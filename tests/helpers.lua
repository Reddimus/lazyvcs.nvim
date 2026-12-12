local M = {}
local temp_roots, deferred = {}, {}
local native_executable = vim.fn.executable

-- Isolate fixture and plugin Git subprocesses from developer signing settings. Git 2.32+
-- accepts config-file overrides; use an empty file for Windows portability.
local function isolate_git_config()
	-- Repository overrides can redirect fixture mutations outside their cwd.
	for key in pairs(vim.fn.environ()) do
		if vim.startswith(key, "GIT_") then
			vim.env[key] = nil
		end
	end
	local empty = vim.fs.normalize(vim.fn.tempname())
	local handle = io.open(empty, "w")
	if not handle then
		return
	end
	handle:close()
	vim.env.GIT_CONFIG_GLOBAL = empty
	vim.env.GIT_CONFIG_SYSTEM = empty
end

isolate_git_config()

local function join(...)
	return vim.fs.normalize(table.concat({ ... }, "/"))
end

-- Normalize separators and resolve temporary-directory symlinks once so buffer and
-- fixture paths match on Windows and macOS.
local function tempdir()
	local dir = vim.fs.normalize(vim.fn.tempname())
	vim.fn.mkdir(dir, "p")
	dir = vim.fs.normalize(vim.uv.fs_realpath(dir) or dir)
	temp_roots[#temp_roots + 1] = dir
	return dir
end

M.tempdir = tempdir

function M.git_identity(dir)
	M.exec({ "git", "config", "user.name", "lazyvcs-test" }, dir)
	M.exec({ "git", "config", "user.email", "lazyvcs@example.com" }, dir)
end

-- Creates a Git repository in dir with the test identity.
function M.git_init(dir)
	M.exec({ "git", "init" }, dir)
	M.git_identity(dir)
end

-- One runner entry. Writing cases as calls keeps each body one level shallower
-- than a `{ name, function() ... end }` table.
function M.case(name, fn)
	return { name, fn }
end

-- A case constructor that passes each body through wrap, such as a guard that
-- restores stubs.
function M.case_with(wrap)
	return function(name, fn)
		return { name, wrap(M.scoped(fn)) }
	end
end

-- Runs fn when the current case ends, even when it fails. Later calls run first.
function M.defer(fn)
	deferred[#deferred + 1] = fn
end

-- Wraps a case body so the teardown it registers runs when the body returns or
-- fails. Guards wrap bodies with this so that teardown runs before their own.
function M.scoped(fn)
	return function(...)
		local mark = #deferred
		local result = vim.F.pack_len(xpcall(fn, function(err)
			return type(err) == "table" and err or debug.traceback(tostring(err), 2)
		end, ...))
		local failure
		while #deferred > mark do
			local ok, err = pcall(table.remove(deferred))
			failure = failure or (not ok and err or nil)
		end
		if not result[1] then
			error(result[2], 0)
		end
		if failure then
			error(failure, 0)
		end
		return unpack(result, 2, result.n)
	end
end

-- Sets object[key] to value until the current case ends; returns the old value.
function M.stub(object, key, value)
	local previous = object[key]
	object[key] = value
	M.defer(function()
		object[key] = previous
	end)
	return previous
end

-- Puts object's current `...` fields back when the case ends.
function M.keep(object, ...)
	for _, key in ipairs({ ... }) do
		M.stub(object, key, object[key])
	end
end

-- Fails with msg, or both values, unless left and right are deeply equal.
function M.eq(left, right, msg)
	assert(vim.deep_equal(left, right), msg or (vim.inspect(left) .. " ~= " .. vim.inspect(right)))
end

-- Counts the current tab's windows that are in diff mode.
function M.diff_window_count()
	local count = 0
	for _, winid in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
		if vim.wo[winid].diff then
			count = count + 1
		end
	end
	return count
end

function M.open_nested_winnew_floating_copies(origin, buf)
	local api = vim.api
	local clones, armed = {}, true
	local hook = api.nvim_create_autocmd("WinNew", {
		callback = function()
			if armed then
				armed = false
				api.nvim_win_call(origin, function()
					for row = 1, 2 do
						clones[row] = api.nvim_open_win(
							buf,
							false,
							{ relative = "editor", row = row, col = 1, width = 12, height = 2 }
						)
					end
				end)
			end
		end,
	})
	local ok, err =
		pcall(api.nvim_open_win, buf, false, { relative = "editor", row = 4, col = 1, width = 12, height = 2 })
	pcall(api.nvim_del_autocmd, hook)
	assert(ok, err)
	assert(#clones == 2)
	local order = {}
	for index, win in ipairs(api.nvim_list_wins()) do
		order[win] = index
	end
	local first, later = clones[1], clones[2]
	assert(order[first] and order[later])
	if order[first] > order[later] then
		first, later = later, first
	end
	return first, later
end

-- Sets lazyvcs up without gitsigns or the sign column, plus `opts`.
function M.setup(opts)
	return require("lazyvcs").setup(
		vim.tbl_deep_extend("force", { use_gitsigns = false, signs = { enabled = false } }, opts or {})
	)
end

-- Skips the current case when condition holds.
function M.skip_if(condition, reason)
	if condition then
		error({ lazyvcs_skip = reason }, 0)
	end
end

-- Answers util.system_start from replies keyed by the joined argv until the case
-- ends. on_call(key), when given, runs before each reply. Returns the commands run.
function M.stub_replies(replies, on_call)
	local calls = {}
	M.stub(require("lazyvcs.util"), "system_start", function(args, _, on_exit)
		local key = table.concat(args, " ")
		calls[#calls + 1] = key
		assert(replies[key] ~= nil, "unexpected command: " .. key)
		if on_call then
			on_call(key)
		end
		local result = { code = 0, stdout = replies[key], stderr = "" }
		on_exit(result, nil, result)
		return {}
	end)
	return calls
end

function M.cleanup()
	local confirm = package.loaded["lazyvcs.source_control.confirm"]
	if confirm and type(confirm._test_reset_session) == "function" then
		confirm._test_reset_session()
	end

	local function belongs_to_fixture(path)
		if not path or path == "" then
			return false
		end
		local normalized = vim.fs.normalize(path)
		if package.config:sub(1, 1) == "\\" then
			normalized = normalized:lower()
		end
		for _, root in ipairs(temp_roots) do
			local candidate = package.config:sub(1, 1) == "\\" and root:lower() or root
			if normalized == candidate or vim.startswith(normalized, candidate .. "/") then
				return true
			end
		end
		return false
	end

	local actions = package.loaded["lazyvcs.actions"]
	local session_state = package.loaded["lazyvcs.state"]
	if actions and session_state and type(session_state.list) == "function" then
		for _, session in ipairs(session_state.list()) do
			if belongs_to_fixture(session.source_path or session.root) then
				pcall(actions.close, session)
			end
		end
	end

	-- A failed test can leave Compare open, and later tests would then run inside it.
	local compare = package.loaded["lazyvcs.compare"]
	if compare then
		local current = vim.api.nvim_get_current_tabpage()
		for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
			if vim.api.nvim_tabpage_is_valid(tab) then
				vim.api.nvim_set_current_tabpage(tab)
				pcall(compare.close, compare.current())
			end
		end
		if vim.api.nvim_tabpage_is_valid(current) then
			vim.api.nvim_set_current_tabpage(current)
		end
	end

	local jobs = package.loaded["lazyvcs.source_control.jobs"]
	if jobs and type(jobs.cancel) == "function" then
		jobs.cancel(function(job)
			return belongs_to_fixture(job.root)
		end, "test fixture cleanup")
	end

	local removed_buffers = false
	for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
		if vim.api.nvim_buf_is_valid(bufnr) and belongs_to_fixture(vim.api.nvim_buf_get_name(bufnr)) then
			removed_buffers = true
			pcall(vim.api.nvim_buf_delete, bufnr, { force = true })
		end
	end
	if removed_buffers then
		vim.wait(100, function()
			return false
		end, 10)
	end

	for index = #temp_roots, 1, -1 do
		pcall(vim.fn.delete, temp_roots[index], "rf")
	end
	temp_roots = {}
end

-- The runner calls this after each case: undo the case's stubs, then remove its
-- fixtures. Cases may call cleanup() alone without losing their stubs.
function M.finish_case()
	local pending = deferred
	deferred = {}
	local failure
	for index = #pending, 1, -1 do
		local ok, err = pcall(pending[index])
		failure = failure or (not ok and err or nil)
	end
	M.cleanup()
	if failure then
		error(failure, 0)
	end
end

-- Deletes every patch view buffer, whatever its state.
function M.wipe_patch_buffers()
	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		if vim.api.nvim_buf_get_name(buf):match("^lazyvcs://patch/") then
			pcall(vim.api.nvim_buf_delete, buf, { force = true })
		end
	end
end

function M.write_file(path, text)
	local lines = vim.split((text or ""):gsub("\n$", ""), "\n", { plain = true })
	vim.fn.writefile(lines, path)
end

-- Writes bytes exactly, without writefile()'s line handling.
function M.write_bytes(path, bytes)
	local fd = assert(io.open(path, "wb"))
	assert(fd:write(bytes))
	assert(fd:close())
end

function M.read_bytes(path)
	local fd = assert(io.open(path, "rb"))
	local bytes = fd:read("*a")
	assert(fd:close())
	return bytes
end

function M.uv_write_bytes(path, bytes)
	local fd = assert(vim.uv.fs_open(path, "w", 384))
	assert(vim.uv.fs_write(fd, bytes, 0) == #bytes)
	assert(vim.uv.fs_close(fd))
end

function M.uv_read_bytes(path)
	local fd = assert(vim.uv.fs_open(path, "r", 438))
	local bytes = assert(vim.uv.fs_read(fd, assert(vim.uv.fs_fstat(fd)).size, 0))
	assert(vim.uv.fs_close(fd))
	return bytes
end

-- Types keys as a user would and runs what they trigger before returning.
function M.feed(keys)
	vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "xt", false)
end

function M.buf_text(bufnr)
	return table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "\n")
end

-- Inject a physical spawn failure after the logical command has been selected.
-- Windows may launch a helper, so tests must not match VCS argv at vim.system.
function M.failed_system_spawn(start, args, opts, done)
	local system = vim.system
	vim.system = function()
		error("injected spawn failure")
	end
	local ok, result = pcall(start, args, opts, done)
	vim.system = system
	assert(ok, result)
	return result
end

-- Argv for a clean headless Neovim child, followed by `...`.
function M.nvim(...)
	return { vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE", ... }
end

function M.exec(args, cwd)
	local result = vim.system(args, { cwd = cwd, text = true }):wait()
	assert(result.code == 0, table.concat(args, " ") .. "\n" .. (result.stderr or ""))
	return result.stdout or ""
end

-- Runs git with `...` in `root` and returns its trimmed output.
function M.git(root, ...)
	return vim.trim(M.exec(vim.list_extend({ "git" }, { ... }), root))
end

-- Calls start(callback), waits for the callback, and returns its arguments.
---@return any ...
function M.await(start, msg, timeout)
	local result
	start(function(...)
		result = vim.F.pack_len(...)
	end)
	assert(
		vim.wait(timeout or 15000, function()
			return result ~= nil
		end, 10),
		msg or "operation did not finish"
	)
	return vim.F.unpack_len(result)
end

-- Repository discovery is asynchronous at runtime. Tests wait for the same path.
function M.discover(root, max_depth)
	local done, specs, err, problems
	require("lazyvcs.source_control.model").discover_async(root, max_depth, function(value, failure, discovery_problems)
		done, specs, err, problems = true, value, failure, discovery_problems
	end)
	assert(
		vim.wait(15000, function()
			return done
		end, 10),
		"repository discovery did not finish"
	)
	assert(specs, err)
	return specs, problems
end

-- Build file URLs with three slashes before Windows drive letters; otherwise SVN treats
-- the drive as a URL authority.
function M.file_url(path)
	local normalized = vim.fs.normalize(path)
	if normalized:sub(1, 1) == "/" then
		return "file://" .. normalized
	end
	return "file:///" .. normalized
end

function M.make_git_fixture()
	local root = tempdir()

	M.git_init(root)

	local file = join(root, "sample.txt")
	M.write_file(file, "one\ntwo\nthree\n")
	M.exec({ "git", "add", "sample.txt" }, root)
	M.exec({ "git", "commit", "-m", "init" }, root)
	M.write_file(file, "one\nchanged\nthree\n")

	return { root = root, file = file }
end

function M.make_git_transfer_fixture()
	local root = tempdir()

	M.git_init(root)

	local file1 = join(root, "alpha.txt")
	local file2 = join(root, "beta.txt")
	local base1 = { "one", "two", "three", "four", "five" }
	local base2 = { "red", "blue", "green", "yellow", "orange" }
	M.write_file(file1, table.concat(base1, "\n") .. "\n")
	M.write_file(file2, table.concat(base2, "\n") .. "\n")
	M.exec({ "git", "add", "alpha.txt", "beta.txt" }, root)
	M.exec({ "git", "commit", "-m", "init" }, root)
	M.write_file(file1, "one\nchanged\nthree\nfour\nfive\n")
	M.write_file(file2, "red\nblue\ngreen\namber\norange\nviolet\n")

	return { root = root, file1 = file1, file2 = file2, base1 = base1, base2 = base2 }
end

function M.make_git_markdown_transfer_fixture()
	local root = tempdir()
	local lua_root = join(root, "lua", "lazyvcs")
	vim.fn.mkdir(lua_root, "p")

	M.git_init(root)

	local lua_file = join(lua_root, "actions.lua")
	local readme = join(root, "README.md")
	local lua_base = { "local M = {}", "function M.demo()", "  return 'base'", "end", "return M" }
	local readme_base = { "# lazyvcs.nvim", "", "Base line", "", "- alpha", "- beta" }
	M.write_file(lua_file, table.concat(lua_base, "\n") .. "\n")
	M.write_file(readme, table.concat(readme_base, "\n") .. "\n")
	M.exec({ "git", "add", "README.md", "lua/lazyvcs/actions.lua" }, root)
	M.exec({ "git", "commit", "-m", "init" }, root)
	M.write_file(lua_file, "local M = {}\nfunction M.demo()\n  return 'changed'\nend\nreturn M\n")
	M.write_file(readme, "# lazyvcs.nvim\n\nChanged line\n\n- alpha\n- gamma\n")

	return { root = root, file1 = lua_file, file2 = readme, base1 = lua_base, base2 = readme_base }
end

function M.svn_on_path()
	local is_win = vim.fn.has("win32") == 1
	local sep = is_win and ";" or ":"
	local path_env = vim.env.PATH or ""
	local pathext = {}
	if is_win then
		for ext in (vim.env.PATHEXT or ".EXE;.CMD;.BAT;.COM"):gmatch("[^;]+") do
			ext = vim.trim(ext)
			if ext ~= "" then
				local lower, upper = ext:lower(), ext:upper()
				pathext[#pathext + 1] = lower
				if upper ~= lower then
					pathext[#pathext + 1] = upper
				end
			end
		end
	end
	local function has_tool(dir, name)
		local base = dir:gsub("[/\\]+$", "") .. "/" .. name
		if not is_win then
			local st = vim.uv.fs_stat(base)
			return st ~= nil and st.type == "file" and vim.uv.fs_access(base, "X") == true
		end
		for _, ext in ipairs(pathext) do
			local st = vim.uv.fs_stat(base .. ext)
			if st ~= nil and st.type == "file" then
				return true
			end
		end
		local st = vim.uv.fs_stat(base)
		return st ~= nil and st.type == "file"
	end
	local found_svn, found_svnadmin = false, false
	for entry in path_env:gmatch("[^" .. sep .. "]+") do
		local dir = vim.trim(entry)
		if is_win then
			dir = dir:gsub('^"(.*)"$', "%1")
		end
		if dir ~= "" then
			if not found_svn and has_tool(dir, "svn") then
				found_svn = true
			end
			if not found_svnadmin and has_tool(dir, "svnadmin") then
				found_svnadmin = true
			end
			if found_svn and found_svnadmin then
				return true
			end
		end
	end
	return false
end

function M.require_svn(label)
	if vim.fn.executable("svn") == 1 and vim.fn.executable("svnadmin") == 1 then
		return true
	end
	if
		vim.fn.executable == native_executable
		and vim.fn.has("win32") == 1
		and (vim.env.PATH or ""):find('"', 1, true)
		and M.svn_on_path()
	then
		return true
	end
	local exec_info = type(debug) == "table" and debug.getinfo and debug.getinfo(vim.fn.executable, "S")
	local exec_src = exec_info
			and (tostring(exec_info.short_src or "?") .. ":" .. tostring(exec_info.linedefined or "?"))
		or "unknown"
	local diag = string.format(
		"label=%s executable(svn)=%s executable(svnadmin)=%s exepath(svn)=%q exepath(svnadmin)=%q svn_on_path=%s cwd=%q exec_src=%s PATH=%q",
		tostring(label or "svn"),
		tostring(vim.fn.executable("svn")),
		tostring(vim.fn.executable("svnadmin")),
		tostring(vim.fn.exepath("svn")),
		tostring(vim.fn.exepath("svnadmin")),
		tostring(M.svn_on_path()),
		tostring(vim.fn.getcwd()),
		exec_src,
		tostring(vim.env.PATH or "")
	)
	if vim.env.LAZYVCS_REQUIRE_SVN == "1" then
		error("SVN required (LAZYVCS_REQUIRE_SVN=1) but unavailable: " .. diag, 0)
	end
	error({ lazyvcs_skip = (label or "svnadmin not installed — SVN tests skipped") .. " (" .. diag .. ")" }, 0)
end

function M.make_svn_fixture()
	M.require_svn()

	local root = tempdir()
	local repo = join(root, "repo")
	local seed = join(root, "seed")
	local wc = join(root, "wc")

	vim.fn.mkdir(root, "p")
	vim.fn.mkdir(seed, "p")
	M.exec({ "svnadmin", "create", repo }, root)

	local file = join(seed, "sample.txt")
	M.write_file(file, "one\ntwo\nthree\n")
	M.exec({ "svn", "import", seed, M.file_url(repo), "-m", "init" }, root)
	M.exec({ "svn", "checkout", M.file_url(repo), wc }, root)

	local wc_file = join(wc, "sample.txt")
	M.write_file(wc_file, "one\nchanged\nthree\n")

	return { root = wc, file = wc_file, repo = repo }
end

function M.make_svn_added_fixture()
	M.require_svn()

	local root = tempdir()
	local repo = join(root, "repo")
	local wc = join(root, "wc")

	vim.fn.mkdir(root, "p")
	M.exec({ "svnadmin", "create", repo }, root)
	M.exec({ "svn", "checkout", M.file_url(repo), wc }, root)

	local wc_file = join(wc, "added.txt")
	M.write_file(wc_file, "alpha\nbeta\n")
	M.exec({ "svn", "add", "added.txt" }, wc)

	return { root = wc, file = wc_file, repo = repo }
end

function M.make_git_remote_fixture()
	local root = tempdir()
	local origin = join(root, "origin.git")
	local seed = join(root, "seed")
	local clone = join(root, "clone")

	vim.fn.mkdir(root, "p")
	vim.fn.mkdir(seed, "p")
	M.exec({ "git", "init", "--bare", origin }, root)
	M.git_init(seed)

	local seed_file = join(seed, "sample.txt")
	M.write_file(seed_file, "one\ntwo\n")
	M.exec({ "git", "add", "sample.txt" }, seed)
	M.exec({ "git", "commit", "-m", "init" }, seed)
	M.exec({ "git", "branch", "-M", "main" }, seed)
	M.exec({ "git", "remote", "add", "origin", origin }, seed)
	M.exec({ "git", "push", "-u", "origin", "main" }, seed)
	M.exec({ "git", "--git-dir", origin, "symbolic-ref", "HEAD", "refs/heads/main" }, root)

	M.exec({ "git", "clone", origin, clone }, root)
	M.git_identity(clone)

	local clone_file = join(clone, "sample.txt")
	M.write_file(clone_file, "one\ntwo\nthree\n")
	M.exec({ "git", "commit", "-am", "ahead" }, clone)

	return { root = clone, file = clone_file, origin = origin }
end

function M.make_git_switch_fixture()
	local root = tempdir()
	local origin = join(root, "origin.git")
	local seed = join(root, "seed")
	local clone = join(root, "clone")

	vim.fn.mkdir(root, "p")
	vim.fn.mkdir(seed, "p")
	M.exec({ "git", "init", "--bare", origin }, root)
	M.git_init(seed)

	M.write_file(join(seed, "sample.txt"), "one\ntwo\n")
	M.exec({ "git", "add", "sample.txt" }, seed)
	M.exec({ "git", "commit", "-m", "init" }, seed)
	M.exec({ "git", "branch", "-M", "main" }, seed)
	M.exec({ "git", "remote", "add", "origin", origin }, seed)
	M.exec({ "git", "push", "-u", "origin", "main" }, seed)
	M.exec({ "git", "--git-dir", origin, "symbolic-ref", "HEAD", "refs/heads/main" }, root)

	M.exec({ "git", "checkout", "-b", "feature/remote" }, seed)
	M.write_file(join(seed, "remote.txt"), "remote branch\n")
	M.exec({ "git", "add", "remote.txt" }, seed)
	M.exec({ "git", "commit", "-m", "remote branch" }, seed)
	M.exec({ "git", "push", "-u", "origin", "feature/remote" }, seed)
	M.exec({ "git", "checkout", "main" }, seed)

	M.exec({ "git", "clone", origin, clone }, root)
	M.git_identity(clone)

	M.exec({ "git", "checkout", "-b", "feature/local" }, clone)
	M.write_file(join(clone, "local.txt"), "local branch\n")
	M.exec({ "git", "add", "local.txt" }, clone)
	M.exec({ "git", "commit", "-m", "local branch" }, clone)
	M.exec({ "git", "checkout", "main" }, clone)
	M.exec({ "git", "tag", "v1.0.0" }, clone)
	M.exec({ "git", "fetch", "--all", "--prune" }, clone)

	return { root = clone, origin = origin }
end

function M.make_svn_transfer_fixture()
	M.require_svn()

	local root = tempdir()
	local repo = join(root, "repo")
	local seed = join(root, "seed")
	local wc = join(root, "wc")

	vim.fn.mkdir(root, "p")
	vim.fn.mkdir(seed, "p")
	M.exec({ "svnadmin", "create", repo }, root)

	local file1 = join(seed, "alpha.txt")
	local file2 = join(seed, "beta.txt")
	local base1 = { "one", "two", "three", "four", "five" }
	local base2 = { "red", "blue", "green", "yellow", "orange" }
	M.write_file(file1, table.concat(base1, "\n") .. "\n")
	M.write_file(file2, table.concat(base2, "\n") .. "\n")
	M.exec({ "svn", "import", seed, M.file_url(repo), "-m", "init" }, root)
	M.exec({ "svn", "checkout", M.file_url(repo), wc }, root)

	local wc_file1 = join(wc, "alpha.txt")
	local wc_file2 = join(wc, "beta.txt")
	local wc_added = join(wc, "added.txt")
	local wc_untracked = join(wc, "scratch.txt")
	M.write_file(wc_file1, "one\nchanged\nthree\nfour\nfive\n")
	M.write_file(wc_file2, "red\nblue\ngreen\namber\norange\nviolet\n")
	M.write_file(wc_added, "new\nfile\n")
	M.write_file(wc_untracked, "scratch\nfile\n")
	M.exec({ "svn", "add", "added.txt" }, wc)

	return {
		root = wc,
		file1 = wc_file1,
		file2 = wc_file2,
		added = wc_added,
		untracked = wc_untracked,
		base1 = base1,
		base2 = base2,
	}
end

function M.make_svn_update_fixture()
	M.require_svn()

	local root = tempdir()
	local repo = join(root, "repo")
	local seed = join(root, "seed")
	local wc = join(root, "wc")
	local peer = join(root, "peer")

	vim.fn.mkdir(root, "p")
	vim.fn.mkdir(seed, "p")
	M.exec({ "svnadmin", "create", repo }, root)

	local file = join(seed, "sample.txt")
	M.write_file(file, "one\ntwo\nthree\n")
	M.exec({ "svn", "import", seed, M.file_url(repo), "-m", "init" }, root)
	M.exec({ "svn", "checkout", M.file_url(repo), wc }, root)
	M.exec({ "svn", "checkout", M.file_url(repo), peer }, root)

	local peer_file = join(peer, "sample.txt")
	M.write_file(peer_file, "one\nupdated\nthree\n")
	M.exec({ "svn", "commit", "-m", "remote change", peer }, peer)

	return { root = wc, file = join(wc, "sample.txt"), peer = peer, repo = repo }
end

function M.make_svn_switch_fixture()
	M.require_svn()

	local root = tempdir()
	local repo = join(root, "repo")
	local seed = join(root, "seed")
	local wc = join(root, "wc")

	vim.fn.mkdir(root, "p")
	vim.fn.mkdir(join(seed, "trunk"), "p")
	vim.fn.mkdir(join(seed, "branches", "release"), "p")
	vim.fn.mkdir(join(seed, "tags", "v1.0.0"), "p")
	M.exec({ "svnadmin", "create", repo }, root)

	M.write_file(join(seed, "trunk", "sample.txt"), "trunk\n")
	M.write_file(join(seed, "branches", "release", "sample.txt"), "release\n")
	M.write_file(join(seed, "tags", "v1.0.0", "sample.txt"), "tag\n")
	M.exec({ "svn", "import", seed, M.file_url(repo), "-m", "init" }, root)
	M.exec({ "svn", "checkout", M.file_url(repo) .. "/trunk", wc }, root)

	return {
		root = wc,
		repo = repo,
		trunk_url = M.file_url(repo) .. "/trunk",
		release_url = M.file_url(repo) .. "/branches/release",
		tag_url = M.file_url(repo) .. "/tags/v1.0.0",
	}
end

function M.make_git_source_control_fixture()
	local root = tempdir()

	local git_dirty = join(root, "apps", "git-dirty")
	vim.fn.mkdir(git_dirty, "p")
	M.git_init(git_dirty)
	M.write_file(join(git_dirty, "sample.txt"), "one\ntwo\nthree\n")
	M.exec({ "git", "add", "sample.txt" }, git_dirty)
	M.exec({ "git", "commit", "-m", "init" }, git_dirty)
	M.write_file(join(git_dirty, "sample.txt"), "one\nchanged\nthree\n")

	local git_clean = join(root, "libs", "git-clean")
	vim.fn.mkdir(git_clean, "p")
	M.git_init(git_clean)
	M.write_file(join(git_clean, "clean.txt"), "alpha\nbeta\n")
	M.exec({ "git", "add", "clean.txt" }, git_clean)
	M.exec({ "git", "commit", "-m", "init" }, git_clean)

	return { root = root, git_dirty = git_dirty, git_clean = git_clean }
end

-- The Git fixture plus a modified SVN working copy under platform/projects.
function M.make_mixed_source_control_fixture()
	M.require_svn()
	local fixture = M.make_git_source_control_fixture()
	local root = fixture.root

	local svn_root = join(root, "platform")
	local svn_repo = join(root, "svn-repo")
	local svn_seed = join(root, "svn-seed")
	local svn_wc = join(svn_root, "projects")
	vim.fn.mkdir(svn_seed, "p")
	M.exec({ "svnadmin", "create", svn_repo }, root)
	M.write_file(join(svn_seed, "app.txt"), "red\nblue\ngreen\n")
	M.exec({ "svn", "import", svn_seed, M.file_url(svn_repo), "-m", "init" }, root)
	vim.fn.mkdir(svn_root, "p")
	M.exec({ "svn", "checkout", M.file_url(svn_repo), svn_wc }, root)
	M.write_file(join(svn_wc, "app.txt"), "red\nteal\ngreen\n")

	fixture.svn_wc = svn_wc
	return fixture
end

return M
