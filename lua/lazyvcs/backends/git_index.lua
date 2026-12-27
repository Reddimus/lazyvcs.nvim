local util = require("lazyvcs.util")
local Task = require("lazyvcs.backends.task")
local M = {}

-- GIT_DIR can name a directory, a symlink, or a file pointing to
-- a linked worktree's Git directory. Git resolves the pointer itself.
local function selector_identity(selection, read)
	local stat, err = read(vim.uv.fs_stat, selection.directory)
	if not stat then
		error(err or "Cannot verify GIT_DIR", 0)
	end
	-- Ordinary Git writes change directory timestamps, not its identity.
	local id = { selection.canonical, selection.directory, stat.dev, stat.ino }
	if stat.type == "file" then
		id.pointer = { stat.size, stat.mtime, stat.ctime }
	end
	return id
end

-- The root alone cannot distinguish two indexes serving the same worktree.
-- Start in the file's directory to catch a new nested repo during preflight.
-- Reads can pass a subdirectory to skip this probe when no .git intervenes.
function M.directory_async(root, relpath, timeout, done, subdir)
	local process = require("lazyvcs.backends.process")
	local task = Task.new(done)
	local probe
	timeout = timeout or require("lazyvcs.backends.executable").TIMEOUT_MS
	if timeout > 0 then
		timeout = math.min(math.ceil(timeout), 2147483646)
		task:set_deadline(timeout, "Git directory check timed out")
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
			task:finish(vim.fn.has("win32") == 1 and dir:gsub("\r$", "") or dir, nil, probe)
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
	local parent = vim.fs.dirname(vim.fs.joinpath(root, relpath))
	local selectors = require("lazyvcs.process_options")
	local function check(cwd, err)
		if not cwd then
			return task:finish(nil, err)
		end
		selectors.git_probe_async(task, cwd, function(selection, problem, identity)
			if problem and not subdir then
				return task:finish(nil, problem)
			end
			probe = { cwd = cwd, identity = identity }
			task:add(
				process.bytes(
					{ "git", "rev-parse", "--show-toplevel", "--absolute-git-dir" },
					{ cwd = cwd, timeout = timeout, git_selection = selection, probe = true },
					task:guard(verified)
				)
			)
		end, not subdir and selector_identity or nil)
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

-- An explicit worktree can switch indexes at the same root while Git
-- reads the base or waits for a worker. Recheck the selector at launch
-- without running another Git command after the final index and HEAD reads.
function M.start_hunk(args, opts, probe, on_exit)
	if not probe.identity and not (vim.env.GIT_DIR and vim.env.GIT_WORK_TREE) then
		return util.system_start(args, opts, on_exit)
	end
	local command
	local check = Task.new(function(valid, err)
		if not valid then
			return on_exit(nil, err or "Git repository changed since confirmation")
		end
		local ok, handle = pcall(util.system_start, args, opts, on_exit)
		if not ok then
			return on_exit(nil, tostring(handle))
		end
		command = handle
	end)
	local limit = require("lazyvcs.backends.executable").TIMEOUT_MS
	check:set_deadline(math.min(opts.timeout or limit, limit), "Git worktree check timed out")
	require("lazyvcs.process_options").git_probe_async(check, probe.cwd, function(_, problem, identity)
		check:finish(not problem and vim.deep_equal(identity, probe.identity), problem)
	end, selector_identity)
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
function M.stat_async(task, dir, timeout, done)
	local lookup = task:add(Task.new(task:guard(function(stat, err)
		if not stat then
			return task:finish(nil, err or "Cannot verify the Git index")
		end
		done(stat)
	end)))
	if timeout > 0 then
		lookup:set_deadline(math.min(math.ceil(timeout), 2147483646), "Git index check timed out")
	end
	util.walk_async(lookup, function(read)
		local stat, err = read(vim.uv.fs_stat, dir .. "/index")
		if stat then
			return { stat.dev, stat.ino, stat.size, stat.mtime, stat.ctime }
		end
		-- An unborn repository may have no index yet. Let ls-files report
		-- the path as untracked in that case.
		if err and err:match("^ENOENT") then
			return {}
		end
		error(err or "Cannot verify the Git index", 0)
	end, function(stat)
		lookup:finish(stat)
	end)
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
