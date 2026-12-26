-- Metadata checks shared by native Git additions and SVN's descriptor reader.
local util = require("lazyvcs.util")
local fs = require("lazyvcs.file_io")
local M = {}

M.identity = fs.identity

function M.identified(entry, allow_link)
	return M.identity(entry)
		and (entry.type == "file" or allow_link and entry.type == "link" and not entry.directory_reparse)
end

M.same = fs.same

local function is_enoent(err)
	return err == "ENOENT" or tostring(err):match("^ENOENT[: ]") ~= nil
end

local function is_unresolvable_link_error(err)
	return is_enoent(err) or err == "ELOOP" or tostring(err):match("^ELOOP[: ]") ~= nil
end

---Return whether `candidate` is a mixed/uppercase spelling of `.git` or `.svn`
---that physically resolves to the same administrative marker as its lowercase name.
---`done(alias, err)` receives `(boolean?, string?)`; on verification error `alias` is `nil`.
---@param candidate string
---@param cache table<string, boolean>
---@param later fun(fn: fun())
---@param done fun(alias: boolean?, err: string?)
function M.administration_alias(candidate, cache, later, done)
	local name = vim.fs.basename(candidate)
	local lower = name:lower()
	if name == lower or (lower ~= ".svn" and lower ~= ".git") then
		return done(false)
	end
	if cache[candidate] ~= nil then
		return done(cache[candidate])
	end
	local function resolved(path, callback)
		vim.uv.fs_realpath(path, function(err, physical)
			later(function()
				if not physical then
					return callback(nil, err)
				end
				fs.fs_lstat(util.normalize_literal_path(physical), function(stat_err, entry)
					later(function()
						callback(entry, stat_err)
					end)
				end)
			end)
		end)
	end
	local function finish(value)
		cache[candidate] = value
		done(value)
	end
	-- Case alone does not identify administration on case-sensitive filesystems.
	-- Resolve only these marker names, then compare authoritative provider IDs.
	resolved(vim.fs.dirname(candidate) .. "/" .. lower, function(marker, err)
		if err and (marker or not is_enoent(err)) then
			return done(nil, err)
		end
		if not marker then
			if is_enoent(err) then
				return finish(false)
			end
			return done(nil, err or "Patch administration marker is unverifiable")
		end
		if marker.type ~= "directory" and not (lower == ".git" and marker.type == "file") then
			return finish(false)
		end
		if not M.identity(marker) then
			return done(nil, "Patch administration marker has no verifiable identity")
		end
		resolved(candidate, function(entry, entry_err)
			if entry_err and is_unresolvable_link_error(entry_err) then
				-- A dangling symlink or symlink loop cannot resolve to the live
				-- administrative marker; check lstat so callers can classify it.
				return fs.fs_lstat(candidate, function(lstat_err, link_entry)
					later(function()
						if not lstat_err and link_entry and link_entry.type == "link" then
							return finish(false)
						end
						done(nil, entry_err)
					end)
				end)
			end
			if entry_err or not M.identity(entry) then
				return done(nil, entry_err or "Patch administration alias has no verifiable identity")
			end
			finish(M.same(marker, entry))
		end)
	end)
end

function M.parent(task, parent, guard, done)
	if not task:is_active() then
		return
	end
	vim.uv.fs_realpath(parent, function(err, physical)
		vim.schedule(guard(function()
			if not physical then
				return task:finish(nil, err)
			end
			physical = util.normalize_literal_path(physical)
			if physical == parent then
				return done()
			end
			local function fail(reason)
				return task:finish(nil, reason or "Patch file parent changed; retry or narrow the patch path")
			end
			local function prefixes(path)
				if path:sub(1, 1) ~= "/" and not path:match("^%a:/") then
					return nil
				end
				local result = {}
				while true do
					result[#result + 1] = path
					local next_parent = vim.fs.dirname(path)
					if next_parent == path then
						return result
					end
					path = next_parent
				end
			end
			local lexical, canonical = prefixes(parent), prefixes(physical)
			if not lexical or not canonical or #lexical ~= #canonical or lexical[#lexical] ~= canonical[#canonical] then
				return fail()
			end
			local component = #lexical
			while component > 0 and lexical[component] == canonical[component] do
				component = component - 1
			end
			local function directory(entry)
				return entry and entry.type == "directory" and M.identity(entry)
			end
			-- A native spelling alias is valid only when every differing prefix
			-- names the same directory without traversing a link or junction.
			local next_component
			next_component = task:guard(function()
				if component == 0 then
					return done()
				end
				fs.fs_lstat(lexical[component], function(left_err, left)
					vim.schedule(guard(function()
						if left_err or not directory(left) then
							return fail(left_err)
						end
						fs.fs_lstat(canonical[component], function(right_err, right)
							vim.schedule(guard(function()
								if right_err or not directory(right) or not M.same(left, right) then
									return fail(right_err)
								end
								component = component - 1
								next_component()
							end))
						end)
					end))
				end)
			end)
			next_component()
		end))
	end)
end

function M.check(task, file, expected, guard, done)
	if not task:is_active() then
		return
	end
	local parent = vim.fs.dirname(file)
	fs.fs_lstat(
		file,
		util.safe_callback(function(err, entry)
			local ok, call_err = pcall(task:guard(function()
				if not M.identified(entry, true) or expected and not M.same(entry, expected) then
					return vim.schedule(guard(function()
						task:finish(nil, err or "Patch file changed; retry or narrow the patch path")
					end))
				end
				M.parent(task, parent, guard, function()
					done({
						type = entry.type,
						dev = entry.dev,
						ino = entry.ino,
						identity = entry.identity,
						directory_reparse = entry.directory_reparse,
					})
				end)
			end))
			if not ok then
				vim.schedule(guard(function()
					task:finish(nil, tostring(call_err))
				end))
			end
		end)
	)
end

return M
