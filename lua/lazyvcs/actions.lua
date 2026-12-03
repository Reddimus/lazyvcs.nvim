local backends = require("lazyvcs.backends")
local compare_text = require("lazyvcs.compare_text")
local compat = require("lazyvcs.compat")
local config = require("lazyvcs.config")
local diff = require("lazyvcs.diff")
local aerial = require("lazyvcs.integrations.aerial")
local editor = require("lazyvcs.integrations.editor")
local layout = require("lazyvcs.layout")
local confirm = require("lazyvcs.source_control.confirm")
local state = require("lazyvcs.state")
local util = require("lazyvcs.util")

local M = {}
local global_augroup
local refresh
local reload_session
local clear_session_maps
local set_session_maps
local attach_session
local attach_source
local schedule_scroll_sync
local schedule_rebalance
local rebalance_tab
local scroll_event_source
local session_sequence = 0
local target_sequence = 0
local TEXT_LIMIT = 1024 * 1024
local pending_opens = {}
local pending_open_windows = setmetatable({}, { __mode = "k" })
local source_attachments = {}
local transfer
local base_changes = {}
local base_reads = require("lazyvcs.live_build_reads").new(base_changes)

-- Collapse an error (often a multi-line Lua traceback) into a single short line.
-- Multi-line messages overflow the command area and make interactive Neovim wait
-- on the hit-enter prompt, which turns a recoverable failure into a hang.
local function one_line(err)
	local text = type(err) == "string" and err or vim.inspect(err)
	text = text:gsub("%s*\n%s*", " ")
	return util.truncate(util.trim(text), 200)
end

local function notify_open_error(err, opts)
	if not opts.silent then
		util.notify(one_line(err), vim.log.levels.ERROR)
	end
end

-- Build sessions asynchronously; Git/SVN processes and working-copy locks must not block
-- navigation.
local function build_session_async(bufnr, on_done, winid)
	if not util.is_real_file_buffer(bufnr) then
		return on_done(nil, "lazyvcs only opens on normal file buffers", { code = "special_buffer" })
	end

	local path = util.buf_path(bufnr)
	if not path then
		return on_done(nil, "Current buffer has no file path")
	end

	local captured, capture_err = compare_text.capture(bufnr, TEXT_LIMIT)
	if not captured then
		return on_done(nil, capture_err, { code = "unsupported_text" })
	end
	local profile, profile_err = compare_text.profile(bufnr)
	if not profile then
		return on_done(nil, profile_err)
	end
	return base_reads.load_async(
		path,
		util.safe_callback(function(result, err, rejection)
			if not result then
				return on_done(nil, err or "Unable to load VCS base", rejection)
			end
			local live_profile = compare_text.profile(bufnr)
			if not live_profile or live_profile.key ~= profile.key or util.buf_path(bufnr) ~= path then
				return on_done(nil, "Buffer decoding context changed while loading")
			end
			local current, current_err = compare_text.capture(bufnr, TEXT_LIMIT)
			if not current then
				return on_done(nil, current_err)
			end
			local document, decode_err = diff.decode_base(bufnr, result, TEXT_LIMIT)
			if not document then
				return on_done(nil, decode_err)
			end
			on_done({
				editable_bufnr = bufnr,
				source_path = path,
				backend = result.name,
				root = result.root,
				relpath = result.relpath,
				tracked = result.tracked,
				presence = result.presence,
				base_label = result.base_label,
				right_label = "WORKTREE",
				base_lines = document.lines,
				base_text = document,
				base_identity = result.base_identity,
				opts = vim.deepcopy(config.get()),
			})
		end),
		{ bufnr = bufnr, winid = winid, tabpage = winid and vim.api.nvim_win_get_tabpage(winid), profile = profile.key }
	)
end

-- Catch failures so autocmds cannot trigger a hit-enter prompt.
local function open_session(session)
	local target_win = session.editable_win or vim.api.nvim_get_current_win()
	local owner = state.for_window(target_win)
	local prior = state.get(session.editable_bufnr)
	if (owner and owner.closing) or (prior and prior.closing) then
		return nil, "Previous live diff cleanup is unfinished"
	end
	if owner and owner.editable_bufnr ~= session.editable_bufnr then
		return nil, "Live diff window is owned by another buffer"
	end
	if prior then
		return nil, "Buffer already has a live diff session"
	end
	local target_tab = vim.api.nvim_win_get_tabpage(target_win)
	local conflict = false
	for _, existing in ipairs(state.list()) do
		if existing.tabpage == target_tab then
			conflict = true
		end
	end
	for _, win in ipairs(vim.api.nvim_tabpage_list_wins(target_tab)) do
		if win ~= target_win and util.get_win_option(win, "diff") then
			conflict = true
		end
	end
	if conflict then
		local function isolate()
			vim.cmd("tab split")
			session.editable_win = vim.api.nvim_get_current_win()
			-- This is a new editor, not the original native diff owner.
			util.unbind_window(session.editable_win)
		end
		vim.api.nvim_win_call(target_win, isolate)
		if session.original_bufnr and util.buf_is_valid(session.original_bufnr) then
			util.show_win_buffer(target_win, session.original_bufnr)
		end
		vim.api.nvim_set_current_win(session.editable_win)
	end
	session_sequence = session_sequence + 1
	session.id = session_sequence
	session.editor_state = session.editor_state
		or editor.guard_markdown_buffer(session.editable_bufnr, session.source_path)
	session.editable_aerial_state = aerial.disable_buffer(session.editable_bufnr, { detach = true })
	local registered = false
	local ok, err = xpcall(function()
		layout.open(session)
		assert(
			util.win_is_valid(session.editable_win)
				and util.win_is_valid(session.base_win)
				and vim.api.nvim_win_get_buf(session.editable_win) == session.editable_bufnr
				and vim.api.nvim_win_get_buf(session.base_win) == session.base_bufnr,
			"Comparison panes changed while opening"
		)
		assert(state.register(session))
		registered = true
		require("lazyvcs.integrations.resession").setup(not session.readonly_comparison)
		set_session_maps(session)
		attach_session(session)
		aerial.resume_win(session.editable_win)
		refresh(session.editable_bufnr)
	end, debug.traceback)
	aerial.restore_buffer(session.editable_aerial_state)
	session.editable_aerial_state = nil
	if not ok then
		if session.maps_installed then
			pcall(clear_session_maps, session)
		end
		if session.augroup then
			pcall(vim.api.nvim_del_augroup_by_id, session.augroup)
		end
		if registered then
			state.unregister(session)
		end
		pcall(layout.close, session)
		editor.restore_buffer(session.editor_state)
		session.editor_state = nil
		return nil, tostring(err)
	end
	aerial.refetch_buffer(session.editable_bufnr)
	return session
end

