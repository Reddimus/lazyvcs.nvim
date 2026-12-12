-- Loads repository status into the sidebar: discovery, summary hydration,
-- restoring expanded details, and invalidation when a repository changes.
local config = require("lazyvcs.config")
local jobs = require("lazyvcs.source_control.jobs")
local model = require("lazyvcs.source_control.model")
local ops = require("lazyvcs.source_control.ops")
local persist = require("lazyvcs.source_control.persist")
local remote_admission = require("lazyvcs.source_control.remote_refresh")
local render = require("lazyvcs.source_control.render")
local sidebar_state = require("lazyvcs.source_control.sidebar_state")
local util = require("lazyvcs.util")
local window = require("lazyvcs.source_control.window")

local M = {}

local states = window.states
local owns_window = window.owns_window
local safely = window.safely

local invalidate_hydration
local reload_local_repo_for_state

-- Advance the generation so late callbacks cannot write into the reset state. A refresh
-- keeps the last completed specs until their replacement arrives; a path change clears them.
local function reset_discovery(state, keep_specs)
	if state.lazyvcs_discovery_handle and type(state.lazyvcs_discovery_handle.kill) == "function" then
		pcall(state.lazyvcs_discovery_handle.kill, state.lazyvcs_discovery_handle, 15)
	end
	state.lazyvcs_discovery_handle = nil
	state.lazyvcs_discovery_generation = (state.lazyvcs_discovery_generation or 0) + 1
	state.lazyvcs_discovering = false
	if not keep_specs then
		state.lazyvcs_repo_specs = nil
	end
	state.lazyvcs_discovery_error = nil
	state.lazyvcs_discovery_incomplete = nil
	state.lazyvcs_discovery_cancelled = nil
end

local function remember_details(state, root)
	state.lazyvcs_restore_details = state.lazyvcs_restore_details or {}
	for current, repo in pairs(state.lazyvcs_repo_cache or {}) do
		if
			(not root or current == root)
			and state.lazyvcs_expanded[model.repo_changes_id(current)]
			and (repo.details_loaded or repo.loading_details)
		then
			state.lazyvcs_restore_details[current] = true
		end
	end
end

local function reset_for_path(state, path)
	if state.lazyvcs_repo_root == path then
		return
	end
	if state.lazyvcs_invalidate_hydration then
		state.lazyvcs_invalidate_hydration(state, nil, "source path changed")
	end
	ops.cancel_commit_generations(state)
	ops.cancel_diff_target(state, "source path changed")
	for scope, generation in pairs(state.lazyvcs_switch_generations or {}) do
		state.lazyvcs_switch_generations[scope] = (generation or 0) + 1
	end
	pcall(jobs.cancel_owner, state, { reason = "source path changed" })
	reset_discovery(state)
	state.lazyvcs_restore_details = {}
	state.lazyvcs_cancelled_summaries = {}
	state.lazyvcs_reload_after_summary = {}
	state.lazyvcs_write_pending = {}
	state.lazyvcs_refresh_view = nil
	state.lazyvcs_repo_cache = {}
	state.lazyvcs_loading_details = {}
	state.lazyvcs_hydration_generation = (state.lazyvcs_hydration_generation or 0) + 1
	state.lazyvcs_hydration_active = false
	state.lazyvcs_hydration_pending = 0
	state.lazyvcs_expanded = {}
	persist.apply_state(state, path)
	state.lazyvcs_repo_root = path
end

