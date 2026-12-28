-- Git and SVN executables: a PATH-keyed availability cache and the default
-- deadline for the backends' asynchronous commands.
local util = require("lazyvcs.util")
local Task = require("lazyvcs.backends.task")
local M = {}

M.TIMEOUT_MS = 30000

-- A command can become available without a PATH change. Limit repeated
-- searches while it is missing, but retry on an explicit repository refresh.
local MISSING_TTL_MS = 5000
local builtin_executable
local cache = {}
local in_flight = {}
local generation = 0

local function is_builtin_executable()
	local fn = vim.fn.executable
	if builtin_executable ~= nil then
		return fn == builtin_executable
	end
	if type(debug) == "table" and type(debug.getinfo) == "function" and type(fn) == "function" then
		local mt = getmetatable(vim.fn)
		local index_fn = type(mt) == "table" and mt.__index or nil
		if type(index_fn) == "function" then
			local fn_info = debug.getinfo(fn, "S")
			local mt_info = debug.getinfo(index_fn, "S")
			if fn_info and mt_info and fn_info.source == mt_info.source then
				builtin_executable = fn
				return true
			end
		end
	end
	return false
end

function M.invalidate()
	generation = generation + 1
	cache = {}
	in_flight = {}
end

local function is_absolute_path(dir, is_win)
	if is_win then
		return dir:match("^%a:[/\\]") ~= nil or dir:match("^[/\\][/\\]") ~= nil
	end
	return dir:sub(1, 1) == "/"
end

local function path_has_relative(path_env, is_win)
	if not path_env or path_env == "" then
		return false
	end
	local sep = is_win and ";" or ":"
	for _, raw in ipairs(vim.split(path_env, sep, { plain = true })) do
		local dir = is_win and vim.trim(raw):gsub('^"(.*)"$', "%1") or raw
		if dir == "" then
			if not is_win then
				return true
			end
		elseif not is_absolute_path(dir, is_win) then
			return true
		end
	end
	return false
end

local function cache_cwd(path_env, is_win)
	if path_has_relative(path_env, is_win) then
		return vim.uv.cwd()
	end
	return nil
end

function M.env_key()
	local path_env = vim.env.PATH
	return {
		path = path_env,
		pathext = vim.env.PATHEXT,
		cwd = cache_cwd(path_env, vim.fn.has("win32") == 1),
	}
end

function M.same_env(saved)
	if not saved then
		return false
	end
	local path_env = vim.env.PATH
	return saved.path == path_env
		and saved.pathext == vim.env.PATHEXT
		and saved.cwd == cache_cwd(path_env, vim.fn.has("win32") == 1)
end

local function join_path(base, tail, is_win)
	if is_win then
		base = base:gsub("\\", "/")
		tail = tail:gsub("\\", "/")
	end
	if base == "/" then
		return "/" .. tail
	end
	if is_win and base:match("^%a:$") then
		return base .. tail
	end
	if is_win and base:match("^%a:/+$") then
		return base:sub(1, 3) .. tail
	end
	return base:gsub("/+$", "") .. "/" .. tail
end

---Return nil when a fresh search is needed. Never search PATH on a cache read.
---@param name string
---@param preliminary? boolean Accept misses from before checking for a working copy.
---@return boolean?
function M.cached(name, preliminary)
	local entry = cache[name]
	local path_env = vim.env.PATH
	if
		entry
		and entry.path == path_env
		and entry.pathext == vim.env.PATHEXT
		and entry.cwd == cache_cwd(path_env, vim.fn.has("win32") == 1)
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
		local before_hr = vim.uv.hrtime()
		local path_env = vim.env.PATH
		present = vim.fn.executable(name) == 1
		local checked = present and before_hr or vim.uv.hrtime()
		cache[name] = {
			path = path_env,
			pathext = vim.env.PATHEXT,
			cwd = cache_cwd(path_env, vim.fn.has("win32") == 1),
			present = present,
			at = at,
			checked = checked,
			preliminary = preliminary,
		}
	end
	return present
end

