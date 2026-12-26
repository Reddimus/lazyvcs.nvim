-- Compare tab windows: the session registry, pane options and labels, sizing,
-- which buffer each pane shows, picker routing, editing the reviewed file in
-- another tab, and closing the tab.
local common = require("lazyvcs.backends.comparison")
local util = require("lazyvcs.util")
local view = require("lazyvcs.compare_view")
local highlighting = require("lazyvcs.highlighting")
local navigation = require("lazyvcs.compare_navigation")
local compat = require("lazyvcs.compat")
local config = require("lazyvcs.config")
local buffers = require("lazyvcs.compare_buffers")
local worktree = require("lazyvcs.compare_worktree")
local rail = require("lazyvcs.absent_rail")
local M = {}
-- Sessions by their Compare tab.
local sessions = {}
local display = view.display

local function protected(callback, prefix)
	return function(...)
		local ok, err = pcall(rail.internal, callback, ...)
		if not ok then
			util.notify((prefix or "Comparison: ") .. tostring(err):gsub("%s+", " "), vim.log.levels.ERROR)
		end
	end
end
local function schedule(callback)
	vim.schedule(protected(callback))
end
local function autocmd(events, opts)
	opts.callback = protected(opts.callback)
	return vim.api.nvim_create_autocmd(events, opts)
end
local function valid(win)
	return win and vim.api.nvim_win_is_valid(win)
end
local function alive(s)
	return not s.closed and vim.api.nvim_tabpage_is_valid(s.tab)
end
local function owned(win)
	return valid(win)
		and (vim.w[win].lazyvcs_compare or vim.bo[vim.api.nvim_win_get_buf(win)].filetype == "lazyvcs-source-control")
end
local function cancel(s, field)
	local job = s[field]
	s[field] = nil
	if job then
		job:kill()
	end
end
-- A picker may preview another buffer in the sidebar window; its cursor and
-- view are not the file list's.
local function sidebar_shown(s)
	return valid(s.sidewin) and vim.api.nvim_win_get_buf(s.sidewin) == s.sidebar
end
local function is_shown(s, item)
	return item and s.shown_item and item.relpath == s.shown_item.relpath and item.old_path == s.shown_item.old_path
end
local function selected(s)
	return sidebar_shown(s) and s.rows and s.rows[vim.api.nvim_win_get_cursor(s.sidewin)[1]] or nil
end
local function capture(win)
	if valid(win) then
		return vim.api.nvim_win_call(win, vim.fn.winsaveview)
	end
end
local function restore(win, saved)
	if valid(win) and saved then
		vim.api.nvim_win_call(win, function()
			vim.fn.winrestview(saved)
			if vim.wo.diff then
				vim.cmd("normal! zv")
				vim.fn.winrestview(saved)
			end
		end)
	end
end
local function bind(_s, buf)
	buffers.context(buf)
	require("lazyvcs.window_controls").sync()
end
local function preview_options(s, win)
	if s.rail and s.rail.win == win then
		rail.release(s)
	end
	-- The buffer this pane holds Compare state for; only that one is reset.
	s.pane_state = s.pane_state or {}
	s.pane_state[win] = vim.api.nvim_win_get_buf(win)
	if s.mode == "text" then
		highlighting.apply(win, config.get().diff_highlighting, win == s.leftwin and "old" or "new")
	else
		highlighting.release(win)
	end
	vim.api.nvim_win_call(win, function()
		vim.w.lazyvcs_compare = true
		util.set_win_option(0, "winfixbuf", false)
		if s.mode ~= "text" or not util.get_win_option(win, "diff") then
			vim.cmd(s.mode == "text" and "diffthis" or "diffoff")
		end
		if s.mode ~= "text" then
			util.set_win_options(win, { foldenable = false, cursorbind = false, scrollbind = false })
		end
	end)
end
local function sidebar_options(s)
	vim.w[s.sidewin].lazyvcs_compare = true
	util.unbind_window(s.sidewin)
	util.set_win_options(s.sidewin, {
		winfixwidth = true,
		winfixbuf = false,
		cursorline = true,
		number = false,
		relativenumber = false,
		wrap = false,
		spell = false,
		foldenable = false,
		signcolumn = "no",
		foldcolumn = "0",
		list = true,
		listchars = "extends:>,precedes:<",
	})
