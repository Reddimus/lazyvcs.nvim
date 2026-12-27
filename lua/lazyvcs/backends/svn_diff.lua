-- Typed SVN comparisons: pick the sides for a source-control item, resolve
-- remote URLs and entry kinds, then load BASE, HEAD and property snapshots.
local util = require("lazyvcs.util")
local process = require("lazyvcs.backends.process")
local entry = require("lazyvcs.backends.entry")
local Task = require("lazyvcs.backends.task")
local svn_xml = require("lazyvcs.backends.xml")
local executable = require("lazyvcs.backends.executable")
local wc = require("lazyvcs.backends.svn_wc")
local diff_side = require("lazyvcs.backends.diff_side")
local M = {}

local ASYNC_TIMEOUT_MS = executable.TIMEOUT_MS

local literal_target = util.svn_target

-- lazyvcs.backends.svn re-exports these functions. Call backend functions
-- through it so a wrapper installed on the backend table still applies.
local function svn()
	return require("lazyvcs.backends.svn")
end

local function svn_side(label, revision, path, remote)
	return {
		label = label,
		source = {
			kind = "svn_object",
			revision = revision,
			path = path,
			remote = remote or false,
		},
		modifiable = false,
	}
end

local function property_patch_side(path, remote, base_revision)
	return {
		label = remote and "REMOTE PROPERTIES" or "LOCAL PROPERTIES",
		source = { kind = "svn_property_patch", path = path, remote = remote, base_revision = base_revision },
		modifiable = false,
	}
end

function M.resolve_diff_target(target)
	target = target or {}
	local root = target.root or target.repo_root
	local relpath = target.relpath
	local path = target.path or (root and relpath and util.normalize_literal_path(root .. "/" .. relpath))
	if not root or not relpath then
		return nil, "SVN diff target requires root and relpath"
	end

	local section = target.section == "incoming" and "remote" or target.section
	local change_kind = target.change_kind
	local local_item = target.wc_item or target.status
	local remote_item = target.repos_item or target.remote_status
	local property_only = target.property_only == true
	local comparison = {
		backend = svn().name,
		vcs = svn().name,
		root = root,
		relpath = relpath,
		path = path,
		section = section,
		change_kind = change_kind,
		status = target.status,
		wc_item = local_item,
		repos_item = remote_item,
		base_revision = target.base_revision,
		property_only = property_only,
	}

	if section == "remote" then
		comparison.kind = "svn_remote"
		if remote_item == "added" then
			comparison.left = diff_side.empty()
		else
			comparison.left = svn_side("BASE", "BASE", path, false)
		end
		if remote_item == "deleted" then
			comparison.right = diff_side.empty()
		else
			comparison.right = svn_side("HEAD", "HEAD", path, true)
		end
	elseif section == "untracked" or change_kind == "untracked" or local_item == "unversioned" then
		comparison.kind = "svn_untracked"
		comparison.presence = { left = "absent", right = "present" }
		comparison.left = diff_side.empty()
		comparison.right = diff_side.worktree(path)
		comparison.editable_side = "right"
	elseif section == "changes" or section == "local" then
		comparison.kind = "svn_local"
		comparison.presence = { left = "present", right = "unknown" }
		if change_kind == "added" or local_item == "added" then
			comparison.left = diff_side.empty()
			comparison.presence.left = "absent"
		else
			comparison.left = svn_side("BASE", "BASE", path, false)
		end
		if change_kind == "deleted" or local_item == "deleted" or local_item == "missing" then
			comparison.right = diff_side.empty()
		else
			comparison.right = diff_side.worktree(path)
			comparison.editable_side = "right"
		end
	else
		return nil, "Unsupported SVN diff section: " .. tostring(section)
	end

	if property_only then
		comparison.property_patch = property_patch_side(path, section == "remote", target.base_revision)
	end
	comparison.title = string.format("%s ↔ %s", comparison.left.label, comparison.right.label)
	return comparison
end

