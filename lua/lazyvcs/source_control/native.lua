local config = require("lazyvcs.config")
local compat = require("lazyvcs.compat")
local display = require("lazyvcs.source_control.display")
local jobs = require("lazyvcs.source_control.jobs")
local model = require("lazyvcs.source_control.model")
local ops = require("lazyvcs.source_control.ops")
local persist = require("lazyvcs.source_control.persist")
local remote_admission = require("lazyvcs.source_control.remote_refresh")
local util = require("lazyvcs.util")

local M = {}

local states = {}
local ns = vim.api.nvim_create_namespace("lazyvcs_native")
local strwidth = vim.api.nvim_strwidth
local lifecycle_augroup
local invalidate_hydration
local reload_local_repo_for_state

-- Canonical, not merely normalized: `state.path` is an identity that gets
-- compared against backend-reported roots. See `util.canonical_path`.
local function normalize(path)
	return util.canonical_path(path or vim.fn.getcwd())
end

local function tabid()
	return vim.api.nvim_get_current_tabpage()
end

local function valid_win(winid)
	return winid and vim.api.nvim_win_is_valid(winid)
end

local function valid_buf(bufnr)
	return bufnr and vim.api.nvim_buf_is_valid(bufnr)
end

local function owns_window(state)
	return valid_win(state.winid) and valid_buf(state.bufnr) and vim.api.nvim_win_get_buf(state.winid) == state.bufnr
end

local function restore_window(state)
	if not valid_win(state.winid) then
		return
	end
	for name, value in pairs(state.lazyvcs_window_options or {}) do
		if util.get_win_option(state.winid, name) == (state.lazyvcs_applied_options or {})[name] then
			util.set_win_option(state.winid, name, value)
		end
	end
	state.lazyvcs_window_options = nil
	state.lazyvcs_applied_options = nil
end

local function safely(callback)
	local ok, err = pcall(callback)
	if not ok then
		util.notify("Source-control callback failed: " .. tostring(err):gsub("[\r\n]+", " "), vim.log.levels.ERROR)
	end
end

local function schedule(callback)
	vim.schedule(function()
		safely(callback)
	end)
end

local function setup_highlights()
	vim.api.nvim_set_hl(0, "LazyVcsDisabled", { default = true, link = "Comment" })
	vim.api.nvim_set_hl(0, "LazyVcsBusy", { default = true, link = "DiagnosticInfo" })
	vim.api.nvim_set_hl(0, "LazyVcsFile", { default = true, link = "Normal" })
	vim.api.nvim_set_hl(0, "LazyVcsSection", { default = true, link = "Title" })
	vim.api.nvim_set_hl(0, "LazyVcsSecondary", { default = true, link = "Comment" })
end

setup_highlights()
vim.api.nvim_create_autocmd("ColorScheme", {
	group = vim.api.nvim_create_augroup("lazyvcs_source_control_highlights", { clear = true }),
	callback = util.safe_callback(setup_highlights),
})

local function truncate_left(text, max_width)
	text = text or ""
	if max_width <= 0 then
		return ""
	end
	if strwidth(text) <= max_width then
		return text
	end
	if max_width <= 3 then
		local chars = vim.fn.strchars(text)
		return vim.fn.strcharpart(text, math.max(0, chars - max_width), max_width)
	end
	local suffix_width = max_width - 3
	local out = ""
	for index = vim.fn.strchars(text) - 1, 0, -1 do
		local next_text = vim.fn.strcharpart(text, index, 1) .. out
		if strwidth(next_text) > suffix_width then
			break
		end
		out = next_text
	end
	return "..." .. out
end

local function compact_sync_text(sync)
	local text = sync and sync.text or ""
	local status = sync and sync.status or ""
	if text == "" then
		return ""
	end
	if status == "publish" then
		return "Pub"
	end
	-- Parenthesised so this returns one value, not (string, count) -- see the
	-- note on `util.trim`.
	return (text:gsub("%s+", ""))
end

local function repo_count_text(counts)
	if counts and counts.complete == false then
		return "?"
	end
	local local_changes = counts and counts.local_changes or 0
	if local_changes <= 0 then
		return ""
	end
	return tostring(local_changes)
end

local function status_text_for_width(sync, counts, max_width)
	local full = sync and sync.text or ""
	local compact = compact_sync_text(sync)
	local count = repo_count_text(counts)
	for _, candidate in ipairs({ full, compact, count }) do
		if candidate ~= "" and strwidth(candidate) <= max_width then
			return candidate
		end
	end
	return nil
end

local function fit_right_text(text, max_width, min_width)
	text = text or ""
	min_width = min_width or 1
	if text == "" or max_width < min_width then
		return nil
	end
	if strwidth(text) <= max_width then
		return text
	end
	local truncated = truncate_left(text, max_width)
	if strwidth(truncated) < min_width then
		return nil
	end
	return truncated
end

local function compose_right_meta(primary, sync, counts, max_width)
	max_width = math.max(0, max_width or 0)
	local status = status_text_for_width(sync, counts, max_width)
	if not primary or primary == "" then
		return status or ""
	end
	if status and status ~= "" then
		local primary_budget = max_width - strwidth(status) - 1
		if primary_budget >= 8 then
			local display = fit_right_text(primary, primary_budget, 8)
			if display then
				return display .. " " .. status
			end
		end
		return status
	end
	return fit_right_text(primary, max_width, 8) or ""
