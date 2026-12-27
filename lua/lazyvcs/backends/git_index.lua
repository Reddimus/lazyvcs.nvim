local util = require("lazyvcs.util")
local Task = require("lazyvcs.backends.task")
local selectors = require("lazyvcs.process_options")
local M = {}
local LOCATION = { "git", "rev-parse", "--show-toplevel", "--absolute-git-dir" }

-- Changes to a directory's timestamps are normal. A worktree pointer
-- file or the index can also change in place, so compare its metadata.
local function stamp(stat)
	if not stat then
		return false
	end
	local id = { stat.dev, stat.ino }
	if stat.type == "file" then
		id.file = { stat.size, stat.mtime, stat.ctime }
	end
	return id
end

-- One worker reads both the selector paths and the index. Separate
-- callbacks leave a window for edits while the other lookup is pending.
local function snapshot(requests, index)
	local values = {}
	local paths = vim.mpack.decode(requests)
	paths[#paths + 1] = { "fs_stat", index }
	for n, request in ipairs(paths) do
		local value, err, code = vim.uv[request[1]](request[2])
		if not value and code ~= "ENOENT" and code ~= "ENOTDIR" then
			return nil, err or "Git metadata unavailable"
		end
		values[n] = value or false
	end
	return vim.mpack.encode(values)
end

local function verify(task, probe, dir, done)
	local paths = vim.list_extend({}, probe.paths)
	local config = probe.metadata and probe.metadata.config or {}
	for path in pairs(config) do
		paths[#paths + 1] = { "fs_stat", path }
	end
	local last_config = #paths
	local function checked(packed, err)
		if not packed then
			return task:finish(nil, err or "Cannot verify the Git directory")
		end
		if not vim.deep_equal(probe.environment, selectors.git_selectors()) then
			return task:finish(nil, "Git repository changed since confirmation")
		end
		local ok, values = pcall(vim.mpack.decode, packed)
		if not ok or type(values) ~= "table" or #values ~= #paths + 1 then
			return task:finish(nil, "Cannot verify Git metadata")
		end
		for n, request in ipairs(probe.paths) do
			local value = values[n]
			if request[1] ~= "fs_realpath" then
				value = stamp(value)
			end
			if not vim.deep_equal(probe.observed[n], value) then
				if request[1] == "fs_lstat" then
					return task:finish(nil, "The saved file changed before the index write")
				end
				return task:finish(nil, "Git repository changed since confirmation")
			end
		end
		for n = #probe.paths + 1, last_config do
			if not vim.deep_equal(config[paths[n][2]], stamp(values[n])) then
				return task:finish(nil, "Git worktree configuration changed since confirmation")
			end
		end
		for n = last_config + 1, #paths, 2 do
			local target, pinned = values[n], values[n + 1]
			if not target or target.type ~= "directory" or not vim.deep_equal(stamp(target), stamp(pinned)) then
				return task:finish(nil, "Git directory changed since confirmation")
			end
		end
		done({ index = stamp(values[#values]), config = config })
	end
	local notify = vim.schedule_wrap(util.safe_callback(task:guard(checked)))
	local function submit()
		local ok, err = pcall(function()
			local work = assert(vim.uv.new_work(snapshot, notify))
			assert(work:queue(vim.mpack.encode(paths), dir .. "/index"))
		end)
		if not ok then
			task:finish(nil, tostring(err))
		end
	end
	-- Git resolves links named inside a gitfile. Check that literal path
	-- alongside the pinned directory, even if the gitfile hasn't changed.
	local function follow(current)
		if not current then
			return submit()
		end
		if not current.pointer then
			return follow(current.owner)
		end
		require("lazyvcs.fs").read_file_async(task, current.pointer, 1024 * 1024, function(bytes, err)
			local target = bytes and bytes:gsub("[\r\n]+$", ""):match("^gitdir: (.+)$")
			if err or not target or target:find("%z") then
				return task:finish(nil, err or "Cannot verify the Git directory pointer")
			end
			if vim.fn.has("win32") == 1 then
				target = target:gsub("\\", "/")
			end
			if target:sub(1, 1) ~= "/" and not (vim.fn.has("win32") == 1 and target:match("^%a:/")) then
				target = vim.fs.dirname(current.pointer) .. "/" .. target
			end
			paths[#paths + 1] = { "fs_stat", target }
			paths[#paths + 1] = { "fs_stat", current.directory }
			follow(current.owner)
		end)
	end
	follow(probe)
end

-- Capture HEAD's storage before re-reading the blob. A soft reset
-- can move the branch without replacing the index.
local function initial_index(task, root, dir, done, refs, observe)
	local function common_dir(directory, cb)
		-- Spawning checks cwd synchronously. Keep it on the checkout even
		-- when the admin directory lives on a different mount.
		local selection = { directory = directory, canonical = root }
		local opts = { cwd = root, git_selection = selection, probe = true }
		local process = require("lazyvcs.backends.process")
		task:add(process.bytes({ "git", "rev-parse", "--git-common-dir" }, opts, function(bytes, err)
			cb(err, bytes)
		end))
	end
	util.walk_async(task, function(read)
		local function stat(path)
			local value, err = read(vim.uv.fs_stat, path)
			-- Loose references, packed references and even an unborn
			-- repository's index can be absent.
			if not value and not (err and (err:match("^ENOENT") or err:match("^ENOTDIR"))) then
				error(err or "Cannot verify Git metadata", 0)
			end
			return value
		end
		for _, path in ipairs(refs or {}) do
			observe(vim.uv.fs_stat, path, stat(path))
		end
		-- A linked checkout can read core.worktree from either its private
		-- config.worktree or the shared config. Let Git resolve commondir.
		local config = {}
		local function watch(path)
			config[path] = stamp(stat(path))
			return config[path]
		end
		local common = dir
		if watch(dir .. "/commondir") then
			local bytes, err = read(common_dir, dir)
			if not bytes or #bytes < 2 or bytes:sub(-1) ~= "\n" then
				error(err or "Cannot verify the shared Git directory", 0)
			end
			common = bytes:sub(1, -2)
			if vim.fn.has("win32") == 1 then
				common = common:gsub("\r$", "")
			end
		end
		watch(common .. "/config")
		watch(dir .. "/config.worktree")
		return { index = stamp(stat(dir .. "/index")), config = config }
	end, done)
end

-- The root alone cannot distinguish two indexes serving the same worktree.
-- Start in the file's directory to catch a new nested repo during preflight.
-- Reads can pass a subdirectory to skip this probe when no .git intervenes.
function M.directory_async(root, relpath, timeout, done, opts)
	opts = opts or {}
	local subdir = opts.subdir
	local process = require("lazyvcs.backends.process")
	local task = Task.new(done)
	local probe
	timeout = timeout or require("lazyvcs.backends.executable").TIMEOUT_MS
	if timeout > 0 then
		timeout = math.min(math.ceil(timeout), 2147483646)
		task:set_deadline(timeout, "Git directory check timed out")
	end
	local function observe(method, path, value)
		local name = method == vim.uv.fs_realpath and "fs_realpath" or "fs_stat"
		local n = #probe.paths + 1
		probe.paths[n] = { name, path }
		probe.observed[n] = name == "fs_realpath" and value or stamp(value)
	end
	local function verified(bytes, err)
		if not bytes then
			return task:finish(nil, err)
		end
		-- Match the known root first. Unix pathnames can contain newlines.
		local stop = #root + 1
		local function checked(actual)
			if actual ~= root then
				return task:finish(nil, "Git worktree changed; retry the action", { code = "stale_root" })
			end
			local dir = bytes:sub(stop + 1):match("^(.+)\n$")
			if not dir then
				return task:finish(nil, "Cannot verify the Git directory")
			end
			dir = vim.fn.has("win32") == 1 and dir:gsub("\r$", "") or dir
			probe.directory = dir
			-- Whole-file staging reads from disk. Keep the file the user
			-- confirmed even if an external edit leaves changedtick alone.
			if opts.capture_file then
				return util.walk_async(task, function(read)
					local stat, err = read(vim.uv.fs_lstat, opts.capture_file)
					if not stat or stat.type ~= "file" then
						error(err or "Whole-file staging requires a regular file", 0)
					end
					return { path = opts.capture_file, stamp = stamp(stat) }
				end, function(saved)
					probe.saved = saved
					task:finish(dir, nil, probe)
				end)
			end
			if opts.track_index then
				probe.location = bytes
				return initial_index(task, root, dir, function(metadata)
					probe.metadata = metadata
					task:finish(dir, nil, probe)
				end, opts.refs, observe)
			end
			task:finish(dir, nil, probe)
		end
		if bytes:sub(1, stop) == root .. "\n" then
			return checked(root)
		end
		-- A new nested checkout or another spelling of the root must not
		-- block the editor while we check the physical directory.
		stop = bytes:find("\n", 1, true)
		if not stop then
			return checked(nil)
		end
		util.walk_async(task, function(read)
			return process.root_output(bytes:sub(1, stop), read)
		end, checked)
	end
	local parent = opts.at_root and root or vim.fs.dirname(vim.fs.joinpath(root, relpath))
	local function check(cwd, err)
		if not cwd then
			return task:finish(nil, err)
		end
		probe = { paths = {}, observed = {}, environment = selectors.git_selectors() }
		if opts.saved then
			probe.paths[1] = { "fs_lstat", opts.saved.path }
			probe.observed[1] = opts.saved.stamp
		end
		local watch = opts.at_root and opts.track_index and relpath:match("^(.+)/")
		selectors.git_probe_async(task, cwd, function(selection, problem, pointer, nested)
			if problem and not subdir then
				return task:finish(nil, problem)
			end
			probe.pointer = pointer
			probe.options = { cwd = cwd, timeout = timeout, git_selection = selection, probe = true }
			local function locate()
				task:add(process.bytes(LOCATION, probe.options, task:guard(verified)))
			end
			if not nested then
				return locate()
			end
			-- Only a sidebar write below another .git needs two locations.
			-- Confirm that the nested repository still shares this worktree,
			-- then watch its configuration without pinning its index.
			local function owned(dir, err, owner)
				if not dir then
					return task:finish(nil, err)
				end
				probe.owner = owner
				for path, value in pairs(owner.metadata.config) do
					probe.paths[#probe.paths + 1] = { "fs_stat", path }
					probe.observed[#probe.observed + 1] = value
				end
				locate()
			end
			task:add(M.directory_async(root, relpath, timeout, task:guard(owned), { track_index = true }))
		end, not subdir and observe or nil, watch)
	end
	local function start(needed)
		if not needed then
			return task:finish(false)
		end
		task:add(util.existing_directory_async(parent, task:guard(check)))
	end
	if subdir then
		-- A plain subdirectory needs no extra Git command.
		selectors.nested_git_async(task, root, subdir, start)
	else
		start(true)
	end
	return task
end

function M.start_hunk(args, opts, probe, on_exit, start)
	local command
	local check = Task.new(function(valid, err)
		if not valid then
			return on_exit(nil, err or "Git repository changed since confirmation")
		end
		local ok, handle = pcall(start or util.system_start, args, opts, on_exit)
		if not ok then
			return on_exit(nil, tostring(handle))
		end
		command = handle
	end)
	local limit = require("lazyvcs.backends.executable").TIMEOUT_MS
	check:set_deadline(math.min(opts.timeout or limit, limit), "Git worktree check timed out")
	-- Repeat the original lookup before pinning the write. A link in
	-- core.worktree or a gitdir pointer can redirect either path.
	local function verify_index()
		verify(check, probe, opts.git_selection.directory, function(metadata)
			if probe.metadata and not vim.deep_equal(metadata.index, probe.metadata.index) then
				return check:finish(nil, "Git index changed since confirmation")
			end
			check:finish(true)
		end)
	end
	local process = require("lazyvcs.backends.process")
	local function locate(current)
		if not current then
			return verify_index()
		end
		check:add(process.bytes(
			LOCATION,
			current.options,
			check:guard(function(bytes, err)
				if not bytes or bytes ~= current.location then
					return check:finish(nil, err or "Git repository or worktree changed since confirmation")
				end
				locate(current.owner)
			end)
		))
	end
	locate(probe)
	return {
		cancel = function(_, reason)
			if command then
				return command:cancel(reason)
			end
			if check:kill() then
				on_exit(nil, "Cancelled", { cancelled = true, code = 130 })
			end
		end,
	}
end

-- Git replaces the index when another command stages a change. Track that
-- file across preflight, including a potentially slow directory check.
function M.stat_async(task, selection, timeout, done, probe)
	local lookup = task:add(Task.new(task:guard(function(stat, err)
		if stat == nil then
			return task:finish(nil, err or "Cannot verify the Git index")
		end
		done(stat)
	end)))
	if timeout > 0 then
		lookup:set_deadline(math.min(math.ceil(timeout), 2147483646), "Git index check timed out")
	end
	local function finish(stat)
		lookup:finish(stat)
	end
	if probe then
		return verify(lookup, probe, selection.directory, finish)
	end
	initial_index(lookup, selection.canonical, selection.directory, finish)
end

-- With Git unavailable, only a plain checkout can establish that its
-- worktree is outside a nested SVN working copy. Leave pointer files,
-- shared configuration and possible redirects to Git.
function M.default_worktree(root, read, task)
	local dir = root .. "/.git"
	local admin = read(vim.uv.fs_lstat, dir)
	if not admin or admin.type ~= "directory" then
		return false
	end
	for _, name in ipairs({ "commondir", "config.worktree" }) do
		local entry, err = read(vim.uv.fs_lstat, dir .. "/" .. name)
		if entry or not (err and err:match("^ENOENT")) then
			return false
		end
	end
	local path, limit = dir .. "/config", 65536
	local stat = read(vim.uv.fs_lstat, path)
	if not stat or stat.type ~= "file" or stat.size > limit then
		return false
	end
	local function config(file, cb)
		if cb then
			require("lazyvcs.fs").read_file_async(task, file, limit, function(bytes, err)
				cb(err, bytes)
			end)
			return
		end
		local flags = vim.fn.has("win32") == 1 and "r" or vim.uv.constants.O_RDONLY + vim.uv.constants.O_NONBLOCK
		local fd = vim.uv.fs_open(file, flags, 0)
		if fd then
			local bytes = vim.uv.fs_read(fd, limit + 1, 0)
			vim.uv.fs_close(fd)
			return bytes
		end
	end
	local data, err = read(config, path)
	if err or not data or #data ~= stat.size then
		return false
	end
	local lower = data:lower()
	return not lower:find("worktree", 1, true) and not lower:find("include", 1, true)
end

-- Cached diff reads the index even when assume-unchanged/skip-worktree suppress
-- worktree status. The two documented ITA views differ only for an ITA entry.
function M.intent_commands(relpath)
	local commands = {}
	for _, visibility in ipairs({ "visible", "invisible" }) do
		commands[#commands + 1] = {
			"git",
			"diff",
			"--cached",
			"--raw",
			"--abbrev=64",
			"--no-renames",
			"--no-color",
			"--no-ext-diff",
			"--no-textconv",
			"-z",
			"--ita-" .. visibility .. "-in-index",
			"--",
			-- Exclude children below relpath so a file replacing a HEAD directory
			-- does not report their deletions, while keeping an exact-path D record
			-- when an ITA entry recreates a committed empty file.
			":(literal)" .. relpath,
			":(exclude,literal)" .. relpath .. "/",
		}
	end
	return commands
end

function M.intent_output_limit(relpath)
	-- Each view contains at most one raw header, its exact NUL-delimited path,
	-- and two full object IDs. util splits its transport budget between streams.
	return 2 * (#relpath + 1024)
end

local function valid_view(raw, relpath)
	if raw == "" then
		return true
	end
	if type(raw) ~= "string" then
		return false
	end
	local before_mode, after_mode, before, after, path = raw:match("^:(%d+) (%d+) (%x+) (%x+) [ADMTU]%z(.-)%z$")
	return path == relpath
		and #before_mode == 6
		and #after_mode == 6
		and (#before == 40 or #before == 64)
		and #after == #before
end

function M.parse_intent(visible, invisible, relpath)
	if not valid_view(visible, relpath) or not valid_view(invisible, relpath) then
		return nil, "Cannot verify exact Git index intent; refresh and retry"
	end
	return visible ~= invisible
end

local function output(result, err, relpath)
	if not result then
		return nil, err or "Cannot inspect Git index intent"
	end
	if result.code ~= 0 or (result.signal or 0) ~= 0 then
		return nil, err or util.system_error(result) or "Cannot inspect Git index intent"
	end
	if
		result.stdout_truncated
		or result.stderr_truncated
		or type(result.stdout) ~= "string"
		or #result.stdout > M.intent_output_limit(relpath) / 2
	then
		return nil, "Git index intent output was truncated; refusing discard"
	end
	return result.stdout
end

function M.intent_to_add(root, relpath)
	local views = {}
	for index, args in ipairs(M.intent_commands(relpath)) do
		local result, err = util.system(args, {
			cwd = root,
			text = false,
			output_limit_bytes = M.intent_output_limit(relpath),
			raw_pathspecs = true,
		})
		views[index], err = output(result, err, relpath)
		if views[index] == nil then
			return nil, err
		end
	end
	return M.parse_intent(views[1], views[2], relpath)
end

-- start has util.system_start's signature. Mutation callers provide their
-- existing worker-local starter, retaining its cancellation and deadline owner.
function M.intent_to_add_async(root, relpath, start, callback, opts)
	local task = Task.new(callback)
	local commands, views = M.intent_commands(relpath), {}
	local function read(index)
		task:add(start(commands[index], {
			cwd = root,
			text = false,
			timeout = opts and (opts.timeout_ms or opts.timeout) or 30000,
			git_selection = opts and opts.git_selection,
			output_limit_bytes = M.intent_output_limit(relpath),
			raw_pathspecs = true,
		}, function(result, err)
			if not task:is_active() then
				return
			end
			views[index], err = output(result, err, relpath)
			if views[index] == nil then
				return task:finish(nil, err)
			end
			if index == 1 then
				return read(2)
			end
			task:finish(M.parse_intent(views[1], views[2], relpath))
		end))
	end
	read(1)
	return task
end

return M