local function comparison_deadline(task, timeout)
	local limit = wc.resolve_timeout(timeout)
	if limit and limit > 0 then
		task:set_deadline(math.min(math.ceil(limit), 2147483646), "SVN comparison timed out")
	end
end

local function load_untracked(task, comparison, timeout)
	comparison_deadline(task, timeout)
	-- A panel can spell the same root through a directory link. Capture
	-- the physical root now so retargeting the link invalidates the hunk.
	local function resolved(err, root)
		if not root then
			return task:finish(nil, err)
		end
		root = util.normalize_literal_path(root)
		if
			root ~= comparison.root
			and util.relative_literal_path(comparison.root, comparison.path, false) == comparison.relpath
		then
			-- Neovim resolves directory links when it creates the buffer.
			comparison.path = util.normalize_literal_path(root .. "/" .. comparison.relpath)
			comparison.right = diff_side.worktree(comparison.path)
		end
		comparison.root = root
		task:add(entry.classify_async(comparison.path, function(kind, entry_err)
			local valid, why = entry.editable(kind, entry_err)
			if not valid then
				return task:finish(nil, why)
			end
			comparison.base_identity = { vcs = svn().name, root = root, relpath = comparison.relpath, untracked = true }
			task:finish(comparison)
		end))
	end
	local request, read_err =
		vim.uv.fs_realpath(comparison.root, vim.schedule_wrap(util.safe_callback(task:guard(resolved))))
	if request then
		task:on_cancel(function()
			pcall(vim.uv.cancel, request)
		end)
	elseif read_err then
		task:finish(nil, read_err)
	end
end

