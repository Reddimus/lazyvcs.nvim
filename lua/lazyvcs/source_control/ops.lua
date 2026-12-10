-- Repository-level sidebar actions: load details, refresh, visibility and view
-- toggles, cancel, the actions picker, sync, and switch. File actions, commit,
-- and the job runner live in sibling modules; this module re-exports their entry
-- points so callers keep one table.
local ai = require("lazyvcs.source_control.ai")
local commit = require("lazyvcs.source_control.commit")
local commit_drafts = require("lazyvcs.source_control.commit_drafts")
local config = require("lazyvcs.config")
local file_changes = require("lazyvcs.source_control.file_changes")
local git_sync = require("lazyvcs.source_control.git_sync")
local jobs = require("lazyvcs.source_control.jobs")
local model = require("lazyvcs.source_control.model")
local persist = require("lazyvcs.source_control.persist")
local picker = require("lazyvcs.picker")
local repo_jobs = require("lazyvcs.source_control.repo_jobs")
local repo_switch = require("lazyvcs.source_control.switch")
local session_state = require("lazyvcs.state")
local sidebar_state = require("lazyvcs.source_control.sidebar_state")
local util = require("lazyvcs.util")

local remote_snapshots = require("lazyvcs.source_control.remote_refresh")

local M = {}

M.cancel_commit_generations = commit_drafts.cancel_commit_generations
M.edit_commit_message = commit.edit_commit_message
M.generate_commit_message = commit.generate_commit_message
M.commit_repo = commit.commit_repo
M.cancel_diff_target = file_changes.cancel_diff_target
M.open_change = file_changes.open_change
M.stage_file = file_changes.stage_file
M.unstage_file = file_changes.unstage_file
M.revert_file = file_changes.revert_file

local current_node = sidebar_state.current_node
local navigate = sidebar_state.navigate
local window_exists = sidebar_state.window_exists
local current_repo = sidebar_state.current_repo
local repo_generation = sidebar_state.repo_generation
local invalidate_hydration = sidebar_state.invalidate_hydration
local repo_changes_expanded = sidebar_state.repo_changes_expanded
local set_repo_changes_expanded = sidebar_state.set_repo_changes_expanded
local restart_source = sidebar_state.restart_source
local navigate_if_visible = sidebar_state.navigate_if_visible
local clear_repo_details_loading = sidebar_state.clear_repo_details_loading
local refresh_repo = sidebar_state.refresh_repo
local confirm_mutation = repo_jobs.confirm_mutation
local current_repo_job = repo_jobs.current_repo_job
local repo_is_busy = repo_jobs.repo_is_busy
local notify_repo_busy = repo_jobs.notify_repo_busy
local clear_repo_job_errors = repo_jobs.clear_repo_job_errors
local set_repo_job = repo_jobs.set_repo_job
local start_repo_job = repo_jobs.start_repo_job
local start_command = repo_jobs.start_command
local start_simple_repo_job = repo_jobs.start_simple_repo_job
local start_git_push = git_sync.start_git_push
local start_git_integrate = git_sync.start_git_integrate

local function repo_needs_publish(repo)
	return repo and repo.sync and repo.sync.status == "publish"
end