end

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

local function icon(node)
	if node.type == "root" then
		return "󰉋"
	end
	if node.type == "repo_selector" or node.type == "repo_changes" then
		return node.extra and node.extra.vcs == "svn" and "󰘦" or "󰊢"
	end
	if node.type == "commit_input" then
		return "󰏫"
	end
	if node.type == "action_button" then
		return "󰒓"
	end
	if node.type == "view_section" or node.type == "section" then
		return "󰉋"
	end
	if node.type == "folder" then
		return ""
	end
	if node.type == "message" then
		return "󰍩"
	end
	return "󰈙"
end

local function right_meta(node, max_width)
	local extra = node.extra or {}
	if node.type == "root" then
		if extra.hydration_active and (extra.hydration_pending or 0) > 0 then
			return "󰑓"
		end
		return ""
	end
	if node.type == "repo_selector" then
		return compose_right_meta(display.label(extra.path_label), extra.sync, extra.counts, max_width)
	end
	if node.type == "repo_changes" then
		return compose_right_meta(display.label(extra.branch), extra.sync, extra.counts, max_width)
	end
	if node.type == "commit_input" and extra.show_input_action_button then
		local label = extra.primary_label or ""
		if strwidth(label) > (max_width or 0) then
			label = label:match("^(%S+)") or label
			if label:match("^Loading") then
				label = "Loading"
			end
		end
		return strwidth(label) <= (max_width or 0) and label or ""
	end
	if node.type == "file" and extra.status then
		return vim.trim(extra.status)
	end
	return ""
end

local function display_name(node)
	if node.type == "repo_selector" then
		local prefix = node.extra and node.extra.visible and "● " or "○ "
		if node.extra and node.extra.focused then
			prefix = "▸ "
		end
		return prefix .. display.label(node.name)
	end
	return display.label(node.name)
end

local function highlight_for(node)
	if node.extra and node.extra.disabled then
		return "LazyVcsDisabled"
	end
	if node.extra and node.extra.error then
		return "DiagnosticError"
	end
	if node.type == "repo_selector" or node.type == "repo_changes" or node.type == "folder" then
		return "Directory"
	end
	if node.type == "commit_input" then
		return "String"
	end
	if node.type == "action_button" then
		return "Function"
	end
	if node.type == "file" then
		return "LazyVcsFile"
	end
	if node.type == "section" or node.type == "view_section" then
		return "LazyVcsSection"
	end
	return "LazyVcsSecondary"
end

local function desired_line_width(node, depth)
	local has_children = #(node.children or {}) > 0
	local marker = has_children and "▾ " or "  "
	local left = string.rep("  ", depth) .. marker .. icon(node) .. " " .. display_name(node)
	local extra = node.extra or {}
	local meta = ""
	if node.type == "root" and extra.hydration_active and (extra.hydration_pending or 0) > 0 then
		meta = "󰑓"
	elseif node.type == "repo_selector" then
		local primary = display.label(extra.path_label)
		local sync = extra.sync and extra.sync.text or ""
		meta = vim.trim((primary .. " " .. sync):gsub("%s+", " "))
	elseif node.type == "repo_changes" then
		local primary = display.label(extra.branch)
		local sync = extra.sync and extra.sync.text or ""
		meta = vim.trim((primary .. " " .. sync):gsub("%s+", " "))
	elseif node.type == "commit_input" and extra.show_input_action_button then
		meta = extra.primary_label or ""
	elseif node.type == "file" and extra.status then
		meta = vim.trim(extra.status)
	end
	if meta == "" then
		return strwidth(left)
	end
	return strwidth(left) + 1 + strwidth(meta)
end

local function line_for_node(node, depth, width)
	local expanded = node.is_expanded and node:is_expanded() or false
	local has_children = #(node.children or {}) > 0
	local marker = has_children and (expanded and "▾ " or "▸ ") or "  "
	local left = string.rep("  ", depth) .. marker .. icon(node) .. " " .. display_name(node)
	local left_width = strwidth(left)
	if left_width >= width then
		if node.type == "root" then
			local prefix = string.rep("  ", depth) .. marker .. icon(node) .. " SC: "
			return prefix .. truncate_left(display.label(node.path), math.max(0, width - strwidth(prefix)))
		end
		return util.truncate_display(left, width)
	end

	local meta_budget = width - left_width - 1
	local meta = right_meta(node, meta_budget)
	if meta == "" then
		return left
	end
	local padding = width - left_width - strwidth(meta)
	if padding < 1 then
		return left
	end
	return left .. string.rep(" ", padding) .. meta, #left + padding
end

local function selection_identity(node)
	local extra = node and node.extra or {}
	if node and node.type == "file" then
		return table.concat({ extra.repo_root or "", extra.section or "", extra.relpath or "" }, "\0")
	end
end

local function capture_view(state)
	if not owns_window(state) then
		return nil
	end
	local ok, cursor = pcall(vim.api.nvim_win_get_cursor, state.winid)
	if not ok then
		return nil
	end
	local node = state.lazyvcs_line_nodes and state.lazyvcs_line_nodes[cursor[1]] or nil
	local view
	pcall(vim.api.nvim_win_call, state.winid, function()
		view = vim.fn.winsaveview()
	end)
	return {
		node_id = node and node.id or nil,
		selection_identity = selection_identity(node),
		lnum = cursor[1],
		col = cursor[2],
		view = view,
	}