end
local function layout_constraints()
	return { min_width = vim.o.winminwidth, min_height = vim.o.winminheight, height = vim.o.lines - vim.o.cmdheight - 3 }
end
local resize, set_label
set_label = function(s, win, label, expected)
	if not valid(win) or vim.api.nvim_win_get_buf(win) ~= expected then
		return
	end
	local collapsed_rail = s.rail and not s.rail.stacked and s.rail.win == win
	local value = collapsed_rail and " - " or ("%<" .. (label or ""))
	util.set_win_option(win, "winbar", value)
	local buf = vim.api.nvim_win_get_buf(win)
	if not buffers.is_managed(buf) then
		worktree.mark_pane(buf, value)
	end
end
resize = rail.guard(function(s, manual_event)
	if not alive(s) or vim.api.nvim_get_current_tabpage() ~= s.tab or s.resizing then
		return
	end
	if not (valid(s.sidewin) and valid(s.leftwin) and valid(s.rightwin)) then
		return
	end
	-- A file-opening action may temporarily occupy a pane until its scheduled
	-- restoration. Never close or rebuild that window around a borrowed buffer.
	if
		vim.api.nvim_win_get_buf(s.sidewin) ~= s.sidebar
		or vim.api.nvim_win_get_buf(s.leftwin) ~= s.left
		or vim.api.nvim_win_get_buf(s.rightwin) ~= s.right
	then
		return
	end
	if
		manual_event
		and s.applied_width
		and vim.api.nvim_win_get_width(s.sidewin) ~= s.applied_width
		and not s.auto_width
	then
		local width = vim.api.nvim_win_get_width(s.sidewin)
		if vim.api.nvim_get_current_win() == s.sidewin or width >= math.min(20, s.applied_width) then
			s.manual_width = width
		end
	end
	s.resizing = true
	local ok, err = xpcall(function()
		local width, stacked, layout_err = view.layout(
			vim.o.columns,
			s.manual_width,
			s.auto_width,
			s.rows_cache and s.rows_cache.width or 0,
			layout_constraints()
		)
		if layout_err then
			return
		end
		local focused = vim.api.nvim_get_current_win()
		local left_view, right_view = capture(s.leftwin), capture(s.rightwin)
		local side_view = capture(s.sidewin)
		local bindings = {}
		for _, win in ipairs({ s.leftwin, s.rightwin }) do
			bindings[win] = util.capture_win_options(win, { "scrollbind", "cursorbind" })
			util.set_win_options(win, { scrollbind = false, cursorbind = false })
		end
		local right_focused = focused == s.rightwin
		if stacked ~= s.stacked then
			rail.release(s)
			-- Move the existing windows so their native jump histories survive.
			vim.api.nvim_win_call(s.rightwin, function()
				vim.cmd(stacked and "wincmd J" or "wincmd L")
			end)
			vim.api.nvim_win_call(s.sidewin, function()
				vim.cmd("wincmd H")
			end)
			s.stacked = stacked
			preview_options(s, s.leftwin)
			preview_options(s, s.rightwin)
		end
		compat.win_set_width(s.sidewin, width)
		local absent
		if
			s.mode == "text"
			and s.presence
			and s.preview_result
			and s.preview_result.left_document
			and s.preview_result.right_document
			and not (s.worktree and s.capture_failed_record == s.worktree)
			and s.shown_item
			and not s.shown_item.property_only
			and s.shown_item.kind ~= "dir"
			and s.shown_item.kind_before ~= "dir"
			and config.get().compare.collapse_absent
			and not s.rail_expanded
			and not s.transitioning
			and (not s.router or not s.router.busy())
		then
			if s.presence.left == "absent" and s.presence.right == "present" then
				absent = "left"
			elseif s.presence.right == "absent" and s.presence.left == "present" then
				absent = "right"
			end
		end
		local candidate = absent == "left" and s.leftwin or absent == "right" and s.rightwin
		if candidate == focused and not s.rail then
			absent = nil
		end
		local total = stacked and (vim.fn.getwininfo(s.leftwin)[1].height + vim.fn.getwininfo(s.rightwin)[1].height)
			or (vim.api.nvim_win_get_width(s.leftwin) + vim.api.nvim_win_get_width(s.rightwin))
		local left_size, _, collapsed =
			view.pane_sizes(total, stacked, absent, stacked and vim.o.winminheight or vim.o.winminwidth)
		rail.apply(s, collapsed and candidate, stacked)
		local setter = stacked and compat.win_set_height or compat.win_set_width
		local sized_win = collapsed and candidate or s.leftwin
		local size = collapsed == "right" and total - left_size or left_size
		if (stacked and vim.fn.getwininfo(sized_win)[1].height or vim.api.nvim_win_get_width(sized_win)) ~= size then
			setter(sized_win, size + (stacked and vim.fn.getwininfo(sized_win)[1].winbar or 0))
		end
		set_label(s, s.leftwin, s.left_label, s.left)
		set_label(s, s.rightwin, s.right_label, s.right)
		s.applied_width = vim.api.nvim_win_get_width(s.sidewin)
		restore(s.leftwin, left_view)
		restore(s.rightwin, right_view)
		restore(s.sidewin, side_view)
		for win, values in pairs(bindings) do
			util.set_win_options(win, values)
		end
		if right_focused then
			vim.api.nvim_set_current_win(s.rightwin)
		end
		view.hints(s)
	end, debug.traceback)
	s.resizing = false
	if not ok then
		error(err, 0)
	end
end)
local function message(s, text)
	if not alive(s) then
		return
	end
	local item, saved = selected(s), sidebar_shown(s) and capture(s.sidewin)
	s.message = text
	view.render(s)
	if item and s.row_by_path[item.relpath] and sidebar_shown(s) then
		if saved then
			saved.lnum = s.row_by_path[item.relpath]
		end
		restore(s.sidewin, saved)
	end
