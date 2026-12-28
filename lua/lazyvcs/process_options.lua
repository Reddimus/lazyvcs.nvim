-- Child environment and argv rules for Git and SVN commands: stable C-locale
-- diagnostics, GIT_DIR/GIT_WORK_TREE kept only inside their work tree, literal
-- pathspecs and non-interactive SVN.
local M = {}

-- The path helpers used here belong to lazyvcs.util. Look them up per call:
-- callers and tests replace its fields, such as canonical_path.
local function util()
	return require("lazyvcs.util")
end

-- Cache .git presence per directory. Entries expire like negative backend
-- resolutions, so a new or removed nested repository is seen without a restart.
local GIT_ENTRY_TTL_MS = 5000
local GIT_ENTRY_LIMIT = 512
local git_entries, git_entry_count = {}, 0
local git_work_tree_cache, sequence = { order = 0 }, 0

-- Async reads can finish out of order. Only completed reads supersede a
-- snapshot, so a stalled or cancelled probe cannot block a fresh result.
local function next_order()
	sequence = sequence + 1
	return sequence
end

local function has_git_entry(directory, read)
	local now = vim.uv.now()
	local cached = git_entries[directory]
	if not read and cached and now - cached.at < GIT_ENTRY_TTL_MS then
		return cached.found
	end
	local entries, order = git_entries, next_order()
	local path = directory .. "/.git"
	local stat, problem
	if read then
		stat, problem = read(vim.uv.fs_stat, path)
		if problem then
			order = 0
		end
	else
		stat = vim.uv.fs_stat(path)
	end
	local found = stat ~= nil and (stat.type == "directory" or stat.type == "file")
	if not problem and entries == git_entries then
		local latest = entries[directory]
		if not (latest and latest.order > order) then
			if not latest then
				if git_entry_count >= GIT_ENTRY_LIMIT then
					git_entries, git_entry_count = {}, 0
				end
				git_entry_count = git_entry_count + 1
			end
			git_entries[directory] = { found = found, at = now, order = order }
		end
	end
	return found
end

---A refresh must also follow a retargeted GIT_WORK_TREE link.
function M.invalidate_git_entries()
	git_entries, git_entry_count = {}, 0
	git_work_tree_cache = { order = next_order() }
end

-- A .git file or directory between cwd and the work tree root marks a nested
-- repository. The work tree root itself is not checked.
local function inside_nested_repository(root, relative, read)
	if relative == "." then
		return false
	end
	local parts = vim.split(relative, "/", { plain = true })
	local base = root:sub(-1) == "/" and root or (root .. "/")
	for count = #parts, 1, -1 do
		if has_git_entry(base .. table.concat(parts, "/", 1, count), read) then
			return true
		end
	end
	return false
end

local function selector_path(path, read)
	if not read then
		return util().canonical_path(path)
	end
	local absolute = assert(util().absolute_literal_path(path))
	local resolved, problem = read(vim.uv.fs_realpath, absolute)
	return util().normalize_literal_path(resolved or absolute), problem
end

local function git_work_tree(environment, cwd, read)
	local git_dir, work_tree = environment.GIT_DIR, environment.GIT_WORK_TREE
	-- Git treats mixed-case names as selectors only on Windows.
	if package.config:sub(1, 1) == "\\" and not (git_dir and work_tree) then
		for key, value in pairs(environment) do
			local name = key:upper()
			if name == "GIT_DIR" then
				git_dir = git_dir or value
			elseif name == "GIT_WORK_TREE" then
				work_tree = work_tree or value
			end
		end
	end
	local base, cached = vim.uv.cwd(), git_work_tree_cache
	local function matches(item)
		return item.git_dir == git_dir and item.work_tree == work_tree and item.base == base
	end
	local selection = cached
	if read or not matches(cached) then
		selection = { git_dir = git_dir, work_tree = work_tree, base = base, order = next_order() }
		local problem
		if type(git_dir) == "string" and git_dir ~= "" and type(work_tree) == "string" and work_tree ~= "" then
			local resolved_work_tree = util().absolute_literal_path(work_tree)
			local resolved_git_dir = util().absolute_literal_path(git_dir)
			if resolved_work_tree then
				local canonical
				canonical, problem = selector_path(resolved_work_tree, read)
				selection.canonical = canonical
			end
			selection.directory = resolved_git_dir and util().normalize_literal_path(resolved_git_dir) or nil
		end
		if
			not problem
			and (selection.order > git_work_tree_cache.order or (cached == git_work_tree_cache and not matches(cached)))
		then
			git_work_tree_cache = selection
		end
	end
	local root = selection.canonical
	if not root or not cwd or cwd == "" then
		return false
	end
	local relative = util().relative_literal_path(root, selector_path(cwd, read), vim.fn.has("win32") == 1)
	return relative and not inside_nested_repository(root, relative, read) and selection or false
