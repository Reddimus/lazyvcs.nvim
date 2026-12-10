-- The Compare help window: keys from the action catalog and the user's
-- keymaps, in a float that closes when left.
local util = require("lazyvcs.util")
local compat = require("lazyvcs.compat")
local config = require("lazyvcs.config")
local view = require("lazyvcs.compare_view")
local catalog = require("lazyvcs.compare_actions")
local panes = require("lazyvcs.compare_panes")
local write = view.write
local M = {}
local valid, schedule, autocmd = panes.valid, panes.schedule, panes.autocmd

-- Open help, or close it when it is already open.
function M.toggle(s)
	if valid(s.helpwin) then
		vim.api.nvim_win_close(s.helpwin, true)
		return
	end
	local opts = config.get()
	local catalog_by_name = {}
	local lines = { "Comparison help", "", "File list:" }
	for _, action in ipairs(catalog) do
		catalog_by_name[action.name] = action
		if action.key then
			lines[#lines + 1] = "  " .. action.key .. ": " .. action.description
		end
	end
	local nav_lines = {}
	if opts.session_keymaps then
		for _, mapping in ipairs({
			{ opts.keymaps.next_hunk, "next hunk; wraps within this file" },
			{ opts.keymaps.prev_hunk, "previous hunk; wraps within this file" },
			{ opts.keymaps.next_file, "next file; wraps and restores your position" },
			{ opts.keymaps.prev_file, "previous file; wraps and restores your position" },
		}) do
			if mapping[1] then
				nav_lines[#nav_lines + 1] = "  " .. mapping[1] .. ": " .. mapping[2]
			end
		end
	end
	if #nav_lines > 0 then
		lines[#lines + 1] = ""
		lines[#lines + 1] = "Navigation:"
		vim.list_extend(lines, nav_lines)
	end
	lines[#lines + 1] = ""
	lines[#lines + 1] = "Text panes:"
	lines[#lines + 1] = s.worktree and "  Right pane edits the real file (:write saves; edits survive closing)."
		or s.editable and "  Current preview is read-only; tracked worktree files open editable on the right."
		or "  Read-only comparison: both panes are read-only snapshots; save buffers and refresh."
	lines[#lines + 1] = "  File search opens your editing buffer; the list selects a review."
	if opts.session_keymaps then
		for _, name in ipairs({ "files", "edit", "help" }) do
			local key = opts.compare.keymaps[name]
			local action = catalog_by_name[name]
			if key then
				lines[#lines + 1] = "  " .. key .. ": " .. (action and action.description or name)
			end
		end
	end
	lines[#lines + 1] = ""
	lines[#lines + 1] = "Commands: :LazyVCS compare metadata / width / base / refresh"
	lines[#lines + 1] = "          / next / prev / edit / files / help / close"
	local max_width = 76
	for _, line in ipairs(lines) do
		max_width = math.max(max_width, vim.fn.strdisplaywidth(line) + 2)
	end
	local width = math.max(1, math.min(max_width, vim.o.columns - 4))
	local wrapped_lines = 0
	for _, line in ipairs(lines) do
		wrapped_lines = wrapped_lines + math.max(1, math.ceil(vim.fn.strdisplaywidth(line) / width))
	end
	local buf = vim.api.nvim_create_buf(false, true)
	vim.bo[buf].bufhidden = "wipe"
	write(buf, lines)
	s.helpwin = vim.api.nvim_open_win(buf, true, {
		relative = "editor",
		style = "minimal",
		border = "rounded",
		row = 1,
		col = 1,
		width = width,
		height = math.max(1, math.min(wrapped_lines, vim.o.lines - 5)),
	})
	util.unbind_window(s.helpwin)
	util.set_win_option(s.helpwin, "foldenable", false)
	vim.w[s.helpwin].lazyvcs_compare = true
	for _, key in ipairs({ "q", "?", "<Esc>" }) do
		compat.keymap_set("n", key, function()
			if valid(s.helpwin) then
				vim.api.nvim_win_close(s.helpwin, true)
			end
		end, { buffer = buf, silent = true, nowait = true })
	end
	local helpwin = s.helpwin
	autocmd("WinLeave", {
		buffer = buf,
		once = true,
		callback = function()
			schedule(function()
				if valid(helpwin) then
					vim.api.nvim_win_close(helpwin, true)
				end
			end)
		end,
	})
end

return M