end
-- Labels are already escaped for the winbar. A pane can show another buffer,
-- such as a picker preview; Neovim would save the label with that buffer's
-- options, so write it only while the pane shows its own buffer. The routing
-- restore applies the latest label when the pane gets its buffer back.
local function labels(s, left, right)
	s.left_label, s.right_label = display(left):gsub("%%", "%%%%"), display(right):gsub("%%", "%%%%")
	set_label(s, s.leftwin, s.left_label, s.left)
	set_label(s, s.rightwin, s.right_label, s.right)
end
-- Neovim saves a pane's options for the buffer it hides. Leave no Compare state
-- for an ordinary window to inherit when it later shows that real buffer. A
-- pane showing a buffer Compare did not set up, such as a picker preview,
-- keeps that buffer's options.
local function release_pane_buffer(s, win, next_buf)
	if valid(win) then
		local buf = vim.api.nvim_win_get_buf(win)
		if buf ~= next_buf and s.pane_state and s.pane_state[win] == buf then
			s.pane_state[win] = nil
			if s.rail and s.rail.win == win then
				rail.release(s)
			end
			highlighting.release(win)
			if not buffers.is_managed(buf) then
				worktree.reset_pane(win)
				if s.worktree and s.worktree.buf == buf and not s.worktree.retained then
					-- Review views and native jump entries already hold the departure
					-- position. Do not leave it as the native default for a private
					-- real buffer that an explicit picker/:edit may open next.
					vim.api.nvim_win_set_cursor(win, { 1, 0 })
				end
			end
		end
	end
end
-- Whether the pane shows the buffer Compare set it up for.
local function owns_shown(s, win)
	return valid(win) and s.pane_state ~= nil and s.pane_state[win] == vim.api.nvim_win_get_buf(win)
