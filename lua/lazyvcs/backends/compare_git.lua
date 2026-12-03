local common = require("lazyvcs.backends.comparison")
local util = require("lazyvcs.util")
local M = {}

-- Git writes LF on Windows too; splitting its output must preserve literal CR bytes.

local function command(task, repo, args, cb, opts)
	local argv = { "git", "--literal-pathspecs" }
	vim.list_extend(argv, args)
	common.command(task, repo, argv, cb, opts)
end

function M.context(repo, callback)
	local task = common.task(callback)
	command(task, repo, { "symbolic-ref", "--quiet", "--short", "HEAD" }, function(branch, err, raw)
		if err and (not raw or raw.code ~= 1) then
			return task:finish(nil, err)
		end
		command(
			task,
			repo,
			{ "for-each-ref", "--format=%(refname)\t%(symref)", "refs/heads", "refs/remotes" },
			function(refs, refs_err)
				if not refs then
					return task:finish(nil, refs_err)
				end
				local context = { branch = branch and util.trim(branch), candidates = {}, suggestion = nil }
				for _, line in ipairs(util.split_lines(refs)) do
					local name, target = line:match("^(.-)\t(.*)$")
					if name and target == "" then
						context.candidates[#context.candidates + 1] = name:gsub("^refs/heads/", "")
							:gsub("^refs/remotes/", "")
					end
					if name == "refs/remotes/origin/HEAD" then
						context.suggestion = target:gsub("^refs/remotes/", "")
					end
				end
				if not context.suggestion then
					for _, name in ipairs(context.candidates) do
						if name == "main" or name == "master" then
							context.suggestion = name
							break
						end
					end
				end
				task:finish(context)
			end
		)
	end)
	return task
end

function M.resolve(repo, base, callback)
	local task = common.task(callback)
	command(task, repo, { "rev-parse", "--verify", "HEAD^{commit}" }, function(head, head_err)
		if not head then
			return task:finish(nil, "A committed HEAD is required: " .. tostring(head_err))
		end
		command(task, repo, { "rev-parse", "--verify", "--end-of-options", base .. "^{commit}" }, function(oid, err)
			if not oid then
				return task:finish(nil, "Cannot resolve comparison base: " .. tostring(err))
			end
			command(task, repo, { "merge-base", "--all", util.trim(head), util.trim(oid) }, function(bases, base_err)
				if not bases then
					return task:finish(
						nil,
						"No common ancestor; check unrelated or shallow history: " .. tostring(base_err)
					)
				end
				local values = util.split_lines(bases)
				if #values ~= 1 then
					return task:finish(nil, "Multiple merge bases; select a specific ancestor commit as the base")
				end
				task:finish({ root = repo.root, vcs = "git", base = base, revision = values[1], head = util.trim(head) })
			end)
		end)
	end)
	return task
end

function M.list(snapshot, include_untracked, callback)
	local task = common.task(callback)
	command(task, snapshot, {
		"diff",
		"--no-ext-diff",
		"--no-textconv",
		"--name-status",
		"-z",
		"--find-renames",
		"-l1000",
		snapshot.revision,
		"--",
	}, function(raw, err)
		if not raw then
			return task:finish(nil, err)
		end
		local fields = vim.split(raw, "\0", { plain = true, trimempty = true })
		local items, by_path, rename_sources, i = {}, {}, {}, 1
		while i <= #fields do
			local code, path = fields[i], fields[i + 1]
			if not path then
				return task:finish(nil, "Invalid Git comparison output")
			end
			local item = { status = code:sub(1, 1), relpath = path }
			i = i + 2
			if item.status == "R" or item.status == "C" then
				item.old_path, item.relpath, i = path, fields[i], i + 1
				if item.status == "R" then
					rename_sources[path] = item
				end
			end
			if not item.relpath then
				return task:finish(nil, "Invalid Git rename output")
			end
			items[#items + 1], by_path[item.relpath] = item, item
		end
		local function finish()
			by_path = {}
			for _, item in ipairs(items) do
				if not common.relative(item.relpath) or (item.old_path and not common.relative(item.old_path)) then
					return task:finish(nil, "Git returned a path outside the comparison")
				end
				by_path[item.relpath] = item
			end
			command(task, snapshot, {
				"diff",
				"--no-ext-diff",
				"--no-textconv",
				"--numstat",
				"-z",
				"--find-renames",
				"-l1000",
				snapshot.revision,
				"--",
			}, function(stats, stats_err)
				if not stats then
					return task:finish(nil, stats_err)
				end
				local index, cursor = {}, 1
				while cursor <= #stats do
					local last = stats:find("\0", cursor, true)
					if not last then
						return task:finish(nil, "Invalid Git line statistics")
					end
					local added, deleted, path = stats:sub(cursor, last - 1):match("^(%S+)\t(%S+)\t(.*)$")
					if not path then
						return task:finish(nil, "Invalid Git line statistics")
					end
					cursor = last + 1
					if path == "" then
						local old_end = stats:find("\0", cursor, true)
						local new_end = old_end and stats:find("\0", old_end + 1, true)
						if not new_end then
							return task:finish(nil, "Invalid Git rename statistics")
						end
						path, cursor = stats:sub(old_end + 1, new_end - 1), new_end + 1
					end
					index[path] = { added = tonumber(added), deleted = tonumber(deleted) }
				end
				for _, item in ipairs(items) do
					local value = index[item.relpath]
					if value and not item.recreated then
						item.added, item.deleted = value.added, value.deleted
					end
				end
				command(
					task,
					snapshot,
					{ "diff", "--no-ext-diff", "--name-only", "--diff-filter=U", "-z", "--" },
					function(conflicts, conflict_err)
						if not conflicts then
							return task:finish(nil, conflict_err)
						end
						for path in conflicts:gmatch("([^%z]+)%z") do
							local item = by_path[path]
							if not item then
								item = { relpath = path }
								items[#items + 1] = item
								by_path[path] = item
							end
							item.original_status, item.status = item.status, "U"
						end
						table.sort(items, function(a, b)
							return a.relpath < b.relpath
						end)
						task:finish(items)
					end
				)
			end)
		end
		if not include_untracked then
			return finish()
		end
		command(task, snapshot, { "ls-files", "--others", "--exclude-standard", "-z" }, function(others, others_err)
			if not others then
				return task:finish(nil, others_err)
			end
			local collisions = {}
			for path in others:gmatch("([^%z]+)%z") do
				local existing = by_path[path]
				if not existing and rename_sources[path] then
					local renamed = rename_sources[path]
					renamed.status, renamed.old_path, renamed.recreated = "A", nil, true
					existing = { status = "M", relpath = path, recreated = true }
					items[#items + 1], by_path[path] = existing, existing
				end
				if existing then
					existing.status = "M"
					existing.recreated = true
					collisions[#collisions + 1] = existing
				else
					items[#items + 1] = { status = "?", relpath = path, untracked = true }
				end
			end
			local cursor = 1
			local function reconcile()
				if not task:is_active() then
					return
				end
				if cursor > #collisions then
					local filtered = {}
					for _, value in ipairs(items) do
						if not value.identical then
							filtered[#filtered + 1] = value
						end
					end
					items = filtered
					return finish()
				end
				local chunk, budget = {}, 0
				local tree_args = { "ls-tree", "-z", snapshot.revision, "--" }
				while cursor <= #collisions and #chunk < 128 do
					local item = collisions[cursor]
					local cost = #item.relpath * 2 + 8
					if #chunk > 0 and budget + cost > 24000 then
						break
					end
					chunk[#chunk + 1], tree_args[#tree_args + 1] = item, item.relpath
					budget, cursor = budget + cost, cursor + 1
				end
				command(task, snapshot, tree_args, function(tree, tree_err)
					if not tree then
						return task:finish(nil, tree_err)
					end
					local entries, eligible = {}, {}
					for record in tree:gmatch("([^%z]+)%z") do
						local mode, oid, path = record:match("^(%d+) blob (%x+)\t(.*)$")
						if path then
							entries[path] = { mode = mode, oid = oid }
						end
					end
					local hash_args = { "hash-object", "--" }
					for _, item in ipairs(chunk) do
						local base = entries[item.relpath]
						local stat = vim.uv.fs_lstat(snapshot.root .. "/" .. item.relpath)
						if
							base
							and (base.mode == "100644" or base.mode == "100755")
							and stat
							and stat.type == "file"
						then
							eligible[#eligible + 1] = { item = item, base = base }
							hash_args[#hash_args + 1] = item.relpath
						end
					end
					if #eligible == 0 then
						return reconcile()
					end
					command(task, snapshot, hash_args, function(hashes, hash_err)
						if not hashes then
							return task:finish(nil, hash_err)
						end
						local values = util.split_lines(hashes)
						if #values ~= #eligible then
							return task:finish(nil, "Invalid Git hash output")
						end
						local posix, mode_differs = vim.fn.has("win32") == 0, false
						for index, value in ipairs(eligible) do
							local stat = vim.uv.fs_lstat(snapshot.root .. "/" .. value.item.relpath)
							-- Git records only the owner execute bit.
							local executable = stat and bit.band(stat.mode, 64) ~= 0
							value.same_mode = executable == (value.base.mode == "100755")
							value.same_bytes = stat and stat.type == "file" and values[index] == value.base.oid
							if posix and value.same_bytes and not value.same_mode then
								mode_differs = true
							end
						end
						local function settle(filemode)
							for _, value in ipairs(eligible) do
								value.item.identical = value.same_bytes and (not filemode or value.same_mode)
							end
							reconcile()
						end
						if not mode_differs then
							return settle(posix)
						end
						-- With core.filemode=false, Git ignores execute bits.
						command(task, snapshot, { "config", "--bool", "--get", "core.filemode" }, function(raw)
							settle(not (raw and util.trim(raw) == "false"))
						end)
					end)
				end)
			end
			reconcile()
		end)
	end)
	return task
end

local function index_entry(task, snapshot, path, done)
	command(task, snapshot, { "ls-files", "--stage", "-t", "-z", "--", path }, function(raw, err)
		if not raw then
			return done(nil, err)
		end
		local entry
		for record in raw:gmatch("([^%z]+)%z") do
			local tag, mode, oid, stage, name = record:match("^(%a) (%d+) (%x+) (%d)\t(.*)$")
			if name == path then
				if entry or tag ~= "S" or stage ~= "0" or (mode ~= "100644" and mode ~= "100755") then
					return done(nil)
				end
				entry = { kind = "index", oid = oid, mode = mode, path = path }
			end
		end
		done(entry)
	end)
end

local function load_saved_side(task, snapshot, item, done)
	common.read_file(task, snapshot.root .. "/" .. item.relpath, function(data, err, kind)
		if data or not tostring(err):match("^ENOENT[:%s]") then
			return done(data, nil, err, kind)
		end
		local missing = err
		index_entry(task, snapshot, item.relpath, function(entry, entry_err)
			if not entry then
				return done(nil, nil, entry_err or missing)
			end
			command(task, snapshot, { "cat-file", "blob", entry.oid }, function(blob, blob_err, raw)
				if not blob then
					if raw and raw.stdout_truncated then
						blob_err = "File exceeds the 1 MiB preview limit"
					end
					return done(nil, nil, blob_err)
				end
				done(blob, entry)
			end, { output_limit_bytes = 2 * common.max_file_bytes })
		end)
	end)
end

function M.preview(snapshot, item, callback, opts)
	local task = common.task(callback)
	local result = {
		presence = require("lazyvcs.diff_labels").snapshot(item),
		left_label = snapshot.base .. " @ " .. snapshot.revision:sub(1, 12),
		right_label = "SAVED WORKTREE",
		loaded = { text = not (opts and opts.mode == "metadata"), metadata = true },
	}
	local function finish()
		local args = {
			"diff",
			"--no-color",
			"--no-ext-diff",
			"--no-textconv",
			"--summary",
			snapshot.revision,
			"--",
			item.relpath,
		}
		if item.old_path then
			args[#args + 1] = item.old_path
		end
		command(task, snapshot, args, function(raw, err)
			if not raw then
				return task:finish(nil, err)
			end
			if raw ~= "" then
				result.details = util.split_lines(raw)
			end
			if not result.right_source then
				return task:finish(result)
			end
			index_entry(task, snapshot, item.relpath, function(current, current_err)
				if not current or not vim.deep_equal(current, result.right_source) then
					return task:finish(nil, current_err or "Index changed during preview; use :LazyVCS compare refresh")
				end
				task:finish(result)
			end)
		end)
	end
	if opts and opts.mode == "metadata" then
		finish()
		return task
	end
	local stat = vim.uv.fs_lstat(snapshot.root .. "/" .. item.relpath)
	result.right_kind = stat and (stat.type == "file" and "regular" or stat.type == "link" and "symlink" or stat.type)
		or "missing"
	local function submodule()
		local args = {
			"diff",
			"--no-color",
			"--no-ext-diff",
			"--no-textconv",
			"--submodule=log",
			snapshot.revision,
			"--",
			item.relpath,
		}
		if item.old_path then
			args[#args + 1] = item.old_path
		end
		command(task, snapshot, args, function(raw, err, output)
			if (output and output.stdout_truncated) or (raw and #raw > common.max_file_bytes) then
				return task:finish(nil, "Submodule log exceeds the 1 MiB preview limit")
			end
			if not raw then
				return task:finish(nil, err)
			end
			result.left = {}
			result.right = raw ~= "" and util.split_lines(raw)
				or { "Nested repository; open its sidebar to inspect internal changes" }
			result.right_label = "SUBMODULE / DIRECTORY"
			task:finish(result)
		end, { output_limit_bytes = 2 * common.max_file_bytes })
	end
	if stat and stat.type == "directory" and item.status ~= "D" then
		submodule()
		return task
	end
	local left_options = { fileencodings = vim.o.fileencodings }
	local right_options = common.decode_options(snapshot.root .. "/" .. item.relpath)
	local blob_options = vim.deepcopy(right_options)
	blob_options.hint = nil
	local function right()
		if item.status == "D" then
			common.decode_side(result, "right", "", { encoding = "utf-8" })
			return finish()
		end
		load_saved_side(task, snapshot, item, function(data, source, err, kind)
			if not data then
				return task:finish(nil, "Saved preview: " .. tostring(err))
			end
			local decoded, line_err = common.decode_side(
				result,
				"right",
				data,
				kind == "link" and { fileencodings = vim.o.fileencodings } or source and blob_options or right_options
			)
			if not decoded then
				return task:finish(nil, line_err)
			end
			result.right_source = source
			if source then
				result.right_label = "INDEX (sparse checkout)"
			end
			finish()
		end)
	end
	local function left()
		if result.presence.left == "absent" then
			result.left_kind = "missing"
			common.decode_side(result, "left", "", { encoding = "utf-8" })
			right()
		else
			command(
				task,
				snapshot,
				{ "show", "--no-ext-diff", snapshot.revision .. ":" .. (item.old_path or item.relpath) },
				function(data, err, raw)
					if raw and raw.stdout_truncated then
						return task:finish(nil, "Base preview: File exceeds the 1 MiB preview limit")
					end
					if not data then
						return task:finish(nil, err)
					end
					local decoded, line_err = common.decode_side(
						result,
						"left",
						data,
						result.left_kind == "symlink" and { fileencodings = vim.o.fileencodings } or left_options
					)
					if not decoded then
						return task:finish(nil, line_err)
					end
					right()
				end,
				{ output_limit_bytes = 2 * common.max_file_bytes }
			)
		end
	end
	local read_left = left
	local function inspect_index()
		-- Missing and replaced gitlinks need the same summary as live directories.
		command(task, snapshot, { "ls-files", "--stage", "-z", "--", item.relpath }, function(index, err)
			if not index then
				return task:finish(nil, err)
			end
			for record in index:gmatch("([^%z]+)%z") do
				local mode, path = record:match("^(%d+) %x+ %d\t(.*)$")
				if path == item.relpath and mode == "160000" then
					return submodule()
				end
			end
			read_left()
		end)
	end
	left = function()
		if item.untracked then
			return read_left()
		end
		if item.status == "A" or item.original_status == "A" then
			return inspect_index()
		end
		command(
			task,
			snapshot,
			{ "ls-tree", "-z", snapshot.revision, "--", item.old_path or item.relpath },
			function(raw, err)
				if not raw then
					return task:finish(nil, err)
				end
				for record in raw:gmatch("([^%z]+)%z") do
					local mode, path = record:match("^(%d+) %S+ %x+\t(.*)$")
					if path == (item.old_path or item.relpath) then
						result.left_kind = (mode == "100644" or mode == "100755") and "regular"
							or mode == "120000" and "symlink"
							or "other"
						if mode == "160000" then
							return submodule()
						end
					end
				end
				inspect_index()
			end
		)
	end
	local attributes = require("lazyvcs.backends.git_attributes")
	local function read_attributes(path, revision, done)
		local args = { "check-attr", "-z" }
		if revision then
			args[#args + 1] = "--source=" .. revision
		end
		vim.list_extend(args, { "working-tree-encoding", "--", path })
		command(task, snapshot, args, function(raw, err)
			if not raw then
				-- Older Git versions cannot inspect attributes from a tree.
				if revision then
					return done({})
				end
				return task:finish(nil, err)
			end
			local attrs, parse_err = attributes.parse(raw, path)
			if not attrs then
				return task:finish(nil, parse_err)
			end
			done(attrs)
		end)
	end
	local empty_left = result.presence.left == "absent"
	local empty_right = item.status == "D"
	local pending = (empty_left and 0 or 1) + (empty_right and 0 or 1)
	local function ready()
		pending = pending - 1
		if pending == 0 and task:is_active() then
			left()
		end
	end
	if pending == 0 then
		left()
	else
		if not empty_right then
			read_attributes(item.relpath, nil, function(attrs)
				right_options.encoding = attributes.encoding(attrs)
				blob_options.encoding = right_options.encoding and "utf-8" or nil
				ready()
			end)
		end
		if not empty_left then
			read_attributes(item.old_path or item.relpath, snapshot.revision, function(before)
				left_options.encoding = attributes.encoding(before) and "utf-8" or nil
				ready()
			end)
		end
	end
	return task
end

return M
