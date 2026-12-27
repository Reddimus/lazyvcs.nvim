-- Git and SVN executables: a PATH-keyed availability cache and the default
-- deadline for the backends' asynchronous commands.
local util = require("lazyvcs.util")
local Task = require("lazyvcs.backends.task")
local M = {}

M.TIMEOUT_MS = 30000

-- A command can become available without a PATH change. Limit repeated
-- searches while it is missing, but retry on an explicit repository refresh.
local MISSING_TTL_MS = 5000
local builtin_executable = vim.fn.executable
local cache = {}
local in_flight = {}

function M.invalidate()
	cache = {}
	for _, shared in pairs(in_flight) do
		shared.stale = true
	end
	in_flight = {}
end

---Return nil when a fresh search is needed. Never search PATH on a cache read.
---@param name string
---@param preliminary? boolean Accept misses from before checking for a working copy.
---@return boolean?
function M.cached(name, preliminary)
	local entry = cache[name]
	if
		entry
		and entry.path == vim.env.PATH
		and entry.pathext == vim.env.PATHEXT
		and (entry.present or ((preliminary or not entry.preliminary) and vim.uv.now() - entry.at < MISSING_TTL_MS))
	then
		return entry.present
	end
end

---@param name string
---@param preliminary? boolean Check for the command before scanning SVN directories.
---@return boolean
function M.available(name, preliminary)
	local present = M.cached(name, preliminary)
	if present == nil then
		-- Once a working copy is found, confirm an earlier miss without
		-- extending its retry time if the command is still unavailable.
		local at = M.cached(name, true) == false and cache[name].at or vim.uv.now()
		present = vim.fn.executable(name) == 1
		cache[name] =
			{ path = vim.env.PATH, pathext = vim.env.PATHEXT, present = present, at = at, preliminary = preliminary }
	end
	return present
end

local function fs_executable(path, cb)
	return vim.uv.fs_access(path, "X", cb)
end

local function search_candidates(name, path_env, pathext_env, cwd, is_win)
	if not path_env or path_env == "" then
		return {}
	end
	local sep = is_win and ";" or ":"
	local exts
	if is_win then
		exts = {}
		local seen_ext = {}
		for ext in (pathext_env and pathext_env ~= "" and pathext_env or ".COM;.EXE;.BAT;.CMD"):gmatch("[^;]+") do
			ext = vim.trim(ext)
			if ext:sub(1, 1) == "." and not ext:find("%z") then
				local key = ext:lower()
				if not seen_ext[key] then
					seen_ext[key] = true
					exts[#exts + 1] = key
				end
			end
		end
	end
	local candidates, seen_dir = {}, {}
	for _, raw in ipairs(vim.split(path_env, sep, { plain = true })) do
		local dir = raw
		if is_win then
			dir = vim.trim(dir):gsub('^"(.*)"$', "%1")
		end
		if (dir ~= "" or not is_win) and not dir:find("%z") then
			local resolved = dir == "" and (cwd or ".") or dir
			if is_win then
				resolved = resolved:gsub("\\", "/")
			end
			local key = is_win and resolved:lower() or resolved
			if not seen_dir[key] then
				seen_dir[key] = true
				local base
				if resolved == "/" then
					base = "/" .. name
				elseif is_win and resolved:match("^%a:/+$") then
					base = resolved:sub(1, 3) .. name
				else
					base = resolved:gsub("/+$", "") .. "/" .. name
				end
				if is_win then
					for _, ext in ipairs(exts) do
						candidates[#candidates + 1] = base .. ext
					end
				else
					candidates[#candidates + 1] = base
				end
			end
		end
	end
	return candidates
end

---Check whether `name` is executable without blocking the editor on slow PATH
---entries. Coalesces concurrent searches and cancels when all listeners leave.
---@param task table
---@param name string
---@param done fun(present: boolean|nil, err?: string)
---@param preliminary? boolean
function M.check_async(task, name, done, preliminary)
	if not task:is_active() then
		return
	end
	local cached = M.cached(name, preliminary)
	if cached ~= nil then
		return done(cached)
	end
	if vim.fn.executable ~= builtin_executable then
		return done(M.available(name, preliminary))
	end
	local path_env, pathext_env = vim.env.PATH, vim.env.PATHEXT
	local shared = in_flight[name]
	if not shared or shared.stale or shared.path ~= path_env or shared.pathext ~= pathext_env then
		local is_win = vim.fn.has("win32") == 1
		local cwd = not is_win and vim.uv.cwd() or nil
		local at = M.cached(name, true) == false and cache[name].at or nil
		shared = {
			path = path_env,
			pathext = pathext_env,
			preliminary = preliminary == true,
			listeners = {},
		}
		shared.owner = Task.new(function(present, err)
			if in_flight[name] == shared then
				in_flight[name] = nil
			end
			if present ~= nil and not shared.stale and vim.env.PATH == path_env and vim.env.PATHEXT == pathext_env then
				cache[name] = {
					path = path_env,
					pathext = pathext_env,
					present = present,
					at = at or vim.uv.now(),
					preliminary = shared.preliminary,
				}
			end
			local listeners = shared.listeners
			shared.listeners = {}
			for wait, listener in pairs(listeners) do
				if wait:is_active() then
					wait:finish()
					if listener.task:is_active() then
						local ok, cb_err = pcall(listener.done, present, err)
						if not ok then
							util.notify("Executable lookup callback failed: " .. tostring(cb_err), vim.log.levels.ERROR)
						end
					end
				end
			end
		end)
		in_flight[name] = shared
		local candidates = search_candidates(name, path_env, pathext_env, cwd, is_win)
		util.walk_async(shared.owner, function(read)
			for _, candidate in ipairs(candidates) do
				local stat = read(vim.uv.fs_stat, candidate)
				if stat and stat.type == "file" then
					if is_win or read(fs_executable, candidate) == true then
						return true
					end
				end
			end
			return false
		end, function(present)
			shared.owner:finish(present)
		end)
	else
		shared.preliminary = shared.preliminary and (preliminary == true)
	end
	local wait = task:add(Task.new())
	shared.listeners[wait] = { task = task, done = done }
	wait:on_cancel(function()
		shared.listeners[wait] = nil
		if next(shared.listeners) == nil then
			if in_flight[name] == shared then
				in_flight[name] = nil
			end
			shared.owner:kill()
		end
	end)
end

---Run `fn()` once `name` is confirmed available, or finish `task` with an error.
---@param task table
---@param name string
---@param fn fun()
---@param timeout_ms? number
function M.with_available(task, name, fn, timeout_ms)
	local cached = M.cached(name)
	if cached == true then
		return fn()
	end
	if cached == false then
		return task:finish_later(nil, name .. " executable not found")
	end
	if vim.fn.executable ~= builtin_executable then
		if M.available(name) then
			return fn()
		end
		return task:finish_later(nil, name .. " executable not found")
	end
	local lookup = task:add(Task.new(task:guard(function(present, err)
		if present == nil then
			return task:finish(nil, err or (name .. " executable check timed out"))
		end
		if not present then
			return task:finish(nil, name .. " executable not found")
		end
		fn()
	end)))
	if timeout_ms and timeout_ms > 0 then
		lookup:set_deadline(math.min(math.ceil(timeout_ms), 2147483646), name .. " executable check timed out")
	end
	M.check_async(lookup, name, function(present, err)
		lookup:finish(present, err)
	end)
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
