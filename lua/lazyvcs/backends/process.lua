local util = require("lazyvcs.util")
local jobs = require("lazyvcs.source_control.jobs")
local Task = require("lazyvcs.backends.task")
local executable = require("lazyvcs.backends.executable")
local M = {}

function M.root_output(stdout, read)
	if stdout:sub(-1) ~= "\n" then
		return nil, "Repository root output has no record terminator"
	end
	local root = stdout:sub(1, -2)
	if vim.fn.has("win32") == 1 and root:sub(-1) == "\r" then
		root = root:sub(1, -2)
	end
	if root == "" then
		return nil, "Repository returned an empty root"
	end
	if read then
		local resolved = read(vim.uv.fs_realpath, root)
		return resolved and util.normalize_literal_path(resolved)
	end
	return util.canonical_path(root)
end

function M.root(args, opts, callback)
	local root = opts.root
	opts = vim.tbl_extend("force", {}, opts)
	opts.root = nil
	if not root then
		local probe_opts = vim.tbl_extend("force", opts, { probe = true })
		return M.bytes(args, probe_opts, function(bytes, err, raw)
			if not bytes then
				return callback(nil, err, raw)
			end
			local decoded, decode_err = M.root_output(bytes)
			callback(decoded, decode_err, raw)
		end)
	end
	local task = Task.new(callback)
	vim.uv.fs_stat(root, function(err, stat)
		vim.schedule(util.safe_callback(task:guard(function()
			if not stat then
				local missing = err and (err:match("^ENOENT:") or err:match("^ENOTDIR:"))
				return task:finish(nil, err, missing and { code = "stale_root" } or nil)
			end
			task:finish(root)
		end)))
	end)
	return task
end

function M.probe_directory(task, path, opts, probe)
	if opts.root then
		vim.schedule(util.safe_callback(function()
			probe(opts.root)
		end))
	else
		task:add(util.existing_directory_async(path, probe))
	end
	return task
end

function M.root_probe(name, discover, empty_error)
	return function(path, on_done, opts)
		local task = Task.new(on_done)
		local timeout_ms = opts and opts.timeout_ms
		if timeout_ms == nil then
			timeout_ms = executable.TIMEOUT_MS
		end
		executable.with_available(task, name, function(remaining)
			local discover_opts = opts or {}
			if remaining ~= timeout_ms then
				discover_opts = vim.tbl_extend("force", discover_opts, { timeout_ms = remaining })
			end
			task:add(discover(path, discover_opts, function(root, err, extra)
				if not root then
					return task:finish(nil, err, extra)
				end
				if root == "" then
					return task:finish(nil, empty_error)
				end
				task:finish({ root = root, problem = err })
			end))
		end, timeout_ms)
		return task
	end
end

function M.with_relpath(task, path, fn)
	return task:guard(function(root, err, extra)
		if not root then
			return task:finish(nil, err, extra)
		end
		local relpath, path_err = util.relpath(root, path)
		if not relpath then
			return task:finish(nil, path_err)
		end
		fn(root, relpath)
	end)
end

---Root and repository-relative path for `path`, or nil and an error.
---@param get_root fun(path: string): string?, string?
---@param absent string? error when `get_root` fails without one
function M.locate(get_root, path, absent)
	local root, err = get_root(path)
	if not root then
		return nil, err or absent
	end
	local relpath, path_err = util.relpath(root, path)
	if not relpath then
		return nil, path_err
	end
	return root, relpath
end

---Asynchronous `M.locate` through `backend.probe_async`. On success it calls
---`fn(task, root, relpath, timeout_ms)`; a failure finishes the task with
---`failed` (nil unless given) and the error.
function M.locate_async(backend, path, on_done, opts, absent, fn, failed)
	opts = opts or {}
	local task = Task.new(on_done)
	task:add(backend.probe_async(path, function(info, err, extra)
		if not task:is_active() then
			return
		end
		if not info then
			return task:finish(failed, err or absent, extra)
		end
		local relpath, path_err = util.relpath(info.root, path)
		if not relpath then
			return task:finish(failed, path_err)
		end
		local confirmed = opts.confirmed_repo
		if confirmed and confirmed.relpath ~= relpath then
			return task:finish(failed, "Repository entry changed since confirmation; nothing was restored")
		end
		fn(task, info.root, relpath, opts.timeout_ms or executable.TIMEOUT_MS)
	end, opts))
	return task
end

function M.start(args, opts, callback)
	opts = vim.tbl_extend("force", {}, opts or {})
	if vim.tbl_contains(args, "-z") then
		opts.text = false
	end
	if opts.probe then
		opts.probe = nil
		return util.system_start(args, opts, callback)
	end
	local task = Task.new(callback, {
		cancel_id = function(id, reason)
			jobs.cancel(function(job)
				return job.id == id
			end, reason)
		end,
	})
	local root = opts.cwd or vim.fn.getcwd()
	task:add(jobs.command({ root = root, vcs = args[1] }, "buffer", args, {
		owner = task,
		timeout_ms = opts.timeout_ms or opts.timeout or 30000,
		output_limit_bytes = opts.output_limit_bytes or opts.output_limit or 4 * 1024 * 1024,
		start = function(argv, scheduled, on_exit)
			return util.system_start(argv, vim.tbl_extend("force", opts, scheduled), on_exit)
		end,
	}, function(result, err, raw)
		task:finish(result, err, raw)
	end))
	return task
end

function M.tracking_probe(backend, command, is_unversioned, prepare, enrich)
	local function check(task, root, relpath, timeout)
		local options = { cwd = root, timeout = timeout }
		local function inspect(identity)
			task:add(M.start(command(relpath), options, function(result, err, raw)
				if result then
					-- Preserve the entry checked by the command. A directory link
					-- can change targets within the same working copy.
					identity = identity or {}
					identity.relpath = relpath
					if enrich then
						enrich(result, relpath, identity)
					end
					return task:finish(true, nil, identity)
				end
				if is_unversioned(err, raw) then
					return task:finish(false)
				end
				task:finish(false, err)
			end))
		end
		if prepare then
			return prepare(task, relpath, options, inspect)
		end
		inspect()
	end
	return function(path, on_done, opts)
		return M.locate_async(backend, path, on_done, opts, nil, check, false)
	end
end

local function truncation_error(args, opts)
	if args[1] == "git" and args[2] == "blame" then
		local limit = (opts and (opts.output_limit_bytes or opts.output_limit)) or (4 * 1024 * 1024)
		return string.format("Blame output exceeded the %d MiB limit", math.floor(limit / 2 / 1024 / 1024))
	end
	return "Command output was truncated; refusing incomplete contents"
end

-- Run a command and pass its complete stdout through `decode`.
local function output(args, opts, decode, callback)
	return M.start(args, opts, function(result, err, raw)
		if not result then
			return callback(nil, err, raw)
		end
		if result.stdout_truncated or result.stderr_truncated then
			return callback(nil, truncation_error(args, opts), raw)
		end
		callback(decode(result.stdout), nil, raw)
	end)
end

---@param args string[]
---@param opts? table
---@param callback fun(bytes: string?, err: string?, raw: table?): any
---@return table task
function M.bytes(args, opts, callback)
	return output(args, vim.tbl_extend("force", opts or {}, { text = false }), function(stdout)
		return stdout or ""
	end, callback)
end

function M.lines(args, opts, callback)
	return output(args, opts or {}, function(stdout)
		return util.split_lines(stdout)
	end, callback)
end

return M
