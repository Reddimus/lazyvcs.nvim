-- Git and SVN executables: a PATH-keyed availability cache and the default
-- deadline for the backends' asynchronous commands.
local M = {}

M.TIMEOUT_MS = 30000

-- A command can become available without a PATH change. Limit repeated
-- searches while it is missing, but retry on an explicit repository refresh.
local MISSING_TTL_MS = 5000
local cache = {}

function M.invalidate()
	cache = {}
end

---Return nil when a fresh search is needed. Never search PATH on a cache read.
---@param name string
---@return boolean?
function M.cached(name)
	local entry = cache[name]
	if
		entry
		and entry.path == vim.env.PATH
		and entry.pathext == vim.env.PATHEXT
		and (entry.present or vim.uv.now() - entry.at < MISSING_TTL_MS)
	then
		return entry.present
	end
end

---@param name string
---@return boolean
function M.available(name)
	local present = M.cached(name)
	if present == nil then
		present = vim.fn.executable(name) == 1
		cache[name] = { path = vim.env.PATH, pathext = vim.env.PATHEXT, present = present, at = vim.uv.now() }
	end
	return present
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
	task:finish_later(nil, name .. " executable not found")
	return true
end

return M