local function build_search(name, path_env, pathext_env, cwd, is_win)
	if not path_env or path_env == "" then
		return {}, {}
	end
	local sep = is_win and ";" or ":"
	local exts = {}
	if is_win then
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
	local entries, seen_dir = {}, {}
	for _, raw in ipairs(vim.split(path_env, sep, { plain = true })) do
		local dir = is_win and vim.trim(raw):gsub('^"(.*)"$', "%1") or raw
		if (dir ~= "" or not is_win) and not dir:find("%z") then
			local resolved
			if dir == "" then
				resolved = cwd or "."
			elseif is_absolute_path(dir, is_win) then
				resolved = is_win and dir:gsub("\\", "/") or dir
			elseif is_win and dir:match("^%a:") then
				local norm = dir:gsub("\\", "/")
				local drive = norm:sub(1, 2):lower()
				local cwd_norm = cwd and cwd:gsub("\\", "/") or nil
				if cwd_norm and cwd_norm:sub(1, 2):lower() == drive then
					local rest = norm:sub(3)
					resolved = rest == "" and cwd_norm or join_path(cwd_norm, rest, true)
				else
					resolved = norm
				end
			elseif is_win and dir:match("^[/\\]") then
				local norm = dir:gsub("\\", "/")
				local cwd_norm = cwd and cwd:gsub("\\", "/") or nil
				local root = cwd_norm and (cwd_norm:match("^(%a:)") or cwd_norm:match("^(//[^/]+/[^/]+)"))
				resolved = root and (root .. norm) or norm
			else
				resolved = cwd and join_path(cwd, dir, is_win) or (is_win and dir:gsub("\\", "/") or dir)
			end
			local key = is_win and resolved:lower() or resolved
			if not seen_dir[key] then
				seen_dir[key] = true
				entries[#entries + 1] = {
					dir = resolved,
					base = join_path(resolved, name, is_win),
				}
			end
		end
	end
	return entries, exts
end

