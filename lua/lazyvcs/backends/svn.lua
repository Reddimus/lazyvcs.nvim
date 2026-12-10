-- SVN backend: working-copy discovery, BASE reads for the live diff, status,
-- whole-file revert and revision logs. Diff targets and blame live in
-- svn_diff.lua and svn_blame.lua and are re-exported here.
local util = require("lazyvcs.util")
local process = require("lazyvcs.backends.process")
local entry = require("lazyvcs.backends.entry")
local Task = require("lazyvcs.backends.task")
local svn_xml = require("lazyvcs.backends.xml")
local executable = require("lazyvcs.backends.executable")
local wc = require("lazyvcs.backends.svn_wc")
local diff = require("lazyvcs.backends.svn_diff")
local blame = require("lazyvcs.backends.svn_blame")

-- LuaLS checks this table against the backend contract in types.lua; the
-- functions below supply the fields the constructor leaves out.
---@type lazyvcs.SvnBackend
---@diagnostic disable-next-line: missing-fields
local M = {
	name = "svn",
}

local ASYNC_TIMEOUT_MS = executable.TIMEOUT_MS

local function is_versioned(path, root)
	if not executable.available("svn") then
		return false
	end
	root = root or util.existing_directory(path)
	if not root then
		return false
	end
	local relpath = util.relpath(root, path)
	if not relpath then
		return false
	end
	local _, err = util.system({ "svn", "info", "--", util.svn_wc_target(relpath) }, { cwd = root })
	return err == nil
end

local function load_base_bytes(path, root, relpath)
	relpath = relpath or util.relpath(root, path)
	if not relpath then
		return nil, nil, "Cannot place path in repository"
	end
	local valid, eligibility_err = entry.editable(entry.classify(path))
	if not valid then
		return nil, nil, eligibility_err
	end
	local target = util.svn_wc_target(relpath)
	local raw_info, info_err = util.system({ "svn", "info", "--xml", "--", target }, { cwd = root })
	if not raw_info then
		return nil, nil, info_err
	end
	if wc.no_pristine(svn_xml.parse_info(raw_info.stdout)) then
		return "", "EMPTY"
	end

	local props, props_err = util.system({ "svn", "proplist", "--xml", "-r", "BASE", "--", target }, { cwd = root })
	if not props then
		if wc.is_added_base_error(props_err) then
			return "", "EMPTY"
		end
		return nil, nil, props_err
	end
	if props.stdout:match('name="svn:special"') then
		return nil, nil, "Editable hunks do not support SVN special entries"
	end
	local loaded, load_err = util.system({ "svn", "cat", "-r", "BASE", "--", target }, { cwd = root, text = false })
	if not loaded then
		if wc.is_added_base_error(load_err) then
			return "", "EMPTY"
		end
		return nil, nil, load_err
	end
	return loaded.stdout, "BASE"
end

local function status_label(code)
	return ({
		M = "modified",
		A = "added",
		D = "deleted",
		R = "replaced",
		C = "conflicted",
		["?"] = "untracked",
		["!"] = "missing",
	})[code] or "changed"
end

function M.probe(path)
	local root, err = wc.get_root(path)
	if not root then
		return nil, err
	end
	return { root = root }
end

function M.probe_async(path, on_done, opts)
	opts = opts or {}
	local task = Task.new(on_done)
	if executable.missing(task, "svn") then
		return task
	end
	task:add(wc.discover_root_async(path, opts, function(result, err, extra)
		if not result then
			return task:finish(nil, err, extra)
		end
		local root = result
		if root == "" then
			return task:finish(nil, "Subversion returned an empty working-copy root")
		end
		task:finish({ root = root })
	end))
	return task
end

function M.load(path)
	local root, err = wc.get_root(path)
	if not root then
		return nil, err or "Not an SVN working copy"
	end

	local relpath, path_err = util.relpath(root, path)
	if not relpath then
		return nil, path_err
	end

	local tracked = is_versioned(path, root)
	if not tracked then
		return nil, "File is not tracked by SVN"
	end
	local base_bytes = ""
	local base_label = "EMPTY"

	local loaded_lines, loaded_label, load_err = load_base_bytes(path, root, relpath)
	if not loaded_lines then
		return nil, load_err or err
	end
	base_bytes = loaded_lines
	base_label = loaded_label or "EMPTY"

	return {
		name = M.name,
		root = root,
		relpath = relpath,
		tracked = tracked,
		base_label = base_label,
		base_bytes = base_bytes,
		base_identity = { root = root, relpath = relpath, content = vim.fn.sha256(vim.base64.encode(base_bytes)) },
	}
