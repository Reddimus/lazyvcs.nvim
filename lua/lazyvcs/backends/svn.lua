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

local function is_versioned(root, relpath)
	local _, err = util.system({ "svn", "info", "--", util.svn_wc_target(relpath) }, { cwd = root })
	return err == nil
end

local function load_base_bytes(path, root, relpath)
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

M.probe_async = process.root_probe(M.name, wc.discover_root_async, "Subversion returned an empty working-copy root")

function M.load(path)
	local payload, err = M.load_base(path)
	if not payload then
		return nil, err
	end
	payload.name = M.name
	payload.tracked = true
	return payload
end

function M.root(path)
	return wc.get_root(path)
end

M.is_versioned_async = process.tracking_probe(M, function(relpath)
	return { "svn", "info", "--", util.svn_wc_target(relpath) }
end, wc.is_unversioned_error)

function M.load_base(path)
	local root, relpath = process.locate(wc.get_root, path, "Not an SVN working copy")
	if not root then
		return nil, relpath
	end

	if not is_versioned(root, relpath) then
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

	local timeout = opts.timeout_ms or ASYNC_TIMEOUT_MS
	local function payload(root, relpath, base_label, base_bytes, presence)
		return {
			-- Only full session payloads name their backend.
			name = not base_only and M.name or nil,
			root = root,
			relpath = relpath,
			tracked = true,
			base_label = base_label,
			presence = presence,
			base_bytes = base_bytes,
			base_identity = { root = root, relpath = relpath, content = vim.fn.sha256(vim.base64.encode(base_bytes)) },
		}
	end

	local on_root = process.with_relpath(task, path, function(root, relpath)
		local target = util.svn_wc_target(relpath)
		-- Entries scheduled for addition have no BASE text yet.
		local function finish_added()
			task:finish(payload(root, relpath, "EMPTY", "", { left = "absent", right = "present" }))
		end
		task:add(entry.classify_async(path, function(kind, kind_err)
			local valid, eligibility_err, rejection = entry.editable(kind, kind_err)
			if not valid then
				return task:finish(nil, eligibility_err, rejection)
			end
			task:add(process.start({ "svn", "info", "--xml", "--", target }, {
				cwd = root,
				timeout = timeout,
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
					return finish_added()
				end

				task:add(
					process.start(
						{ "svn", "proplist", "--xml", "-r", "BASE", "--", target },
						{ cwd = root, timeout = timeout },
						function(props, props_err)
							if not props then
								if wc.is_added_base_error(props_err) then
									return finish_added()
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
									{ cwd = root, timeout = timeout },
									function(lines, cat_err)
										if not lines then
											if wc.is_added_base_error(cat_err) then
												return finish_added()
											end
											return task:finish(nil, cat_err)
										end
										task:finish(
											payload(
												root,
												relpath,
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
	end)
	executable.with_available(task, "svn", function(remaining)
		if remaining ~= timeout then
			timeout = remaining
			opts = vim.tbl_extend("force", opts, { timeout_ms = remaining })
		end
		task:add(wc.discover_root_async(path, opts, on_root))
	end, timeout)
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

local function revert_stat_error(stat, err)
	if err and err ~= "ENOENT" and not tostring(err):match("^ENOENT[: ]") then
		return "Cannot verify whole-file Discard target: " .. tostring(err)
	end
	if not stat and not err then
		return "Cannot verify whole-file Discard target"
	end
	if stat and stat.type ~= "file" and stat.type ~= "link" then
		return "Whole-file Discard refuses " .. stat.type .. " obstruction; refresh and retry"
	end
end

local function revert_windows_link_error(result)
	local is_symlink, is_directory = util.parse_windows_symlink(result)
	if not is_symlink then
		return "Whole-file Discard refuses junction or unknown link obstruction"
	end
	if is_directory then
		-- Subversion cannot replace a directory link on Windows; revert fails
		-- and leaves the working copy locked.
		return "Whole-file Discard refuses directory link obstruction; Subversion cannot replace it on Windows"
	end
end

local function git_work_tree_conflict(git_environment, root, relpath)
	local selectors = require("lazyvcs.process_options")
	if not vim.deep_equal(git_environment, selectors.git_selectors()) then
		return "Git environment changed during Discard; nothing was restored"
	end
	if not (git_environment.GIT_DIR and git_environment.GIT_WORK_TREE) then
		return nil
	end
	local abs = util.absolute_literal_path(git_environment.GIT_WORK_TREE)
	if not abs then
		return "Git environment changed during Discard; nothing was restored"
	end
	local _, err, code = vim.uv.fs_realpath(abs)
	if err and code ~= "ENOENT" and code ~= "ENOTDIR" then
		return "Git environment changed during Discard; nothing was restored"
	end
	local target_dir = vim.fs.dirname(util.normalize_literal_path(root .. "/" .. relpath))
	local selection = selectors.git_work_tree_selection(git_environment, target_dir)
	if
		selection
		and selection.canonical
		and util.relative_literal_path(root, selection.canonical, vim.fn.has("win32") == 1)
	then
		return "Git environment changed during Discard; nothing was restored"
	end
	return nil
end

local function check_git_work_tree_async(task, git_environment, root, relpath, timeout, done)
	local selectors = require("lazyvcs.process_options")
	if not vim.deep_equal(git_environment, selectors.git_selectors()) then
		return task:finish(nil, "Git environment changed during Discard; nothing was restored")
	end
	if not (git_environment.GIT_DIR and git_environment.GIT_WORK_TREE) then
		return done()
	end
	local target_dir = vim.fs.dirname(util.normalize_literal_path(root .. "/" .. relpath))
	local probe = task:add(Task.new(task:guard(function(selection, problem)
		if not vim.deep_equal(git_environment, selectors.git_selectors()) then
			return task:finish(nil, "Git environment changed during Discard; nothing was restored")
		end
		if problem then
			return task:finish(nil, problem)
		end
		if
			selection
			and selection.canonical
			and util.relative_literal_path(root, selection.canonical, vim.fn.has("win32") == 1)
		then
			return task:finish(nil, "Git environment changed during Discard; nothing was restored")
		end
		done()
	end)))
	if timeout and timeout > 0 then
		probe:set_deadline(math.min(math.ceil(timeout), 2147483646), "Git worktree check timed out")
	end
	selectors.git_probe_async(probe, target_dir, function(selection, problem)
		probe:finish(selection, problem)
	end, nil, nil, git_environment)
end

function M.revert_file(path)
	local root, relpath = process.locate(wc.get_root, path, "Not an SVN working copy")
	if not root then
		return nil, relpath
	end
	local target = util.normalize_literal_path(root .. "/" .. relpath)
	local stat, stat_err = vim.uv.fs_lstat(target)
	local refusal = revert_stat_error(stat, stat_err)
	if refusal then
		return nil, refusal
	end
	-- libuv reports junctions and file and directory symbolic links as links on Windows.
	if stat and stat.type == "link" and vim.fn.has("win32") == 1 then
		local command, env = util.windows_link_command(target)
		local link_err = revert_windows_link_error(util.system(command, { cwd = root, env = env }))
		if link_err then
			return nil, link_err
		end
	end
	local current, current_err = util.relpath(root, path)
	if current ~= relpath or util.canonical_path(root) ~= root then
		return nil, current_err or "Repository entry changed before discard; retry the action"
	end
	local conflict = git_work_tree_conflict(require("lazyvcs.process_options").git_selectors(), root, relpath)
	if conflict then
		return nil, conflict
	end
	return util.system({ "svn", "revert", "--", util.svn_wc_target(relpath) }, { cwd = root })
end

function M.revert_file_async(path, on_done, opts)
	opts = opts or {}
	local selectors = require("lazyvcs.process_options")
	local git_environment = opts.git_environment or selectors.git_selectors()
	return process.locate_async(
		M,
		path,
		on_done,
		opts,
		"Not an SVN working copy",
		function(task, root, relpath, timeout)
			local perform_revert = task:guard(function()
				check_git_work_tree_async(task, git_environment, root, relpath, timeout, function()
					local current, current_err = util.relpath(root, path)
					if current ~= relpath or util.canonical_path(root) ~= root then
						return task:finish(
							nil,
							current_err or "Repository entry changed before discard; retry the action"
						)
					end
					if not vim.deep_equal(git_environment, selectors.git_selectors()) then
						return task:finish(nil, "Git environment changed during Discard; nothing was restored")
					end
					local start = opts.start or util.system_start
					task:add(start({ "svn", "revert", "--", util.svn_wc_target(relpath) }, {
						cwd = root,
						timeout = timeout,
						preserve_on_shutdown = true,
						scope = "mutation",
					}, function(result, revert_err)
						task:finish(result, revert_err)
					end))
				end)
			end)
			check_git_work_tree_async(task, git_environment, root, relpath, timeout, function()
				task:add(process.start(
					{ "svn", "info", "--", util.svn_wc_target(relpath) },
					{
						cwd = root,
						timeout = timeout,
					},
					task:guard(function(_, tracked_err, raw)
						if tracked_err then
							if wc.is_unversioned_error(tracked_err, raw) then
								return task:finish(nil, "File is untracked; nothing to revert")
							end
							return task:finish(nil, tracked_err)
						end
						local target = util.normalize_literal_path(root .. "/" .. relpath)
						local request, submit_err = vim.uv.fs_lstat(target, function(stat_err, stat)
							vim.schedule(util.safe_callback(task:guard(function()
								local refusal = revert_stat_error(stat, stat_err)
								if refusal then
									return task:finish(nil, refusal)
								end
								if stat and stat.type == "link" and vim.fn.has("win32") == 1 then
									local command, env = util.windows_link_command(target)
									return task:add(process.start(
										command,
										{
											cwd = root,
											env = env,
											timeout = timeout,
										},
										task:guard(function(link)
											local link_err = revert_windows_link_error(link)
											if link_err then
												return task:finish(nil, link_err)
											end
											perform_revert()
										end)
									))
								end
								perform_revert()
							end)))
						end)
						if not request then
							return task:finish(nil, "Cannot verify whole-file Discard target: " .. tostring(submit_err))
						end
					end)
				))
			end)
		end
	)
end

function M.parse_status(raw, root, conflicts_only)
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
			if code and (not conflicts_only or (code == "C" and not item.file_external)) then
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
		local args = { "svn", "status", "--xml" }
		if opts.conflicts_only then
			args[#args + 1] = "--ignore-externals"
		end
		task:add(process.bytes(args, {
			cwd = info.root,
			timeout = opts.timeout_ms or ASYNC_TIMEOUT_MS,
		}, function(lines, status_err)
			if not lines then
				return task:finish(nil, status_err)
			end
			if opts.conflicts_only then
				return task:finish(M.parse_status(lines, info.root, true))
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
	local root, relpath = process.locate(wc.get_root, path, "Not an SVN working copy")
	if not root then
		return nil, relpath
	end
	return util.system_lines(
		{ "svn", "log", "-r", tostring(revision), "--", util.svn_wc_target(relpath) },
		{ cwd = root }
	)
end

function M.revision_log_async(path, revision, on_done, opts)
	return process.locate_async(
		M,
		path,
		on_done,
		opts,
		"Not an SVN working copy",
		function(task, root, relpath, timeout)
			task:add(
				process.lines(
					{ "svn", "log", "-r", tostring(revision), "--", util.svn_wc_target(relpath) },
					{ cwd = root, timeout = timeout },
					function(lines, log_err)
						task:finish(lines, log_err)
					end
				)
			)
		end
	)
end

return M
