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
local git_work_tree_cache, latest_selection = {}, nil

local function has_git_entry(directory, read)
	local now = vim.uv.now()
	local cached = git_entries[directory]
	if not read and cached and now - cached.at < GIT_ENTRY_TTL_MS then
		return cached.found
	end
	local entries = git_entries
	local path = directory .. "/.git"
	local stat
	if read then
		stat = read(vim.uv.fs_stat, path)
	else
		stat = vim.uv.fs_stat(path)
	end
	local found = stat ~= nil and (stat.type == "directory" or stat.type == "file")
	if entries ~= git_entries then
		return found
	end
	if not entries[directory] then
		if git_entry_count >= GIT_ENTRY_LIMIT then
			git_entries, git_entry_count = {}, 0
		end
		git_entry_count = git_entry_count + 1
	end
	git_entries[directory] = { found = found, at = now }
	return found
end

---A refresh must also follow a retargeted GIT_WORK_TREE link.
function M.invalidate_git_entries()
	git_entries, git_entry_count = {}, 0
	git_work_tree_cache, latest_selection = {}, nil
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
	return util().normalize_literal_path(read(vim.uv.fs_realpath, absolute) or absolute)
end

local function git_work_tree(environment, cwd, read)
	local git_dir, work_tree
	for key, value in pairs(environment) do
		local name = key:upper()
		if name == "GIT_DIR" then
			git_dir = value
		elseif name == "GIT_WORK_TREE" then
			work_tree = value
		end
	end
	local base, cached = vim.uv.cwd(), git_work_tree_cache
	local selection = cached
	if read or cached.git_dir ~= git_dir or cached.work_tree ~= work_tree or cached.base ~= base then
		selection = { git_dir = git_dir, work_tree = work_tree, base = base }
		latest_selection = selection
		if type(git_dir) == "string" and git_dir ~= "" and type(work_tree) == "string" and work_tree ~= "" then
			local resolved_work_tree = util().absolute_literal_path(work_tree)
			local resolved_git_dir = util().absolute_literal_path(git_dir)
			selection.canonical = resolved_work_tree and selector_path(resolved_work_tree, read) or nil
			selection.directory = resolved_git_dir and util().normalize_literal_path(resolved_git_dir) or nil
		end
		if latest_selection == selection then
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

-- Probe selectors can live on a different mount. Resolve them inside the
-- probe's deadline and pass that decision directly to its child process.
function M.git_probe_async(task, cwd, done)
	local tree, dir = vim.env.GIT_WORK_TREE, vim.env.GIT_DIR
	if not tree or not dir then
		return done()
	end
	local base = vim.uv.cwd()
	util().walk_async(task, function(read)
		local function checked_read(method, path)
			local value, err = read(method, path)
			if err and not (err:match("^ENOENT") or err:match("^ENOTDIR")) then
				error(err, 0)
			end
			return value
		end
		local selection = git_work_tree({ GIT_WORK_TREE = tree, GIT_DIR = dir }, cwd, checked_read)
		if tree ~= vim.env.GIT_WORK_TREE or dir ~= vim.env.GIT_DIR or base ~= vim.uv.cwd() then
			error("Git environment changed during repository discovery", 0)
		end
		return selection
	end, done)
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
			GIT_DIR = not selection,
			GIT_WORK_TREE = not selection,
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
			elseif selection and key:upper() == "GIT_DIR" then
				environment[key] = selection.directory
			elseif selection and key:upper() == "GIT_WORK_TREE" then
				environment[key] = selection.canonical
			end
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
		local subcommand
		local position = 2
		while position <= #args do
			local argument = args[position]
			if argument == "-c" or argument == "-C" or argument == "--git-dir" or argument == "--work-tree" then
				position = position + 2
			elseif argument:sub(1, 1) == "-" then
				position = position + 1
			else
				subcommand = pathspec_commands[argument] and argument
				break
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