local close_session
close_session = function(session, opts, automatic_retry)
	opts = opts or {}
	if not session or session.close_running or not state.owns(session) then
		return
	end

	if session.diff_queue then
		session.diff_queue:close()
		session.diff_queue = nil
	end
	session.close_running = true
	session.closing = true
	session.phase = "closing"
	session.close_opts = session.close_opts or opts
	opts = session.close_opts
	if session.refresh_job and type(session.refresh_job.kill) == "function" then
		pcall(session.refresh_job.kill, session.refresh_job, 15)
		session.refresh_job = nil
	end
	local cleanup_error
	local function cleanup(fn, ...)
		local ok, err = pcall(fn, ...)
		if not ok then
			cleanup_error = cleanup_error or err
		end
	end
	cleanup(state.clear_pending_transfer, session.editable_win)
	cleanup(clear_session_maps, session)
	if session.augroup then
		pcall(vim.api.nvim_del_augroup_by_id, session.augroup)
	end
	cleanup(layout.close, session, opts)
	if not cleanup_error then
		cleanup(editor.restore_buffer, session.editor_state)
		if not cleanup_error then
			session.editor_state = nil
		end
	end
	if
		not cleanup_error
		and session.owned_editor_win
		and not opts.keep_editor_win
		and util.win_is_valid(session.editable_win)
		and vim.api.nvim_win_get_buf(session.editable_win) == session.editable_bufnr
	then
		pcall(vim.api.nvim_win_close, session.editable_win, true)
	end
	if not cleanup_error and session.owned_editable_buf and not session.editable_wiping then
		if
			(opts.keep_editor_win or not session.owned_editor_win)
			and util.win_is_valid(session.editable_win)
			and vim.api.nvim_win_get_buf(session.editable_win) == session.editable_bufnr
		then
			local replacement = (not session.owned_editor_win and util.buf_is_valid(session.original_bufnr))
					and session.original_bufnr
				or nil
			if not replacement then
				replacement = vim.api.nvim_create_buf(not opts.keep_editor_win, opts.keep_editor_win == true)
				if opts.keep_editor_win then
					vim.bo[replacement].bufhidden = "wipe"
				end
			end
			pcall(vim.api.nvim_win_set_buf, session.editable_win, replacement)
		end
		if util.buf_is_valid(session.editable_bufnr) then
			pcall(vim.api.nvim_buf_delete, session.editable_bufnr, { force = true })
		end
	end
	session.close_running = false
	if cleanup_error then
		if not automatic_retry then
			util.notify("lazyvcs: cleanup failed: " .. one_line(cleanup_error), vim.log.levels.ERROR)
		end
		if not session.close_retry_used then
			session.close_retry_used = true
			vim.schedule(util.safe_callback(function()
				if state.owns(session) then
					close_session(session, opts, true)
				end
			end))
		end
		return
	end
	session.phase = "closed"
	state.unregister(session)
end

-- Automatic events may have queued before a failed close removed the autocmds.
-- Only explicit closes and the one scheduled retry may retry a closing owner.
local function close_automatically(session, opts)
	if session and not session.closing then
		close_session(session, opts)
	end
end

local function release_transfer_resources(old)
	clear_session_maps(old)
	if old.augroup then
		vim.api.nvim_del_augroup_by_id(old.augroup)
		old.augroup = nil
	end
	if old.refresh_job and type(old.refresh_job.kill) == "function" then
		pcall(old.refresh_job.kill, old.refresh_job, 15)
		old.refresh_job = nil
	end
	if old.diff_queue then
		old.diff_queue:close()
		old.diff_queue = nil
	end
	require("lazyvcs.align").clear(old)
	editor.restore_buffer(old.editor_state)
	old.editor_state = nil
end

local function commit_transfer(old, replacement)
	session_sequence = session_sequence + 1
	replacement.id = session_sequence
	replacement.phase = "committing"
	release_transfer_resources(old)
	layout.rebind(old, replacement)
	state.replace(old, replacement)
	old.phase, old.closing = "closed", true
	set_session_maps(replacement)
	attach_session(replacement)
	replacement.hunks = {}
	vim.schedule(util.safe_callback(function()
		if state.get(replacement.editable_bufnr) == replacement then
			refresh(replacement.editable_bufnr)
		end
	end))
end

local function pause_transfer(old, target, path, reason)
	local close = old.opts.session_keymaps and old.opts.keymaps.close or ":LazyVCS diff close"
	local paused = {
		editable_bufnr = target,
		source_path = path,
		backend = old.backend,
		root = old.root,
		relpath = path and vim.fs.basename(path) or "unavailable",
		opts = old.opts,
		base_lines = {
			"Diff paused",
			"",
			(reason or "This file has no editable VCS comparison."):gsub("[\r\n]+", " "),
			"",
			"Select a supported file to resume.",
			"Close with " .. close .. ".",
		},
		base_label = "PAUSED",
		paused = true,
	}
	session_sequence = session_sequence + 1
	paused.id = session_sequence
	release_transfer_resources(old)
	layout.rebind(old, paused)
	state.replace(old, paused)
	old.closing, old.phase = true, "closed"
	paused.phase = "paused"
	set_session_maps(paused)
	attach_session(paused)
	return paused
end

transfer = require("lazyvcs.live_transfer").new({
	build = build_session_async,
	close = close_automatically,
	commit = commit_transfer,
	pause = pause_transfer,
	attach_source = function(session)
		attach_source(session, true)
	end,
	refresh = function(session)
		refresh(session.editable_bufnr)
	end,
})

local function safe_callback(fn)
	return function(...)
		local ok, result = pcall(fn, ...)
		if not ok then
			util.notify("lazyvcs: " .. one_line(result), vim.log.levels.ERROR)
			return nil
		end
		return result
	end
end

local function ensure_global_autocmds()
	if global_augroup then
		return
	end

	global_augroup = vim.api.nvim_create_augroup("lazyvcs_global", { clear = true })
	vim.api.nvim_create_autocmd("WinEnter", {
		group = global_augroup,
		callback = safe_callback(function()
			local session = state.for_window(vim.api.nvim_get_current_win())
			if session then
				layout.rail_focus(session)
			end
		end),
	})
	vim.api.nvim_create_autocmd("BufWinEnter", {
		group = global_augroup,
		callback = safe_callback(function(args)
			layout.cleanup_buffer(args.buf, vim.api.nvim_get_current_win())
		end),
	})
	vim.api.nvim_create_autocmd("BufWipeout", {
		group = global_augroup,
		callback = safe_callback(function(args)
			layout.forget_departed(args.buf)
		end),
	})
	vim.api.nvim_create_autocmd({ "BufEnter", "BufWinEnter", "TabEnter" }, {
		group = global_augroup,
		callback = safe_callback(function()
			for _, session in ipairs(state.list()) do
				transfer.schedule(session)
				require("lazyvcs.align").schedule(session)
			end
		end),
	})
	vim.api.nvim_create_autocmd({ "WinNew", "WinClosed", "BufWinLeave" }, {
		group = global_augroup,
		callback = safe_callback(function(args)
			if args.event == "WinClosed" then
				layout.forget_departed(nil, tonumber(args.match))
			end
			for _, session in ipairs(state.list()) do
				require("lazyvcs.align").schedule(session)
			end
		end),
	})
	vim.api.nvim_create_autocmd("TabEnter", {
		group = global_augroup,
		callback = safe_callback(function()
			rebalance_tab(vim.api.nvim_get_current_tabpage())
		end),
	})
	vim.api.nvim_create_autocmd({ "BufReadPre", "BufNewFile" }, {
		group = global_augroup,
		callback = safe_callback(function(args)
			local win = vim.api.nvim_get_current_win()
			local session = state.for_window(win)
			if session and win == session.editable_win then
				transfer.guard(session, args.buf, args.match)
			end
		end),
	})
	vim.api.nvim_create_autocmd({ "WinResized", "VimResized" }, {
		group = global_augroup,
		callback = safe_callback(function()
			for _, session in ipairs(state.list()) do
				schedule_rebalance(session)
			end
		end),
	})
end

