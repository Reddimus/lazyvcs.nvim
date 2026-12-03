local common = require("lazyvcs.backends.comparison")
local util = require("lazyvcs.util")
local M = {}

local schedule = common.schedule_read

-- Expand only native unversioned rows. lstat keeps directory symlinks as entries.
function M.expand(task, repo, entries, callback, opts)
	opts = opts or {}
	local items, seen = {}, {}
	local identities = opts.capture_identity and {} or nil
	if opts.selected_path then
		local selected = util.relative_literal_path(repo.root, opts.selected_path, opts.ignorecase)
		if not selected then
			return callback(nil, "Selected untracked path is outside the working copy")
		end
		for component in selected:gmatch("[^/]+") do
			if component == ".git" or component == ".svn" then
				return callback(items, nil, identities)
			end
		end
	end
	local pending, switched = {}, {}
	for _, entry in ipairs(entries) do
		if entry.switched or entry.wc_item == "external" then
			switched[#switched + 1] = { path = entry.path, recursive = entry.wc_item == "external" }
		end
		if entry.wc_item == "unversioned" then
			local relpath = common.relative(entry.path) and entry.path
				or util.relative_literal_path(repo.root, entry.path, opts.ignorecase)
			local admin = false
			if relpath then
				local normalized_rel = vim.fn.has("win32") == 1 and relpath:gsub("\\", "/") or relpath
				for component in normalized_rel:gmatch("[^/]+") do
					if component == ".git" or component == ".svn" then
						admin = true
						break
					end
				end
			end
			if not admin then
				pending[#pending + 1] = util.normalize_literal_path(
					common.relative(entry.path) and (repo.root .. "/" .. entry.path) or entry.path
				)
			end
		end
	end
	local cursor, scanned = 0, 0
	local ignored
	local function visit()
		cursor = cursor + 1
		local path = pending[cursor]
		if not path then
			return callback(items, nil, identities)
		end
		local toward = opts.selected_path and util.relative_literal_path(path, opts.selected_path, opts.ignorecase)
		if
			opts.selected_path
			and not toward
			and not util.relative_literal_path(opts.selected_path, path, opts.ignorecase)
		then
			return visit()
		end
		(opts.lstat or vim.uv.fs_lstat)(path, function(stat_err, stat)
			schedule(task, function()
				if not task:is_active() then
					return
				end
				if stat_err then
					if not opts.missing_is_error and tostring(stat_err):match("^ENOENT[: ]") then
						visit()
						return
					end
					callback(nil, stat_err)
					return
				end
				if toward and toward ~= "." and stat.type ~= "directory" then
					return callback(nil, "Selected patch ancestor is no longer a directory")
				end
				if stat.type == "directory" then
					local function scan()
						-- Native status proved the seed unversioned. Follow only the selected
						-- ancestor chain, checking the same ignores and markers as a full walk.
						if toward and toward ~= "." then
							local name = assert(toward:match("^[^/]+"))
							scanned = scanned + 1
							if name ~= ".svn" and name ~= ".git" and not ignored(path .. "/" .. name, name) then
								pending[#pending + 1] = path .. "/" .. name
							end
							if #pending > 10000 or scanned > 100000 then
								return callback(
									nil,
									"Untracked discovery exceeded its path limit; narrow the patch path"
								)
							end
							return visit()
						end
						vim.uv.fs_scandir(path, function(scan_err, handle)
							local consume
							consume = function()
								if not task:is_active() then
									return
								end
								if not handle then
									if not opts.missing_is_error and tostring(scan_err):match("^ENOENT[: ]") then
										visit()
										return
									end
									callback(nil, scan_err)
									return
								end
								for _ = 1, 128 do
									local name = vim.uv.fs_scandir_next(handle)
									if not name then
										visit()
										return
									end
									scanned = scanned + 1
									if name ~= ".svn" and name ~= ".git" and not ignored(path .. "/" .. name, name) then
										pending[#pending + 1] = path .. "/" .. name
									end
									if #pending > 10000 or scanned > 100000 then
										callback(
											nil,
											"Untracked discovery exceeded its path limit; exclude untracked files or narrow the working copy"
										)
										return
									end
								end
								schedule(task, consume)
							end
							schedule(task, consume)
						end)
					end
					-- Follow administrative markers only; directory entries above stay literal.
					vim.uv.fs_stat(path .. "/.svn", function(svn_err, svn)
						schedule(task, function()
							if svn and svn.type == "directory" then
								visit()
								return
							end
							if svn_err and not tostring(svn_err):match("^ENOENT[: ]") then
								callback(nil, svn_err)
								return
							end
							vim.uv.fs_stat(path .. "/.git", function(git_err, git)
								schedule(task, function()
									if git and (git.type == "file" or git.type == "directory") then
										visit()
									elseif git_err and not tostring(git_err):match("^ENOENT[: ]") then
										callback(nil, git_err)
									else
										scan()
									end
								end)
							end)
						end)
					end)
					return
				end
				if opts.files_only and stat.type ~= "file" then
					return visit()
				end
				local relpath = util.relative_literal_path(repo.root, path, opts.ignorecase)
				if not relpath then
					return visit()
				end
				if not seen[relpath] then
					items[#items + 1] = relpath
					seen[relpath] = true
					if identities then
						---@cast stat table
						identities[relpath] = {
							type = stat.type,
							dev = stat.dev,
							ino = stat.ino,
							identity = stat.identity,
							directory_reparse = stat.directory_reparse,
						}
					end
				end
				visit()
			end)
		end)
	end
	if #pending == 0 then
		return callback(items, nil, identities)
	end
	require("lazyvcs.backends.svn_ignore").load(task, repo, function(predicate, ignore_err)
		if not predicate then
			return callback(nil, ignore_err)
		end
		ignored = predicate
		visit()
	end, switched)
end

return M