end
-- Switch a pane to one of Compare's slot buffers. A buffer Compare did not set
-- up there, such as a picker preview, keeps its own winbar and bindings; a
-- recognized Compare label identifies inherited pane state to reset. Its diff
-- ends in the pane, as Neovim otherwise keeps a hidden buffer in the tab's diff.
-- Only the pane's own record of that buffer changes.
local function show_slot(s, win, buf)
	if vim.api.nvim_win_get_buf(win) ~= buf and not owns_shown(s, win) then
		if worktree.is_label(vim.api.nvim_win_get_buf(win), util.get_win_option(win, "winbar")) then
			worktree.reset_pane(win)
		elseif util.get_win_option(win, "diff") then
			local keep = util.capture_win_options(win, { "scrollbind", "cursorbind", "winbar" })
			util.diff_off(win)
			util.set_win_options(win, keep)
		end
	end
	util.show_win_buffer(win, buf)
end
local function panes_usable(s, epoch)
	if not alive(s) or sessions[s.tab] ~= s or s.panes_invalid or epoch ~= (s.pane_epoch or 0) then
		return false
	end
	for _, win in ipairs({ s.sidewin, s.leftwin, s.rightwin }) do
		if not valid(win) or vim.api.nvim_win_get_tabpage(win) ~= s.tab then
			return false
		end
	end
	return true
end

local function invalidate_panes(s)
	if s.panes_invalid then
		return
	end
	s.panes_invalid, s.pane_epoch = true, (s.pane_epoch or 0) + 1
	s.preview_generation = (s.preview_generation or 0) + 1
	s.deferred_display = nil
	navigation.cancel(s)
	if s.router then
		s.router.cancel()
	end
	cancel(s, "job")
	cancel(s, "preview_job")
	cancel(s, "worktree_list_job")
	for _, pair in pairs(s.buffer_cache.pairs) do
		pair.reload_generation = (pair.reload_generation or 0) + 1
		cancel(pair, "reload_job")
	end
end

local function pane_request(s, value)
	value.generation, value.preview_generation, value.pane_epoch = s.generation, s.preview_generation, s.pane_epoch or 0
	return value
end

local function editor_window(win)
	return valid(win)
		and not owned(win)
		and vim.api.nvim_win_get_config(win).relative == ""
		and vim.bo[vim.api.nvim_win_get_buf(win)].buftype == ""
end

local function origin_window(s, editing, buf)
	local win = editing and s.origin_edit_win or s.origin_win
	if valid(win) and vim.api.nvim_win_get_tabpage(win) ~= s.tab and (not editing or editor_window(win)) then
		return win
	end
	if s.origin_tab ~= s.tab and vim.api.nvim_tabpage_is_valid(s.origin_tab) then
		for _, candidate in ipairs(vim.api.nvim_tabpage_list_wins(s.origin_tab)) do
			if editor_window(candidate) then
				s.origin_edit_win = candidate
				return candidate
			end
		end
	end
	for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
		if tab ~= s.tab and not sessions[tab] then
			for _, candidate in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
				if editor_window(candidate) then
					s.origin_edit_win = candidate
					return candidate
				end
			end
		end
	end
	vim.cmd("tab split")
	util.editor_window(vim.api.nvim_get_current_win())
	util.show_win_buffer(vim.api.nvim_get_current_win(), buf or vim.api.nvim_create_buf(true, false))
	util.editor_window(vim.api.nvim_get_current_win())
	s.origin_tab = vim.api.nvim_get_current_tabpage()
	s.origin_edit_win = vim.api.nvim_get_current_win()
	return s.origin_edit_win
end
local function target(s)
	return vim.api.nvim_get_current_win() == s.sidewin and selected(s) or s.shown_item
end