function M.load_repo_details(state, root)
	local repo = state.lazyvcs_repo_cache and state.lazyvcs_repo_cache[root]
	if
		not repo
		or not window_exists(state)
		or state.lazyvcs_target_owner_valid and not state.lazyvcs_target_owner_valid(state)
		or repo_is_busy(root)
	then
		return repo
	end
	if repo.details_loaded then
		return repo
	end
	if repo.loading_details then
		return repo
	end

	state.lazyvcs_loading_details = state.lazyvcs_loading_details or {}
	state.lazyvcs_loading_details[repo.root] = true
	state.lazyvcs_repo_cache[repo.root] = vim.tbl_extend("force", repo, { loading_details = true })

	local generation = repo_generation(state, repo.root)
	local bg = config.get().source_control.background
	model.load_repo_details_async(repo, {
		previous = repo,
		remote_refresh = false,
		changes_sort = state.lazyvcs_changes_sort or config.get().source_control.changes_sort,
		status_timeout_ms = bg.status_timeout_ms,
		remote_timeout_ms = bg.remote_timeout_ms,
	}, function(args, opts, on_done)
		jobs.command(repo, opts.kind, args, {
			timeout_ms = opts.timeout_ms,
			output_limit_bytes = opts.output_limit_bytes,
			generation = generation,
			-- Use a per-repository scope; one repository generation must not mark another
			-- repository stale.
			scope = "details:" .. repo.root,
			owner = state,
			priority = 10,
		}, on_done)
	end, function(detail, err)
		local ok, failure = pcall(function()
			if repo_generation(state, repo.root) ~= generation then
				return
			end
			state.lazyvcs_loading_details[repo.root] = nil
			if state.lazyvcs_target_owner_valid and not state.lazyvcs_target_owner_valid(state) then
				local cached = state.lazyvcs_repo_cache[repo.root]
				if cached then
					cached.loading_details = false
					state.lazyvcs_restore_details = state.lazyvcs_restore_details or {}
					state.lazyvcs_restore_details[repo.root] = true
				end
				return
			end
			if detail then
				state.lazyvcs_repo_cache[repo.root] = model.merge_details(state.lazyvcs_repo_cache[repo.root], detail)
			else
				state.lazyvcs_repo_cache[repo.root] =
					model.merge_details(state.lazyvcs_repo_cache[repo.root], model.make_error(repo, repo, err))
				util.notify(tostring(err):gsub("[\r\n]+", " "), vim.log.levels.WARN)
			end
			state.lazyvcs_repo_cache[repo.root] =
				model.with_remote_snapshot(state.lazyvcs_repo_cache[repo.root], remote_snapshots.read(repo.root))
			navigate_if_visible(state)
		end)
		if not ok then
			util.notify(tostring(failure):gsub("[\r\n]+", " "), vim.log.levels.ERROR)
		end
	end)
	return state.lazyvcs_repo_cache[repo.root]
end

function M.refresh(state, remote_refresh)
	require("lazyvcs.backends").invalidate(state.path)
	clear_repo_job_errors()
	restart_source(state, remote_refresh)
end

function M.toggle_show_clean(state)
	persist.mark(state, "show_clean")
	state.lazyvcs_show_clean = not state.lazyvcs_show_clean
	persist.save_state(state)
	navigate(state)
end

function M.toggle_changes_view_mode(state)
	persist.mark(state, "changes_view_mode")
	state.lazyvcs_changes_view_mode = state.lazyvcs_changes_view_mode == "tree" and "list" or "tree"
	persist.save_state(state)
	navigate(state)
end