end

function M.root(path)
	return wc.get_root(path)
end

function M.is_versioned_async(path, on_done, opts)
	opts = opts or {}
	local task = Task.new(on_done)
	task:add(M.probe_async(path, function(info, err, extra)
		if not task:is_active() then
			return
		end
		if not info then
			return task:finish(false, err, extra)
		end
		local relpath, path_err = util.relpath(info.root, path)
		if not relpath then
			return task:finish(false, path_err)
		end
		task:add(process.start({ "svn", "info", "--", util.svn_wc_target(relpath) }, {
			cwd = info.root,
			timeout = opts.timeout_ms or ASYNC_TIMEOUT_MS,
		}, function(result, tracked_err, raw)
			if result then
				return task:finish(true)
			end
			if wc.is_unversioned_error(tracked_err, raw) then
				return task:finish(false)
			end
			task:finish(false, tracked_err)
		end))
	end, opts))
	return task
end

function M.load_base(path)
	local root, err = wc.get_root(path)
	if not root then
		return nil, err or "Not an SVN working copy"
	end

	local relpath, path_err = util.relpath(root, path)
	if not relpath then
		return nil, path_err
	end

	if not is_versioned(path, root) then
		return nil, "File is not tracked by SVN"
	end

	local lines, base_label, load_err = load_base_bytes(path, root, relpath)
	if not lines then
		return nil, load_err
	end
	return {
		root = root,
		relpath = relpath,
		base_label = base_label,
		base_bytes = lines,
		base_identity = { root = root, relpath = relpath, content = vim.fn.sha256(vim.base64.encode(lines)) },
	}
end

local function load_payload_async(path, on_done, opts, base_only)
	opts = opts or {}
	local task = Task.new(on_done)
	if executable.missing(task, "svn") then
		return task
	end

	local function payload(root, relpath, tracked, base_label, base_bytes, presence)
		local value = {
			root = root,
			relpath = relpath,
			tracked = tracked,
			base_label = base_label,
			presence = presence,
			base_bytes = base_bytes,
			base_identity = { root = root, relpath = relpath, content = vim.fn.sha256(vim.base64.encode(base_bytes)) },
		}
		if not base_only then
			value.name = M.name
		end
		return value
	end

	task:add(wc.discover_root_async(path, opts, function(result, err, extra)
		if not task:is_active() then
			return
		end
		if err then
			return task:finish(nil, err, extra)
		end
		local root = result
		local relpath, path_err = util.relpath(root, path)
		if not relpath then
			return task:finish(nil, path_err)
		end
		local target = util.svn_wc_target(relpath)
		task:add(entry.classify_async(path, function(kind, kind_err)
			local valid, eligibility_err, rejection = entry.editable(kind, kind_err)
			if not valid then
				return task:finish(nil, eligibility_err, rejection)
			end
			task:add(process.start({ "svn", "info", "--xml", "--", target }, {
				cwd = root,
				timeout = opts.timeout_ms or ASYNC_TIMEOUT_MS,
			}, function(info, tracked_err, tracked_raw)
				if not task:is_active() then
					return
				end
				if tracked_err then
					if wc.is_unversioned_error(tracked_err, tracked_raw) then
						return task:finish(nil, "File is not tracked by SVN", { code = "untracked" })
					end
					return task:finish(nil, tracked_err)
				end
				if wc.no_pristine(svn_xml.parse_info(info.stdout)) then
					return task:finish(
						payload(root, relpath, true, "EMPTY", "", { left = "absent", right = "present" })
					)
				end

				task:add(
					process.start(
						{ "svn", "proplist", "--xml", "-r", "BASE", "--", target },
						{ cwd = root, timeout = opts.timeout_ms or ASYNC_TIMEOUT_MS },
						function(props, props_err)
							if not props then
								if wc.is_added_base_error(props_err) then
									return task:finish(
										payload(
											root,
											relpath,
											true,
											"EMPTY",
											"",
											{ left = "absent", right = "present" }
										)
									)
								end
								return task:finish(nil, props_err)
							end
							if props.stdout:match('name="svn:special"') then
								return task:finish(
									nil,
									"Editable hunks do not support SVN special entries",
									{ code = "unsupported_entry", kind = "symlink" }
								)
							end
							task:add(
								process.bytes(
									{ "svn", "cat", "-r", "BASE", "--", target },
									{ cwd = root, timeout = opts.timeout_ms or ASYNC_TIMEOUT_MS },
									function(lines, cat_err)
										if not lines then
											if wc.is_added_base_error(cat_err) then
												return task:finish(
													payload(
														root,
														relpath,
														true,
														"EMPTY",
														"",
														{ left = "absent", right = "present" }
													)
												)
											end
											return task:finish(nil, cat_err)
										end
										task:finish(
											payload(
												root,
												relpath,
												true,
												"BASE",
												lines,
												{ left = "present", right = "present" }
											)
										)
									end
								)
							)
						end
					)
				)
			end))
		end))
	end))
	return task
