-- Sidebar states, one per tab page, and the window, buffer, and callback guards
-- the sidebar modules share.
local util = require("lazyvcs.util")

local M = {}

M.states = {}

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

M.tabid = tabid
M.valid_win = valid_win
M.valid_buf = valid_buf
M.owns_window = owns_window
M.restore_window = restore_window
M.safely = safely
M.schedule = schedule

return M
