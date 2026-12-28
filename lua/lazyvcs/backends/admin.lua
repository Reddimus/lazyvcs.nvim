-- Administrative directory and explicit Git worktree marker scans used by
-- repository ownership resolution.
local util = require("lazyvcs.util")
local executable = require("lazyvcs.backends.executable")
local selectors = require("lazyvcs.process_options")

local M = {}

-- Look for SVN before launching `svn info` on Git files. If Git itself
-- is unavailable, check for .git directories and worktree pointer files
-- before allowing an enclosing SVN working copy to handle a write.
local markers = { git = { ".git" }, svn = { ".svn", "_svn" } }

local function ancestors(path, visit)
	while path do
		local found = visit(path)
		if found then
			return found
		end
		local parent = vim.fs.dirname(path)
		path = parent ~= path and parent or nil
	end
	return false
end

-- Let the command decide if a read fails. Only a missing path or a
-- non-directory rules out a marker at that location.
local function inconclusive(err)
	local code = err and err:match("^[^: ]+")
	return code and code ~= "ENOENT" and code ~= "ENOTDIR"
end

-- With no SVN command, an empty leftover directory must not block Git.
-- Keep both modern and pre-1.7 working copies, including unreadable ones.
local function svn_metadata(dir, read, task)
	if task then
		local available = read(function(_, cb)
			executable.check_async(task, "svn", function(present)
				cb(nil, present)
			end)
		end, "svn")
		if available then
			return true
		end
	elseif executable.available("svn") then
		return true
	end
	for _, file in ipairs({ "wc.db", "entries", "format" }) do
		local stat, err = read(vim.uv.fs_stat, dir .. "/" .. file)
		if stat or inconclusive(err) then
			return true
		end
	end
	return false
end

local function find_admin(path, name, read, task)
	return ancestors(path, function(current)
		for _, admin in ipairs(markers[name]) do
			local entry = current .. "/" .. admin
			local stat, err = read(vim.uv.fs_stat, entry)
			if inconclusive(err) then
				return true
			elseif stat then
				if name == "git" or (stat.type == "directory" and svn_metadata(entry, read, task)) then
					return current
				end
			else
				local link, link_err = read(vim.uv.fs_lstat, entry)
				if inconclusive(link_err) or (link and link.type == "link") then
					return true
				end
			end
		end
	end)
end

-- A parent .git may redirect into the SVN checkout via core.worktree.
-- Only use its directory as the root when we can exclude that case.
local function implicit_git_root(real, admin, read, task)
	if not real or type(admin) ~= "string" or executable.cached("git") ~= false then
		return admin ~= false
	end
	local svn = find_admin(real, "svn", read, task)
	if
		type(svn) ~= "string"
		or svn == admin
		or not util.relative_literal_path(admin, svn, vim.fn.has("win32") == 1)
	then
		return true
	end
	local parent = vim.fs.dirname(admin)
	if parent and parent ~= admin and find_admin(parent, "git", read, task) then
		return true
	end
	return require("lazyvcs.backends.git_index").default_worktree(admin, read, task) and admin or true
end

function M.selectors_match(shared)
	if not shared or vim.deep_equal(shared.git_selectors, selectors.git_selectors()) then
		return true
	end
	shared.drifted = true
	return false
end

local function git_work_tree(real, admin, read, task, shared)
	if not M.selectors_match(shared) then
		return true
	end
	local env = shared and shared.git_selectors or vim.env
	local git_dir, tree = env.GIT_DIR, env.GIT_WORK_TREE
	if admin == true or not git_dir or git_dir == "" or not tree or tree == "" then
		return implicit_git_root(real, admin, read, task)
	end
	local absolute = util.absolute_literal_path(tree)
	if not absolute or not real then
		return true
	end
	local root, err = read(vim.uv.fs_realpath, absolute)
	if inconclusive(err) or not M.selectors_match(shared) then
		return true
	end
	root = root or absolute
	local windows = vim.fn.has("win32") == 1
	-- Child processes drop the selectors outside the tree and inside
	-- nested repositories. A .git at or above the tree does not override it.
	if not util.relative_literal_path(root, real, windows) then
		return implicit_git_root(real, admin, read, task)
	end
	if admin and not util.relative_literal_path(admin, root, windows) then
		return true
	end
	return root
end

local function inside_admin(dir, name, read, task, shared)
	local admin = find_admin(dir, name, read, task)
	if admin == true then
		return true
	end
	-- A new directory has no real path yet; resolve its nearest existing parent.
	local real, existing, err
	ancestors(dir, function(current)
		existing = current
		real, err = read(vim.uv.fs_realpath, current)
		return real ~= nil or inconclusive(err)
	end)
	real = real and util.normalize_literal_path(real)
	if inconclusive(err) then
		return true
	end
	-- The visible and physical ancestors of a symlink can belong to
	-- different working copies. Only the latter can prove containment.
	if real and real ~= existing then
		admin = find_admin(real, name, read, task)
	end
	if name == "git" then
		return git_work_tree(real, admin, read, task, shared)
	end
	return admin
end

local function read_sync(method, path)
	return method(path)
end

function M.inside_admin_sync(dir, name)
	return inside_admin(dir, name, read_sync)
end

function M.inside_admin_async(dir, name, task, done, shared)
	util.walk_async(task, function(read)
		return inside_admin(dir, name, read, task, shared)
	end, done)
end

return M
