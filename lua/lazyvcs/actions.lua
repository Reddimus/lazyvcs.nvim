-- Live diff sessions: builds one for a buffer or a comparison target, opens
-- and closes its panes, and carries it across buffers in the editor window.
local backends = require("lazyvcs.backends")
local compare_text = require("lazyvcs.compare_text")
local config = require("lazyvcs.config")
local diff = require("lazyvcs.diff")
local aerial = require("lazyvcs.integrations.aerial")
local editor = require("lazyvcs.integrations.editor")
local layout = require("lazyvcs.layout")
local state = require("lazyvcs.state")
local util = require("lazyvcs.util")

local M = {}
-- From live_events, which needs this module's transfer and close first.
local events
local clear_session_maps
local set_session_maps
local attach_session
local ensure_global_autocmds
local session_sequence = 0
local target_sequence = 0
local TEXT_LIMIT = 1024 * 1024
local pending_opens = {}
local pending_open_windows = setmetatable({}, { __mode = "k" })
local transfer
local base_changes = {}
local build_reads = require("lazyvcs.live_build_reads")
local base_reads = build_reads.new(base_changes)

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

local hunks = require("lazyvcs.live_hunks").new({ safe_callback = safe_callback, text_limit = TEXT_LIMIT })
local refresh, reload_session = hunks.refresh, hunks.reload_session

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
		events.attach_source(session, true)
	end,
	refresh = function(session)
		refresh(session.editable_bufnr)
	end,
})

events = require("lazyvcs.live_events").new({
	actions = M,
	transfer = transfer,
	close_automatically = close_automatically,
	schedule_refresh = hunks.schedule_refresh,
	safe_callback = safe_callback,
})
clear_session_maps, set_session_maps = events.clear_session_maps, events.set_session_maps
attach_session, ensure_global_autocmds = events.attach_session, events.ensure_global_autocmds

local function change_matches(change, session)
	return not session.readonly_comparison
		and session.root
		and build_reads.matches(change, session.root, session.source_path)
end

function M.begin_base_change(root, paths)
	local change = build_reads.change(root, paths)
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

local function comparison_snapshot(comparison, side, editor_win, failure_context)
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

local function open_target_impl(comparison, failure_context, opts)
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

	-- bufadd matches file IDs. Directory aliases share an entry, but a
	-- hard link or a final symlink has its own repository path. Reject a
	-- mismatch before changing focus or closing the current comparison.
	local editable_bufnr, buffer_path, owned
	local side = comparison.right
	if comparison.editable_side == "right" and side.modifiable and side.path then
		editable_bufnr = vim.fn.bufadd(side.path)
		buffer_path = util.buf_path(editable_bufnr)
		if buffer_path ~= side.path then
			local verified = comparison._verified_editable_buf
			local same
			if
				verified
				and verified.bufnr == editable_bufnr
				and verified.buffer_path == buffer_path
				and verified.side_path == side.path
			then
				same = verified.match
			else
				local target = util.canonical_entry_path(side.path, true)
				same = target ~= nil and util.canonical_entry_path(buffer_path, true) == target
			end
			if not same then
				util.notify(
					("Buffer %d uses a different path. Save any edits, then run :bwipeout %d before comparing."):format(
						editable_bufnr,
						editable_bufnr
					),
					vim.log.levels.WARN
				)
				return nil
			end
		end
	end
	if opts then
		if not require("lazyvcs.editor_target").valid(opts) then
			util.notify("Comparison destination changed before opening", vim.log.levels.WARN)
			return nil
		end
		vim.api.nvim_set_current_win(opts.winid)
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
	if editable_bufnr then
		vim.fn.bufload(editable_bufnr)
		util.show_win_buffer(editor_win, editable_bufnr)
		owned = false
	else
		editable_bufnr, owned = comparison_snapshot(comparison, side, editor_win, failure_context)
	end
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
		source_path = buffer_path or comparison.path,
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
	if opts and not require("lazyvcs.editor_target").valid(opts) then
		util.notify("Comparison destination changed before opening", vim.log.levels.WARN)
		return nil
	end
	ensure_global_autocmds()
	local failure_context = {
		tabpage = opts and opts.tabid or vim.api.nvim_get_current_tabpage(),
		original_windows = {},
	}
	for _, winid in ipairs(vim.api.nvim_tabpage_list_wins(failure_context.tabpage)) do
		failure_context.original_windows[winid] = true
	end
	local ok, result = xpcall(function()
		return open_target_impl(comparison, failure_context, opts)
	end, debug.traceback)
	if opts and (opts.preserve_focus or not ok or not result) and util.win_is_valid(previous_win) then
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

M.revert_hunk, M.jump_to_hunk = hunks.revert_hunk, hunks.jump_to_hunk
M.stage_comparison = hunks.stage_comparison

function M.next_hunk()
	M.jump_to_hunk("next")
end

function M.prev_hunk()
	M.jump_to_hunk("prev")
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
	events.rebalance_tab(tabpage or vim.api.nvim_get_current_tabpage())
end

M._test_scroll_event_source = events.scroll_event_source

for _, name in ipairs({ "open", "open_target", "jump_to_hunk" }) do
	M[name] = require("lazyvcs.absent_rail").guard(M[name])
end

return M
