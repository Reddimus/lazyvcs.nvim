-- Git and SVN executables: a PATH-keyed availability cache and the default
-- deadline for the backends' asynchronous commands.
local util = require("lazyvcs.util")
local M = {}

M.TIMEOUT_MS = 30000

-- Recheck after PATH changes, including Homebrew fixes in GUI-launched Neovim.
-- Names are cached separately: a missing SVN must not break Git.
local cache = {}

---@param name string
---@return boolean
function M.available(name)
	local path = vim.env.PATH or ""
	local entry = cache[name]
	if not entry or entry.path ~= path then
		entry = { path = path, present = vim.fn.executable(name) == 1 }
		cache[name] = entry
	end
	return entry.present
end

---Fail `task` on the next tick when `name` is missing, so callers still get
---their callback asynchronously.
---@param task table
---@param name string
---@return boolean missing
function M.missing(task, name)
	if M.available(name) then
		return false
	end
	vim.schedule(util.safe_callback(function()
		task:finish(nil, name .. " executable not found")
	end))
	return true
end

return M
