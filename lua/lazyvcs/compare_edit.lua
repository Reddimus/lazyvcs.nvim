-- Opens the reviewed file for editing in a window outside the Compare tab, at
-- the matching position.
local common = require("lazyvcs.backends.comparison")
local util = require("lazyvcs.util")
local worktree = require("lazyvcs.compare_worktree")
local panes = require("lazyvcs.compare_panes")
local M = {}
local sessions, valid, alive, target, origin_window =
	panes.sessions, panes.valid, panes.alive, panes.target, panes.origin_window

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
function M.edit(s)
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

M.edit_buffer = edit_buffer
return M