end

function M.load_async(path, on_done, opts)
	return load_payload_async(path, on_done, opts, false)
end

function M.load_base_async(path, on_done, opts)
	return load_payload_async(path, on_done, opts, true)
end

function M.validate_editable_base_async(path, identity, callback, opts)
	if identity.untracked then
		local task = Task.new(callback)
		task:add(entry.classify_async(path, function(kind, err)
			local valid, why = entry.editable(kind, err)
			if not valid then
				return task:finish(false, why)
			end
			if util.relpath(identity.root, path) ~= identity.relpath then
				return task:finish(false, "Repository entry changed")
			end
			task:add(M.is_versioned_async(path, function(versioned, version_err)
				task:finish(
					not versioned and not version_err,
					version_err or (versioned and "Repository entry is now tracked" or nil)
				)
			end, opts))
		end))
		return task
	end
	return M.load_base_async(path, function(result, err)
		local valid = result ~= nil and vim.deep_equal(result.base_identity, identity)
		callback(valid, err or (not valid and "Hunk base changed; retry the action" or nil))
	end, opts)
end

function M.revert_file(path)
	local root, err = wc.get_root(path)
	if not root then
		return nil, err
	end
	local relpath, path_err = util.relpath(root, path)
	if not relpath then
		return nil, path_err
	end
	return util.system({ "svn", "revert", "--", util.svn_wc_target(relpath) }, { cwd = root })
end

function M.revert_file_async(path, on_done, opts)
	opts = opts or {}
	local task = Task.new(on_done)
	task:add(M.probe_async(path, function(info, err)
		if not task:is_active() then
			return
		end
		if not info then
			return task:finish(nil, err or "Not an SVN working copy")
		end
		local relpath, path_err = util.relpath(info.root, path)
		if not relpath then
			return task:finish(nil, path_err)
		end
		task:add(process.start({ "svn", "info", "--", util.svn_wc_target(relpath) }, {
			cwd = info.root,
			timeout = opts.timeout_ms or ASYNC_TIMEOUT_MS,
		}, function(_, tracked_err, raw)
			if not task:is_active() then
				return
			end
			if tracked_err then
				if wc.is_unversioned_error(tracked_err, raw) then
					return task:finish(nil, "File is untracked; nothing to revert")
				end
				return task:finish(nil, tracked_err)
			end
			local current, current_err = util.relpath(info.root, path)
			if current ~= relpath or util.canonical_path(info.root) ~= info.root then
				return task:finish(nil, current_err or "Repository entry changed before discard; retry the action")
			end
			local start = opts.start or util.system_start
			task:add(start({ "svn", "revert", "--", util.svn_wc_target(relpath) }, {
				cwd = info.root,
				timeout = opts.timeout_ms or ASYNC_TIMEOUT_MS,
				preserve_on_shutdown = true,
				scope = "mutation",
			}, function(result, revert_err)
				if not result then
					return task:finish(nil, revert_err)
				end
				task:finish(result)
			end))
		end))
	end, opts))
	return task
end

