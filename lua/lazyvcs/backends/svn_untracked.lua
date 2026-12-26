local common = require("lazyvcs.backends.comparison")
local paths = require("lazyvcs.backends.patch_path")
local util = require("lazyvcs.util")
local M = {}

local schedule = common.schedule_read

local function is_enoent(err)
	return err == "ENOENT" or tostring(err):match("^ENOENT[: ]") ~= nil
end

local function is_mixed_admin_name(name)
	local lower = name:lower()
	return name ~= lower and (lower == ".git" or lower == ".svn")
end

-- Expand only native unversioned rows. lstat keeps directory symlinks as entries.
function M.expand(task, repo, entries, callback, opts)
	opts = opts or {}
	local items, seen, aliases = {}, {}, {}
	local identities = opts.capture_identity and {} or nil
	local failed = false
	local function fail(err)
		if failed then
			return
		end
		failed = true
		callback(nil, err)
	end
	local function later(fn)
		schedule(task, fn)
	end
	local function check_alias(candidate, done)
		paths.administration_alias(candidate, aliases, later, function(alias, err)
			if err then
				if not opts.missing_is_error and is_enoent(err) then
					return done(false)
				end
				return fail(err)
			end
			done(alias)
		end)
	end
	local function path_is_admin(relpath, done)
		local normalized_rel = vim.fn.has("win32") == 1 and relpath:gsub("\\", "/") or relpath
		local candidates = {}
		local prefix
		for component in normalized_rel:gmatch("[^/]+") do
			if component == ".git" or component == ".svn" then
				return done(true)
			end
			prefix = prefix and (prefix .. "/" .. component) or component
			if is_mixed_admin_name(component) then
				candidates[#candidates + 1] = util.normalize_literal_path(repo.root .. "/" .. prefix)
			end
		end
		if #candidates == 0 then
			return done(false)
		end
		local idx = 0
		local function next_candidate()
			idx = idx + 1
			local candidate = candidates[idx]
			if not candidate then
				return done(false)
			end
			check_alias(candidate, function(alias)
				if alias then
					return done(true)
				end
				next_candidate()
			end)
		end
		next_candidate()
	end

	local pending, switched = {}, {}
	local cursor, scanned = 0, 0
	local ignored
	local function add_candidates(candidates, on_done)
		local idx = 0
		local function step()
			while true do
				idx = idx + 1
				local candidate = candidates[idx]
				if not candidate then
					return on_done()
				end
				local sync_done, sync_alias
				local continued = false
				check_alias(candidate, function(alias)
					if not continued then
						sync_done, sync_alias = true, alias
						return
					end
					if not alias then
						pending[#pending + 1] = candidate
						if #pending > 10000 then
							return fail(
								"Untracked discovery exceeded its path limit; exclude untracked files or narrow the working copy"
							)
						end
					end
					step()
				end)
				continued = true
				if failed then
					return
				end
				if not sync_done then
					return
				end
				if not sync_alias then
					pending[#pending + 1] = candidate
					if #pending > 10000 then
						return fail(
							"Untracked discovery exceeded its path limit; exclude untracked files or narrow the working copy"
						)
					end
				end
			end
		end
		step()
	end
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
				if stat_err then
					if not opts.missing_is_error and is_enoent(stat_err) then
						visit()
						return
					end
					fail(stat_err)
					return
				end
				if toward and toward ~= "." and stat.type ~= "directory" then
					return fail("Selected patch ancestor is no longer a directory")
				end
				if stat.type == "directory" then
					local function scan()
						-- Native status proved the seed unversioned. Follow only the selected
						-- ancestor chain, checking the same ignores and markers as a full walk.
						if toward and toward ~= "." then
							local name = assert(toward:match("^[^/]+"))
							scanned = scanned + 1
							if #pending > 10000 or scanned > 100000 then
								return fail("Untracked discovery exceeded its path limit; narrow the patch path")
							end
							local child = path .. "/" .. name
							if name == ".svn" or name == ".git" or ignored(child, name) then
								return visit()
							end
							return check_alias(child, function(alias)
								if not alias then
									pending[#pending + 1] = child
									if #pending > 10000 then
										return fail(
											"Untracked discovery exceeded its path limit; narrow the patch path"
										)
									end
								end
								visit()
							end)
						end
						vim.uv.fs_scandir(path, function(scan_err, handle)
							local candidates = {}
							local consume
							consume = task:guard(function()
								if not handle then
									if not opts.missing_is_error and is_enoent(scan_err) then
										visit()
										return
									end
									fail(scan_err)
									return
								end
								for _ = 1, 128 do
									local name = vim.uv.fs_scandir_next(handle)
									if not name then
										if #candidates == 0 then
											visit()
										else
											add_candidates(candidates, visit)
										end
										return
									end
									scanned = scanned + 1
									local child = path .. "/" .. name
									if name ~= ".svn" and name ~= ".git" and not ignored(child, name) then
										if is_mixed_admin_name(name) then
											candidates[#candidates + 1] = child
										else
											pending[#pending + 1] = child
										end
									end
									if #pending > 10000 or scanned > 100000 then
										fail(
											"Untracked discovery exceeded its path limit; exclude untracked files or narrow the working copy"
										)
										return
									end
								end
								schedule(task, consume)
							end)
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
							if svn_err and not is_enoent(svn_err) then
								fail(svn_err)
								return
							end
							vim.uv.fs_stat(path .. "/.git", function(git_err, git)
								schedule(task, function()
									if git and (git.type == "file" or git.type == "directory") then
										visit()
									elseif git_err and not is_enoent(git_err) then
										fail(git_err)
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

	local function check_entries()
		local entry_index = 0
		local function next_entry()
			while true do
				entry_index = entry_index + 1
				local entry = entries[entry_index]
				if not entry then
					if #pending == 0 then
						return callback(items, nil, identities)
					end
					return require("lazyvcs.backends.svn_ignore").load(task, repo, function(predicate, ignore_err)
						if not predicate then
							return fail(ignore_err)
						end
						ignored = predicate
						visit()
					end, switched)
				end
				if entry.switched or entry.wc_item == "external" then
					switched[#switched + 1] = { path = entry.path, recursive = entry.wc_item == "external" }
				end
				if entry.wc_item == "unversioned" then
					local relpath = common.relative(entry.path) and entry.path
						or util.relative_literal_path(repo.root, entry.path, opts.ignorecase)
					local full_path = util.normalize_literal_path(
						common.relative(entry.path) and (repo.root .. "/" .. entry.path) or entry.path
					)
					if not relpath then
						pending[#pending + 1] = full_path
					else
						local sync_done, sync_admin
						local continued = false
						path_is_admin(relpath, function(admin)
							if not continued then
								sync_done, sync_admin = true, admin
								return
							end
							if not admin then
								pending[#pending + 1] = full_path
							end
							next_entry()
						end)
						continued = true
						if failed then
							return
						end
						if not sync_done then
							return
						end
						if not sync_admin then
							pending[#pending + 1] = full_path
						end
					end
				end
			end
		end
		next_entry()
	end

	if opts.selected_path then
		local selected = util.relative_literal_path(repo.root, opts.selected_path, opts.ignorecase)
		if not selected then
			return fail("Selected untracked path is outside the working copy")
		end
		return path_is_admin(selected, function(admin)
			if admin then
				return callback(items, nil, identities)
			end
			check_entries()
		end)
	end
	check_entries()
end

return M