---Begin asynchronous repository discovery if specs are unknown or rediscovery is requested.
---
---@return boolean pending `true` when discovery is in flight, so the caller
---should render a loading state and leave `M.navigate` to the callback;
---`false` when the specs are already known and the caller should navigate now.
local function start_discovery(state, rediscover)
	if state.lazyvcs_discovering then
		return true
	end
	if state.lazyvcs_repo_specs ~= nil and not rediscover then
		return false
	end
	state.lazyvcs_discovering = true
	state.lazyvcs_repo_specs = state.lazyvcs_repo_specs or {}
	state.lazyvcs_discovery_error = nil
	state.lazyvcs_discovery_incomplete = nil
	state.lazyvcs_discovery_generation = (state.lazyvcs_discovery_generation or 0) + 1
	local generation = state.lazyvcs_discovery_generation
	state.lazyvcs_discovery_handle = model.discover_async(
		state.path,
		config.get().source_control.scan_depth,
		function(specs, err, problems)
			safely(function()
				if
					states[state.tabid] ~= state
					or state.lazyvcs_discovery_generation ~= generation
					or state.lazyvcs_tearing_down
				then
					return
				end
				state.lazyvcs_discovery_handle = nil
				state.lazyvcs_discovering = false
				state.lazyvcs_repo_specs = specs or {}
				state.lazyvcs_discovery_error = err
				state.lazyvcs_discovery_incomplete = problems and problems.incomplete or nil
				M.navigate(state)
			end)
		end,
		{ entry_budget = 64 }
	)
	return true
end

local function should_remote_refresh(state)
	if state.lazyvcs_remote_refresh ~= nil then
		return state.lazyvcs_remote_refresh
	end
	return config.get().source_control.remote_refresh == "on_open" and "auto" or false
end

local function summary_generation(state, repo_root)
	state.lazyvcs_summary_generations = state.lazyvcs_summary_generations or {}
	return state.lazyvcs_summary_generations[repo_root] or 0
end

local function bump_summary_generation(state, repo_root)
	local generation = summary_generation(state, repo_root) + 1
	state.lazyvcs_summary_generations[repo_root] = generation
	return generation
end

local function update_hydration_counts(state)
	local pending = 0
	local progress = state.lazyvcs_hydration_progress or { roots = {}, total = 0 }
	for root, repo in pairs(state.lazyvcs_repo_cache or {}) do
		if repo.loading_summary then
			pending = pending + 1
			if not progress.roots[root] then
				progress.roots[root] = true
				progress.total = progress.total + 1
			end
		end
	end
	state.lazyvcs_hydration_pending = pending
	state.lazyvcs_hydration_active = pending > 0
	if pending == 0 then
		state.lazyvcs_hydration_progress = nil
	elseif pending > 1 and not state.lazyvcs_hydration_progress then
		state.lazyvcs_hydration_progress = progress
		vim.defer_fn(
			util.safe_callback(function()
				if state.lazyvcs_hydration_progress == progress then
					progress.visible = true
					render.schedule_render(state)
				end
			end),
			200
		)
	end
end

