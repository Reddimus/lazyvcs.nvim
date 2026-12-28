local util = require("lazyvcs.util")
local Task = require("lazyvcs.backends.task")
local selectors = require("lazyvcs.process_options")
local M = {}
local LOCATION = { "git", "rev-parse", "--show-toplevel", "--absolute-git-dir" }
local CONFIG_QUERY = {
	"git",
	"config",
	"--includes",
	"--show-origin",
	"--null",
	"--get-regexp",
	"^(core\\.worktree|extensions\\.worktreeconfig|include(if\\..+)?\\.path)$",
}

local function resolve_path(base, target)
	if vim.fn.has("win32") == 1 then
		base = base:gsub("\\", "/")
		target = target:gsub("\\", "/")
	end
	if target:sub(1, 1) ~= "/" and not (vim.fn.has("win32") == 1 and target:match("^%a:/")) then
		local prefix = base == "/" and "" or base:gsub("/+$", "")
		target = prefix .. "/" .. target
	end
	return target
end

local function parent_dir(path)
	return path:match("^(.+)/[^/]+$") or "/"
end

local function resolve_include(base, target)
	if target:sub(1, 2) == "~/" or (vim.fn.has("win32") == 1 and target:sub(1, 2) == "~\\") then
		local home = vim.env.HOME or vim.uv.os_homedir()
		if not home or home == "" then
			return nil
		end
		return resolve_path(home, target:sub(3))
	end
	return resolve_path(base, target)
end