refresh = function(bufnr, reuse)
	local session = state.get(bufnr)
	if not session or session.closing or session.phase ~= "active" or session.base_changing then
		return
	end

	if not session.readonly_comparison then
		local profile = compare_text.profile(session.editable_bufnr)
		if session.failed_profile_key and profile and session.failed_profile_key == profile.key then
			session.hunk_cache = nil
			session.hunks = {}
			return
		end
		local path_changed = util.buf_path(session.editable_bufnr) ~= session.source_path
		if
			session.base_invalid
			or not profile
			or not session.base_text
			or session.base_text.profile_key ~= profile.key
			or path_changed
		then
			session.hunk_cache = nil
			layout.clear_rail(session)
			session.hunks, session.base_invalid = {}, true
			if
				not path_changed
				and not session.refresh_job
				and (not session.reload_retry_at or vim.uv.now() >= session.reload_retry_at)
			then
				reload_session(session)
			end
			return
		end
	end
	local identity = compare_text.identity(session.editable_bufnr)
	local diffopt = vim.o.diffopt
	local cache = session.hunk_cache
	if
		reuse
		and identity
		and cache
		and cache.bufnr == bufnr
		and cache.path == session.source_path
		and cache.base == (session.base_text or session.base_lines)
		and cache.generation == session.base_generation
		and cache.hunks == session.hunks
		and cache.current == session.current_text
		and cache.diffopt == diffopt
		and vim.deep_equal(cache.identity, identity)
	then
		return
	end
	session.hunk_cache = nil
	if not session.readonly_comparison then
		local current, err = compare_text.capture(session.editable_bufnr, TEXT_LIMIT)
		if not current then
			layout.clear_rail(session)
			session.hunks = {}
			if session.capture_error ~= err then
				session.capture_error = err
				util.notify(err, vim.log.levels.WARN)
			end
			return
		end
		session.capture_error = nil
		session.current_text = current
		local base, generation = session.base_text, session.base_generation
		local left, right = compare_text.serialize(base), compare_text.serialize(current)
		if #left + #right > 32768 and left ~= right then
			session.hunks, session.hunks_pending = {}, true
			session.diff_queue = session.diff_queue or require("lazyvcs.diff_work").latest()
			session.diff_queue:request(left, right, function(raw, failure)
				if
					state.get(bufnr) ~= session
					or session.closing
					or session.base_text ~= base
					or session.base_generation ~= generation
					or not util.buf_is_valid(bufnr)
				then
					return
				end
				if not vim.deep_equal(compare_text.identity(bufnr), identity) then
					return refresh(bufnr)
				end
				if vim.o.diffopt ~= diffopt then
					return refresh(bufnr)
				end
				session.hunks_pending = nil
				if not raw then
					return util.notify(failure or "Could not update live diff hunks", vim.log.levels.WARN)
				end
				session.hunks = diff.text_hunks(raw, base, current)
				session.hunk_cache = {
					bufnr = bufnr,
					path = session.source_path,
					base = base,
					generation = generation,
					identity = identity,
					diffopt = diffopt,
					current = current,
					hunks = session.hunks,
				}
				layout.refresh(session)
			end)
			return
		end
		session.hunks_pending = nil
		session.hunks = diff.compute_text_hunks(session.base_text, current)
	elseif session.base_text and session.current_text then
		session.hunks = diff.compute_text_hunks(session.base_text, session.current_text)
	else
		session.hunks = diff.compute_hunks(session.base_lines, util.get_buf_lines(session.editable_bufnr))
	end
	session.hunk_cache = {
		bufnr = bufnr,
		path = session.source_path,
		base = session.base_text or session.base_lines,
		generation = session.base_generation,
		identity = identity,
		diffopt = diffopt,
		current = session.current_text,
		hunks = session.hunks,
	}
	layout.refresh(session)
end

local function path_identity(path, entry, ignorecase)
	local canonical = entry and util.canonical_entry_path(path) or util.canonical_path(path)
	return ignorecase and canonical:lower() or canonical
end

local function change_matches(change, session)
	return not session.readonly_comparison
		and path_identity(session.root, false, change.ignorecase) == change.root
		and (not change.paths or change.paths[path_identity(session.source_path, true, change.ignorecase)])
end

function M.begin_base_change(root, paths)
	local change = { ignorecase = vim.o.fileignorecase }
	change.root = path_identity(root, false, change.ignorecase)
	if paths then
		change.paths = {}
		for _, path in ipairs(paths) do
			change.paths[path_identity(path, true, change.ignorecase)] = true
		end
	end
	base_changes[change] = true
	base_reads.begin(change)
	for _, session in ipairs(state.list()) do
		if change_matches(change, session) then
			session.base_changing = true
			session.base_generation = (session.base_generation or 0) + 1
			session.hunks, session.hunk_cache, session.base_invalid = {}, nil, true
			if session.diff_queue then
				session.diff_queue:close()
				session.diff_queue = nil
			end
			if session.refresh_job then
				pcall(session.refresh_job.kill, session.refresh_job, 15)
				session.refresh_job = nil
			end
		end
	end
	return change
end

function M.finish_base_change(change)
	if not base_changes[change] then
		return
	end
	base_changes[change] = nil
	base_reads.finish(change)
	for _, session in ipairs(state.list()) do
		if change_matches(change, session) then
			session.base_changing = nil
			for pending in pairs(base_changes) do
				if change_matches(pending, session) then
					session.base_changing = true
				end
			end
			if not session.base_changing then
				reload_session(session)
			end
		end
	end
end

function M.resume_session_save(session)
	if state.get(session.editable_bufnr) == session and not session.closing then
		transfer.schedule(session)
		if
			util.win_is_valid(session.editable_win)
			and util.win_is_valid(session.base_win)
			and vim.api.nvim_win_get_buf(session.editable_win) == session.editable_bufnr
			and vim.api.nvim_win_get_buf(session.base_win) == session.base_bufnr
			and vim.api.nvim_win_get_tabpage(session.editable_win) == session.tabpage
			and vim.api.nvim_win_get_tabpage(session.base_win) == session.tabpage
		then
			refresh(session.editable_bufnr)
		end
	end
end

local function schedule_refresh(bufnr)
	local session = state.get(bufnr)
	if not session or session.closing or session.phase ~= "active" then
		return
	end

	session.refresh_tick = (session.refresh_tick or 0) + 1
	local tick = session.refresh_tick
	vim.defer_fn(function()
		local live = state.get(bufnr)
		if not live or live ~= session or live.closing or live.phase ~= "active" or live.refresh_tick ~= tick then
			return
		end
		safe_callback(refresh)(bufnr)
	end, session.opts.debounce_ms)
end

clear_session_maps = function(session)
	require("lazyvcs.window_controls").unregister(session)
	session.maps_installed = false
end

schedule_rebalance = function(session)
	if not session or session.closing or session.phase ~= "active" then
		return
	end

	session.rebalance_tick = (session.rebalance_tick or 0) + 1
	local tick = session.rebalance_tick
	vim.defer_fn(function()
		local live = state.get(session.editable_bufnr)
		if not live or live ~= session or live.closing or live.phase ~= "active" or live.rebalance_tick ~= tick then
			return
		end
		safe_callback(layout.rebalance)(live)
	end, 20)
end

-- Coalesce scroll gestures, then sync 20 ms after the last event. Earlier syncs feed a
-- moving relative offset back into scrollbind and misalign the panes.
schedule_scroll_sync = function(session, source_win)
	if not session or session.closing or session.phase ~= "active" then
		return
	end

	session.scroll_sync_tick = (session.scroll_sync_tick or 0) + 1
	local tick = session.scroll_sync_tick
	vim.defer_fn(function()
		local live = state.get(session.editable_bufnr)
		if not live or live ~= session or live.closing or live.phase ~= "active" or live.scroll_sync_tick ~= tick then
			return
		end
		safe_callback(layout.sync_scroll)(live, source_win)
	end, 20)
end