end

function M.git_work_tree_selection(environment, cwd)
	M.invalidate_git_entries()
	return git_work_tree(environment, cwd)
end

local function optional_entry(read, method, path)
	local value, err = read(method, path)
	if err and not (err:match("^ENOENT") or err:match("^ENOTDIR")) then
		return nil, err
	end
	return value
end

function M.nested_git_async(task, root, relative, done)
	util().walk_async(task, function(read)
		-- If a marker cannot be inspected, let Git decide from the file's
		-- directory. Only a definite miss can skip that command.
		local uncertain = false
		local function check(method, path)
			local value, err = optional_entry(read, method, path)
			uncertain = uncertain or err ~= nil
			return value, err
		end
		return inside_nested_repository(root, relative, check) or uncertain
	end, done)
end

local function absolute(path)
	if package.config:sub(1, 1) == "\\" then
		return path:match("^%a:[/\\]") or path:match("^[/\\][/\\]")
	end
	return path:sub(1, 1) == "/"
end

-- Switching windows can change :lcd. It only affects relative selectors.
function M.git_selectors()
	local tree, dir = vim.env.GIT_WORK_TREE, vim.env.GIT_DIR
	if type(tree) ~= "string" or tree == "" or type(dir) ~= "string" or dir == "" then
		return {}
	end
	local env = { GIT_WORK_TREE = tree, GIT_DIR = dir }
	if not (absolute(tree) and absolute(dir)) then
		env.base = vim.uv.cwd()
	end
	return env
end

-- Probe selectors can live on a different mount. Resolve them inside the
-- probe's deadline and pass that decision directly to its child process.
-- A writer can capture the selector identity within the same environment check.
function M.git_probe_async(task, cwd, done, observe, watch_subdir, expected_env)
	local env = expected_env or M.git_selectors()
	local explicit = env.GIT_WORK_TREE and env.GIT_DIR
	if not observe and not explicit then
		if expected_env and not vim.deep_equal(env, M.git_selectors()) then
			return task:finish(nil, "Git environment changed during repository discovery")
		end
		return done(false)
	end
	local function check_environment()
		if not vim.deep_equal(env, M.git_selectors()) then
			error("Git environment changed during repository discovery", 0)
		end
	end
	local problem, pointer, nested
	util().walk_async(task, function(read)
		local function checked_read(method, path)
			local value, err = optional_entry(read, method, path)
			if observe then
				observe(method, path, value)
			end
			if err then
				-- Keep the same fallback as a synchronous read. The result
				-- may be displayed, but cannot authorize a write.
				problem = problem or err
				return nil, err
			end
			return value
		end
		-- The walk starts on a later turn. Resolve paths from the original
		-- directory even if the user switches away and back during the read.
		check_environment()
		local selection = explicit and git_work_tree(env, cwd, checked_read) or false
		if observe and not problem then
			-- A sidebar write selects Git at the root, but a checkout
			-- appearing below it while queued can change the file's owner.
			if watch_subdir then
				nested = inside_nested_repository(cwd, watch_subdir, checked_read)
			end
			-- Record the selector Git will follow and any missing nearer
			-- markers. A linked checkout can change its .git pointer in place.
			local current = cwd
			while current do
				local path = selection and selection.directory or vim.fs.joinpath(current, ".git")
				local stat = checked_read(vim.uv.fs_stat, path)
				if stat or problem then
					pointer = stat and stat.type == "file" and path or nil
					break
				end
				local parent = vim.fs.dirname(current)
				current = not selection and parent ~= current and parent or nil
			end
			if not current then
				problem = "Cannot verify the Git directory"
			end
		end
		check_environment()
		return selection
	end, function(selection)
		done(selection, problem, pointer, nested)
	end)
end

local function apply_c_messages_locale(opts, extra)
	-- Snapshot via libuv because commands can start in fast-event callbacks.
	local environment =
		vim.tbl_extend("force", opts.clear_env and {} or vim.uv.os_environ(), extra or {}, opts.env or {})
	-- Preserve the effective character locale for hooks and filters, but keep
	-- diagnostics stable for messages parsed by the Git and SVN backends.
	local all = environment.LC_ALL
	environment.LC_ALL = nil
	if all and all ~= "" then
		for _, category in ipairs({
			"CTYPE",
			"NUMERIC",
			"TIME",
			"COLLATE",
			"MONETARY",
			"PAPER",
			"NAME",
			"ADDRESS",
			"TELEPHONE",
			"MEASUREMENT",
			"IDENTIFICATION",
		}) do
			environment["LC_" .. category] = all
		end
	end
	environment.LC_MESSAGES = "C"
	opts.clear_env = true
	opts.env = environment
	return environment