-- Changes to a directory's timestamps are normal. A worktree pointer
-- file or the index can also change in place, so compare its metadata.
local function stamp(stat)
	if not stat or type(stat) == "string" then
		return stat or false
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
	local ok, packed, err = pcall(function()
		local values = {}
		local paths = vim.mpack.decode(requests)
		paths[#paths + 1] = { "fs_stat", index }
		for n, request in ipairs(paths) do
			local method = request[1]
			local optional = method == "fs_stat_optional"
			local value, stat_err, code
			if method == "fs_readlink" then
				local lstat, lerr, lcode = vim.uv.fs_lstat(request[2])
				if not lstat then
					if lcode ~= "ENOENT" and lcode ~= "ENOTDIR" then
						return nil, lerr or "Git metadata unavailable"
					end
					value = false
				elseif lstat.type == "link" then
					value, stat_err, code = vim.uv.fs_readlink(request[2])
					if not value and code ~= "ENOENT" and code ~= "ENOTDIR" then
						return nil, stat_err or "Git metadata unavailable"
					end
				else
					value = false
				end
			else
				value, stat_err, code = vim.uv[optional and "fs_stat" or method](request[2])
				if not value and code ~= "ENOENT" and code ~= "ENOTDIR" then
					if optional then
						value = "error:" .. tostring(code or stat_err)
					else
						return nil, stat_err or "Git metadata unavailable"
					end
				end
			end
			values[n] = value or false
		end
		return vim.mpack.encode(values)
	end)
	if not ok then
		return nil, tostring(packed)
	end
	return packed, err
end

local function verify(task, probe, dir, done)
	local paths = vim.list_extend({}, probe.paths)
	local config = probe.metadata and probe.metadata.config or {}
	local optional = probe.metadata and probe.metadata.optional or {}
	local markers = probe.metadata and probe.metadata.markers or {}
	local worktrees = probe.metadata and probe.metadata.worktrees or {}
	local commondir = probe.metadata and type(probe.metadata.commondir) == "table" and probe.metadata.commondir or nil
	for path in pairs(config) do
		paths[#paths + 1] = { optional[path] and "fs_stat_optional" or "fs_stat", path }
	end
	local last_config = #paths
	for path in pairs(markers) do
		paths[#paths + 1] = { "fs_stat", path }
	end
	local last_marker = #paths
	for path in pairs(worktrees) do
		paths[#paths + 1] = { "fs_realpath", path }
	end
	if commondir then
		paths[#paths + 1] = { "fs_realpath", commondir.path }
	end
	local last_worktree = #paths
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
			if request[1] ~= "fs_realpath" and request[1] ~= "fs_readlink" then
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
		for n = last_config + 1, last_marker do
			if not vim.deep_equal(markers[paths[n][2]], stamp(values[n])) then
				return task:finish(nil, "Git repository changed since confirmation")
			end
		end
		local worktree_end = commondir and (last_worktree - 1) or last_worktree
		for n = last_marker + 1, worktree_end do
			if not vim.deep_equal(worktrees[paths[n][2]], values[n]) then
				return task:finish(nil, "Git worktree changed since confirmation")
			end
		end
		if commondir and not vim.deep_equal(commondir.real, values[last_worktree]) then
			return task:finish(nil, "Git directory changed since confirmation")
		end
		for n = last_worktree + 1, #paths, 2 do
			local target, pinned = values[n], values[n + 1]
			if not target or target.type ~= "directory" or not vim.deep_equal(stamp(target), stamp(pinned)) then
				return task:finish(nil, "Git directory changed since confirmation")
			end
		end
		done({
			index = stamp(values[#values]),
			config = config,
			worktrees = worktrees,
			optional = optional,
			markers = markers,
			commondir = probe.metadata and probe.metadata.commondir,
		})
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

local function read_commondir_info(task, read, dir)
	local raw_commondir, read_err = read(function(file, cb)
		require("lazyvcs.fs").read_file_async(task, file, 1024 * 1024, function(raw, e)
			cb(e, raw)
		end)
	end, dir .. "/commondir")
	local literal_target = raw_commondir and raw_commondir:gsub("[\r\n]+$", "")
	if read_err or not literal_target or literal_target == "" or literal_target:find("%z") then
		error(read_err or "Cannot verify the shared Git directory", 0)
	end
	local literal_common = resolve_path(dir, literal_target)
	local real_common, real_err = read(vim.uv.fs_realpath, literal_common)
	if not real_common then
		error(real_err or "Cannot verify the shared Git directory", 0)
	end
	local common_stat, stat_err = read(vim.uv.fs_stat, real_common)
	if not common_stat or common_stat.type ~= "directory" then
		error(stat_err or "Cannot verify the shared Git directory", 0)
	end
	return { path = literal_common, real = real_common, stamp = stamp(common_stat) }
end

-- Capture HEAD's storage before re-reading the blob. A soft reset
-- can move the branch without replacing the index.
local function initial_index(task, root, dir, done, refs, observe, opts)
	local function common_dir(directory, cb)
		-- Spawning checks cwd synchronously. Keep it on the checkout even
		-- when the admin directory lives on a different mount.
		local selection = { directory = directory, canonical = root }
		local query_opts = { cwd = root, git_selection = selection, probe = true }
		local process = require("lazyvcs.backends.process")
		task:add(process.bytes({ "git", "rev-parse", "--git-common-dir" }, query_opts, function(bytes, err)
			cb(err, bytes)
		end))
	end
	local function query_config(directory, cb)
		local selection = { directory = directory, canonical = root }
		local query_opts = { cwd = root, git_selection = selection, probe = true, text = false }
		local process = require("lazyvcs.backends.process")
		task:add(process.start(CONFIG_QUERY, query_opts, function(result, err, raw)
			if result then
				if result.stdout_truncated or result.stderr_truncated then
					return cb("Git worktree configuration output was truncated", nil)
				end
				return cb(nil, result.stdout)
			end
			if
				raw
				and raw.code == 1
				and (raw.signal or 0) == 0
				and not raw.stdout_truncated
				and not raw.stderr_truncated
			then
				return cb(nil, "")
			end
			cb(err or "Cannot verify Git worktree configuration", nil)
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
		local function readlink(path)
			local lstat, lerr = read(vim.uv.fs_lstat, path)
			if not lstat then
				if not (lerr and (lerr:match("^ENOENT") or lerr:match("^ENOTDIR"))) then
					error(lerr or "Cannot verify Git metadata", 0)
				end
				return false
			end
			if lstat.type ~= "link" then
				return false
			end
			local link, rl_err = read(vim.uv.fs_readlink, path)
			if not link and not (rl_err and (rl_err:match("^ENOENT") or rl_err:match("^ENOTDIR"))) then
				error(rl_err or "Cannot verify Git metadata", 0)
			end
			return link or false
		end
		for _, path in ipairs(refs or {}) do
			observe(vim.uv.fs_stat, path, stat(path))
			observe(vim.uv.fs_readlink, path, readlink(path))
		end
		-- Watch the Git directory itself so replacing .git at the same path
		-- cannot match a pre-confirmation snapshot.
		local config, worktrees, optional, markers = {}, {}, {}, {}
		local function watch_marker(path)
			if markers[path] ~= nil then
				return nil
			end
			local value = stat(path)
			markers[path] = stamp(value)
			return value
		end
		local function watch(path)
			optional[path] = nil
			if config[path] ~= nil and type(config[path]) ~= "string" then
				return nil
			end
			local value = stat(path)
			config[path] = stamp(value)
			return value
		end
		local function watch_optional(path)
			if config[path] ~= nil then
				return
			end
			local value, err = read(vim.uv.fs_stat, path)
			if not value then
				if err and (err:match("^ENOENT") or err:match("^ENOTDIR")) then
					config[path], optional[path] = false, true
				else
					local code = err and err:match("^([^: ]+)")
					config[path], optional[path] = "error:" .. tostring(code or err), true
				end
				return
			end
			config[path], optional[path] = stamp(value), true
		end
		local dir_stat = watch(dir)
		if not dir_stat or dir_stat.type ~= "directory" then
			error("Cannot verify the Git directory", 0)
		end
		-- A linked checkout can read core.worktree from either its private
		-- config.worktree or the shared config. Pin both the literal target
		-- named inside commondir (in case it traverses a symlink) and Git's
		-- resolved shared directory.
		local common = dir
		---@type table|boolean
		local commondir = false
		if watch(dir .. "/commondir") then
			commondir = read_commondir_info(task, read, dir)
			local bytes, err = read(common_dir, dir)
			if not bytes or #bytes < 2 or bytes:sub(-1) ~= "\n" then
				error(err or "Cannot verify the shared Git directory", 0)
			end
			common = bytes:sub(1, -2)
			if vim.fn.has("win32") == 1 then
				common = common:gsub("\r$", "")
			end
			common = resolve_path(root, common)
			local common_stat = common == dir and dir_stat or watch(common)
			if
				not common_stat
				or common_stat.type ~= "directory"
				or not vim.deep_equal(stamp(common_stat), commondir.stamp)
			then
				error("Cannot verify the shared Git directory", 0)
			end
		end
		local common_config = common .. "/config"
		watch(common_config)
		local function same_config(path, expected, expected_stamp)
			if not path then
				return false
			end
			if path == expected or (vim.fn.has("win32") == 1 and path:lower() == expected:lower()) then
				return true
			end
			local actual = config[path]
			return type(actual) == "table"
				and type(expected_stamp) == "table"
				and actual[2] ~= 0
				and actual[1] == expected_stamp[1]
				and actual[2] == expected_stamp[2]
		end
		local bytes, err = read(query_config, dir)
		if err or not bytes then
			error(err or "Cannot verify Git worktree configuration", 0)
		end
		local pos, len, worktree_config = 1, #bytes, false
		local worktree_entries = {}
		while pos <= len do
			local z1 = bytes:find("\0", pos, true)
			local z2 = z1 and bytes:find("\0", z1 + 1, true)
			if not z1 or not z2 then
				error("Cannot verify Git worktree configuration", 0)
			end
			local origin = bytes:sub(pos, z1 - 1)
			local entry = bytes:sub(z1 + 1, z2 - 1)
			pos = z2 + 1
			local nl = entry:find("\n", 1, true)
			local key = (nl and entry:sub(1, nl - 1) or entry):lower()
			local value = nl and entry:sub(nl + 1) or ""
			local origin_path = origin:match("^file:(.+)$")
			if origin_path then
				origin_path = resolve_path(root, origin_path)
				watch(origin_path)
			end
			if key == "core.worktree" then
				if origin_path then
					worktree_entries[#worktree_entries + 1] = { path = origin_path, value = value }
				end
			elseif key == "extensions.worktreeconfig" then
				if same_config(origin_path, common_config, config[common_config]) then
					if not nl then
						worktree_config = true
					else
						local lower = value:lower()
						worktree_config = lower ~= ""
							and lower ~= "false"
							and lower ~= "no"
							and lower ~= "off"
							and lower ~= "0"
					end
				end
			elseif origin_path and value ~= "" then
				local included = resolve_include(parent_dir(origin_path), value)
				if included then
					if key:sub(1, 10) == "includeif." then
						watch_optional(included)
					else
						watch(included)
					end
				end
			end
		end
		local worktree_config_file = dir .. "/config.worktree"
		if worktree_config then
			watch(worktree_config_file)
		end
		-- Git reads core.worktree directly from common/config (for the main
		-- worktree, or any worktree when extensions.worktreeConfig is enabled)
		-- and dir/config.worktree; explicit GIT_WORK_TREE overrides it.
		-- Keep private worktree precedence even if common/config is included later.
		local common_worktree, private_worktree
		if not (opts and opts.explicit_worktree) then
			for _, item in ipairs(worktree_entries) do
				if same_config(item.path, common_config, config[common_config]) then
					common_worktree = item.value
				elseif
					worktree_config and same_config(item.path, worktree_config_file, config[worktree_config_file])
				then
					private_worktree = item.value
				end
			end
		end
		local active_worktree = private_worktree
		if active_worktree == nil and (common == dir or worktree_config) then
			active_worktree = common_worktree
		end
		if active_worktree and active_worktree ~= "" then
			local wt = resolve_path(dir, active_worktree)
			local real, real_err = read(vim.uv.fs_realpath, wt)
			if not real and not (real_err and (real_err:match("^ENOENT") or real_err:match("^ENOTDIR"))) then
				error(real_err or "Cannot verify Git worktree", 0)
			end
			worktrees[wt] = real or false
		end
		-- Watch strictly nested SVN markers along relpath so restoring a nested
		-- working copy after confirmation aborts queued Git writes and Discard.
		local nested_sub = opts and opts.relpath and opts.relpath:match("^(.+)/")
		if nested_sub then
			local parts = vim.split(nested_sub, "/", { plain = true })
			local prefix = root == "/" and "" or root:gsub("/+$", "")
			for _, part in ipairs(parts) do
				prefix = prefix .. "/" .. part
				for _, admin in ipairs({ ".svn", "_svn" }) do
					local admin_path = prefix .. "/" .. admin
					local admin_stat = watch_marker(admin_path)
					if admin_stat and admin_stat.type == "directory" then
						watch_marker(admin_path .. "/wc.db")
						watch_marker(admin_path .. "/entries")
						watch_marker(admin_path .. "/format")
					end
				end
			end
		end
		local index
		if not (opts and opts.skip_index) then
			index = stamp(stat(dir .. "/index"))
		end
		return {
			index = index,
			config = config,
			worktrees = worktrees,
			optional = optional,
			markers = markers,
			commondir = commondir,
		}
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
		local name = method == vim.uv.fs_realpath and "fs_realpath"
			or (method == vim.uv.fs_readlink and "fs_readlink" or "fs_stat")
		local n = #probe.paths + 1
		probe.paths[n] = { name, path }
		probe.observed[n] = (name == "fs_realpath" or name == "fs_readlink") and value or stamp(value)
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
			-- Whole-file staging reads from disk, and confirmation pins the
			-- Git directory and buffer path identities before writing.
			if opts.capture_file or opts.capture_dir or opts.capture_path then
				return util.walk_async(task, function(read)
					local captured = {}
					if opts.capture_dir then
						local dir_stat, dir_err = read(vim.uv.fs_stat, dir)
						if not dir_stat or dir_stat.type ~= "directory" then
							error(dir_err or "Cannot verify the Git directory", 0)
						end
						captured.dir_stamp = stamp(dir_stat)
						local cm_stat, cm_err = read(vim.uv.fs_stat, dir .. "/commondir")
						if cm_stat then
							captured.common_stamp = read_commondir_info(task, read, dir)
						elseif cm_err and (cm_err:match("^ENOENT") or cm_err:match("^ENOTDIR")) then
							captured.common_stamp = false
						else
							error(cm_err or "Cannot verify the shared Git directory", 0)
						end
					end
					if opts.capture_file then
						local file_stat, file_err = read(vim.uv.fs_lstat, opts.capture_file)
						if not file_stat or file_stat.type ~= "file" then
							error(file_err or "Whole-file staging requires a regular file", 0)
						end
						captured.saved = { path = opts.capture_file, stamp = stamp(file_stat) }
					end
					if opts.capture_path then
						local parent_path = vim.fs.dirname(opts.capture_path)
						local parent_real, parent_err = read(vim.uv.fs_realpath, parent_path)
						if
							not parent_real
							and not (parent_err and (parent_err:match("^ENOENT") or parent_err:match("^ENOTDIR")))
						then
							error(parent_err or "Cannot verify the buffer path", 0)
						end
						local target_real, target_err = read(vim.uv.fs_realpath, opts.capture_path)
						if
							not target_real
							and not (target_err and (target_err:match("^ENOENT") or target_err:match("^ENOTDIR")))
						then
							error(target_err or "Cannot verify the buffer path", 0)
						end
						local watched = {
							{ path = parent_path, real = parent_real or false },
							{ path = opts.capture_path, real = target_real or false },
						}
						local ancestor = parent_path
						while not parent_real do
							local next_ancestor = vim.fs.dirname(ancestor)
							if not next_ancestor or next_ancestor == ancestor then
								break
							end
							ancestor = next_ancestor
							local anc_real, anc_err = read(vim.uv.fs_realpath, ancestor)
							if
								not anc_real
								and not (anc_err and (anc_err:match("^ENOENT") or anc_err:match("^ENOTDIR")))
							then
								error(anc_err or "Cannot verify the buffer path", 0)
							end
							watched[#watched + 1] = { path = ancestor, real = anc_real or false }
							if anc_real then
								break
							end
						end
						captured.watched_paths = watched
					end
					return captured
				end, function(captured)
					probe.dir_stamp = captured.dir_stamp
					probe.common_stamp = captured.common_stamp
					probe.saved = captured.saved
					probe.watched_paths = captured.watched_paths
					task:finish(dir, nil, probe)
				end)
			end
			if opts.track_index or opts.track_config then
				probe.location = bytes
				return initial_index(
					task,
					root,
					dir,
					function(metadata)
						probe.metadata = metadata
						task:finish(dir, nil, probe)
					end,
					opts.refs,
					observe,
					{
						skip_index = not opts.track_index,
						explicit_worktree = probe.explicit,
						relpath = relpath,
					}
				)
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
		for _, item in ipairs(opts.watched_paths or {}) do
			probe.paths[#probe.paths + 1] = { "fs_realpath", item.path }
			probe.observed[#probe.observed + 1] = item.real
		end
		local watch = opts.at_root and opts.track_index and relpath:match("^(.+)/")
		selectors.git_probe_async(task, cwd, function(selection, problem, pointer, nested)
			if problem and not subdir and not opts.display_only then
				return task:finish(nil, problem)
			end
			probe.pointer = pointer
			probe.explicit = selection ~= false
			-- Spawning checks cwd synchronously. Keep it on the checkout root
			-- and let Git enter any nested directory asynchronously via -C.
			probe.args = cwd == root and LOCATION
				or { "git", "-C", cwd, "rev-parse", "--show-toplevel", "--absolute-git-dir" }
			probe.options = { cwd = root, timeout = timeout, git_selection = selection, probe = true }
			local function locate()
				task:add(process.bytes(probe.args, probe.options, task:guard(verified)))
			end
			if not nested then
				return locate()
			end
			-- Only a sidebar write below another .git needs two locations.
			-- Confirm that the nested repository still shares this worktree,
			-- then watch its configuration without inspecting its index.
			local function owned(dir, err, owner)
				if not dir then
					return task:finish(nil, err)
				end
				probe.owner = owner
				local owner_optional = owner.metadata.optional or {}
				for path, value in pairs(owner.metadata.config) do
					probe.paths[#probe.paths + 1] = { owner_optional[path] and "fs_stat_optional" or "fs_stat", path }
					probe.observed[#probe.observed + 1] = value
				end
				for path, value in pairs(owner.metadata.worktrees or {}) do
					probe.paths[#probe.paths + 1] = { "fs_realpath", path }
					probe.observed[#probe.observed + 1] = value
				end
				if type(owner.metadata.commondir) == "table" then
					probe.paths[#probe.paths + 1] = { "fs_realpath", owner.metadata.commondir.path }
					probe.observed[#probe.observed + 1] = owner.metadata.commondir.real
				end
				locate()
			end
			task:add(M.directory_async(root, relpath, timeout, task:guard(owned), { track_config = true }))
		end, not subdir and not opts.display_only and observe or nil, watch)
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
			if
				probe.metadata
				and probe.metadata.index ~= nil
				and not vim.deep_equal(metadata.index, probe.metadata.index)
			then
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
			current.args or LOCATION,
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
function M.stat_async(task, selection, timeout, done, probe, opts)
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
	initial_index(lookup, selection.canonical, selection.directory, finish, nil, nil, opts)
end

M.default_worktree = require("lazyvcs.backends.git_config").default_worktree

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