local function has_scroll_delta(entry)
	return entry
		and (
			(entry.topline or 0) ~= 0
			or (entry.topfill or 0) ~= 0
			or (entry.leftcol or 0) ~= 0
			or (entry.skipcol or 0) ~= 0
		)
end

-- Choose the authoritative pane from WinScrolled window-ID entries. The optional windows
-- field supports pre-shaped callers.
scroll_event_source = function(session, event)
	if not session then
		return nil
	end

	local windows = (event or {}).windows or event or {}
	local editable_scrolled = has_scroll_delta(windows[tostring(session.editable_win)])
	local base_scrolled = has_scroll_delta(windows[tostring(session.base_win)])

	-- Exactly one pane moved. This is the case Vim deliberately does not handle:
	-- the wheel over a window without cursor focus ignores 'scrollbind'
	-- (:h scrollbind-quickadj), so the moved pane is authoritative.
	if base_scrolled and not editable_scrolled then
		return session.base_win
	end
	if editable_scrolled and not base_scrolled then
		return session.editable_win
	end

	-- Both moved, which is what 'scrollbind' does when the focused pane scrolls.
	if base_scrolled and editable_scrolled then
		-- With wrapped alignment, keep native binding. Extra syncbind applies a drifting
		-- relative offset that padding cannot correct.
		if require("lazyvcs.align").is_active(session) then
			return nil
		end

		-- Without wrapping there is no drift, and following the focused pane
		-- corrects the topfill and sub-line offsets that returning nil here used
		-- to decline silently.
		local current = vim.api.nvim_get_current_win()
		if current == session.editable_win or current == session.base_win then
			return current
		end
		return session.editable_win
	end

	return nil
end

rebalance_tab = function(tabpage)
	for _, session in ipairs(state.list()) do
		if not session.closing and util.win_is_valid(session.editable_win) and util.win_is_valid(session.base_win) then
			local editable_tab = vim.api.nvim_win_get_tabpage(session.editable_win)
			local base_tab = vim.api.nvim_win_get_tabpage(session.base_win)
			if editable_tab == tabpage and base_tab == tabpage then
				schedule_rebalance(session)
			end
		end
	end
end