end

local function line_for_node_id(state, node_id, identity)
	if not node_id then
		return nil
	end
	for line, node in pairs(state.lazyvcs_line_nodes or {}) do
		if node.id == node_id or (identity and selection_identity(node) == identity) then
			return line
		end
	end
	return nil
end

local function restore_view(state, saved)
	if not saved or not owns_window(state) then
		return
	end
	local current_win = vim.api.nvim_get_current_win()
	pcall(vim.api.nvim_win_call, state.winid, function()
		if saved.view then
			pcall(vim.fn.winrestview, saved.view)
		end
		local line_count = math.max(1, vim.api.nvim_buf_line_count(state.bufnr))
		local lnum = line_for_node_id(state, saved.node_id, saved.selection_identity)
			or math.min(saved.lnum or 1, line_count)
		local line = vim.api.nvim_buf_get_lines(state.bufnr, lnum - 1, lnum, false)[1] or ""
		vim.api.nvim_win_set_cursor(state.winid, { lnum, math.min(saved.col or 0, #line) })
	end)
	if valid_win(current_win) and vim.api.nvim_get_current_win() ~= current_win then
		pcall(vim.api.nvim_set_current_win, current_win)
	end
end

local function attach_node_methods(state, node)
	node.is_expanded = function(current)
		return state.lazyvcs_expanded[current.id] == true
	end
	return node
end

local function apply_force_expand(state, node)
	if not node then
		return
	end
	if state.lazyvcs_force_expand and state.lazyvcs_force_expand[node.id] then
		state.lazyvcs_expanded[node.id] = true
		local repo = node.type == "repo_changes" and state.lazyvcs_repo_cache[node.extra.repo_root]
		if not repo or repo.details_loaded or repo.detail_error or repo.error then
			state.lazyvcs_force_expand[node.id] = nil
		end
		if node.type == "repo_changes" then
			for _, child in ipairs(node.children or {}) do
				if child.type == "section" then
					state.lazyvcs_expanded[child.id] = true
				end
			end
		end
	end
	for _, child in ipairs(node.children or {}) do
		apply_force_expand(state, child)
	end
end

local function add_line(state, lines, marks, node, depth, width)
	attach_node_methods(state, node)
	local expanded = state.lazyvcs_expanded[node.id] == true
	local has_children = #(node.children or {}) > 0
	if state.lazyvcs_auto_expand_width then
		state.lazyvcs_longest_line_width =
			math.max(state.lazyvcs_longest_line_width or 0, desired_line_width(node, depth))
	end
	local line, meta_start = line_for_node(node, depth, width)
	lines[#lines + 1] = line
	marks[#lines] = {
		node = node,
		highlight = highlight_for(node),
		meta_start = meta_start,
		meta_highlight = node.extra and node.extra.sync and node.extra.sync.highlight,
	}
	if not has_children or not expanded then
		return
	end
	for _, child in ipairs(node.children or {}) do
		add_line(state, lines, marks, child, depth + 1, width)
	end
end

local function sidebar_width(state)
	if owns_window(state) then
		return vim.api.nvim_win_get_width(state.winid)
	end
	return config.get().source_control.width
end

local function max_auto_width()
	local source_opts = config.get().source_control
	return math.max(20, math.floor(vim.o.columns * source_opts.auto_expand_max_width_ratio))
end

local function auto_width_target(state)
	local source_opts = config.get().source_control
	local base_width = state.lazyvcs_last_user_width or source_opts.width
	local desired = (state.lazyvcs_longest_line_width or base_width) + 1
	return math.min(max_auto_width(), math.max(base_width, desired))
end

local function maybe_apply_auto_width(state)
	if not owns_window(state) or not state.lazyvcs_auto_expand_width then
		return false
	end
	local target = auto_width_target(state)
	if target == vim.api.nvim_win_get_width(state.winid) then
		return false
	end
	vim.api.nvim_win_set_width(state.winid, target)
	return true
end

local function build_lines(state, root)
	local width = math.max(20, sidebar_width(state))
	local lines = {}
	local marks = {}
	state.lazyvcs_longest_line_width = 0
	add_line(state, lines, marks, root, 0, width)
	return lines, marks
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
	for _, repo in pairs(state.lazyvcs_repo_cache or {}) do
		if repo.loading_summary then
			pending = pending + 1
		end
	end
	state.lazyvcs_hydration_pending = pending
	state.lazyvcs_hydration_active = pending > 0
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
		M.schedule_render(state)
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
		local current = capture_view(state)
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
	local roots = {}
	if repo_root then
		roots[repo_root] = true
	else
		for _, repo in ipairs(state.lazyvcs_repo_specs or {}) do
			roots[repo.root] = true
		end
		for root in pairs(state.lazyvcs_repo_cache or {}) do
			roots[root] = true
		end
	end
	state.lazyvcs_cancelled_summaries = state.lazyvcs_cancelled_summaries or {}
	for root in pairs(roots) do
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
		state.lazyvcs_repo_generations = state.lazyvcs_repo_generations or {}
		state.lazyvcs_repo_generations[root] = (state.lazyvcs_repo_generations[root] or 0) + 1
		local cached = state.lazyvcs_repo_cache and state.lazyvcs_repo_cache[root] or nil
		if cached then
			cached.loading_summary = false
			cached.refreshing_summary = false
		end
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
				M.schedule_render(state)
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
	M.render(state)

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
				M.schedule_render(state)
			end)
		end)
	end
end

local function current_node(state)
	if not owns_window(state) then
		return nil
	end
	local invoking = vim.api.nvim_get_current_win()
	local winid = vim.api.nvim_win_get_buf(invoking) == state.bufnr and invoking or state.winid
	local lnum = vim.api.nvim_win_get_cursor(winid)[1]
	return state.lazyvcs_line_nodes and state.lazyvcs_line_nodes[lnum] or nil
end

local function node_can_expand(node)
	return node
		and (node.type == "root" or node.type == "view_section" or node.type == "section" or node.type == "folder")
end

local function toggle_node(state)
	local node = current_node(state)
	local node_id = node and node.id or nil
	if not node_can_expand(node) or not node_id then
		return
	end
	state.lazyvcs_expanded[node_id] = not state.lazyvcs_expanded[node_id]
	M.render(state)
end

local function rebalance_tab_later(state)
	schedule(function()
		local ok, actions = pcall(require, "lazyvcs.actions")
		if ok and actions.rebalance_tab then
			pcall(actions.rebalance_tab, state.tabid or vim.api.nvim_get_current_tabpage())
		end
	end)
end

local function toggle_auto_expand_width(state)
	if not owns_window(state) then
		return
	end
	if state.lazyvcs_auto_expand_width then
		state.lazyvcs_auto_expand_width = false
		local width = state.lazyvcs_last_user_width or config.get().source_control.width
		vim.api.nvim_win_set_width(state.winid, width)
		M.render(state)
		rebalance_tab_later(state)
		return
	end
	state.lazyvcs_last_user_width = vim.api.nvim_win_get_width(state.winid)
	state.lazyvcs_auto_expand_width = true
	M.render(state)
	rebalance_tab_later(state)
end

local function bind(bufnr, lhs, rhs, desc)
	compat.keymap_set("n", lhs, rhs, { buffer = bufnr, nowait = lhs ~= "<space>", silent = true, desc = desc })
end

local function setup_buffer(state)
	setup_highlights()
	local bufnr = state.bufnr
	vim.bo[bufnr].buftype = "nofile"
	vim.bo[bufnr].bufhidden = "hide"
	vim.bo[bufnr].buflisted = false
	vim.bo[bufnr].swapfile = false
	vim.bo[bufnr].undolevels = -1
	vim.bo[bufnr].modifiable = false
	vim.bo[bufnr].filetype = "lazyvcs-source-control"

	vim.api.nvim_create_autocmd("BufWinLeave", {
		buffer = bufnr,
		callback = function()
			ops.cancel_diff_target(state, "sidebar hidden")
			local win = state.winid
			schedule(function()
				local ok, err = pcall(function()
					if state.winid == win and not owns_window(state) then
						restore_window(state)
					end
				end)
				if not ok then
					util.notify(tostring(err):gsub("[\r\n]+", " "), vim.log.levels.WARN)
				end
			end)
		end,
	})

	bind(bufnr, "q", function()
		M.close()
	end, "Close lazyvcs source control")
	bind(bufnr, "<cr>", function()
		M.dispatch("open")
	end, "Open lazyvcs node")
	bind(bufnr, "<2-LeftMouse>", function()
		M.dispatch("open")
	end, "Open lazyvcs node")
	bind(bufnr, "l", function()
		local node = current_node(state)
		if node and node_can_expand(node) and state.lazyvcs_expanded[node.id] then
			return
		end
		M.dispatch("open")
	end, "Open lazyvcs node")
	bind(bufnr, "h", function()
		local node = current_node(state)
		if node and node.type == "repo_changes" then
			return ops.collapse_repo(state, node)
		end
		if node and node_can_expand(node) and state.lazyvcs_expanded[node.id] then
			toggle_node(state)
		end
	end, "Close lazyvcs node")
	bind(bufnr, "?", function()
		require("lazyvcs.util").show_text("Source control help", {
			"Enter/l/double-click: open file diff or toggle section",
			"h: collapse   q: close",
			"Space/Tab: toggle folder, section, or repository visibility   H: show clean repositories",
			"R: refresh   X: cancel active operation or discovery",
			"s: Sync (sync_button_behavior: picker opens actions; direct synchronizes)",
			"Direct Sync requests Git sync or SVN update, subject to confirm_mutations",
			".: open repository actions   b: switch branch or target",
			"c: commit   e: edit commit message or auto-fit width",
			"ga: stage   gu: unstage   gr: revert   gm: generate commit message",
			"v: tree/list   S: change sort order   C: compare against base",
		})
	end, "Show source control help")
	bind(bufnr, "<space>", function()
		M.dispatch("toggle_repo_visibility")
	end, "Toggle repository visibility")
	bind(bufnr, "<tab>", function()
		M.dispatch("toggle_repo_visibility")
	end, "Toggle repository visibility")
	bind(bufnr, "R", function()
		M.dispatch("refresh_source")
	end, "Refresh source control")
	bind(bufnr, "e", function()
		M.dispatch("smart_e")
	end, "Edit commit message or auto-fit width")
	bind(bufnr, "H", function()
		M.dispatch("toggle_show_clean")
	end, "Toggle clean repositories")
	bind(bufnr, "s", function()
		M.dispatch("sync_repo")
	end, "Sync repository (sync_button_behavior)")
	bind(bufnr, ".", function()
		M.dispatch("repo_actions")
	end, "Repository actions")
	bind(bufnr, "C", function()
		require("lazyvcs.compare").open()
	end, "Compare repository against base")
	bind(bufnr, "c", function()
		M.dispatch("commit_repo")
	end, "Commit repository")
	bind(bufnr, "b", function()
		M.dispatch("switch_repo")
	end, "Switch branch or target")
	bind(bufnr, "gm", function()
		M.dispatch("generate_commit_message")
	end, "Generate commit message")
	bind(bufnr, "ga", function()
		M.dispatch("stage_file")
	end, "Stage file")
	bind(bufnr, "gu", function()
		M.dispatch("unstage_file")
	end, "Unstage file")
	bind(bufnr, "gr", function()
		M.dispatch("revert_file")
	end, "Revert file")
	bind(bufnr, "X", function()
		M.dispatch("cancel_repo")
	end, "Cancel repository operation")
	bind(bufnr, "v", function()
		M.dispatch("toggle_changes_view_mode")
	end, "Toggle changes view")
	bind(bufnr, "S", function()
		M.dispatch("cycle_changes_sort")
	end, "Cycle changes sort")
end

local function ensure_window(state, opts)
	opts = opts or {}
	if owns_window(state) then
		if opts.focus ~= false then
			vim.api.nvim_set_current_win(state.winid)
		end
		return
	end
	restore_window(state)
	ops.cancel_diff_target(state, "sidebar replaced")
	local current = vim.api.nvim_get_current_win()
	state.editor_winid = current
	local source_opts = config.get().source_control
	vim.cmd("topleft " .. source_opts.width .. "vsplit")
	state.winid = vim.api.nvim_get_current_win()
	state.lazyvcs_last_user_width = state.lazyvcs_last_user_width or source_opts.width
	if not valid_buf(state.bufnr) then
		state.bufnr = vim.api.nvim_create_buf(false, true)
		setup_buffer(state)
	end
	util.show_win_buffer(state.winid, state.bufnr)
	local names = {
		"number",
		"relativenumber",
		"signcolumn",
		"foldcolumn",
		"foldenable",
		"wrap",
		"cursorline",
		"winfixwidth",
		"scrollbind",
		"cursorbind",
	}
	state.lazyvcs_window_options = util.capture_win_options(state.winid, names)
	util.unbind_window(state.winid)
	util.set_win_option(state.winid, "number", false)
	util.set_win_option(state.winid, "relativenumber", false)
	util.set_win_option(state.winid, "signcolumn", "no")
	util.set_win_option(state.winid, "foldcolumn", "0")
	util.set_win_option(state.winid, "foldenable", false)
	util.set_win_option(state.winid, "wrap", false)
	util.set_win_option(state.winid, "cursorline", true)
	util.set_win_option(state.winid, "winfixwidth", true)
	state.lazyvcs_applied_options = util.capture_win_options(state.winid, names)
	vim.api.nvim_win_set_width(state.winid, source_opts.width)
	if opts.focus == false and valid_win(current) then
		vim.api.nvim_set_current_win(current)
	end
end

function M.schedule_render(state)
	if not state or state.lazyvcs_render_pending then
		return
	end
	state.lazyvcs_render_pending = true
	schedule(function()
		state.lazyvcs_render_pending = false
		if states[state.tabid] == state and owns_window(state) then
			M.render(state)
		end
	end)
end

local function render(state)
	state = state or states[tabid()]
	if not state or not valid_buf(state.bufnr) then
		return
	end
	local saved_view = capture_view(state)
	local pending = state.lazyvcs_refresh_view
	if pending and not vim.deep_equal(saved_view, pending.expected) then
		state.lazyvcs_refresh_view = nil
		pending = nil
	end
	if pending then
		saved_view = pending.saved
	end
	state.lazyvcs_commit_drafts = state.lazyvcs_commit_drafts or {}
	local root = model.collect(state, {
		root = state.path,
		scan_depth = config.get().source_control.scan_depth,
	})
	state.lazyvcs_expanded[root.id] = true
	for _, child in ipairs(root.children or {}) do
		state.lazyvcs_expanded[child.id] = state.lazyvcs_expanded[child.id] ~= false
	end
	apply_force_expand(state, root)

	local lines, marks = build_lines(state, root)
	if maybe_apply_auto_width(state) then
		lines, marks = build_lines(state, root)
	end
	local nodes = {}
	for index, mark in ipairs(marks) do
		nodes[index] = mark.node
	end

	vim.bo[state.bufnr].modifiable = true
	vim.api.nvim_buf_set_lines(state.bufnr, 0, -1, false, lines)
	vim.bo[state.bufnr].modifiable = false
	state.lazyvcs_line_nodes = nodes
	vim.api.nvim_buf_clear_namespace(state.bufnr, ns, 0, -1)
	for index, mark in ipairs(marks) do
		vim.api.nvim_buf_set_extmark(state.bufnr, ns, index - 1, 0, {
			end_row = index,
			hl_group = mark.highlight,
			hl_eol = true,
			priority = 100,
		})
		if mark.meta_start and mark.meta_highlight then
			vim.api.nvim_buf_set_extmark(state.bufnr, ns, index - 1, mark.meta_start, {
				end_col = #lines[index],
				hl_group = mark.meta_highlight,
				priority = 110,
			})
		end
	end
	restore_view(state, saved_view)
	if pending then
		if
			line_for_node_id(state, saved_view and saved_view.node_id, saved_view and saved_view.selection_identity)
			or (
				not state.lazyvcs_discovering
				and not state.lazyvcs_hydration_active
				and not next(state.lazyvcs_restore_details or {})
				and not next(state.lazyvcs_loading_details or {})
			)
		then
			state.lazyvcs_refresh_view = nil
		else
			pending.expected = capture_view(state)
		end
	end
	if owns_window(state) then
		state.lazyvcs_rendered_width = vim.api.nvim_win_get_width(state.winid)
		state.lazyvcs_rendered_columns = vim.o.columns
	end
end

function M.render(state)
	state = state or states[tabid()]
	local ok, err = pcall(render, state)
	if state and valid_buf(state.bufnr) then
		vim.bo[state.bufnr].modifiable = false
	end
	if not ok then
		util.notify("Could not render source control: " .. tostring(err):gsub("[\r\n]+", " "), vim.log.levels.ERROR)
		return false
	end
	return true
end

function M.navigate(state)
	state = state or states[tabid()]
	if not state or not valid_buf(state.bufnr) then
		return
	end
	M.render(state)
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

local function prepare_state(path)
	local id = tabid()
	local state = states[id] or {}
	states[id] = state
	state.tabid = id
	state.path = normalize(path or state.path or vim.fn.getcwd())
	if state.lazyvcs_auto_expand_width == nil then
		state.lazyvcs_auto_expand_width = config.get().source_control.auto_expand_width
	end
	state.lazyvcs_render = M.navigate
	state.lazyvcs_repaint = M.render
	state.lazyvcs_invalidate_hydration = invalidate_hydration
	state.lazyvcs_repository_changed = M.repository_changed
	state.lazyvcs_window_exists = function(current)
		return owns_window(current)
	end
	state.lazyvcs_target_owner_valid = function(current)
		return states[current.tabid] == current and not current.lazyvcs_tearing_down and owns_window(current)
	end
	state.lazyvcs_get_node = current_node
	state.lazyvcs_open_file = function(_, path_to_open)
		local created = false
		local destination = require("lazyvcs.editor_target").capture(state.editor_winid, state.winid)
		if not destination.fallback then
			state.editor_winid = destination.winid
			vim.api.nvim_set_current_win(destination.winid)
		else
			vim.cmd("wincmd l")
			if vim.api.nvim_get_current_win() == state.winid then
				vim.cmd("rightbelow split")
				util.editor_window(vim.api.nvim_get_current_win())
				created = true
			end
			state.editor_winid = vim.api.nvim_get_current_win()
		end
		vim.cmd.edit(vim.fn.fnameescape(path_to_open))
		if created then
			util.editor_window(state.editor_winid)
		end
	end
	reset_for_path(state, state.path)
	return state
end

function M.open(opts)
	local compare = package.loaded["lazyvcs.compare"]
	if compare and compare.current() then
		return compare.source_control("open", opts)
	end
	opts = opts or {}
	local state = prepare_state(opts.path or opts.root)
	ensure_window(state, { focus = opts.focus })
	state.lazyvcs_cancelled_summaries = {}
	local rediscover = state.lazyvcs_discovery_cancelled
	if rediscover then
		reset_discovery(state, true)
	end
	state.lazyvcs_remote_refresh = should_remote_refresh(state)
	-- Start discovery before painting. While pending, render without consuming remote-
	-- refresh intent; navigate once specs arrive.
	if start_discovery(state, rediscover) then
		M.render(state)
	else
		M.navigate(state)
	end
	return state
end

local function cancel_state_jobs(state)
	ops.cancel_commit_generations(state)
	ops.cancel_diff_target(state, "owner closed")
	invalidate_hydration(state, nil, "owner closed")
	if state.lazyvcs_discovery_handle and type(state.lazyvcs_discovery_handle.kill) == "function" then
		pcall(state.lazyvcs_discovery_handle.kill, state.lazyvcs_discovery_handle, 15)
		state.lazyvcs_discovery_handle = nil
	end
	pcall(jobs.cancel_owner, state, { reason = "owner closed" })
end

local function teardown_state(state, opts)
	opts = opts or {}
	if not state or state.lazyvcs_tearing_down then
		return
	end
	state.lazyvcs_tearing_down = true
	persist.save_state(state)
	cancel_state_jobs(state)
	if opts.close_window and owns_window(state) then
		if #vim.api.nvim_tabpage_list_wins(state.tabid) == 1 then
			pcall(vim.api.nvim_win_call, state.winid, function()
				util.editor_window(state.winid)
				vim.cmd("enew")
			end)
		else
			pcall(vim.api.nvim_win_close, state.winid, true)
		end
	end
	restore_window(state)
	state.winid = nil
	if valid_buf(state.bufnr) then
		pcall(vim.api.nvim_buf_delete, state.bufnr, { force = true })
	end
	state.bufnr = nil
	states[state.tabid] = nil
	state.lazyvcs_tearing_down = false
end

function M.close()
	local compare = package.loaded["lazyvcs.compare"]
	if compare and compare.current() then
		return compare.source_control("close", nil)
	end
	local state = states[tabid()]
	teardown_state(state, { close_window = true })
end

function M.toggle(opts)
	local compare = package.loaded["lazyvcs.compare"]
	if compare and compare.current() then
		return compare.source_control("toggle", opts)
	end
	local state = states[tabid()]
	if state and owns_window(state) then
		local path = opts and (opts.path or opts.root)
		if path and normalize(path) ~= state.path then
			return M.open(opts)
		end
		M.close()
		return
	end
	return M.open(opts)
end

function M.refresh(remote_refresh)
	local compare = package.loaded["lazyvcs.compare"]
	if compare and compare.current() then
		return compare.source_control("refresh", nil)
	end
	local state = states[tabid()]
	require("lazyvcs.backends").invalidate(state and state.path or normalize())
	if not state then
		return M.open()
	end
	remember_details(state)
	invalidate_hydration(state, nil, "source refreshed")
	state.lazyvcs_repo_cache = model.refresh_cache(state.lazyvcs_repo_cache)
	state.lazyvcs_loading_details = {}
	state.lazyvcs_remote_refresh = remote_refresh ~= false
	persist.save_state(state)
	-- Rediscover on refresh so repositories created or removed while the sidebar was open
	-- are reflected.
	reset_discovery(state, true)
	if start_discovery(state, true) then
		M.render(state)
	else
		M.navigate(state)
	end
end

function M.cancel(path)
	local compare = package.loaded["lazyvcs.compare"]
	if compare and compare.current() then
		return compare.source_control("cancel", path)
	end
	local normalized = path and path ~= "" and util.canonical_path(path) or nil
	local state = states[tabid()]
	local hydration_count = 0
	for _, current in pairs(states) do
		if not normalized or not state or current == state then
			hydration_count = hydration_count + invalidate_hydration(current, normalized, "user")
			if not normalized or util.relative_literal_path(normalized, current.path) ~= nil then
				local handle = current.lazyvcs_discovery_handle
				current.lazyvcs_discovery_generation = (current.lazyvcs_discovery_generation or 0) + 1
				current.lazyvcs_discovery_handle = nil
				current.lazyvcs_discovery_cancelled = current.lazyvcs_discovering or current.lazyvcs_discovery_cancelled
				current.lazyvcs_discovering = false
				current.lazyvcs_remote_refresh = nil
				if not normalized then
					current.lazyvcs_remote_refresh_roots = nil
				end
				if handle and type(handle.kill) == "function" then
					pcall(handle.kill, handle, 15)
					hydration_count = hydration_count + 1
				end
			end
		end
	end
	local count
	if normalized and state then
		count = ops.cancel(normalized, { owner = state })
		count = count + ops.cancel(normalized, { owner = normalized })
	else
		count = ops.cancel(normalized, { all_owners = true })
	end
	for _, current in pairs(states) do
		if not normalized or not state or current == state then
			current.lazyvcs_loading_details = current.lazyvcs_loading_details or {}
			for root, repo in pairs(current.lazyvcs_repo_cache or {}) do
				if not normalized or normalize(root) == normalized then
					current.lazyvcs_loading_details[root] = nil
					repo.loading_details = false
				end
			end
			if not normalized or current.lazyvcs_diff_target_root == normalized then
				ops.cancel_diff_target(current, "user")
			end
			M.render(current)
		end
	end
	return count + hydration_count
end

function M.dispatch(action)
	local state = states[tabid()]
	if not state then
		return
	end
	local node = current_node(state)
	if action == "open" then
		if not node then
			return
		end
		if node.type == "message" and node.extra and node.extra.action == "show_clean" then
			return ops.toggle_show_clean(state)
		end
		if node.type == "message" and node.extra and node.extra.action == "retry_repo" then
			return ops.retry_repo(state, node)
		end
		if node.type == "message" and node.extra and node.extra.action == "load_repo_details" then
			ops.load_repo_details(state, node.extra.repo_root)
			return M.navigate(state)
		end
		if node.type == "file" then
			return ops.open_change(state, node)
		end
		if node.type == "commit_input" then
			return ops.edit_commit_message(state, node)
		end
		if node.type == "action_button" then
			return ops.run_primary_action(state, node)
		end
		if node.type == "repo_selector" then
			return ops.focus_repo(state, node, true)
		end
		if node.type == "repo_changes" then
			return ops.open_repo(state, node, toggle_node)
		end
		return toggle_node(state)
	end
	if action == "refresh_source" then
		return M.refresh(true)
	end
	if action == "smart_e" then
		if node and node.type == "commit_input" then
			return ops.edit_commit_message(state, node)
		end
		return toggle_auto_expand_width(state)
	end
	if action == "toggle_show_clean" then
		return ops.toggle_show_clean(state)
	end
	if action == "toggle_repo_visibility" then
		if node_can_expand(node) then
			return toggle_node(state)
		end
		return ops.toggle_repo_visibility(state, node)
	end
	if action == "toggle_changes_view_mode" then
		return ops.toggle_changes_view_mode(state)
	end
	if action == "cycle_changes_sort" then
		return ops.cycle_changes_sort(state)
	end
	if action == "sync_repo" then
		return ops.sync_repo(state, node)
	end
	if action == "repo_actions" then
		return ops.repo_action_picker(state, node)
	end
	if action == "commit_repo" then
		return ops.commit_repo(state, node)
	end
	if action == "switch_repo" then
		return ops.switch_repo(state, node)
	end
	if action == "generate_commit_message" then
		return ops.generate_commit_message(state, node)
	end
	if action == "stage_file" then
		return ops.stage_file(state, node)
	end
	if action == "unstage_file" then
		return ops.unstage_file(state, node)
	end
	if action == "revert_file" then
		return ops.revert_file(state, node)
	end
	if action == "cancel_repo" and type(ops.cancel_repo) == "function" then
		return ops.cancel_repo(state, node)
	end
end

function M.comparison_context()
	local state = states[tabid()]
	if not state or not owns_window(state) or vim.api.nvim_get_current_win() ~= state.winid then
		return nil
	end
	local node = current_node(state)
	local root = node and node.extra and node.extra.repo_root
	local repos = {}
	for _, repo in ipairs(state.lazyvcs_repo_specs or {}) do
		if state.lazyvcs_repo_visibility and state.lazyvcs_repo_visibility[repo.root] then
			repos[#repos + 1] = repo
		end
	end
	return {
		path = root,
		repos = repos,
		origin_tab = state.tabid,
		origin_win = state.winid,
		origin_edit_win = state.editor_winid,
		origin_sidebar_path = state.path,
	}
end

function M._state()
	return states[tabid()]
end

M._test_should_remote_refresh = should_remote_refresh

local function schedule_geometry_render(state)
	if not owns_window(state) then
		return
	end
	if
		state.lazyvcs_rendered_width ~= vim.api.nvim_win_get_width(state.winid)
		or state.lazyvcs_auto_expand_width and state.lazyvcs_rendered_columns ~= vim.o.columns
	then
		M.schedule_render(state)
	end
end

local function setup_lifecycle()
	if lifecycle_augroup then
		return
	end
	lifecycle_augroup = vim.api.nvim_create_augroup("lazyvcs_source_control_lifecycle", { clear = true })
	vim.api.nvim_create_autocmd({ "WinResized", "VimResized", "TabEnter" }, {
		group = lifecycle_augroup,
		callback = function()
			safely(function()
				for _, state in pairs(states) do
					schedule_geometry_render(state)
				end
			end)
		end,
	})
	vim.api.nvim_create_autocmd("TabClosed", {
		group = lifecycle_augroup,
		callback = function()
			schedule(function()
				local snapshot = {}
				for _, state in pairs(states) do
					snapshot[#snapshot + 1] = state
				end
				for _, state in ipairs(snapshot) do
					if not vim.api.nvim_tabpage_is_valid(state.tabid) then
						teardown_state(states[state.tabid])
					end
				end
			end)
		end,
	})
	vim.api.nvim_create_autocmd("WinClosed", {
		group = lifecycle_augroup,
		callback = function(args)
			local closed_win = tonumber(args.match)
			schedule(function()
				for _, state in pairs(states) do
					if state.winid == closed_win and not valid_win(state.winid) then
						teardown_state(state)
					end
				end
			end)
		end,
	})
	local writes = {}
	vim.api.nvim_create_autocmd({ "BufWritePost", "FileWritePost", "FileAppendPost" }, {
		group = lifecycle_augroup,
		callback = function(args)
			safely(function()
				if args.event == "BufWritePost" and (not valid_buf(args.buf) or vim.bo[args.buf].buftype ~= "") then
					return
				end
				local name = (args.file and args.file ~= "") and args.file
					or (valid_buf(args.buf) and vim.api.nvim_buf_get_name(args.buf) or "")
				if name == "" or name:match("^%a[%a-]*://") then
					return
				end
				local entry_path = util.canonical_entry_path(name)
				local canonical = util.canonical_path(name)
				if not entry_path and not canonical then
					return
				end
				local deepest
				for _, state in pairs(states) do
					for _, repo in ipairs(state.lazyvcs_repo_specs or {}) do
						local matches = (entry_path and util.relative_literal_path(repo.root, entry_path))
							or (canonical and util.relative_literal_path(repo.root, canonical))
						if matches and (not deepest or #repo.root > #deepest) then
							deepest = repo.root
						end
					end
				end
				if not deepest then
					return
				end
				local token = {}
				writes[deepest] = token
				vim.defer_fn(function()
					if writes[deepest] == token then
						writes[deepest] = nil
						safely(function()
							M.local_repository_changed(deepest)
						end)
					end
				end, 250)
			end)
		end,
	})

	vim.api.nvim_create_autocmd("VimLeavePre", {
		group = lifecycle_augroup,
		callback = function()
			safely(function()
				for _, state in pairs(states) do
					persist.save_state(state)
					cancel_state_jobs(state)
				end
			end)
		end,
	})
end

setup_lifecycle()

M._test_start_summary_hydration = start_summary_hydration
M._test_invalidate_hydration = invalidate_hydration

return M