-- Edit the reviewed file in a window outside the Compare tab, at the matching
-- position.
local function edit_buffer(s, buf, position)
	local win = origin_window(s, true, buf)
	vim.api.nvim_set_current_win(win)
	local can_hide = vim.bo.bufhidden == "hide" or (vim.bo.bufhidden == "" and vim.o.hidden)
	if vim.wo.winfixbuf or (vim.bo.modified and not can_hide) then
		vim.cmd("rightbelow split")
		s.origin_edit_win = vim.api.nvim_get_current_win()
		util.editor_window(s.origin_edit_win)
	end
	-- Neovim gives a window without its own option record for the buffer the
	-- live pane's options: diff mode, bindings, and the Compare label. Undo only
	-- those. A window that already shows the buffer, a window whose own record
	-- has a diff, and a live diff's window keep their diff.
	local editor = vim.api.nvim_get_current_win()
	local before, copied
	if vim.api.nvim_win_get_buf(editor) ~= buf and not require("lazyvcs.state").for_window(editor) then
		before = util.capture_win_options(editor, { "diff", "scrollbind", "cursorbind" })
		-- Any Compare session's live pane can be the source.
		local panes = {}
		for _, session in pairs(sessions) do
			if alive(session) then
				vim.list_extend(panes, { session.leftwin, session.rightwin })
			end
		end
		copied = worktree.copies_pane(editor, buf, panes)
	end
	if vim.api.nvim_buf_is_loaded(buf) then
		vim.api.nvim_win_set_buf(editor, buf)
	else
		vim.api.nvim_win_call(editor, function()
			vim.cmd({ cmd = "buffer", args = { tostring(buf) } })
		end)
	end
	-- An autocommand may have shown another buffer; its options are its own.
	if valid(editor) and vim.api.nvim_win_get_buf(editor) == buf then
		if before then
			worktree.reset_editor(editor, before, copied)
		end
		worktree.reset_label(editor)
	end
	if not valid(editor) or vim.api.nvim_win_get_buf(editor) ~= buf or not vim.api.nvim_buf_is_loaded(buf) then
		error("File loading was cancelled")
	end
	if type(position) == "function" then
		position = position()
	end
	if position then
		local line = math.min(position[1], vim.api.nvim_buf_line_count(buf))
		local text = vim.api.nvim_buf_get_lines(buf, line - 1, line, false)[1] or ""
		vim.api.nvim_win_set_cursor(0, { line, math.min(position[2], #text) })
	end
end
local function map_position(from, to, position)
	local line, column = position[1], position[2]
	local delta = 0
	for _, hunk in
		ipairs(require("lazyvcs.diff").compute_hunks(from, to, { algorithm = "histogram", result_type = "indices" }))
	do
		if hunk.base_count > 0 and line >= hunk.base_start and line < hunk.base_start + hunk.base_count then
			return { math.max(1, hunk.current_start), 0 }
		end
		local finish = hunk.base_count == 0 and hunk.base_start or hunk.base_start + hunk.base_count - 1
		if line > finish then
			delta = delta + hunk.current_count - hunk.base_count
		end
	end
	return { math.max(1, line + delta), column }
end
local function edit(s)
	local item = target(s)
	if not item then
		return
	end
	local path = s.root .. "/" .. item.relpath
	if not vim.uv.fs_lstat(path) then
		return util.notify("This path is deleted from the working tree", vim.log.levels.INFO)
	end
	local buf = -1
	do
		local resolved = util.canonical_path(path)
		local literal = util.normalize_literal_path(path)
		for _, candidate in ipairs(vim.api.nvim_list_bufs()) do
			local name = util.buf_path(candidate)
			if
				name
				and vim.bo[candidate].buftype == ""
				and (name == literal or (util.is_real_file_buffer(candidate) and util.canonical_path(name) == resolved))
			then
				buf = candidate
				break
			end
		end
	end
	local created = buf < 0
	buf = created and vim.fn.bufadd(path) or buf
	local previous_listed = vim.bo[buf].buflisted
	vim.bo[buf].buflisted = true
	local position, saved_lines = { 1, 0 }, nil
	local win = vim.api.nvim_get_current_win()
	if s.mode == "text" and s.preview_result and (win == s.leftwin or win == s.rightwin) then
		position = vim.api.nvim_win_get_cursor(win)
		if win ~= s.rightwin or vim.api.nvim_win_get_buf(win) ~= buf then
			local saved = s.preview_result.right
			if win == s.leftwin then
				position = map_position(s.preview_result.left, saved, position)
			end
			saved_lines = saved
		end
	end
	local ok, err = pcall(edit_buffer, s, buf, function()
		if saved_lines then
			if vim.api.nvim_buf_get_offset(buf, vim.api.nvim_buf_line_count(buf)) <= common.max_file_bytes then
				position = map_position(saved_lines, vim.api.nvim_buf_get_lines(buf, 0, -1, false), position)
			else
				util.notify("Large editing buffer: review position is clamped to its line count", vim.log.levels.INFO)
			end
		end
		return position
	end)
	if not ok then
		if vim.api.nvim_buf_is_valid(buf) then
			vim.bo[buf].buflisted = previous_listed
			if
				created
				and #vim.fn.win_findbuf(buf) == 0
				and (not vim.api.nvim_buf_is_loaded(buf) or not vim.bo[buf].modified and util.buffer_size(buf) <= 1)
			then
				pcall(vim.api.nvim_buf_delete, buf, { force = true })
			end
		end
		util.notify("Could not edit selected file: " .. tostring(err):gsub("%s+", " "), vim.log.levels.WARN)
	end
end

function M.close(s, return_focus)
	s = s or sessions[vim.api.nvim_get_current_tabpage()]
	if not s or s.closed then
		return
	end
	rail.release(s)
	s.closed = true
	require("lazyvcs.window_controls").unregister(s)
	invalidate_panes(s)
	if s.router then
		s.router.close()
	end
	s.deferred_display = nil
	navigation.cancel(s)
	highlighting.release(s.leftwin)
	highlighting.release(s.rightwin)
	cancel(s, "job")
	cancel(s, "preview_job")
	cancel(s, "worktree_list_job")
	if s.worktree_diff then
		s.worktree_diff:close()
	end
	if s.navigation_diff then
		s.navigation_diff:close()
	end
	sessions[s.tab] = nil
	if s.augroup then
		vim.api.nvim_del_augroup_by_id(s.augroup)
	end
	if valid(s.helpwin) then
		vim.api.nvim_win_close(s.helpwin, true)
	end
	local borrowed = {}
	-- A session loaded from the Compare tab replaces Compare's windows with its
	-- own. That tab belongs to the session now: leave its windows and keep it.
	local replaced = s.session_replaced and vim.api.nvim_tabpage_is_valid(s.tab)
	if replaced then
		for _, win in ipairs(vim.api.nvim_tabpage_list_wins(s.tab)) do
			vim.w[win].lazyvcs_compare = nil
		end
	end
	if vim.api.nvim_tabpage_is_valid(s.tab) and not replaced then
		for _, win in ipairs(vim.api.nvim_tabpage_list_wins(s.tab)) do
			-- Reset only the panes, and only a buffer they hold Compare state for.
			-- Other windows in this tab, and a picker preview in a pane, keep
			-- their own options.
			if win == s.leftwin or win == s.rightwin then
				release_pane_buffer(s, win)
			end
			local buf = vim.api.nvim_win_get_buf(win)
			if not buffers.is_managed(buf) and vim.bo[buf].modified then
				borrowed[buf] = borrowed[buf] or vim.bo[buf].bufhidden
				vim.bo[buf].bufhidden = "hide"
			end
		end
	end
	if vim.api.nvim_tabpage_is_valid(s.tab) and not replaced then
		if #vim.api.nvim_list_tabpages() == 1 then
			vim.api.nvim_set_current_tabpage(s.tab)
			origin_window(s, true)
		end
		if vim.api.nvim_get_current_tabpage() == s.tab then
			vim.cmd("tabclose")
		else
			vim.cmd("tabclose " .. vim.api.nvim_tabpage_get_number(s.tab))
		end
	end
	for buf, hidden in pairs(borrowed) do
		if vim.api.nvim_buf_is_valid(buf) then
			vim.bo[buf].bufhidden = hidden
		end
	end
	worktree.release(s, s.worktree)
	worktree.trim_jumps(s, true)
	s.worktree = nil
	buffers.close(s)
	if vim.api.nvim_buf_is_valid(s.sidebar) then
		vim.api.nvim_buf_delete(s.sidebar, { force = true })
	end
	if return_focus ~= false and not replaced and valid(s.origin_win) then
		vim.api.nvim_set_current_win(s.origin_win)
	end
end
-- Pooled so closed sessions do not leave one key namespace each.
local jump_namespaces = {}

-- File pickers finish setting their search position after BufEnter. Restore the
-- owned window on the next turn, then route only its latest file selection.
local function router(s)
	local restoring = function(callback)
		return protected(callback, "Could not restore comparison: ")
	end
	local slots = function()
		return { [s.sidewin] = s.sidebar, [s.leftwin] = s.left, [s.rightwin] = s.right }
	end
	local function usable()
		return alive(s) and valid(s.sidewin) and valid(s.leftwin) and valid(s.rightwin)
	end
	local function restore_slot(win, saved)
		local request = pane_request(s, { routing_win = win, views = saved })
		local status = require("lazyvcs.compare_display").set_panes(s, request)
		if status == "installed" then
			resize(s)
		end
		return status
	end
	local function resume()
		local deferred = s.deferred_display
		s.deferred_display = nil
		if deferred then
			require("lazyvcs.compare_display").set_panes(s, deferred)
		end
		resize(s)
	end
	local views, pending = nil, {}
	-- Observe native jump keys without replacing user mappings. A picker that
	-- selects the same real buffer must still open it in the original editor.
	local jump_win
	local namespace = table.remove(jump_namespaces)
		or vim.api.nvim_create_namespace("lazyvcs_compare_jumps_" .. s.buffer_id)
	vim.on_key(
		restoring(function(key)
			if (key == "\15" or key == "\9") and vim.fn.mode() == "n" then
				local win = vim.api.nvim_get_current_win()
				if (win == s.leftwin or win == s.rightwin) and slots()[win] == vim.api.nvim_get_current_buf() then
					jump_win = win
					vim.schedule(restoring(function()
						jump_win = nil
					end))
				end
			end
		end),
		namespace
	)
	vim.api.nvim_create_autocmd("BufWinLeave", {
		group = s.augroup,
		callback = restoring(function(args)
			if not usable() or s.resizing or (s.swapping or 0) > 0 then
				return
			end
			local win = vim.api.nvim_get_current_win()
			if not slots()[win] or vim.api.nvim_win_get_buf(win) ~= args.buf then
				return
			end
			if slots()[win] == args.buf then
				navigation.remember(s)
				views = { capture(s.leftwin), capture(s.rightwin), capture(s.sidewin) }
			end
			if util.get_win_option(win, "diff") then
				util.diff_off(win)
			end
		end),
	})
	vim.api.nvim_create_autocmd({ "BufEnter", "WinEnter" }, {
		group = s.augroup,
		callback = restoring(function(args)
			local win, buf = vim.api.nvim_get_current_win(), args.buf
			local owned = slots()[win]
			if not usable() or s.resizing or (s.swapping or 0) > 0 or not owned then
				return
			end
			if buf == owned then
				if pending[win] then
					pending[win] = nil
					-- The slot got its own buffer back from a picker without a routing
					-- restore. Its window record holds the labels from before the picker.
					vim.schedule(restoring(function()
						if usable() then
							if vim.api.nvim_win_get_buf(s.leftwin) == s.left then
								preview_options(s, s.leftwin)
							end
							if vim.api.nvim_win_get_buf(s.rightwin) == s.right then
								preview_options(s, s.rightwin)
							end
							set_label(s, s.leftwin, s.left_label, s.left)
							set_label(s, s.rightwin, s.right_label, s.right)
							view.labels(s)
							resume()
						end
					end))
				end
				return
			end
			local request = pending[win]
			if not request or request.buf ~= buf then
				request = {
					buf = buf,
					views = views,
					generation = s.generation,
					preview_generation = s.preview_generation,
					native_jump = jump_win == win,
				}
				pending[win] = request
			end
			local saved, generation, preview_generation = request.views, request.generation, request.preview_generation
			vim.schedule(restoring(function()
				if pending[win] ~= request then
					return
				end
				if not usable() or not vim.api.nvim_win_is_valid(win) or vim.api.nvim_win_get_buf(win) ~= buf then
					pending[win] = nil
					resume()
					return
				end
				if s.worktree and (s.worktree.unloading or s.worktree.deleted) then
					pending[win] = nil
					return
				end
				local expected = slots()[win]
				if
					expected and (not vim.api.nvim_buf_is_valid(expected) or not vim.api.nvim_buf_is_loaded(expected))
				then
					pending[win] = nil
					M.close(s, false)
					resume()
					return
				end
				local focused = vim.api.nvim_get_current_win() == win
				-- Do not fight a picker using an unfocused owned window as its preview.
				if not focused and vim.api.nvim_get_current_tabpage() == s.tab then
					return
				end
				pending[win] = nil
				local position = vim.api.nvim_win_get_cursor(win)
				local resource = buffers.resource(buf)
				local ok, err = pcall(function()
					-- A picker may select an existing unsaved buffer with 'nohidden'.
					-- Keep it loaded while restoring the preview, without discarding it.
					local hidden = vim.bo[buf].bufhidden
					vim.bo[buf].bufhidden = "hide"
					local current = generation == s.generation and preview_generation == s.preview_generation
					local restored, status = pcall(restore_slot, win, current and saved or nil)
					if vim.api.nvim_buf_is_valid(buf) then
						vim.bo[buf].bufhidden = hidden
					end
					if not restored then
						error(status)
					end
					if status ~= "installed" or not focused then
						return
					end
					if
						s.worktree
						and buf == s.worktree.buf
						and buf == s.right
						and win ~= s.rightwin
						and vim.api.nvim_win_is_valid(s.rightwin)
					then
						vim.api.nvim_set_current_win(s.rightwin)
						vim.cmd("normal! m'")
						local line = math.min(position[1], vim.api.nvim_buf_line_count(buf))
						local text = vim.api.nvim_buf_get_lines(buf, line - 1, line, false)[1] or ""
						vim.api.nvim_win_set_cursor(s.rightwin, { line, math.min(position[2], #text) })
						vim.cmd("normal! zv")
						return
					end
					if buffers.is_presentation(buf) or buf == s.left or buf == s.right then
						return
					end
					if resource and resource.session and not resource.session.closed then
						local owner = resource.session
						if alive(owner) then
							if owner ~= s then
								vim.api.nvim_set_current_tabpage(owner.tab)
								vim.api.nvim_set_current_win(
									resource.side == "base" and owner.leftwin or owner.rightwin
								)
							end
							owner.select_snapshot(resource, position)
						end
						return
					end
					if request.native_jump then
						local name = util.buf_path(buf)
						local path = name and s.root and util.relative_literal_path(s.root, name)
						if path and s.rows_cache and s.rows_cache.by_path[path] then
							return s.select_snapshot({ pair = { path = path }, side = "saved" }, position)
						end
					end
					edit_buffer(s, buf, position)
				end)
				resume()
				if not ok then
					util.notify(
						"Could not open selected file: " .. tostring(err):gsub("[\r\n]+", " "),
						vim.log.levels.ERROR
					)
				end
			end))
		end),
	})
	return {
		busy = function()
			for win, buf in pairs(slots()) do
				local current = vim.api.nvim_win_get_buf(win)
				if (pending[win] and current == pending[win].buf) or current ~= buf then
					return true
				end
			end
			return false
		end,
		cancel = function()
			pending, views, jump_win = {}, nil, nil
		end,
		close = function()
			pending, views, jump_win = {}, nil, nil
			if namespace then
				vim.on_key(nil, namespace)
				jump_namespaces[#jump_namespaces + 1] = namespace
				namespace = nil
			end
		end,
	}
end

M.sessions = sessions
M.protected, M.schedule, M.autocmd = protected, schedule, autocmd
M.valid, M.alive, M.cancel = valid, alive, cancel
M.sidebar_shown, M.is_shown, M.selected, M.target = sidebar_shown, is_shown, selected, target
M.capture, M.restore, M.bind = capture, restore, bind
M.preview_options, M.sidebar_options, M.layout_constraints = preview_options, sidebar_options, layout_constraints
M.set_label, M.resize, M.message, M.labels = set_label, resize, message, labels
M.release_pane_buffer, M.owns_shown, M.show_slot = release_pane_buffer, owns_shown, show_slot
M.panes_usable, M.invalidate_panes, M.pane_request = panes_usable, invalidate_panes, pane_request
M.origin_window, M.edit, M.router = origin_window, edit, router
return M