set_session_maps = function(session)
	if not session.opts.session_keymaps then
		return
	end
	local maps = session.opts.keymaps
	local close = { { key = maps.close, callback = M.close, desc = "lazyvcs close diff view" } }
	local base = vim.deepcopy(close)
	local function key_identity(key)
		return key and key ~= false and vim.api.nvim_replace_termcodes(key, true, true, true) or nil
	end
	if key_identity(maps.close) ~= key_identity("<leader>q") then
		base[#base + 1] = { key = "<leader>q", callback = M.close, desc = "lazyvcs close diff view" }
	end
	for _, definition in ipairs(base) do
		if definition.key and definition.key ~= false then
			compat.keymap_set("n", definition.key, definition.callback, {
				buffer = session.base_bufnr,
				silent = true,
				desc = definition.desc,
			})
		end
	end
	local source = vim.list_extend(vim.deepcopy(close), {
		{ key = maps.next_hunk, callback = M.next_hunk, desc = "lazyvcs next hunk" },
		{ key = maps.prev_hunk, callback = M.prev_hunk, desc = "lazyvcs previous hunk" },
	})
	if not session.readonly_comparison and not session.paused then
		source[#source + 1] = { key = maps.revert_hunk, callback = M.revert_hunk, desc = "lazyvcs revert current hunk" }
	end
	require("lazyvcs.window_controls").register(
		session,
		function(win, buf)
			if session.closing or session.phase == "closed" or vim.w[win].lazyvcs_compare then
				return
			end
			-- A paused view can share a buffer and tab with another view's window.
			local owner = state.for_window(win)
			if owner and owner ~= session then
				return
			end
			if win == session.base_win and buf == session.base_bufnr then
				return base
			end
			-- Other diff windows on the buffer, such as splits of the editable
			-- window, belong to the view that owns the buffer. A paused view owns
			-- none, so it claims only its own windows.
			if
				buf == session.editable_bufnr
				and (
					win == session.editable_win
					or (
						vim.wo[win].diff
						and vim.api.nvim_win_get_tabpage(win) == session.tabpage
						and state.get(buf) == session
					)
				)
			then
				return session.phase == "active" and source or close
			end
		end,
		10,
		function(win)
			return state.for_window(win) == session
		end
	)
	session.maps_installed = true
end

local function has_pending_transfer(bufnr)
	for _, pending in pairs(state.pending_transfers) do
		if pending.editable_bufnr == bufnr or pending.target_bufnr == bufnr then
			return true
		end
	end
	return false
end

attach_source = function(session, reattach)
	if not session.paused and not session.readonly_comparison and not source_attachments[session.editable_bufnr] then
		source_attachments[session.editable_bufnr] = vim.api.nvim_buf_attach(session.editable_bufnr, false, {
			on_lines = safe_callback(function(_, bufnr)
				local live = state.get(bufnr)
				if live and live.editable_bufnr == bufnr and not live.closing then
					schedule_refresh(bufnr)
					return
				end
				if not has_pending_transfer(bufnr) then
					source_attachments[bufnr] = nil
					return true
				end
			end),
			on_detach = safe_callback(function(_, bufnr)
				source_attachments[bufnr] = nil
				local live = state.get(bufnr)
				if live and live.editable_bufnr == bufnr then
					transfer.detached(live)
				end
			end),
		})
		-- A reload detaches the source; refresh hunks against the reloaded text.
		if reattach then
			schedule_refresh(session.editable_bufnr)
		end
	end
end

attach_session = function(session)
	attach_source(session)
	session.augroup = vim.api.nvim_create_augroup("lazyvcs_view_" .. session.view_id, { clear = true })

	vim.api.nvim_create_autocmd("OptionSet", {
		group = session.augroup,
		pattern = { "fileencoding", "fileformat", "bomb", "binary", "endofline", "endoffile", "fixendofline" },
		callback = safe_callback(function()
			if vim.api.nvim_get_current_buf() == session.editable_bufnr then
				if session.paused then
					transfer.retry(session)
				else
					schedule_refresh(session.editable_bufnr)
				end
			end
		end),
	})
	vim.api.nvim_create_autocmd("OptionSet", {
		group = session.augroup,
		pattern = {
			"wrap",
			"linebreak",
			"breakindent",
			"breakindentopt",
			"showbreak",
			"tabstop",
			"vartabstop",
			"diffopt",
		},
		callback = safe_callback(function(args)
			if state.get(session.editable_bufnr) ~= session or session.closing then
				return
			end
			for _, pane in ipairs({ session.editable_win, session.base_win }) do
				local buf = pane == session.editable_win and session.editable_bufnr or session.base_bufnr
				if not util.win_is_valid(pane) or vim.api.nvim_win_get_buf(pane) ~= buf then
					return
				end
			end
			if args.match == "diffopt" then
				session.hunk_cache = nil
				schedule_refresh(session.editable_bufnr)
			elseif
				(args.match == "tabstop" or args.match == "vartabstop")
				and vim.api.nvim_get_current_buf() == session.editable_bufnr
			then
				vim.bo[session.base_bufnr][args.match] = vim.bo[session.editable_bufnr][args.match]
			end
			local win = vim.api.nvim_get_current_win()
			if
				args.match == "diffopt"
				or (args.match == "showbreak" and vim.v.option_type == "global")
				or win == session.editable_win
				or win == session.base_win
			then
				require("lazyvcs.align").schedule(session)
			end
		end),
	})

	vim.api.nvim_create_autocmd("BufFilePost", {
		group = session.augroup,
		buffer = session.editable_bufnr,
		callback = safe_callback(function()
			if session.paused then
				return transfer.retry(session)
			end
			session.base_invalid, session.hunks = true, {}
			vim.schedule(safe_callback(function()
				close_automatically(session)
			end))
		end),
	})
	if session.paused then
		vim.api.nvim_create_autocmd({ "BufWritePost", "BufReadPost" }, {
			group = session.augroup,
			buffer = session.editable_bufnr,
			callback = safe_callback(function()
				transfer.retry(session)
			end),
		})
	end

	vim.api.nvim_create_autocmd("WinScrolled", {
		group = session.augroup,
		callback = safe_callback(function()
			local live = state.get(session.editable_bufnr)
			if not live or live ~= session or live.closing or live.phase ~= "active" or live.syncing_scroll then
				return
			end

			-- WinScrolled is global and one callback is registered per live
			-- session, so bail immediately when neither pane is involved --
			-- otherwise every session pays for every unrelated scroll.
			local event = vim.v.event or {}
			local windows = event.windows or event
			if not (windows[tostring(live.editable_win)] or windows[tostring(live.base_win)]) then
				return
			end

			-- Refresh visible padding after every relevant scroll, even when native binding needs
			-- no correction.
			require("lazyvcs.align").schedule(live)

			local source_win = scroll_event_source(live, event)
			if source_win then
				schedule_scroll_sync(live, source_win)
			end
		end),
	})

	vim.api.nvim_create_autocmd("BufWipeout", {
		group = session.augroup,
		buffer = session.editable_bufnr,
		callback = safe_callback(function()
			session.editable_wiping = true
			transfer.detached(session)
		end),
	})

	vim.api.nvim_create_autocmd("BufWipeout", {
		group = session.augroup,
		buffer = session.base_bufnr,
		callback = safe_callback(function()
			-- Deleting a buffer during its BufWipeout raises E937. Mark it so layout.close skips
			-- deletion.
			session.base_wiping = true
			vim.schedule(safe_callback(function()
				if state.owns(session) then
					close_automatically(session)
				end
			end))
		end),
	})

	if not session.readonly_comparison then
		vim.api.nvim_create_autocmd("BufWinLeave", {
			group = session.augroup,
			buffer = session.editable_bufnr,
			callback = safe_callback(function()
				transfer.leave(session)
			end),
		})
	end

	vim.api.nvim_create_autocmd("WinClosed", {
		group = session.augroup,
		pattern = tostring(session.base_win),
		callback = safe_callback(function()
			state.clear_pending_transfer(session.editable_win)
			session.phase = "closed"
			vim.schedule(safe_callback(function()
				if state.owns(session) then
					close_automatically(session)
				end
			end))
		end),
	})

	vim.api.nvim_create_autocmd("WinClosed", {
		group = session.augroup,
		pattern = tostring(session.editable_win),
		callback = safe_callback(function()
			state.clear_pending_transfer(session.editable_win)
			session.phase = "closed"
			vim.schedule(safe_callback(function()
				if state.owns(session) then
					close_automatically(session)
				end
			end))
		end),
	})
end

function M.open(opts)
	opts = opts or {}
	local invoking_win = opts.winid or vim.api.nvim_get_current_win()
	if not util.win_is_valid(invoking_win) then
		return
	end
	if vim.w[invoking_win].lazyvcs_compare then
		return util.notify("Open the file in an editing window before starting a live diff", vim.log.levels.INFO)
	end
	ensure_global_autocmds()

	local bufnr = opts.bufnr or vim.api.nvim_win_get_buf(invoking_win)
	local invoking_tab = vim.api.nvim_win_get_tabpage(invoking_win)
	local owner = state.for_window(invoking_win)
	if owner and owner.paused then
		transfer.retry(owner)
		return owner
	end
	if owner and owner.readonly_comparison then
		transfer.reconcile_now(owner)
		owner = state.for_window(invoking_win)
	end
	if owner and owner.closing then
		if not opts.silent then
			util.notify("Previous live diff cleanup is unfinished", vim.log.levels.WARN)
		end
		return owner
	end
	-- A window whose session is mid-transfer keeps that owner. Buffers that already
	-- have a session (including a session's base buffer) focus it below.
	if owner and owner.editable_bufnr ~= bufnr and not state.get(bufnr) then
		return owner
	end
	local existing = state.get(bufnr)
	if existing then
		if existing.closing then
			if not opts.silent then
				util.notify("Previous live diff cleanup is unfinished", vim.log.levels.WARN)
			end
			return existing
		end
		if util.win_is_valid(existing.editable_win) then
			vim.api.nvim_set_current_win(existing.editable_win)
		end
		return existing
	end

	local pending = pending_opens[bufnr]
	if pending then
		local active = true
		if type(pending.is_active) == "function" then
			local ok, result = pcall(pending.is_active, pending)
			active = not ok or result
		end
		if active then
			return pending
		end
		pending_opens[bufnr] = nil
	end

	-- Resolve and read the base asynchronously; working-copy locks must not freeze the UI.
	local source_path = util.buf_path(bufnr)
	local request = {}
	pending_open_windows[request] = invoking_win
	local task
	pending_opens[bufnr] = request
	task = build_session_async(bufnr, function(session, err)
		local current = pending_opens[bufnr]
		if current ~= request and current ~= task then
			return
		end
		pending_opens[bufnr] = nil
		if not session then
			notify_open_error(err, opts)
			return
		end
		-- The buffer may have been wiped, renamed, or already opened while the
		-- backend call was in flight.
		if not util.buf_is_valid(bufnr) or util.buf_path(bufnr) ~= source_path or state.get(bufnr) then
			return
		end
		if
			not util.win_is_valid(invoking_win)
			or vim.api.nvim_win_get_tabpage(invoking_win) ~= invoking_tab
			or vim.api.nvim_win_get_buf(invoking_win) ~= bufnr
		then
			return
		end
		session.editable_win = invoking_win
		local opened, open_err
		vim.api.nvim_win_call(invoking_win, function()
			opened, open_err = open_session(session)
		end)
		if not opened then
			notify_open_error(open_err, opts)
			return
		end
		if opened.editable_win ~= invoking_win and vim.api.nvim_get_current_win() == invoking_win then
			vim.api.nvim_set_current_win(opened.editable_win)
		end
		if type(opts.on_open) == "function" then
			opts.on_open(opened)
		end
	end, invoking_win)
	if pending_opens[bufnr] == request then
		pending_opens[bufnr] = task
		if task then
			pending_open_windows[task] = invoking_win
		end
	end
	if task and type(task.on_cancel) == "function" then
		pcall(task.on_cancel, task, function()
			if pending_opens[bufnr] == task then
				pending_opens[bufnr] = nil
			end
		end)
	end
	return task
end

local function target_editor_window()
	local target = require("lazyvcs.editor_target").capture(vim.api.nvim_get_current_win())
	if not target.fallback then
		return target.winid, false
	end
	local current_buf = vim.api.nvim_win_get_buf(target.winid)
	if vim.bo[current_buf].filetype ~= "lazyvcs-source-control" then
		return target.winid, false
	end
	vim.cmd("rightbelow split")
	util.editor_window(vim.api.nvim_get_current_win())
	return vim.api.nvim_get_current_win(), true
end

local function comparison_buffer(comparison, side, editor_win, failure_context)
	if comparison.editable_side == "right" and side.modifiable and side.path then
		local bufnr = vim.fn.bufadd(side.path)
		vim.fn.bufload(bufnr)
		util.show_win_buffer(editor_win, bufnr)
		return bufnr, false
	end

	target_sequence = target_sequence + 1
	local bufnr = vim.api.nvim_create_buf(false, true)
	failure_context.editable_bufnr, failure_context.owned_editable_buf = bufnr, true
	local name = string.format(
		"lazyvcs://comparison/%s/%s/%s//right-%d",
		comparison.backend or comparison.vcs or "vcs",
		comparison.kind or "diff",
		(comparison.relpath or "buffer"):gsub("[/\\%c]+", "/"),
		target_sequence
	)
	vim.api.nvim_buf_set_name(bufnr, name)
	vim.bo[bufnr].buftype = "nofile"
	vim.bo[bufnr].bufhidden = "wipe"
	vim.bo[bufnr].buflisted = false
	vim.bo[bufnr].swapfile = false
	vim.bo[bufnr].modifiable = true
	vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, side.lines or {})
	if side.document then
		vim.bo[bufnr].endofline = side.document.eol
		vim.bo[bufnr].fixendofline = false
	end
	if comparison.property_only or comparison.kind == "git_submodule" then
		vim.bo[bufnr].filetype = "diff"
	else
		vim.bo[bufnr].filetype = vim.filetype.match({ buf = bufnr, filename = comparison.path or comparison.relpath })
			or ""
	end
	vim.bo[bufnr].modifiable = false
	vim.bo[bufnr].readonly = true
	util.show_win_buffer(editor_win, bufnr)
	return bufnr, true
end

local function cleanup_failed_comparison(context)
	if not context or context.registered then
		return
	end
	local editor_win = context.editor_win
	local editable_bufnr = context.editable_bufnr
	if
		context.created_editor_win
		and util.win_is_valid(editor_win)
		and vim.api.nvim_win_get_buf(editor_win) == (editable_bufnr or context.original_bufnr)
	then
		pcall(vim.api.nvim_win_close, editor_win, true)
	elseif not editor_win and context.tabpage and vim.api.nvim_tabpage_is_valid(context.tabpage) then
		for _, winid in ipairs(vim.api.nvim_tabpage_list_wins(context.tabpage)) do
			if not context.original_windows[winid] then
				pcall(vim.api.nvim_win_close, winid, true)
			end
		end
	elseif
		context.owned_editable_buf
		and util.win_is_valid(editor_win)
		and vim.api.nvim_win_get_buf(editor_win) == editable_bufnr
		and util.buf_is_valid(context.original_bufnr)
	then
		pcall(vim.api.nvim_win_set_buf, editor_win, context.original_bufnr)
	end
	if context.owned_editable_buf and util.buf_is_valid(editable_bufnr) then
		pcall(vim.api.nvim_buf_delete, editable_bufnr, { force = true })
	end
end

local function open_target_impl(comparison, failure_context)
	if not comparison or not comparison.left or not comparison.right then
		util.notify("Invalid LazyVCS diff target", vim.log.levels.ERROR)
		return nil
	end
	if comparison.property_only and comparison.property_patch then
		comparison = vim.deepcopy(comparison)
		comparison.left = { label = "PROPERTIES", lines = {}, modifiable = false }
		comparison.right = comparison.property_patch
		comparison.property_patch = nil
		comparison.editable_side = nil
	end

	local editor_win, created_editor_win = target_editor_window()
	failure_context.editor_win = editor_win
	failure_context.created_editor_win = created_editor_win
	local current_session = state.for_window(editor_win) or state.get(vim.api.nvim_win_get_buf(editor_win))
	local inherited_editor_win = current_session and current_session.owned_editor_win or false
	if current_session then
		close_session(current_session, { keep_editor_win = true })
	end
	local original_bufnr = vim.api.nvim_win_get_buf(editor_win)
	failure_context.original_bufnr = original_bufnr
	local editable_bufnr, owned = comparison_buffer(comparison, comparison.right, editor_win, failure_context)
	failure_context.editable_bufnr = editable_bufnr
	failure_context.owned_editable_buf = owned
	assert(
		util.win_is_valid(editor_win) and vim.api.nvim_win_get_buf(editor_win) == editable_bufnr,
		"Editor destination changed while opening"
	)
	local existing = state.get(editable_bufnr)
	if existing then
		close_session(existing)
	end
	local session = {
		editable_bufnr = editable_bufnr,
		editable_win = editor_win,
		source_path = comparison.path,
		backend = comparison.backend or comparison.vcs,
		root = comparison.root,
		relpath = comparison.relpath,
		tracked = comparison.kind ~= "git_untracked" and comparison.kind ~= "svn_untracked",
		base_label = comparison.left.label,
		presence = comparison.presence,
		left_label = comparison.left.label,
		right_label = comparison.right.label,
		base_lines = comparison.left.lines or {},
		base_text = comparison.left.document,
		current_text = comparison.right.document,
		opts = vim.deepcopy(config.get()),
		readonly_comparison = not (comparison.editable_side == "right" and comparison.right.modifiable),
		owned_editable_buf = owned,
		owned_editor_win = created_editor_win or inherited_editor_win,
		original_bufnr = owned and original_bufnr or nil,
		comparison = comparison,
	}
	if session.readonly_comparison then
		session.rail_text = require("lazyvcs.absent_rail").text_lines(session.base_lines)
			and require("lazyvcs.absent_rail").text_lines(comparison.right.lines or {})
	end
	if not session.readonly_comparison then
		local document, decode_err = diff.decode_base(editable_bufnr, {
			base_bytes = comparison.left.bytes
				or (comparison.left.source and comparison.left.source.kind == "empty" and "" or nil),
			base_lines = comparison.left.lines,
			base_encoding = comparison.left.base_encoding,
		}, TEXT_LIMIT)
		if not document then
			error(decode_err)
		end
		session.base_text, session.base_lines, session.base_identity =
			document, document.lines, comparison.base_identity
		comparison.left.bytes = nil
	end
	vim.api.nvim_set_current_win(editor_win)
	local opened, err = open_session(session)
	if not opened then
		cleanup_failed_comparison(failure_context)
		util.notify("Could not open comparison: " .. one_line(err), vim.log.levels.ERROR)
		return nil
	end
	failure_context.registered = true
	return opened
end

function M.open_target(comparison, opts)
	local previous_win = vim.api.nvim_get_current_win()
	if opts then
		if not require("lazyvcs.editor_target").valid(opts) then
			util.notify("Comparison destination changed before opening", vim.log.levels.WARN)
			return nil
		end
		vim.api.nvim_set_current_win(opts.winid)
	end
	ensure_global_autocmds()
	local failure_context = {
		tabpage = vim.api.nvim_get_current_tabpage(),
		original_windows = {},
	}
	for _, winid in ipairs(vim.api.nvim_tabpage_list_wins(failure_context.tabpage)) do
		failure_context.original_windows[winid] = true
	end
	local ok, result = xpcall(function()
		return open_target_impl(comparison, failure_context)
	end, debug.traceback)
	if opts and opts.preserve_focus and util.win_is_valid(previous_win) then
		vim.api.nvim_set_current_win(previous_win)
	end
	if not ok then
		cleanup_failed_comparison(failure_context)
		util.notify("Could not open comparison: " .. one_line(result), vim.log.levels.ERROR)
		return nil
	end
	return result
end

function M.close(target)
	if target == nil and vim.w.lazyvcs_compare then
		return false
	end
	if type(target) == "table" then
		return close_session(target)
	end
	local bufnr = type(target) == "number" and target or vim.api.nvim_get_current_buf()
	-- Cancel an open that is still resolving, so closing before the backend
	-- returns does not leave a session that appears moments later.
	local pending = pending_opens[bufnr]
	if
		pending
		and (target ~= nil or pending_open_windows[pending] == vim.api.nvim_get_current_win())
		and type(pending.kill) == "function"
	then
		pcall(pending.kill, pending, 15)
		pending_opens[bufnr] = nil
	end
	local session
	if target == nil then
		session = state.current()
	else
		session = state.get(bufnr)
	end
	if not session and target ~= nil then
		for _, view in ipairs(state.list()) do
			if view.paused and view.editable_bufnr == bufnr then
				session = view
				break
			end
		end
	end
	if not session then
		for _, pending_transfer in pairs(state.pending_transfers) do
			if
				(target ~= nil or pending_transfer.editable_win == vim.api.nvim_get_current_win())
				and util.win_is_valid(pending_transfer.editable_win)
				and vim.api.nvim_win_get_buf(pending_transfer.editable_win) == bufnr
			then
				session = state.for_window(pending_transfer.editable_win)
				break
			end
		end
	end
	close_session(session)
end

function M.toggle()
	local session = state.current()
	if session then
		return M.close(session)
	end
	local current_bufnr = vim.api.nvim_get_current_buf()
	if
		pending_opens[current_bufnr]
		and pending_open_windows[pending_opens[current_bufnr]] == vim.api.nvim_get_current_win()
	then
		return M.close()
	end
	return M.open()
end

local function hunk_window(session)
	local win = vim.api.nvim_get_current_win()
	if
		vim.api.nvim_win_get_tabpage(win) == session.tabpage
		and vim.api.nvim_win_get_buf(win) == session.editable_bufnr
		and util.get_win_option(win, "diff")
	then
		return win
	end
	return session.editable_win
end

local function hunk_pane(session)
	local win = vim.api.nvim_get_current_win()
	if vim.api.nvim_win_get_tabpage(win) ~= session.tabpage then
		return nil
	end
	local buf = vim.api.nvim_win_get_buf(win)
	if win == session.base_win and buf == session.base_bufnr then
		return "base"
	end
	if buf == session.editable_bufnr and util.get_win_option(win, "diff") then
		return "editable"
	end
end

function M.revert_hunk()
	if require("lazyvcs.compare_navigation").owns(require("lazyvcs.compare").current()) then
		util.notify("Hunk revert is unavailable in Compare", vim.log.levels.WARN)
		return false
	end
	local session = state.current()
	if not session then
		return require("lazyvcs.signs").revert_hunk()
	end
	if session.readonly_comparison then
		util.notify("This comparison is read-only", vim.log.levels.WARN)
		return false
	end

	if session.paused then
		util.notify(
			"Hunk revert is unavailable while the live diff is paused; select a supported file to resume",
			vim.log.levels.WARN
		)
		return false
	end
	if not vim.bo[session.editable_bufnr].modifiable then
		util.notify("Buffer is not modifiable; nothing was reverted", vim.log.levels.WARN)
		return false
	end
	local supported, unsupported = diff.native_hunks_supported()
	if not supported then
		util.notify(unsupported, vim.log.levels.WARN)
		return false
	end
	local pane = hunk_pane(session)
	if not pane then
		util.notify("Live diff panes changed; hunk revert is unavailable", vim.log.levels.WARN)
		return false
	end
	local action_win = hunk_window(session)
	local base_line = pane == "base" and vim.api.nvim_win_get_cursor(session.base_win)[1] or nil
	local function at_cursor(hunks, line)
		if not base_line then
			return diff.find_current_hunk(hunks, line)
		end
		for _, h in ipairs(hunks) do
			local first = math.max(h.base_start, 1)
			if base_line >= first and base_line <= first + math.max(h.base_count - 1, 0) then
				return h
			end
		end
	end
	local function can_mutate()
		return state.get(session.editable_bufnr) == session
			and not session.closing
			and session.phase == "active"
			and vim.bo[session.editable_bufnr].modifiable
			and not session.base_changing
			and (not base_line or (util.win_is_valid(session.base_win) and vim.api.nvim_win_get_buf(session.base_win) == session.base_bufnr and vim.api.nvim_win_get_tabpage(
				session.base_win
			) == session.tabpage))
			and util.win_is_valid(action_win)
			and vim.api.nvim_win_get_buf(action_win) == session.editable_bufnr
			and util.get_win_option(action_win, "diff")
			and util.win_is_valid(session.editable_win)
			and vim.api.nvim_win_get_buf(session.editable_win) == session.editable_bufnr
	end
	if not can_mutate() then
		util.notify("Wait for the live diff transfer to finish before reverting a hunk", vim.log.levels.WARN)
		return false
	end

	refresh(session.editable_bufnr, true)
	if session.hunks_pending then
		util.notify("Updating diff hunks; try again shortly", vim.log.levels.INFO)
		return false
	end
	local line = vim.api.nvim_win_get_cursor(action_win)[1]
	local hunk = at_cursor(session.hunks or {}, line)
	if not hunk then
		util.notify("No modified hunk at the cursor", vim.log.levels.WARN)
		return
	end
	local context = util.capture_buffer_context(action_win)
	if not context or context.bufnr ~= session.editable_bufnr then
		return false
	end
	local confirmed_base = vim.deepcopy(session.base_text)
	local confirmed_hunk = vim.deepcopy(hunk)
	local function context_is_unchanged()
		local supported_now, why = diff.native_hunks_supported()
		if not supported_now then
			util.notify(why, vim.log.levels.WARN)
			return false
		end
		if not can_mutate() or context.bufnr ~= session.editable_bufnr then
			return false
		end
		if not util.buffer_context_is_unchanged(context) then
			util.notify("Hunk context changed while confirmation was open; nothing was reverted", vim.log.levels.WARN)
			return false
		end
		refresh(session.editable_bufnr, true)
		if session.base_invalid then
			return false
		end
		local current_hunk = at_cursor(session.hunks or {}, context.cursor[1])
		if
			not vim.deep_equal(session.base_text, confirmed_base) or not vim.deep_equal(current_hunk, confirmed_hunk)
		then
			util.notify("Hunk base changed while confirmation was open; nothing was reverted", vim.log.levels.WARN)
			return false
		end
		return true
	end

	return confirm.mutation({ prompt = "Revert hunk under cursor?", before_confirm = context_is_unchanged }, function()
		if not context_is_unchanged() then
			return false
		end
		local function reset()
			if not context_is_unchanged() then
				return false
			end
			local ok, result = pcall(vim.api.nvim_win_call, action_win, function()
				diff.reset_text_hunk(session.editable_bufnr, confirmed_base, session.current_text, confirmed_hunk)

				schedule_refresh(session.editable_bufnr)
				return true
			end)
			if not ok then
				util.notify("Could not revert hunk: " .. tostring(result):gsub("[\r\n]+", " "), vim.log.levels.WARN)
				return false
			end
			return result
		end
		if not session.base_identity then
			return reset()
		end
		return backends.validate_editable_base_async(
			context.path,
			session.base_identity,
			util.safe_callback(function(valid, err)
				if state.get(session.editable_bufnr) ~= session or session.closing then
					return
				end
				if not valid then
					session.hunks = {}
					session.base_invalid = true
					reload_session(session)
					return util.notify(err or "Hunk base is no longer editable", vim.log.levels.WARN)
				end
				reset()
			end)
		)
	end)
end

function M.jump_to_hunk(direction)
	if require("lazyvcs.compare").jump_to_hunk(direction) then
		return
	end
	local session = state.current()
	if not session then
		return require("lazyvcs.signs").jump_to_hunk(direction)
	end

	local supported, why = diff.native_hunks_supported()
	if not supported then
		util.notify(why, vim.log.levels.WARN)
		return
	end

	local pane = hunk_pane(session)
	local action_win = pane and hunk_window(session) or nil
	if not pane or not action_win then
		util.notify("Live diff panes changed; hunk navigation is unavailable", vim.log.levels.WARN)
		return
	end
	local function panes_valid()
		return not session.closing
			and session.phase == "active"
			and util.win_is_valid(action_win)
			and vim.api.nvim_win_get_buf(action_win) == session.editable_bufnr
			and (
				pane ~= "base"
				or (
					util.win_is_valid(session.base_win)
					and vim.api.nvim_win_get_buf(session.base_win) == session.base_bufnr
				)
			)
	end
	if not panes_valid() then
		util.notify("Live diff panes changed; hunk navigation is unavailable", vim.log.levels.WARN)
		return
	end

	refresh(session.editable_bufnr, true)
	if session.hunks_pending then
		util.notify("Updating diff hunks; try again shortly", vim.log.levels.INFO)
		return
	end
	if not panes_valid() then
		util.notify("Live diff panes changed; hunk navigation is unavailable", vim.log.levels.WARN)
		return
	end
	local hunks = session.hunks or {}
	if #hunks == 0 then
		util.notify("No hunks in the current buffer", vim.log.levels.INFO)
		return
	end

	local base = pane == "base"
	if base then
		local line = vim.api.nvim_win_get_cursor(session.base_win)[1]
		local ranges = {}
		for _, h in ipairs(hunks) do
			ranges[#ranges + 1] = { current_start = h.base_start, current_count = h.base_count, original = h }
		end
		local target = diff.find_neighbor_hunk(ranges, line, direction)
		if target then
			vim.cmd("normal! m'")
			diff.focus_hunk(session.base_win, session.base_bufnr, target)
			diff.focus_hunk(action_win, session.editable_bufnr, target.original)
		end
		return
	end
	local line = vim.api.nvim_win_get_cursor(action_win)[1]
	local hunk = diff.find_neighbor_hunk(hunks, line, direction)
	vim.api.nvim_win_call(action_win, function()
		vim.cmd("normal! m'")
	end)
	diff.focus_hunk(action_win, session.editable_bufnr, hunk)
end

function M.next_hunk()
	M.jump_to_hunk("next")
end

function M.prev_hunk()
	M.jump_to_hunk("prev")
end

reload_session = function(session)
	if not session or session.closing or session.phase ~= "active" then
		return
	end
	if not session.readonly_comparison and util.buf_path(session.editable_bufnr) ~= session.source_path then
		return
	end
	if session.refresh_job and type(session.refresh_job.kill) == "function" then
		pcall(session.refresh_job.kill, session.refresh_job, 15)
	end
	session.base_generation = (session.base_generation or 0) + 1
	local generation = session.base_generation
	local profile = compare_text.profile(session.editable_bufnr)
	local source_path = util.buf_path(session.editable_bufnr)
	local function loaded_impl(result, err)
		local live = state.get(session.editable_bufnr)
		if not live or live ~= session or live.closing or live.base_generation ~= generation then
			return
		end
		live.refresh_job = nil
		local pending = state.peek_pending_transfer(live.editable_win)
		if live.phase ~= "active" and pending and pending.session == live and pending.detached then
			pending.refresh_completion = function()
				loaded_impl(result, err)
			end
			return
		end
		local current_profile = compare_text.profile(live.editable_bufnr)
		if not current_profile or not profile or util.buf_path(live.editable_bufnr) ~= source_path then
			return
		end
		if current_profile.key ~= profile.key then
			if live.phase == "active" then
				return reload_session(live)
			end
			return
		end
		if not result then
			live.hunks, live.base_invalid = {}, true
			local message = err or "Could not refresh the VCS comparison base"
			live.reload_retry_at = vim.uv.now() + 3000
			if live.reload_error ~= message then
				live.reload_error = message
				util.notify(message, vim.log.levels.WARN)
			end
			return
		end
		live.reload_error, live.reload_retry_at = nil, nil
		if live.comparison then
			live.comparison = result
			live.left_label = result.left.label
			live.right_label = result.right.label
			result.base_label = result.left.label
			result.base_lines = result.left.lines or {}
			result.base_encoding = result.left.base_encoding
			result.base_bytes = result.left.bytes
				or (result.left.source and result.left.source.kind == "empty" and "" or nil)
			if live.readonly_comparison and util.buf_is_valid(live.editable_bufnr) then
				local rail = require("lazyvcs.absent_rail")
				live.rail_text = rail.text_lines(result.left.lines or {}) and rail.text_lines(result.right.lines or {})
				vim.bo[live.editable_bufnr].modifiable = true
				vim.bo[live.editable_bufnr].readonly = false
				vim.api.nvim_buf_set_lines(live.editable_bufnr, 0, -1, false, result.right.lines or {})
				live.base_text, live.current_text = result.left.document, result.right.document
				if live.current_text then
					vim.bo[live.editable_bufnr].endofline = live.current_text.eol
					vim.bo[live.editable_bufnr].fixendofline = false
				end
				vim.bo[live.editable_bufnr].modifiable = false
				vim.bo[live.editable_bufnr].readonly = true
			end
		end
		if not live.comparison then
			local backend = backends.resolve_cached(live.source_path)
			if backend then
				live.backend = backend.name
			end
		end
		live.root = result.root
		live.relpath = result.relpath
		live.base_label = result.base_label
		if not live.readonly_comparison then
			local document, decode_err = diff.decode_base(live.editable_bufnr, result, TEXT_LIMIT)
			if not document then
				live.hunks, live.base_invalid = {}, true
				live.failed_profile_key = profile.key
				util.notify(decode_err, vim.log.levels.WARN)
				return
			end
			live.base_text, live.base_lines = document, document.lines
			if live.comparison then
				live.comparison.left.bytes = nil
			end
			live.base_invalid = false
			live.failed_profile_key = nil
		else
			live.base_lines = result.base_lines
		end
		live.base_identity = result.base_identity
		live.presence = result.presence
		if util.buf_is_valid(live.base_bufnr) then
			vim.bo[live.base_bufnr].modifiable = true
			vim.bo[live.base_bufnr].readonly = false
			vim.api.nvim_buf_set_lines(live.base_bufnr, 0, -1, false, live.base_lines)
			if live.base_text then
				vim.bo[live.base_bufnr].endofline = live.base_text.eol
				vim.bo[live.base_bufnr].fixendofline = false
			end
			vim.bo[live.base_bufnr].modifiable = false
			vim.bo[live.base_bufnr].readonly = true
		end
		refresh(live.editable_bufnr)
	end
	local loaded = safe_callback(loaded_impl)
	if session.comparison then
		session.refresh_job = backends.load_diff_target_async(session.comparison, loaded)
	else
		session.refresh_job = backends.load_base_async(session.source_path, loaded)
	end
end

function M.refresh_current()
	local session = state.current()
	if session and session.paused then
		return transfer.retry(session)
	end
	if session and not session.comparison then
		backends.invalidate(session.source_path)
	end
	return reload_session(session)
end

function M.rebalance(target)
	local bufnr = type(target) == "number" and target or vim.api.nvim_get_current_buf()
	local session
	if type(target) == "number" then
		session = state.get(bufnr)
	else
		session = state.current()
	end
	if session then
		return layout.rebalance(session)
	end
	return false
end

function M.rebalance_tab(tabpage)
	rebalance_tab(tabpage or vim.api.nvim_get_current_tabpage())
end

M._test_scroll_event_source = scroll_event_source

for _, name in ipairs({ "open", "open_target", "jump_to_hunk" }) do
	M[name] = require("lazyvcs.absent_rail").guard(M[name])
end

return M