local function resume_details(state)
	if state.lazyvcs_discovering or not owns_window(state) then
		return
	end
	local known, ready = {}, {}
	for _, spec in ipairs(state.lazyvcs_repo_specs or {}) do
		known[spec.root] = true
	end
	for root in pairs(state.lazyvcs_restore_details or {}) do
		local repo = state.lazyvcs_repo_cache[root]
		local job = require("lazyvcs.state").get_repo_job(root)
		if not known[root] then
			state.lazyvcs_restore_details[root] = nil
		elseif repo and repo.summary_loaded and not repo.loading_summary and not (job and job.status == "running") then
			state.lazyvcs_restore_details[root] = nil
			if
				not repo.error
				and state.lazyvcs_repo_visibility[root]
				and state.lazyvcs_expanded[state.path .. "::changes"]
				and state.lazyvcs_expanded[model.repo_changes_id(root)]
				and not repo.details_loaded
			then
				ready[#ready + 1] = root
			end
		end
	end
	for _, root in ipairs(ready) do
		ops.load_repo_details(state, root)
	end
	if #ready > 0 then
		render.schedule_render(state)
	end
end

invalidate_hydration = function(state, repo_root, reason, defer_cancel)
	if reason == "source refreshed" or reason == "repository refreshed" then
		for key in pairs(state.lazyvcs_expanded or {}) do
			local root = key:match("^(.*)::section::")
			if root and (not repo_root or root == repo_root) and state.lazyvcs_force_expand then
				state.lazyvcs_force_expand[model.repo_changes_id(root)] = nil
			end
		end
	end
	if
		reason == "source restarted"
		or reason == "source refreshed"
		or reason == "repository refreshed"
		or reason == "repository changed"
	then
		local current = render.capture_view(state)
		local pending = state.lazyvcs_refresh_view
		local saved = pending and vim.deep_equal(current, pending.expected) and pending.saved or current
		state.lazyvcs_refresh_view = { saved = saved, expected = current }
		if reason == "repository refreshed" then
			remember_details(state, repo_root)
		elseif reason == "source restarted" then
			remember_details(state)
		end
		if reason ~= "repository refreshed" and reason ~= "repository changed" then
			state.lazyvcs_cancelled_summaries = {}
		end
	else
		state.lazyvcs_refresh_view = nil
	end
	state.lazyvcs_hydration_generation = (state.lazyvcs_hydration_generation or 0) + 1
	state.lazyvcs_cancelled_summaries = state.lazyvcs_cancelled_summaries or {}
	for root in pairs(sidebar_state.hydration_roots(state, repo_root)) do
		if state.lazyvcs_remote_refresh_roots and reason == "user" then
			state.lazyvcs_remote_refresh_roots[root] = nil
		end
		state.lazyvcs_cancelled_summaries[root] = reason == "user" or nil
		if reason == "user" and state.lazyvcs_restore_details then
			state.lazyvcs_restore_details[root] = nil
		end
		if state.lazyvcs_reload_after_summary then
			state.lazyvcs_reload_after_summary[root] = nil
		end
		if state.lazyvcs_write_pending then
			state.lazyvcs_write_pending[root] = nil
		end
		bump_summary_generation(state, root)
		-- Detail requests survive summary refreshes, but not repository invalidation.
		sidebar_state.retire_repo_loads(state, root)
	end
	update_hydration_counts(state)
	if defer_cancel then
		return 0
	end
	return jobs.cancel(function(job)
		return job.owner == state
			and (job.scope == "hydration" or job.scope == "details:" .. job.root)
			and (not repo_root or job.root == repo_root)
	end, reason or "hydration invalidated")
end

remote_admission.set_listener(function(root)
	safely(function()
		for _, state in pairs(states) do
			local cached = state.lazyvcs_repo_cache and state.lazyvcs_repo_cache[root]
			if cached and cached.vcs == "svn" then
				-- Invalidation and new publications supersede this tab's private result.
				cached.remote_local = nil
				state.lazyvcs_repo_cache[root] = model.with_remote_snapshot(
					cached,
					remote_admission.read(root),
					(cached.remote_snapshot ~= nil or cached.remote_unknown) and true or nil
				)
				render.schedule_render(state)
			end
		end
	end)
end)

local function start_summary_hydration(state, remote_refresh, remote_refresh_roots)
	local specs = state.lazyvcs_repo_specs or {}
	if #specs == 0 then
		return
	end

	local queue = {}
	for _, repo in ipairs(specs) do
		local cached = state.lazyvcs_repo_cache and state.lazyvcs_repo_cache[repo.root] or nil
		if not (state.lazyvcs_cancelled_summaries or {})[repo.root] and not (cached and cached.loading_summary) then
			local refresh = remote_refresh == true
				or (remote_refresh_roots and remote_refresh_roots[repo.root] == true)
				or false
			if not refresh and remote_refresh == "auto" then
				refresh = remote_admission.claim(
					repo.root,
					config.get().source_control.remote_refresh_interval_ms,
					vim.uv.now()
				)
			end
			if refresh or not (cached and cached.summary_loaded) then
				queue[#queue + 1] = {
					repo = repo,
					remote_refresh = refresh,
					remote_unknown = remote_refresh == "auto" and not refresh or nil,
				}
			end
		end
	end
	if #queue == 0 then
		update_hydration_counts(state)
		return
	end

	state.lazyvcs_hydration_generation = (state.lazyvcs_hydration_generation or 0) + 1
	state.lazyvcs_repo_cache = state.lazyvcs_repo_cache or {}
	for _, item in ipairs(queue) do
		local repo = item.repo
		local previous = state.lazyvcs_repo_cache[repo.root] or {}
		state.lazyvcs_repo_cache[repo.root] = vim.tbl_extend(
			"force",
			previous,
			model.with_remote_snapshot(
				model.make_placeholder(repo, previous),
				remote_admission.read(repo.root),
				item.remote_unknown
			),
			{
				loading_summary = true,
				refreshing_summary = previous.summary_loaded == true,
			}
		)
	end
	update_hydration_counts(state)
	render.render(state)

	local bg = config.get().source_control.background
	for _, item in ipairs(queue) do
		local current_repo = item.repo
		local remote_refresh = item.remote_refresh
		local token = current_repo.vcs == "svn" and remote_refresh and remote_admission.begin(current_repo.root)
		local generation = bump_summary_generation(state, current_repo.root)
		local previous = state.lazyvcs_repo_cache[current_repo.root] or nil
		state.lazyvcs_summary_remote = state.lazyvcs_summary_remote or {}
		state.lazyvcs_summary_remote[current_repo.root] = remote_refresh
		model.load_repo_summary_async(current_repo, {
			previous = previous or {},
			remote_refresh = remote_refresh,
			include_details = current_repo.vcs == "svn"
					and state.lazyvcs_restore_details
					and state.lazyvcs_restore_details[current_repo.root] == true
				or false,
			changes_sort = state.lazyvcs_changes_sort or config.get().source_control.changes_sort,
			status_timeout_ms = bg.status_timeout_ms,
			remote_timeout_ms = bg.remote_timeout_ms,
		}, function(args, opts, on_done)
			jobs.command(current_repo, opts.kind, args, {
				timeout_ms = opts.timeout_ms,
				output_limit_bytes = opts.output_limit_bytes,
				scope = "hydration",
				owner = state,
				priority = remote_refresh and -10 or 0,
			}, on_done)
		end, function(summary, err)
			safely(function()
				if summary_generation(state, current_repo.root) ~= generation then
					return
				end
				local published = false
				if token and summary and not err and not summary.remote_error and not summary.incomplete then
					published = remote_admission.publish(token, summary.remote_snapshot or {})
				end
				local snapshot = remote_admission.read(current_repo.root)
				local cached = state.lazyvcs_repo_cache and state.lazyvcs_repo_cache[current_repo.root] or nil
				if published and token and summary and not snapshot then
					-- The shared cache can reject a large result; its producer still owns it.
					snapshot = { items = summary.remote_snapshot or {}, version = token.version }
					if cached then
						cached.remote_local = snapshot
					end
				end
				state.lazyvcs_repo_cache[current_repo.root] = model.with_remote_snapshot(
					model.merge_summary(
						cached,
						summary or model.make_error(current_repo, cached, err, { remote_refresh = remote_refresh })
					),
					snapshot
				)
				if state.lazyvcs_reload_after_summary and state.lazyvcs_reload_after_summary[current_repo.root] then
					state.lazyvcs_reload_after_summary[current_repo.root] = nil
					local refreshed = state.lazyvcs_repo_cache[current_repo.root]
					refreshed.summary_loaded = false
					if not (cached and cached.details_loaded) then
						refreshed.details_loaded = false
						refreshed.sections = {}
					end
					return start_summary_hydration(state, false)
				end
				if state.lazyvcs_write_pending and state.lazyvcs_write_pending[current_repo.root] then
					state.lazyvcs_write_pending[current_repo.root] = nil
					if reload_local_repo_for_state(state, current_repo.root) then
						return
					end
				end
				update_hydration_counts(state)
				resume_details(state)
				render.schedule_render(state)
			end)
		end)
	end
end

function M.navigate(state)
	state = state or states[window.tabid()]
	if not state or not window.valid_buf(state.bufnr) then
		return
	end
	render.render(state)
	-- Wait for discovery before hydration or consuming remote-refresh intent. The discovery
	-- callback resumes navigation.
	if state.lazyvcs_discovering then
		return state
	end
	local remote_refresh = state.lazyvcs_remote_refresh
	local remote_refresh_roots = state.lazyvcs_remote_refresh_roots
	state.lazyvcs_remote_refresh = nil
	state.lazyvcs_remote_refresh_roots = nil
	start_summary_hydration(state, remote_refresh, remote_refresh_roots)
	resume_details(state)
	return state
end

function M.repository_changed(origin, root, remote_refresh, cancelled)
	local affected, pending_local = {}, {}
	for _, state in pairs(states) do
		local contains = state.lazyvcs_repo_cache and state.lazyvcs_repo_cache[root] ~= nil
		for _, repo in ipairs(state.lazyvcs_repo_specs or {}) do
			contains = contains or repo.root == root
		end
		if contains then
			affected[state] = true
			local previous = state.lazyvcs_repo_cache[root]
			local generation = summary_generation(state, root)
			local preserve = cancelled
				and state ~= origin
				and previous
				and previous.vcs == "svn"
				and previous.loading_summary
				and (state.lazyvcs_summary_remote or {})[root] == false
			remember_details(state, root)
			invalidate_hydration(state, root, "repository changed", true)
			if preserve then
				-- Keep the pending local merge, then read status again after cancellation.
				pending_local[state] = true
				state.lazyvcs_summary_generations[root] = generation
				state.lazyvcs_reload_after_summary = state.lazyvcs_reload_after_summary or {}
				state.lazyvcs_reload_after_summary[root] = true
			end
			state.lazyvcs_repo_cache[root] = previous
					and model.make_placeholder(previous, {
						remote_unknown = previous.remote_unknown,
						remote_local = previous.remote_local,
						loading_summary = preserve or false,
					})
				or nil
			state.lazyvcs_loading_details = state.lazyvcs_loading_details or {}
			state.lazyvcs_loading_details[root] = nil
		end
	end
	jobs.cancel(function(job)
		return affected[job.owner]
			and job.root == root
			and (job.scope == "hydration" and not pending_local[job.owner] or job.scope == "details:" .. root)
	end, "repository changed")
	for state in pairs(affected) do
		if state == origin and remote_refresh ~= false then
			state.lazyvcs_remote_refresh_roots = state.lazyvcs_remote_refresh_roots or {}
			state.lazyvcs_remote_refresh_roots[root] = true
		end
		if owns_window(state) then
			M.navigate(state)
		end
	end
end

reload_local_repo_for_state = function(state, root)
	local job = require("lazyvcs.state").get_repo_job(root)
	if job and job.status == "running" then
		return false
	end
	local previous = state.lazyvcs_repo_cache and state.lazyvcs_repo_cache[root]
	if not (previous and owns_window(state)) then
		return false
	end
	if previous.loading_summary then
		state.lazyvcs_write_pending = state.lazyvcs_write_pending or {}
		state.lazyvcs_write_pending[root] = true
		return true
	end
	remember_details(state, root)
	invalidate_hydration(state, root, "repository changed")
	local fresh = model.make_placeholder(previous, previous)
	fresh.summary_loaded, fresh.details_loaded = false, false
	fresh.loading_summary, fresh.loading_details = false, false
	fresh.sections = {}
	state.lazyvcs_repo_cache[root] = fresh
	state.lazyvcs_loading_details[root] = nil
	M.navigate(state)
	return true
end

function M.local_repository_changed(root)
	local job = require("lazyvcs.state").get_repo_job(root)
	if job and job.status == "running" then
		return
	end
	for _, state in pairs(states) do
		reload_local_repo_for_state(state, root)
	end
end

M.reset_discovery = reset_discovery
M.remember_details = remember_details
M.reset_for_path = reset_for_path
M.start_discovery = start_discovery
M.should_remote_refresh = should_remote_refresh
M.invalidate_hydration = invalidate_hydration
M.start_summary_hydration = start_summary_hydration

return M
