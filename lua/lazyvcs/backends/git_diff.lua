-- Typed Git comparisons: pick the sides for a source-control item, then load
-- their object snapshots, encodings and editable bases.
local util = require("lazyvcs.util")
local process = require("lazyvcs.backends.process")
local base = require("lazyvcs.backends.git_base")
local executable = require("lazyvcs.backends.executable")
local diff_side = require("lazyvcs.backends.diff_side")
local M = {}

local ASYNC_TIMEOUT_MS = executable.TIMEOUT_MS

-- lazyvcs.backends.git re-exports these functions. Call backend functions
-- through it so a wrapper installed on the backend table still applies.
local function git()
	return require("lazyvcs.backends.git")
end

local function git_side(label, object, allow_missing)
	return {
		label = label,
		source = {
			kind = "git_object",
			object = object,
			allow_missing = allow_missing or false,
		},
		modifiable = false,
	}
end

---Resolve a source-control file item into an explicit comparison.
---@param target table
---@return table|nil comparison, string|nil err
function M.resolve_diff_target(target)
	target = target or {}
	local root = target.root or target.repo_root
	local relpath = target.relpath
	local path = target.path or (root and relpath and util.normalize_literal_path(root .. "/" .. relpath))
	if not root or not relpath then
		return nil, "Git diff target requires root and relpath"
	end

	local section = target.section
	if section == "unstaged" then
		section = "changes"
	end
	local change_kind = target.change_kind
	local status = target.status or ""
	local comparison = {
		backend = git().name,
		vcs = git().name,
		root = root,
		relpath = relpath,
		path = path,
		section = section,
		renamed_from = target.renamed_from,
		change_kind = change_kind,
		status = status,
	}

	if target.gitlink then
		comparison.kind = "git_submodule"
		comparison.left = diff_side.empty()
		comparison.left.label = section == "staged" and "HEAD" or "INDEX"
		comparison.right = {
			label = section == "staged" and "INDEX PATCH" or "WORKTREE PATCH",
			modifiable = false,
			source = { kind = "git_submodule_patch", section = section },
		}
	elseif section == "merge" or change_kind == "conflict" then
		comparison.kind = "git_conflict"
		comparison.base = git_side("BASE", ":1:" .. relpath, true)
		comparison.ours = git_side("OURS", ":2:" .. relpath, true)
		comparison.theirs = git_side("THEIRS", ":3:" .. relpath, true)
		comparison.left = comparison.ours
		comparison.right = diff_side.worktree(path)
		comparison.editable_side = "right"
	elseif section == "untracked" or change_kind == "untracked" or status == "??" then
		comparison.kind = "git_untracked"
		comparison.left = diff_side.empty()
		comparison.right = diff_side.worktree(path)
		comparison.editable_side = "right"
	elseif section == "staged" then
		comparison.kind = "git_staged"
		local old_path = target.renamed_from or relpath
		comparison.presence = { left = "unknown", right = "unknown", base = "HEAD", right_base = "INDEX" }
		comparison.left = git_side("HEAD", "HEAD:" .. old_path, false)
		comparison.right = git_side("INDEX", ":0:" .. relpath, false)
	elseif section == "changes" then
		comparison.kind = "git_unstaged"
		comparison.presence = { left = "present", right = "unknown" }
		comparison.left = git_side("INDEX", ":0:" .. relpath, false)
		if change_kind == "deleted" or status:sub(2, 2) == "D" then
			comparison.right = diff_side.empty()
			comparison.presence.right = "absent"
		else
			comparison.right = diff_side.worktree(path)
			comparison.editable_side = "right"
		end
	else
		return nil, "Unsupported Git diff section: " .. tostring(section)
	end

	comparison.title = string.format("%s ↔ %s", comparison.left.label, comparison.right.label)
	return comparison
end