function M.parse_status(raw, root)
	local items = {}
	local codes = {
		modified = "M",
		added = "A",
		deleted = "D",
		replaced = "R",
		conflicted = "C",
		unversioned = "?",
		missing = "!",
		obstructed = "~",
		incomplete = "!",
	}
	for _, item in ipairs(svn_xml.parse_status(raw)) do
		local code = codes[item.wc_item]
		if item.wc_item ~= "external" and item.wc_item ~= "ignored" then
			if item.tree_conflicted or item.wc_props == "conflicted" then
				code = "C"
			elseif not code and item.wc_props == "modified" then
				code = "M"
			end
			if code then
				local path = item.path
				items[#items + 1] = {
					status = code,
					label = status_label(code),
					path = path,
					absolute_path = root and util.normalize_literal_path(root .. "/" .. path) or path,
				}
			end
		end
	end
	return items
end

function M.changed_files(root)
	if not executable.available("svn") then
		return nil, "svn executable not found"
	end

	local lines, err = util.system({ "svn", "status", "--xml" }, { cwd = root })
	if not lines then
		return nil, err
	end
	return M.parse_status(lines.stdout, root)
end

function M.changed_files_async(path, on_done, opts)
	opts = opts or {}
	local task = require("lazyvcs.backends.comparison").task(on_done)
	task:add(M.probe_async(path, function(info, err, extra)
		if not task:is_active() then
			return
		end
		if not info then
			return task:finish(nil, err or "Not an SVN working copy", extra)
		end
		task:add(process.bytes({ "svn", "status", "--xml" }, {
			cwd = info.root,
			timeout = opts.timeout_ms or ASYNC_TIMEOUT_MS,
		}, function(lines, status_err)
			if not lines then
				return task:finish(nil, status_err)
			end
			require("lazyvcs.backends.svn_untracked").expand(
				task,
				{ root = info.root, vcs = "svn" },
				svn_xml.parse_status(lines),
				function(paths, expand_err)
					if not paths then
						return task:finish(nil, expand_err)
					end
					local items = vim.tbl_filter(function(item)
						return item.status ~= "?"
					end, M.parse_status(lines, info.root))
					for _, relpath in ipairs(paths) do
						items[#items + 1] = {
							status = "?",
							label = status_label("?"),
							path = relpath,
							absolute_path = util.normalize_literal_path(info.root .. "/" .. relpath),
						}
					end
					task:finish(items)
				end
			)
		end))
	end, opts))
	return task
end

M.resolve_diff_target = diff.resolve_diff_target
M.load_diff_target_async = diff.load_diff_target_async

M.blame_lines = blame.blame_lines
M.blame_lines_async = blame.blame_lines_async
M.parse_blame_entries = blame.parse_blame_entries
M.parse_blame_metadata = blame.parse_blame_metadata
M.line_revision = blame.line_revision
M.line_revision_async = blame.line_revision_async

function M.revision_log(path, revision)
	local root, err = wc.get_root(path)
	if not root then
		return nil, err or "Not an SVN working copy"
	end
	local relpath, path_err = util.relpath(root, path)
	if not relpath then
		return nil, path_err
	end
	local lines, log_err = util.system_lines(
		{ "svn", "log", "-r", tostring(revision), "--", util.svn_wc_target(relpath) },
		{ cwd = root }
	)
	if not lines then
		return nil, log_err
	end
	return lines
end

function M.revision_log_async(path, revision, on_done, opts)
	opts = opts or {}
	local task = Task.new(on_done)
	task:add(M.probe_async(path, function(info, err, extra)
		if not task:is_active() then
			return
		end
		if not info then
			return task:finish(nil, err or "Not an SVN working copy", extra)
		end
		local relpath, path_err = util.relpath(info.root, path)
		if not relpath then
			return task:finish(nil, path_err)
		end
		task:add(process.lines({ "svn", "log", "-r", tostring(revision), "--", util.svn_wc_target(relpath) }, {
			cwd = info.root,
			timeout = opts.timeout_ms or ASYNC_TIMEOUT_MS,
		}, function(lines, log_err)
			if not lines then
				return task:finish(nil, log_err)
			end
			task:finish(lines)
		end))
	end, opts))
	return task
end

return M
