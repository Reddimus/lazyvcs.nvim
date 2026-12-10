-- The source-control sidebar: open, close, refresh, and cancel per tab page,
-- the buffer's key bindings and the actions they dispatch, and editor autocmds.
-- Drawing lives in render.lua and status loading in hydration.lua.
local config = require("lazyvcs.config")
local compat = require("lazyvcs.compat")
local hydration = require("lazyvcs.source_control.hydration")
local jobs = require("lazyvcs.source_control.jobs")
local model = require("lazyvcs.source_control.model")
local ops = require("lazyvcs.source_control.ops")
local persist = require("lazyvcs.source_control.persist")
local render = require("lazyvcs.source_control.render")
local util = require("lazyvcs.util")
local window = require("lazyvcs.source_control.window")

local M = {}

M.render = render.render
M.schedule_render = render.schedule_render
M.navigate = hydration.navigate
M.repository_changed = hydration.repository_changed
M.local_repository_changed = hydration.local_repository_changed

local states = window.states
local tabid = window.tabid
local valid_win = window.valid_win
local valid_buf = window.valid_buf
local owns_window = window.owns_window
local restore_window = window.restore_window
local safely = window.safely
local schedule = window.schedule
local setup_highlights = render.setup_highlights
local reset_discovery = hydration.reset_discovery
local remember_details = hydration.remember_details
local reset_for_path = hydration.reset_for_path
local start_discovery = hydration.start_discovery
local should_remote_refresh = hydration.should_remote_refresh
local invalidate_hydration = hydration.invalidate_hydration

local lifecycle_augroup

-- Canonical, not merely normalized: `state.path` is an identity that gets
-- compared against backend-reported roots. See `util.canonical_path`.
local function normalize(path)
	return util.canonical_path(path or vim.fn.getcwd())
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
		compat.win_set_width(state.winid, width)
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
	compat.win_set_width(state.winid, source_opts.width)
	if opts.focus == false and valid_win(current) then
		vim.api.nvim_set_current_win(current)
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

M._test_start_summary_hydration = hydration.start_summary_hydration
M._test_invalidate_hydration = invalidate_hydration

return M