---Load immutable Git-object sides of a typed comparison. Worktree sides retain
---their path so the UI can use the user's real buffer rather than a stale read.
local function load_sides_for_target(task, comparison, opts)
	if comparison.kind == "git_staged" and not comparison._staged_entries then
		require("lazyvcs.backends.git_staged").prepare(
			task,
			comparison,
			opts.timeout_ms or ASYNC_TIMEOUT_MS,
			function(entries, err)
				if not entries then
					return task:finish(nil, err)
				end
				comparison._staged_entries = true
				comparison.presence = { base = "HEAD", right_base = "INDEX" }
				for _, key in ipairs({ "left", "right" }) do
					local item = entries[key]
					comparison.presence[key] = item and "present" or "absent"
					comparison[key] = item and git_side(key == "left" and "HEAD" or "INDEX", item.object, false)
						or diff_side.empty()
					comparison[key].label = key == "left" and "HEAD" or "INDEX"
					comparison[key].snapshot_oid = item and item.oid or nil
				end
				comparison.title = "HEAD ↔ INDEX"
				task:add(git().load_diff_target_async(comparison, function(value, why)
					task:finish(value, why)
				end, opts))
			end
		)
		return task
	end

	local sides = {}
	local seen = {}
	for _, key in ipairs({ "left", "right", "base", "ours", "theirs" }) do
		local side = comparison[key]
		if side and not seen[side] then
			seen[side] = true
			sides[#sides + 1] = side
		end
	end

	local function snapshot_side(side, bytes, decode_opts)
		if #bytes > 1024 * 1024 then
			return nil, "File exceeds the 1 MiB preview limit"
		end
		side.bytes = bytes
		side.document =
			require("lazyvcs.backends.comparison").snapshot_document(bytes, comparison.path, "git-object", decode_opts)
		side.lines = side.document.lines
		return true
	end

	local function snapshot_options(side, bytes, done)
		local object = side.source and side.source.object or ""
		local revision, relpath = object:match("^([^:]*):(.*)$")
		if not relpath then
			return done({})
		end
		if revision == "" then
			relpath = relpath:match("^%d:(.*)$") or relpath
		end
		local command_opts = { cwd = comparison.root, timeout = opts.timeout_ms or ASYNC_TIMEOUT_MS }
		local args = {
			"git",
			"check-attr",
			"-z",
			revision == "" and "--cached" or "--source=" .. revision,
			"working-tree-encoding",
			"--",
			relpath,
		}
		local attributes_loaded = task:guard(function(raw, err)
			if not raw then
				return done(nil, "Git snapshot attributes: " .. tostring(err))
			end
			local attributes = require("lazyvcs.backends.git_attributes")
			local parsed, parse_err = attributes.parse(raw, relpath)
			if not parsed or parsed["working-tree-encoding"] == nil then
				return done(nil, parse_err or "Git returned no exact snapshot attribute record")
			end
			done(attributes.encoding(parsed) and { hint = false, encoding = "utf-8" } or {})
		end)
		local function changed_attributes()
			local text = require("lazyvcs.compare_text")
			local prefix = bytes:sub(1, 4)
			if
				prefix:sub(1, 3) == "\239\187\191"
				or prefix:sub(1, 2) == "\255\254"
				or prefix:sub(1, 2) == "\254\255"
				or prefix == "\0\0\254\255"
			then
				return done({ hint = false, fileencodings = "ucs-bom," .. vim.o.fileencodings })
			end
			if not bytes:find("\0", 1, true) and text.valid_utf8(bytes) then
				local hint = require("lazyvcs.backends.comparison").decode_options(comparison.path).hint
				if hint and hint.fileencoding ~= "utf-8" then
					local profile = {
						fileencoding = hint.fileencoding,
						fileformat = "unix",
						key = "historical-fallback",
						binary = false,
						bomb = false,
					}
					local hinted = text.decode(bytes, profile, 1024 * 1024)
					profile.fileencoding = "utf-8"
					local utf8 = text.decode(bytes, profile, 1024 * 1024)
					if hinted and utf8 and not vim.deep_equal(hinted.lines, utf8.lines) then
						return done(
							nil,
							"Git snapshot encoding is ambiguous: historical attributes changed and this Git lacks --source support"
						)
					end
				end
				return done({ hint = false, encoding = "utf-8" })
			end
			return done({})
		end
		local function older_git_attributes()
			-- Git 2.34 cannot inspect attributes from a tree. If the relevant
			-- attribute files match INDEX, --cached proves the same source policy.
			local paths, parent = { ".gitattributes" }, relpath:match("^(.*)/[^/]*$")
			while parent and parent ~= "" do
				paths[#paths + 1] = parent .. "/.gitattributes"
				parent = parent:match("^(.*)/[^/]*$")
			end
			local cursor = 1
			local batch
			batch = task:guard(function()
				if cursor > #paths then
					local cached = vim.deepcopy(args)
					cached[4] = "--cached"
					return task:add(process.bytes(cached, command_opts, attributes_loaded))
				end
				local argv = {
					"git",
					"diff",
					"--cached",
					"--name-only",
					"--no-ext-diff",
					"--no-textconv",
					"--no-renames",
					"-z",
					revision,
					"--",
				}
				local length = 0
				repeat
					argv[#argv + 1] = paths[cursor]
					length, cursor = length + #paths[cursor] + 32, cursor + 1
				until cursor > #paths or length + #paths[cursor] + 32 > 8192
				task:add(
					process.bytes(
						argv,
						vim.tbl_extend("force", command_opts, { output_limit_bytes = 2 * (length + 1024) }),
						task:guard(function(changed, err)
							if not changed then
								return done(nil, "Git snapshot attributes: " .. tostring(err))
							end
							if changed ~= "" then
								return changed_attributes()
							end
							batch()
						end)
					)
				)
			end)
			batch()
		end
		task:add(process.bytes(args, command_opts, function(raw, err)
			if not task:is_active() then
				return
			end
			if
				not raw
				and revision ~= ""
				and type(err) == "string"
				and (err:find("unknown option", 1, true) or err:find("unrecognized option", 1, true))
			then
				return older_git_attributes()
			end
			attributes_loaded(raw, err)
		end))
	end

	local pending = 0
	local failed = false
	local function complete()
		if failed or pending ~= 0 or not task:is_active() then
			return
		end
		comparison._staged_entries = nil
		if comparison.editable_side == "right" then
			pending = 1
			local function loaded(payload, err)
				if not payload then
					return task:finish(nil, err)
				end
				comparison.base_identity = payload.base_identity
				comparison.presence = payload.presence
				comparison.left.base_encoding = payload.base_encoding
				comparison.left.bytes, comparison.left.lines = payload.base_bytes, nil
				task:finish(comparison)
			end
			if comparison.kind == "git_conflict" then
				task:add(base.conflict_base_async(comparison.path, comparison.root, comparison.relpath, loaded, opts))
			else
				-- Bind the displayed base and subsequent hunk writes to the
				-- selected sidebar index. Two indexes can hold the same blob.
				local root = comparison.root
				local function selected(dir, err, probe)
					if
						not dir
						or (
							comparison.git_dir
							and (
								dir ~= comparison.git_dir
								or (comparison.git_dir_stamp and not vim.deep_equal(
									probe and probe.dir_stamp,
									comparison.git_dir_stamp
								))
								or (
									comparison.git_common_stamp ~= nil
									and not vim.deep_equal(probe and probe.common_stamp, comparison.git_common_stamp)
								)
							)
						)
					then
						return task:finish(nil, err or "Git repository changed; reopen the comparison")
					end
					comparison.git_dir = dir
					comparison.git_dir_stamp = probe and probe.dir_stamp
					comparison.git_common_stamp = probe and probe.common_stamp
					task:add(git().load_base_async(comparison.path, loaded, {
						root = root,
						timeout_ms = opts.timeout_ms,
						git_selection = { canonical = root, directory = dir },
					}))
				end
				local index = require("lazyvcs.backends.git_index")
				task:add(index.directory_async(root, comparison.relpath, opts.timeout_ms, task:guard(selected), {
					at_root = true,
					display_only = true,
					capture_dir = true,
				}))
			end
		elseif
			comparison.kind == "git_staged"
			and comparison.right.bytes == ""
			and comparison.presence.right == "present"
		then
			pending = 1
			task:add(
				require("lazyvcs.backends.git_index").intent_to_add_async(
					comparison.root,
					comparison.relpath,
					util.system_start,
					function(intent, err)
						if intent == nil then
							return task:finish(nil, err)
						end
						if intent then
							comparison.presence.right = "absent"
						end
						task:finish(comparison)
					end,
					opts
				)
			)
		else
			task:finish(comparison)
		end
	end
	for _, side in ipairs(sides) do
		local source = side.source or {}
		if source.kind == "empty" then
			side.lines = {}
			if not comparison.editable_side then
				snapshot_side(side, "")
			end
		elseif source.kind == "git_submodule_patch" then
			pending = pending + 1
			local args = {
				"git",
				"-c",
				"diff.autoRefreshIndex=false",
				"diff",
				"--no-ext-diff",
				"--no-color",
				"--submodule=short",
				"--full-index",
			}
			if source.section == "staged" then
				args[#args + 1] = "--cached"
			end
			vim.list_extend(args, { "--", comparison.relpath })
			task:add(process.lines(args, {
				cwd = comparison.root,
				timeout = opts.timeout_ms or ASYNC_TIMEOUT_MS,
			}, function(lines, err)
				pending = pending - 1
				if not lines then
					failed = true
					return task:finish(nil, err)
				end
				side.lines = lines
				complete()
			end))
		elseif
			source.kind == "git_object" and not (comparison.editable_side == "right" and side == comparison.left)
		then
			pending = pending + 1
			local loader = process.bytes
			task:add(loader({ "git", "show", "--no-ext-diff", side.snapshot_oid or source.object }, {
				cwd = comparison.root,
				timeout = opts.timeout_ms or ASYNC_TIMEOUT_MS,
			}, function(lines, err, raw)
				if failed then
					return
				end
				if not lines then
					if
						source.allow_missing
						and raw
						and raw.code == 128
						and not raw.timed_out
						and not raw.cancelled
						and not raw.stderr_truncated
						and type(err) == "string"
						and (
							err:match("does not exist in")
							or err:match("exists on disk, but not in")
							or err:match("is in the index, but not at stage")
							or err:match("does not exist %(neither")
						)
					then
						snapshot_side(side, "")
						pending = pending - 1
						return complete()
					end
					failed = true
					return task:finish(nil, err)
				end
				if comparison.editable_side then
					side.lines = util.split_lines(lines)
					pending = pending - 1
					return complete()
				end
				snapshot_options(side, lines, function(decode_opts, attribute_err)
					if failed or not task:is_active() then
						return
					end
					pending = pending - 1
					if not decode_opts then
						failed = true
						return task:finish(nil, attribute_err)
					end
					local decoded, decode_err = snapshot_side(side, lines, decode_opts)
					if not decoded then
						failed = true
						return task:finish(nil, decode_err)
					end
					complete()
				end)
			end))
		end
	end
	complete()
	return task
end

function M.load_diff_target_async(target, on_done, opts)
	return diff_side.load(git(), target, on_done, opts, load_sides_for_target)
end

return M