function M.cycle_changes_sort(state)
	persist.mark(state, "changes_sort")
	local current = state.lazyvcs_changes_sort or config.get().source_control.changes_sort
	local order = { "path", "name", "status" }
	local next_index = 1
	for index, value in ipairs(order) do
		if value == current then
			next_index = (index % #order) + 1
			break
		end
	end
	state.lazyvcs_changes_sort = order[next_index]
	persist.save_state(state)
	navigate(state)
end

function M.focus_repo(state, node, activate_changes)
	local repo = current_repo(state, node)
	if not repo then
		return
	end

	state.lazyvcs_focused_repo = repo.root
	state.lazyvcs_repo_visibility_overrides = state.lazyvcs_repo_visibility_overrides or {}
	if state.lazyvcs_selection_mode == "single" then
		state.lazyvcs_repo_visibility_overrides = { [repo.root] = true }
	else
		state.lazyvcs_repo_visibility_overrides[repo.root] = true
	end

	if activate_changes and not repo_is_busy(repo.root) then
		repo = M.load_repo_details(state, repo.root)
		state.lazyvcs_force_expand = state.lazyvcs_force_expand or {}
		state.lazyvcs_force_expand[model.repo_changes_id(repo.root)] = true
	end

	persist.save_state(state)
	navigate(state)
end

function M.toggle_repo_visibility(state, node)
	node = node or current_node(state)
	local repo = current_repo(state, node)
	if not repo then
		return
	end

	state.lazyvcs_repo_visibility = state.lazyvcs_repo_visibility or {}
	state.lazyvcs_repo_visibility_overrides = state.lazyvcs_repo_visibility_overrides or {}
	if state.lazyvcs_selection_mode == "single" then
		state.lazyvcs_repo_visibility_overrides = { [repo.root] = true }
		state.lazyvcs_focused_repo = repo.root
	else
		local enabled = state.lazyvcs_repo_visibility[repo.root] == true
		state.lazyvcs_repo_visibility_overrides[repo.root] = not enabled
		if enabled and state.lazyvcs_focused_repo == repo.root then
			state.lazyvcs_focused_repo = nil
		elseif not enabled then
			state.lazyvcs_focused_repo = repo.root
		end
	end

	persist.save_state(state)
	navigate(state)
end

function M.collapse_repo(state, node)
	local repo = current_repo(state, node)
	if repo and repo_changes_expanded(state, node, repo) then
		return set_repo_changes_expanded(state, repo, false)
	end
end

function M.retry_repo(state, node)
	local repo = current_repo(state, node)
	if not repo then
		return
	end
	state.lazyvcs_restore_details = state.lazyvcs_restore_details or {}
	state.lazyvcs_restore_details[repo.root] = true
	refresh_repo(state, repo.root, false)
end

function M.open_repo(state, node, _toggle_node)
	local repo = current_repo(state, node)
	if not repo then
		return
	end
	local expanded = repo_changes_expanded(state, node, repo)
	local busy = repo_is_busy(repo.root)
	if expanded and (repo.details_loaded or busy or repo.loading_details or repo.detail_error) then
		return set_repo_changes_expanded(state, repo, false)
	end
	if not repo.details_loaded then
		if busy then
			return
		end
		if not expanded then
			state.lazyvcs_force_expand = state.lazyvcs_force_expand or {}
			state.lazyvcs_force_expand[model.repo_changes_id(repo.root)] = true
		end
		M.load_repo_details(state, repo.root)
		return navigate(state)
	end
	if busy then
		return
	end
	return set_repo_changes_expanded(state, repo, true)
end

local function repo_actions(repo)
	local actions = {
		{ label = "Compare against base...", action = "compare" },
		{ label = "Show patch", action = "patch" },
		{ label = "Commit", action = "commit", enabled = not repo.incomplete },
		{ label = "Generate Commit Message", action = "generate", enabled = ai.available() },
		{ label = "Refresh", action = "refresh" },
	}

	local job = current_repo_job(repo.root)
	if
		job and job.status == "error" and job.error
		or repo.error
		or repo.detail_error
		or repo.remote_error
		or (repo.sync and repo.sync.fetch_error)
		or ai.last_error(repo.root)
	then
		actions[#actions + 1] = { label = "Show Last Error", action = "show_error" }
	end

	if repo.vcs == "git" then
		if repo.upstream or repo.has_remotes ~= false then
			actions[#actions + 1] = { label = "Sync Changes", action = "sync" }
			actions[#actions + 1] = { label = "Pull", action = "pull" }
			actions[#actions + 1] = { label = "Push", action = "push" }
		end
		if repo.has_remotes ~= false then
			actions[#actions + 1] = { label = "Fetch", action = "fetch" }
		end
		actions[#actions + 1] = { label = "Checkout Branch or Tag...", action = "switch" }
		actions[#actions + 1] = { label = "Stage All", action = "stage_all", enabled = not repo.incomplete }
	else
		actions[#actions + 1] = { label = "Switch...", action = "switch" }
		actions[#actions + 1] = { label = "Update", action = "update" }
	end

	return vim.tbl_filter(function(item)
		return item.enabled == nil or item.enabled
	end, actions)
end

-- `:LazyVCS sidebar cancel <path>` matches jobs by root, so the argument has to
-- canonicalize the same way the job owners did.
local function normalize_cancel_root(path)
	if not path or path == "" then
		return nil
	end
	return util.canonical_path(path)
end

function M.cancel(path, opts)
	opts = opts or {}
	local root = normalize_cancel_root(path)
	local ai_count = commit_drafts.cancel_matching_generations(root, opts)
	ai_count = ai_count
		+ require("lazyvcs.source_control.ai_requests").cancel(
			root,
			not opts.all_owners and opts.owner or nil,
			opts.reason
		)
	local count = jobs.cancel(function(job)
		if job.kind == "buffer" then
			return false
		end
		if root and job.root ~= root then
			return false
		end
		if not opts.all_owners then
			if opts.owner ~= nil and job.owner ~= opts.owner then
				return false
			end
			if job.scope == "hydration" then
				return opts.owner ~= nil
			end
		end
		return true
	end, opts.reason or "user")
	local function owns(job)
		return opts.all_owners or opts.owner == nil or opts.owner == (job.owner or job.root)
	end
	if root then
		local current = session_state.get_repo_job(root)
		if current and current.status == "running" and not jobs.has_active_repo(root) and owns(current) then
			session_state.clear_repo_job(root)
		end
	else
		for _, job in ipairs(session_state.list_repo_jobs()) do
			if job.status == "running" and not jobs.has_active_repo(job.root) and owns(job) then
				session_state.clear_repo_job(job.root)
			end
		end
	end
	return count + ai_count
end

function M.cancel_repo(state, node)
	local repo = current_repo(state, node or current_node(state))
	if not repo then
		local count = invalidate_hydration(state, nil, "user")
		state.lazyvcs_loading_details = {}
		for _, cached in pairs(state.lazyvcs_repo_cache or {}) do
			cached.loading_details = false
		end
		state.lazyvcs_remote_refresh = nil
		state.lazyvcs_remote_refresh_roots = nil
		local handle = state.lazyvcs_discovery_handle
		state.lazyvcs_discovery_generation = (state.lazyvcs_discovery_generation or 0) + 1
		state.lazyvcs_discovery_handle = nil
		if state.lazyvcs_discovering then
			state.lazyvcs_discovery_cancelled = true
			count = count + 1
		end
		state.lazyvcs_discovering = false
		if handle and type(handle.kill) == "function" then
			pcall(handle.kill, handle, 15)
		end
		if state.lazyvcs_repaint then
			state.lazyvcs_repaint(state)
		else
			navigate_if_visible(state)
		end
		util.notify(
			count > 0 and string.format("Cancelled %d active operation(s)", count) or "No active operation to cancel",
			count > 0 and vim.log.levels.INFO or vim.log.levels.WARN
		)
		return count
	end
	local hydration_count = invalidate_hydration(state, repo.root, "user")
	clear_repo_details_loading(state, repo.root)
	if state.lazyvcs_diff_target_root == repo.root then
		M.cancel_diff_target(state, "user")
	end
	local count = hydration_count + M.cancel(repo.root, { owner = state })
	count = count + M.cancel(repo.root, { owner = repo.root })
	if state.lazyvcs_repaint then
		state.lazyvcs_repaint(state)
	else
		navigate_if_visible(state)
	end
	util.notify(
		count == 1 and ("Cancelled the active operation for " .. repo.name)
			or string.format("Cancelled %d operations for %s", count, repo.name),
		count > 0 and vim.log.levels.INFO or vim.log.levels.WARN
	)
	return count
end

local function execute_repo_action(state, repo, action, node)
	if action == "show_error" then
		local job = current_repo_job(repo.root)
		local errors = {}
		local candidates = {
			job and job.error,
			repo.error,
			repo.detail_error,
			repo.remote_error,
			repo.sync and repo.sync.fetch_error,
			ai.last_error(repo.root),
		}
		for i = 1, 6 do
			local err = candidates[i]
			if err then
				errors[#errors + 1] = tostring(err):gsub("\n$", "")
			end
		end
		if #errors > 0 then
			return util.show_text(
				"LazyVCS: Last Error",
				vim.split(table.concat(errors, "\n\n"), "\n", { plain = true })
			)
		end
		return
	end
	if action == "patch" then
		return require("lazyvcs").patch({
			path = repo.root,
			editor_winid = state.editor_winid,
			anchor_winid = state.winid,
		})
	end
	if action == "compare" then
		if window_exists(state) then
			vim.api.nvim_set_current_win(state.winid)
			return require("lazyvcs.compare").open({ path = repo.root })
		end
		return
	end
	if action == "cancel" then
		return M.cancel_repo(state, node)
	end
	if action == "commit" then
		return M.commit_repo(state, node)
	end
	if action == "generate" then
		return M.generate_commit_message(state, node)
	end
	if action == "refresh" then
		clear_repo_job_errors(repo.root)
		refresh_repo(state, repo.root, true)
		return
	end
	local busy, job = repo_is_busy(repo.root)
	if busy then
		return notify_repo_busy(repo, job)
	end
	local mutation_labels = {
		stage_all = "Stage all changes in " .. repo.name .. "?",
		fetch = "Fetch " .. repo.name .. "?",
		pull = "Pull " .. repo.name .. "?",
		update = "Update " .. repo.name .. "?",
		sync = repo.vcs == "svn" and ("Sync " .. repo.name .. "?") or nil,
	}
	if mutation_labels[action] then
		return confirm_mutation(state, mutation_labels[action], function()
			execute_repo_action(state, repo, "_" .. action, node)
		end)
	end
	if action:sub(1, 1) == "_" then
		action = action:sub(2)
	end
	if action == "stage_all" then
		local current = state.lazyvcs_repo_cache and state.lazyvcs_repo_cache[repo.root] or repo
		if repo.incomplete or current.incomplete then
			return util.notify("Status incomplete; refresh before Stage All.", vim.log.levels.WARN)
		end
		if repo.vcs ~= "git" then
			util.notify("Stage all is only supported for Git", vim.log.levels.WARN)
			return
		end
		return start_simple_repo_job(
			state,
			repo,
			{
				action = "stage_all",
				label = "Staging all changes...",
				sync_text = "Stage All",
				remote_refresh = false,
			},
			"git_stage_all",
			{ "git", "add", "-A" },
			{
				status_complete = function()
					return not ((state.lazyvcs_repo_cache or {})[repo.root] or repo).incomplete
				end,
			}
		)
	end
	if action == "switch" then
		return M.switch_repo(state, node)
	end
	if action == "fetch" then
		start_repo_job(state, repo, {
			action = "fetch",
			label = "Fetching...",
			sync_text = "Fetch",
			remote_refresh = false,
			start = function(resolve, reject)
				start_command(
					repo,
					"git_fetch",
					{ "git", "fetch", "--all", "--prune", "--quiet" },
					function(result, err, raw)
						if err then
							return reject(err, raw)
						end
						resolve(result, raw)
					end
				)
			end,
		})
		return
	end
	if action == "pull" then
		start_repo_job(state, repo, {
			action = "pull",
			label = "Pulling...",
			sync_text = "Pull",
			remote_refresh = false,
			checktime = true,
			close_sessions = true,
			guard_modified_buffers = true,
			start = function(resolve, reject)
				start_git_integrate(repo, false, function(result, err, raw)
					if err then
						return reject(err, raw)
					end
					resolve(result, raw)
				end)
			end,
		})
		return
	end
	if action == "push" then
		local publishing = repo_needs_publish(repo)
		start_repo_job(state, repo, {
			action = "push",
			label = publishing and "Publishing..." or "Pushing...",
			sync_text = publishing and "Publish" or "Push",
			remote_refresh = true,
			start = function(resolve, reject)
				start_git_push(repo, function(result, err, raw)
					if err then
						return reject(err, raw)
					end
					resolve(result, raw)
				end)
			end,
		})
		return
	end
	if action == "update" or (action == "sync" and repo.vcs ~= "git") then
		start_repo_job(state, repo, {
			action = action,
			label = "Updating...",
			sync_text = "Update",
			remote_refresh = true,
			checktime = true,
			close_sessions = true,
			guard_modified_buffers = true,
			start = function(resolve, reject)
				start_command(
					repo,
					"svn_update",
					{ "svn", "update", util.svn_target(repo.root) },
					function(result, err, raw)
						if err then
							return reject(err, raw)
						end
						resolve(result, raw)
					end,
					{ guard_modified_buffers = true }
				)
			end,
		})
		return
	end
	if action == "sync" then
		local publishing = repo_needs_publish(repo)
		start_repo_job(state, repo, {
			action = "sync",
			label = publishing and "Publishing..." or "Syncing...",
			sync_text = publishing and "Publish" or "Sync",
			remote_refresh = false,
			checktime = true,
			start = function(resolve, reject)
				start_git_integrate(repo, true, function(result, err, raw)
					if err then
						return reject(err, raw)
					end
					resolve(result, raw)
				end)
			end,
		})
		return
	end
end

function M.switch_repo(state, node)
	local repo = current_repo(state, node)
	if not repo then
		return
	end
	local busy, job = repo_is_busy(repo.root)
	if busy then
		return notify_repo_busy(repo, job)
	end

	local marker = {}
	set_repo_job(state, repo.root, {
		token = marker,
		owner = state,
		status = "running",
		action = "switch_targets",
		label = "Loading targets...",
		sync_text = "Branches",
	})
	local bg = config.get().source_control.background
	-- One generation per enumeration, established here. Bumping it inside the
	-- per-command runner below would make each step of the chain supersede the
	-- previous one and cancel the enumeration's own earlier subprocesses.
	local origin_path = state.path
	state.lazyvcs_switch_generations = state.lazyvcs_switch_generations or {}
	local switch_scope = "switch:" .. tostring(repo.root)
	local switch_generation = (state.lazyvcs_switch_generations[switch_scope] or 0) + 1
	state.lazyvcs_switch_generations[switch_scope] = switch_generation
	return repo_switch.open_async(repo, {
		cancel_id = function(id)
			jobs.cancel(function(candidate)
				return candidate.id == id
			end, "switch targets cancelled")
		end,
		-- Check picker liveness separately; cancelled SVN callbacks can continue the
		-- enumeration chain.
		is_stale = function()
			return state.lazyvcs_tearing_down == true
				or not window_exists(state)
				or state.path ~= origin_path
				or (
					state.lazyvcs_switch_generations
					and state.lazyvcs_switch_generations[switch_scope] ~= switch_generation
				)
		end,
		on_complete = function()
			local current = session_state.get_repo_job(repo.root)
			if current and current.token == marker then
				session_state.clear_repo_job(repo.root)
			end
		end,
		on_ready = function()
			navigate_if_visible(state)
		end,
		before_mutation = function()
			return true
		end,
		run_mutation = function(target_repo, choice, args, mutation_opts)
			local label = choice and (choice.label or choice.short or choice.text or choice.name) or "selected target"
			confirm_mutation(state, "Switch " .. target_repo.name .. " to " .. label .. "?", function()
				local guard_worktree = not (choice and choice.preserves_worktree)
				start_repo_job(state, target_repo, {
					action = "switch",
					label = "Switching...",
					sync_text = "Switch",
					remote_refresh = false,
					checktime = true,
					close_sessions = true,
					guard_modified_buffers = guard_worktree,
					start = function(resolve, reject)
						start_command(target_repo, "switch_mutation", args, function(result, err, raw)
							if err then
								return reject(err, raw)
							end
							resolve(result, raw)
						end, {
							cwd = mutation_opts.cwd or target_repo.root,
							guard_modified_buffers = guard_worktree,
						})
					end,
					after_success = function(result)
						if type(mutation_opts.on_success) == "function" then
							mutation_opts.on_success(result)
						end
					end,
				})
			end)
		end,
		after_mutation = function() end,
	}, function(args, opts, on_done)
		-- Own enumeration with the sidebar state so teardown cancels it. Use a per-repository
		-- scope and generation to avoid stale watermarks from earlier sidebar lifetimes.
		return jobs.command(repo, opts.kind or "switch", args, {
			timeout_ms = bg.switch_timeout_ms,
			owner = state,
			generation = switch_generation,
			scope = switch_scope,
			priority = 20,
		}, on_done)
	end)
end

function M.run_primary_action(state, node)
	node = node or current_node(state)
	local repo = current_repo(state, node)
	if not repo then
		return
	end
	local action = node.extra and node.extra.action or "commit"
	execute_repo_action(state, repo, action, node)
end

function M.repo_action_picker(state, node)
	local repo = current_repo(state, node)
	if not repo then
		return
	end
	local busy, job = repo_is_busy(repo.root)
	if busy and job then
		return picker.select({
			{
				label = "Cancel " .. (job.label or job.sync_text or "Operation"),
				action = "cancel",
			},
		}, {
			prompt = "Operation running for " .. repo.name,
			format_item = function(item)
				return item.label
			end,
			snacks = {
				layout = "select",
				matcher = { sort_empty = true },
			},
		}, function(choice)
			if choice then
				execute_repo_action(state, repo, choice.action, node)
			end
		end)
	end
	local actions = repo_actions(repo)
	picker.select(actions, {
		prompt = "Actions for " .. repo.name,
		format_item = function(item)
			return item.label
		end,
		snacks = {
			layout = "select",
			matcher = { sort_empty = true },
		},
	}, function(choice)
		if not choice then
			return
		end
		execute_repo_action(state, repo, choice.action, node)
	end)
end

function M.sync_repo(state, node)
	local repo = current_repo(state, node)
	if not repo then
		return
	end
	local busy, job = repo_is_busy(repo.root)
	if busy then
		return notify_repo_busy(repo, job)
	end
	if config.get().source_control.sync_button_behavior == "direct" then
		return execute_repo_action(state, repo, "sync", node)
	end
	return M.repo_action_picker(state, node)
end

return M