-- Chain libuv filesystem calls directly off libuv callbacks so searching a long
-- PATH (especially Windows PATH x PATHEXT) does not bounce every candidate
-- through vim.schedule, while finishing once on the main loop.
local function probe_path_async(owner, entries, exts, is_win)
	local active, pending = true, nil
	owner:on_cancel(function()
		active = false
		if pending then
			pcall(vim.uv.cancel, pending)
			pending = nil
		end
	end)
	local function finish(present, err, observed_hr)
		if not active then
			return
		end
		active = false
		pending = nil
		vim.schedule(util.safe_callback(function()
			owner:finish(present, err, observed_hr)
		end))
	end
	local uv = vim.uv
	local started_hr = uv.hrtime()
	local count = #entries
	if count == 0 or (is_win and #exts == 0) then
		return finish(false, nil, started_hr)
	end
	local dir_idx, ext_idx = 1, 1
	local phase = (is_win and #exts > 1) and "dir" or "file"
	local match_hr = started_hr
	local step
	step = function()
		while active do
			if dir_idx > count then
				return finish(false, nil, started_hr)
			end
			local entry = entries[dir_idx]
			local target = phase == "dir" and entry.dir or (is_win and (entry.base .. exts[ext_idx]) or entry.base)
			local sync_done, sync_err, sync_res = false, nil, nil
			local function handle(err, res)
				if phase == "dir" then
					if not res then
						if type(err) == "string" and (err:match("^ENOENT") or err:match("^ENOTDIR")) then
							dir_idx, ext_idx = dir_idx + 1, 1
						else
							phase, ext_idx = "file", 1
						end
					elseif res.type == "directory" then
						phase, ext_idx = "file", 1
					else
						dir_idx, ext_idx = dir_idx + 1, 1
					end
				elseif phase == "file" then
					if res and res.type == "file" then
						if is_win then
							return finish(true, nil, match_hr)
						end
						phase = "access"
					elseif is_win and ext_idx < #exts then
						ext_idx = ext_idx + 1
					else
						dir_idx, ext_idx = dir_idx + 1, 1
						phase = (is_win and #exts > 1) and "dir" or "file"
					end
				else
					if res == true then
						return finish(true, nil, match_hr)
					end
					dir_idx = dir_idx + 1
					phase = "file"
				end
			end
			local in_call = true
			local function cb(err, res)
				pending = nil
				if not active then
					return
				end
				if in_call then
					sync_done, sync_err, sync_res = true, err, res
					return
				end
				local ok, cb_err = pcall(function()
					handle(err, res)
					if active then
						step()
					end
				end)
				if not ok then
					finish(nil, tostring(cb_err))
				end
			end
			local ok, req, start_err
			if phase == "access" then
				ok, req, start_err = pcall(uv.fs_access, target, "X", cb)
			else
				if phase == "file" then
					match_hr = uv.hrtime()
				end
				ok, req, start_err = pcall(uv.fs_stat, target, cb)
			end
			in_call = false
			if not ok or start_err then
				return finish(nil, start_err or tostring(req))
			end
			if sync_done then
				handle(sync_err, sync_res)
			else
				pending = req
				if not active and pending then
					pcall(uv.cancel, pending)
					pending = nil
				end
				return
			end
		end
	end
	step()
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
	if not is_builtin_executable() then
		return done(M.available(name, preliminary))
	end
	local is_win = vim.fn.has("win32") == 1
	local path_env, pathext_env = vim.env.PATH, vim.env.PATHEXT
	local cwd = cache_cwd(path_env, is_win)
	local shared = in_flight[name]
	local start_probe = false
	local entries, exts
	if
		not shared
		or shared.generation ~= generation
		or shared.path ~= path_env
		or shared.pathext ~= pathext_env
		or shared.cwd ~= cwd
	then
		local gen = generation
		local at = M.cached(name, true) == false and cache[name].at or nil
		shared = {
			generation = gen,
			path = path_env,
			pathext = pathext_env,
			cwd = cwd,
			preliminary = preliminary == true,
			listeners = {},
		}
		shared.owner = Task.new(function(present, err, observed_hr)
			local current_slot = in_flight[name] == shared
			if current_slot then
				in_flight[name] = nil
			end
			local delivered = present
			if
				present ~= nil
				and current_slot
				and gen == generation
				and vim.env.PATH == path_env
				and vim.env.PATHEXT == pathext_env
				and (cwd == nil or vim.uv.cwd() == cwd)
			then
				local existing = cache[name]
				local same_env = existing
					and existing.path == path_env
					and existing.pathext == pathext_env
					and existing.cwd == cwd
				if same_env and existing.checked and observed_hr and existing.checked >= observed_hr then
					if not shared.preliminary then
						existing.preliminary = false
					end
					delivered = existing.present
				else
					local miss_at = at
					local now = vim.uv.now()
					if
						not present
						and same_env
						and existing.present == false
						and existing.at
						and now - existing.at < MISSING_TTL_MS
					then
						miss_at = miss_at and math.min(miss_at, existing.at) or existing.at
					end
					cache[name] = {
						path = path_env,
						pathext = pathext_env,
						cwd = cwd,
						present = present,
						at = miss_at or now,
						checked = observed_hr or vim.uv.hrtime(),
						preliminary = shared.preliminary,
					}
				end
			end
			local listeners = shared.listeners
			shared.listeners = {}
			for wait, listener in pairs(listeners) do
				if wait:is_active() then
					wait:finish()
					if listener.task:is_active() then
						local ok, cb_err = pcall(listener.done, delivered, err)
						if not ok then
							util.notify("Executable lookup callback failed: " .. tostring(cb_err), vim.log.levels.ERROR)
						end
					end
				end
			end
		end)
		in_flight[name] = shared
		entries, exts = build_search(name, path_env, pathext_env, cwd, is_win)
		start_probe = true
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
	if start_probe then
		probe_path_async(shared.owner, entries, exts, is_win)
	end
end

---Run `fn(remaining_timeout_ms)` once `name` is confirmed available, or finish
---`task` with an error. Subtracts elapsed PATH search time from `timeout_ms`.
---@param task table
---@param name string
---@param fn fun(remaining?: number)
---@param timeout_ms? number
function M.with_available(task, name, fn, timeout_ms)
	local cached = M.cached(name)
	if cached == true then
		return fn(timeout_ms)
	end
	if cached == false then
		return task:finish_later(nil, name .. " executable not found")
	end
	if not is_builtin_executable() then
		if M.available(name) then
			return fn(timeout_ms)
		end
		return task:finish_later(nil, name .. " executable not found")
	end
	local started = timeout_ms and timeout_ms > 0 and vim.uv.now() or nil
	local lookup = task:add(Task.new(task:guard(function(present, err)
		if present == nil then
			return task:finish(nil, err or (name .. " executable check timed out"))
		end
		if not present then
			return task:finish(nil, name .. " executable not found")
		end
		local remaining = timeout_ms
		if started then
			remaining = timeout_ms - (vim.uv.now() - started)
			if remaining <= 0 then
				return task:finish(nil, name .. " executable check timed out")
			end
			remaining = math.ceil(remaining)
		end
		fn(remaining)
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