function M.load_diff_target_async(target, on_done, opts)
	opts = opts or {}
	local comparison, resolve_err
	if target and target.left and target.right then
		comparison = vim.deepcopy(target)
	else
		comparison, resolve_err = svn().resolve_diff_target(target)
	end
	local task = Task.new(on_done)
	if not comparison then
		return task:finish_later(nil, resolve_err)
	end

	local needs_remote_url = comparison.section == "remote"

	local function snapshot_side(side, bytes)
		if #bytes > 1024 * 1024 then
			return nil, "File exceeds the 1 MiB preview limit"
		end
		-- Retain the existing object line model, including CRLF and BOM bytes.
		side.bytes = bytes
		side.document = require("lazyvcs.backends.comparison").snapshot_document(bytes, comparison.path, "svn-object")
		side.lines = side.document.lines
		return true
	end

	local function load_sides(entry_url)
		local sides = {}
		for _, key in ipairs({ "left", "right", "property_patch" }) do
			if
				comparison[key]
				and (not comparison.property_only or (comparison[key].source or {}).kind == "svn_property_patch")
			then
				sides[#sides + 1] = comparison[key]
			end
		end
		local pending = 0
		local failed = false
		local function complete()
			if failed or pending ~= 0 or not task:is_active() then
				return
			end
			if comparison.editable_side == "right" and not comparison.property_only then
				pending = 1
				if comparison.kind == "svn_untracked" then
					load_untracked(task, comparison, opts.timeout_ms)
				else
					task:add(svn().load_base_async(comparison.path, function(payload, err)
						if not payload then
							return task:finish(nil, err)
						end
						if comparison.left and (comparison.left.source or {}).kind == "svn_object" then
							if payload.base_label == "EMPTY" and comparison.wc_item == "replaced" then
								comparison.left.label, comparison.left.source, comparison.left.lines =
									"EMPTY", { kind = "empty" }, {}
								comparison.title = "EMPTY ↔ " .. comparison.right.label
							else
								comparison.left.lines = nil
							end
							comparison.left.bytes = payload.base_bytes
						end
						comparison.base_identity = payload.base_identity
						comparison.presence = payload.presence
						task:finish(comparison)
					end, { root = comparison.root, timeout_ms = opts.timeout_ms }))
				end
			elseif
				comparison.kind == "svn_local"
				and not comparison.property_only
				and (comparison.right.source or {}).kind == "empty"
			then
				pending = 1
				-- Scheduled deletion can retain a file or link (--keep-local).
				-- Preserve the logical empty snapshot; only ENOENT proves absence.
				comparison.presence = comparison.presence or { left = "unknown", right = "unknown" }
				comparison.presence.right = "unknown"
				comparison_deadline(task, opts.timeout_ms)
				vim.uv.fs_lstat(comparison.path, function(err, stat)
					vim.schedule(util.safe_callback(task:guard(function()
						if not stat and err and tostring(err):match("^ENOENT[: ]") then
							comparison.presence.right = "absent"
						end
						task:finish(comparison)
					end)))
				end)
			else
				task:finish(comparison)
			end
		end
		for _, side in ipairs(sides) do
			local source = side.source or {}
			if source.kind == "empty" then
				snapshot_side(side, "")
			elseif source.kind == "worktree" and not comparison.editable_side then
				pending = pending + 1
				require("lazyvcs.backends.comparison").read_file(task, source.path, function(raw, err)
					pending = pending - 1
					if not raw then
						failed = true
						return task:finish(nil, err)
					end
					local decoded, decode_err = snapshot_side(side, raw)
					if not decoded then
						failed = true
						return task:finish(nil, decode_err)
					end
					complete()
				end)
			elseif
				(source.kind == "svn_object" and not (comparison.editable_side == "right" and side == comparison.left))
				or source.kind == "svn_property_patch"
			then
				pending = pending + 1
				local command_path = source.path
				if source.remote then
					command_path = entry_url
				end
				local args
				if source.kind == "svn_property_patch" then
					args = { "svn", "diff", "--properties-only", "--depth", "empty" }
					if source.remote then
						local base_revision = source.base_revision or comparison.base_revision
						if not base_revision or base_revision == "" then
							pending = pending - 1
							failed = true
							task:finish(nil, "SVN remote property diff requires a working-copy base revision")
							break
						end
						vim.list_extend(args, { "-r", tostring(base_revision) .. ":HEAD" })
					end
					vim.list_extend(args, { "--", source.remote and literal_target(command_path) or command_path })
				else
					args = { "svn", "cat", "-r", source.revision, literal_target(command_path, source.peg_revision) }
				end
				local loader = source.kind == "svn_object" and process.bytes or process.lines
				task:add(loader(args, {
					cwd = comparison.root,
					timeout = opts.timeout_ms or ASYNC_TIMEOUT_MS,
				}, function(lines, err)
					pending = pending - 1
					if failed then
						return
					end
					if not lines then
						if
							comparison.kind == "svn_local"
							and comparison.wc_item == "replaced"
							and side == comparison.left
							and wc.is_added_base_error(err)
						then
							side.label, side.source, side.bytes, side.lines = "EMPTY", { kind = "empty" }, "", {}
							comparison.title = "EMPTY ↔ " .. comparison.right.label
							return complete()
						end
						if
							source.allow_missing
							and type(err) == "string"
							and (err:match("E160013") or err:match("W160013") or wc.is_added_base_error(err))
						then
							snapshot_side(side, "")
							return complete()
						end
						failed = true
						return task:finish(nil, err)
					end
					if source.kind == "svn_object" then
						local decoded, decode_err = snapshot_side(side, lines)
						if not decoded then
							failed = true
							return task:finish(nil, decode_err)
						end
					else
						side.lines = lines
					end
					complete()
				end))
			end
		end
		complete()
	end

	local function classify_sides(entry_url)
		if comparison.property_only then
			return load_sides(entry_url)
		end
		local keys, cursor, kinds = { "left", "right" }, 0, {}
		local base_source
		local next_side
		next_side = task:guard(function()
			cursor = cursor + 1
			local key = keys[cursor]
			if not key then
				local directory = kinds.left == "dir" or kinds.right == "dir"
				if directory then
					local text_side = kinds.left == "file" or kinds.right == "file"
					comparison.editable_side = nil
					if not text_side then
						comparison.property_only = true
						comparison.property_patch =
							property_patch_side(comparison.path, needs_remote_url, comparison.base_revision)
					else
						if kinds.left == "file" and base_source then
							comparison.left.source = base_source
						end
						for _, name in ipairs(keys) do
							if kinds[name] == "dir" then
								comparison[name] = diff_side.empty(comparison[name].label .. " (DIRECTORY)")
							end
						end
					end
				end
				return load_sides(entry_url)
			end
			local side = comparison[key]
			local source = side.source or {}
			if
				key == "left"
				and source.kind == "empty"
				and comparison.kind == "svn_local"
				and comparison.wc_item == "added"
			then
				-- Copies have a pristine base even while scheduled for addition.
				side = svn_side("BASE", "BASE", comparison.path, false)
				comparison.left, source = side, side.source
				comparison.title = "BASE ↔ " .. comparison.right.label
			end
			if source.kind == "empty" then
				return next_side()
			end
			if source.kind == "worktree" then
				return task:add(entry.classify_async(source.path, function(kind, err)
					if not kind then
						return task:finish(nil, err)
					end
					kinds[key] = kind == "directory" and "dir" or kind == "missing" and "missing" or "file"
					next_side()
				end))
			end
			if
				key == "left"
				and not source.remote
				and comparison.wc_item == "replaced"
				and comparison.base_revision
				and entry_url
			then
				base_source = vim.tbl_extend("force", source, {
					path = entry_url,
					revision = tostring(comparison.base_revision),
					peg_revision = tostring(comparison.base_revision),
				})
				source = base_source
			end
			local path = source.remote and entry_url or source.path
			local args = { "svn", "info", "--xml" }
			-- A revision makes info contact the server, even for BASE. Ordinary
			-- local sides use the kind retained in working-copy metadata.
			local historical = source.remote or source == base_source or source.revision ~= "BASE"
			if historical then
				vim.list_extend(args, { "-r", source.revision })
			end
			args[#args + 1] = literal_target(path, historical and source.peg_revision or nil)
			task:add(process.bytes(args, {
				cwd = comparison.root,
				timeout = opts.timeout_ms or ASYNC_TIMEOUT_MS,
			}, function(raw, err)
				local info = raw and svn_xml.parse_info(raw)
				if not info then
					if comparison.wc_item == "replaced" and wc.is_added_base_error(err) then
						return next_side()
					end
					return task:finish(nil, err or "Unable to determine SVN entry kind")
				end
				if key == "left" and not historical and wc.no_pristine(info) then
					comparison.left = diff_side.empty()
					comparison.title = "EMPTY ↔ " .. comparison.right.label
				else
					kinds[key] = info.kind
				end
				next_side()
			end))
		end)
		next_side()
	end

	if not needs_remote_url and not (comparison.wc_item == "replaced" and comparison.base_revision) then
		classify_sides(nil)
		return task
	end
	local timeout_ms = wc.resolve_timeout(opts.timeout_ms)
	local deadline = timeout_ms and (vim.uv.now() + timeout_ms) or nil
	local function resolve_url(path, suffix)
		local remaining = deadline and (deadline - vim.uv.now()) or nil
		if remaining and remaining <= 0 then
			return task:finish(nil, "SVN URL discovery timed out")
		end
		task:add(process.start({ "svn", "info", "--xml", literal_target(path) }, {
			cwd = comparison.root,
			timeout = remaining or 0,
		}, function(result, err, raw)
			if not result then
				local parent = vim.fs.dirname(path)
				if
					parent
					and parent ~= path
					and util.relative_literal_path(comparison.root, parent)
					and wc.is_unversioned_error(err, raw)
				then
					return resolve_url(parent, vim.fs.basename(path) .. (suffix == "" and "" or "/" .. suffix))
				end
				return task:finish(nil, err)
			end
			local info = svn_xml.parse_info(result.stdout)
			if not info or not info.url then
				return task:finish(nil, "Unable to parse SVN entry URL")
			end
			comparison.base_revision = comparison.base_revision or info.revision
			classify_sides(require("lazyvcs.backends.svn_url").append_path(info.url, suffix))
		end))
	end
	resolve_url(comparison.path, "")
	return task
end

return M