end

function M.command_options(args, opts)
	opts = vim.tbl_extend("force", {}, opts or {})
	local raw_pathspecs = opts.raw_pathspecs
	opts.raw_pathspecs = nil
	if args[1] == "git" then
		-- Preserve a dotfiles repository only within its explicit work tree and
		-- outside nested repositories.
		local environment = apply_c_messages_locale(opts, { GIT_TERMINAL_PROMPT = "0", GIT_OPTIONAL_LOCKS = "0" })
		local selection = opts.git_selection
		opts.git_selection = nil
		if selection == nil then
			selection = git_work_tree(environment, opts.cwd)
		end
		local selectors = {
			GIT_LITERAL_PATHSPECS = true,
			GIT_GLOB_PATHSPECS = true,
			GIT_NOGLOB_PATHSPECS = true,
			GIT_ICASE_PATHSPECS = true,
			GIT_DIR = true,
			GIT_WORK_TREE = true,
			GIT_COMMON_DIR = true,
			GIT_INDEX_FILE = true,
			GIT_OBJECT_DIRECTORY = true,
			GIT_ALTERNATE_OBJECT_DIRECTORIES = true,
			GIT_NAMESPACE = true,
			GIT_PREFIX = true,
			GIT_SHALLOW_FILE = true,
			GIT_GRAFT_FILE = true,
			GIT_IMPLICIT_WORK_TREE = true,
		}
		for key in pairs(environment) do
			if selectors[key:upper()] then
				environment[key] = nil
			end
		end
		-- Windows can preserve a different spelling of either inherited key.
		if selection then
			environment.GIT_DIR = selection.directory
			environment.GIT_WORK_TREE = selection.canonical
		end
		-- Git's global literal flag exports GIT_LITERAL_PATHSPECS to hooks.
		-- Use pathspec magic only for commands that accept pathspecs. Other
		-- commands (blame/check-attr/hash-object) already accept literal paths.
		local pathspec_commands = {
			add = true,
			rm = true,
			restore = true,
			checkout = true,
			reset = true,
			status = true,
			diff = true,
			["ls-files"] = true,
			log = true,
			show = true,
		}
		local command, subcommand
		local position = 2
		while position <= #args do
			local argument = args[position]
			if argument == "-c" or argument == "-C" or argument == "--git-dir" or argument == "--work-tree" then
				position = position + 2
			elseif argument:sub(1, 1) == "-" then
				position = position + 1
			else
				command = argument
				subcommand = pathspec_commands[argument] and argument
				break
			end
		end
		if command == "config" then
			local explicit_file = false
			for index = position + 1, #args do
				local argument = args[index]
				if argument == "--" then
					break
				end
				if argument == "-f" or argument == "--file" or argument:sub(1, 7) == "--file=" then
					explicit_file = true
					break
				end
			end
			if not explicit_file then
				for key in pairs(environment) do
					if key:upper() == "GIT_CONFIG" then
						environment[key] = nil
					end
				end
			end
		end
		if subcommand == "diff" then
			for index = position + 1, #args do
				if args[index] == "--" then
					break
				end
				if args[index] == "--no-index" then
					subcommand = nil
					break
				end
			end
		end
		if subcommand and not raw_pathspecs then
			local literal, rewritten = false, {}
			for _, argument in ipairs(args) do
				if literal or argument ~= "--literal-pathspecs" then
					rewritten[#rewritten + 1] = literal and (":(literal)" .. argument) or argument
				end
				if argument == "--" then
					literal = true
				end
			end
			args = rewritten
		end
	elseif args[1] == "svn" then
		apply_c_messages_locale(opts)
		if not vim.tbl_contains(args, "--non-interactive") then
			args = vim.list_extend({ "svn", "--non-interactive" }, vim.list_slice(args, 2))
		end
	end
	return opts, args
end

-- Neovim before 0.11.3 passes clear_env straight to libuv, which needs a list.
function M.system_options(opts)
	if opts.clear_env and opts.env and vim.fn.has("nvim-0.11.3") == 0 and not vim.islist(opts.env) then
		local entries = {}
		for name, value in pairs(opts.env) do
			entries[#entries + 1] = name .. "=" .. tostring(value)
		end
		return vim.tbl_extend("force", opts, { env = entries })
	end
	return opts
end

return M
