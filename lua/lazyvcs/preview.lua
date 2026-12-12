local util = require("lazyvcs.util")
local compat = require("lazyvcs.compat")

return function(title, lines, filetype, footer)
	local width = math.min(math.max(60, math.floor(vim.o.columns * 0.7)), vim.o.columns - 4)
	local height = math.min(math.max(4, #lines), vim.o.lines - 6)
	if width < 1 or height < 1 then
		return util.notify("Editor is too small for a " .. title:lower() .. " preview", vim.log.levels.INFO)
	end
	local buf, win
	local function shows_preview(target)
		return util.win_is_valid(target) and vim.api.nvim_win_get_buf(target) == buf
	end
	local function close_preview(target)
		if shows_preview(target) then
			vim.api.nvim_win_close(target, false)
		end
	end
	local ok, err = pcall(function()
		buf = vim.api.nvim_create_buf(false, true)
		vim.bo[buf].buftype = "nofile"
		vim.bo[buf].bufhidden = "wipe"
		vim.bo[buf].swapfile = false
		vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
		if filetype then
			vim.bo[buf].filetype = filetype
		end
		vim.bo[buf].modifiable = false
		vim.bo[buf].readonly = true
		win = vim.api.nvim_open_win(buf, true, {
			relative = "editor",
			width = width,
			height = height,
			row = math.max(1, math.floor((vim.o.lines - height) / 2)),
			col = math.max(1, math.floor((vim.o.columns - width) / 2)),
			style = "minimal",
			border = "rounded",
			title = " LazyVCS " .. title .. " ",
			footer = footer or " q / Esc close ",
			footer_pos = "right",
		})
		assert(shows_preview(win), "Preview window was redirected")
		util.unbind_window(win)
		util.set_win_option(win, "foldenable", false)
		local dismiss = util.safe_callback(function()
			close_preview(vim.api.nvim_get_current_win())
		end)
		compat.keymap_set("n", "q", dismiss, { buffer = buf, silent = true, nowait = true })
		compat.keymap_set("n", "<Esc>", dismiss, { buffer = buf, silent = true, nowait = true })
	end)
	if not ok then
		pcall(close_preview, win)
		if util.buf_is_valid(buf) and #vim.fn.win_findbuf(buf) == 0 then
			pcall(vim.api.nvim_buf_delete, buf, {})
		end
		return util.notify("Unable to open " .. title:lower() .. " preview: " .. tostring(err), vim.log.levels.WARN)
	end
	return buf, win
end
