-- Git backend: work-tree discovery, index bases for the live diff, status,
-- whole-file discard and revision logs. Diff targets and blame live in
-- git_diff.lua and git_blame.lua and are re-exported here.
local util = require("lazyvcs.util")
local process = require("lazyvcs.backends.process")
local entry = require("lazyvcs.backends.entry")
local Task = require("lazyvcs.backends.task")
local base = require("lazyvcs.backends.git_base")
local executable = require("lazyvcs.backends.executable")

-- LuaLS checks this table against the backend contract in types.lua; the
-- functions below supply the fields the constructor leaves out.
---@type lazyvcs.Backend
---@diagnostic disable-next-line: missing-fields
local M = {
	name = "git",
}

local ASYNC_TIMEOUT_MS = executable.TIMEOUT_MS

local function get_root(path)
	if not executable.available("git") then
		return nil, "git executable not found"
	end
	local cwd, cwd_err = util.existing_directory(path)
	if not cwd then
		return nil, cwd_err
	end
	local result, err = util.system({ "git", "rev-parse", "--show-toplevel" }, { cwd = cwd, text = false })
	if not result then
		return nil, err
	end
	-- Canonicalize roots to match sidebar identities, including Windows short paths.
	return process.root_output(result.stdout)
end

-- `git status --porcelain` reports two status columns (index, worktree). Collapse
-- them to the single most meaningful code so the sidebar and picker can share the
-- svn presentation.
local function status_label(code)
	return ({
		M = "modified",
		A = "added",
		D = "deleted",
		R = "renamed",
		C = "copied",
		U = "conflicted",
		["?"] = "untracked",
		["!"] = "ignored",
	})[code] or "changed"
end

function M.probe(path)
	-- A worktree link can have a new target with the same environment.
	---@type string?
	local problem
	if vim.env.GIT_WORK_TREE then
		util.invalidate_git_entries()
		if vim.env.GIT_DIR and vim.env.GIT_DIR ~= "" and vim.env.GIT_WORK_TREE ~= "" then
			local abs = util.absolute_literal_path(vim.env.GIT_WORK_TREE)
			if abs then
				local _, err, code = vim.uv.fs_realpath(abs)
				if err and code ~= "ENOENT" and code ~= "ENOTDIR" then
					problem = tostring(err)
				end
			end
		end
	end
	local root, err = get_root(path)
	if not root then
		return nil, err or problem, problem and { problem = problem } or nil
	end
	return { root = root, problem = problem }
end

local function discover_root_async(path, opts, callback)
	local task = Task.new(callback)
	local timeout = opts.timeout_ms
	if timeout == nil then
		timeout = ASYNC_TIMEOUT_MS
	end
	if timeout > 0 then
		task:set_deadline(math.min(math.ceil(timeout), 2147483646), "Git root discovery timed out")
	end
	local probe = task:guard(function(cwd, cwd_err)
		if not cwd then
			return task:finish(nil, cwd_err)
		end
		local function discover(selection, problem)
			task:add(process.root({ "git", "rev-parse", "--show-toplevel" }, {
				cwd = cwd,
				root = opts.root,
				git_selection = selection,
				timeout = timeout,
			}, function(root, err, extra)
				if problem and not root then
					extra = vim.tbl_extend("force", extra or {}, { problem = problem })
				end
				task:finish(root, err or problem, extra)
			end))
		end
		if opts.root then
			return discover()
		end
		require("lazyvcs.process_options").git_probe_async(task, cwd, discover, nil, nil, opts.git_selectors)
	end)
	return process.probe_directory(task, path, opts, probe)
end

M.probe_async = process.root_probe(M.name, discover_root_async, "Git returned an empty working-tree root")

function M.load(path)
	local payload, err = M.load_base(path)
	if not payload then
		return nil, err
	end
	payload.name = M.name
	payload.tracked = not payload.base_identity.untracked
	return payload
end

function M.root(path)
	return get_root(path)
end

local function with_git_dir(task, root, relpath, timeout, done, opts)
	task:add(
		require("lazyvcs.backends.git_index").directory_async(
			root,
			relpath,
			timeout,
			task:guard(function(dir, err, extra)
				if not dir then
					return task:finish(nil, err, extra)
				end
				done(dir, extra)
			end),
			opts
		)
	)
end

M.is_versioned_async = process.tracking_probe(M, function(relpath)
	if relpath == "." then
		return { "git", "ls-files", "--error-unmatch", "--", relpath }
	end
	return { "git", "ls-files", "--stage", "-z", "--error-unmatch", "--", relpath }
end, function(_, raw)
	return raw and raw.code == 1
end, function(task, relpath, options, inspect)
	with_git_dir(task, options.cwd, relpath, options.timeout, function(dir, probe)
		options.git_selection = { directory = dir, canonical = options.cwd }
		inspect({ git_dir = dir, git_metadata = probe and probe.metadata, git_explicit = probe and probe.explicit })
	end, { track_config = true })
end, function(result, relpath, identity)
	if relpath ~= "." then
		if not result.stdout_truncated and not result.stderr_truncated then
			local mode, oid, stage, indexed = result.stdout:match("^(%d+) (%x+) (%d)\t([^%z]+)%z$")
			if stage == "0" and indexed == relpath and (mode == "100644" or mode == "100755" or mode == "120000") then
				identity.git_entry = mode .. " " .. oid
				return
			end
		end
		-- Mark non-stage-0 entries (such as unmerged conflicts) explicitly so
		-- resolving them in the index during confirmation cannot authorize Discard.
		identity.git_entry = false
	end
end)

-- Base content for gutter signs and previews: the index, matching what the live
-- diff compares against. Untracked files have an empty base, the Git counterpart
-- of an SVN file scheduled for addition.
function M.load_base(path)
	local root, relpath = process.locate(get_root, path, "Not a Git working tree")
	if not root then
		return nil, relpath
	end
	local item, eligibility_err = base.editable_sync(root, relpath, path)
	if not item then
		return nil, eligibility_err
	end
	if item.untracked then
		return base.finalize_payload({
			root = root,
			relpath = relpath,
			base_label = "EMPTY",
			base_bytes = "",
			base_identity = { vcs = M.name, root = root, relpath = relpath, untracked = true },
		})
	end

	local encoding, encoding_err = base.encoding_sync(root, relpath)
	if not encoding then
		return nil, encoding_err
	end
	local loaded, load_err = util.system(base.index_command(relpath, item.oid, encoding), { cwd = root, text = false })
	if not loaded then
		return nil, load_err
	end
	return base.finalize_payload({
		root = root,
		relpath = relpath,
		base_label = "INDEX",
		base_bytes = loaded.stdout,
		base_encoding = encoding.encoding,
		base_identity = {
			root = root,
			relpath = relpath,
			mode = item.mode,
			oid = item.oid,
			working_tree_encoding = encoding.attribute,
			filter = encoding.filter,
		},
	}, not encoding.checkout)
end

local function load_payload_async(path, on_done, options, base_only)
	options = options or {}
	-- Only full session payloads name their backend.
	local name = not base_only and M.name or nil
	local task = Task.new(on_done)

	local function read(root, relpath, opts)
		task:add(entry.classify_async(path, function(kind, kind_err)
			local valid, eligibility_err, rejection = entry.editable(kind, kind_err)
			if not valid then
				return task:finish(nil, eligibility_err, rejection)
			end
			task:add(
				process.start(
					{ "git", "ls-files", "--stage", "-z", "--error-unmatch", "--", relpath },
					base.read_options(root, opts),
					task:guard(function(_, tracked_err, raw)
						if tracked_err then
							-- `--error-unmatch` uses exit 1 for an ordinary untracked path.
							-- Other exit codes indicate a real repository/process failure.
							if not raw or raw.code ~= 1 then
								return task:finish(nil, tracked_err)
							end
							local payload = {
								name = name,
								root = root,
								relpath = relpath,
								tracked = false,
								base_label = "EMPTY",
								base_bytes = "",
								base_identity = { vcs = M.name, root = root, relpath = relpath, untracked = true },
							}
							return task:add(
								process.start(
									{ "git", "check-ignore", "-q", "--", "./" .. relpath },
									base.read_options(root, opts),
									function(ignored, ignore_err, ignore_raw)
										if ignored then
											return task:finish(nil, "File is ignored by Git", { code = "untracked" })
										end
										if not ignore_raw or ignore_raw.code ~= 1 then
											return task:finish(nil, ignore_err)
										end
										task:finish(base.finalize_payload(payload))
									end
								)
							)
						end

						if raw and (raw.stdout_truncated or raw.stderr_truncated) then
							return task:finish(nil, "Git index output was truncated")
						end
						local item, parse_err = base.index_entry(raw and raw.stdout, relpath)
						if not item then
							if base_only and parse_err and parse_err:match("^Unmerged") then
								return task:finish(nil)
							end
							return task:finish(nil, parse_err or "Missing exact index entry")
						end

						-- Start the larger read first; check-attr finishes while it streams.
						local attributes
						task:add(
							process.bytes(
								{ "git", "show", item.oid },
								base.read_options(root, opts),
								function(bytes, show_err)
									if bytes == nil then
										return task:finish(nil, show_err)
									end
									local payload = {
										name = name,
										root = root,
										relpath = relpath,
										tracked = true,
										base_label = "INDEX",
										base_bytes = bytes,
										base_identity = {
											root = root,
											relpath = relpath,
											mode = item.mode,
											oid = item.oid,
										},
									}
									base.finish_index_payload(task, root, relpath, payload, opts, nil, attributes)
								end
							)
						)
						attributes = base.attributes_async(task, root, relpath, opts)
					end)
				)
			)
		end))
	end
	local on_root = process.with_relpath(task, path, function(root, relpath)
		local subdir = relpath:match("^(.+)/")
		if options.index_at_root or options.git_selection ~= nil or not subdir then
			return read(root, relpath, options)
		end
		-- A nested Git directory can use this same worktree. Refresh from
		-- the index Git selects at the file, just as hunk writes do.
		local function selected(dir, err, extra)
			if err then
				return task:finish(nil, err, extra)
			end
			if not dir then
				return read(root, relpath, options)
			end
			local selection = { canonical = root, directory = dir }
			read(root, relpath, vim.tbl_extend("force", options, { git_selection = selection }))
		end
		local index = require("lazyvcs.backends.git_index")
		task:add(index.directory_async(root, relpath, options.timeout_ms, task:guard(selected), { subdir = subdir }))
	end)
	local timeout = options.timeout_ms or ASYNC_TIMEOUT_MS
	executable.with_available(task, "git", function(remaining)
		if remaining ~= timeout then
			options = vim.tbl_extend("force", options, { timeout_ms = remaining })
		end
		task:add(discover_root_async(path, options, on_root))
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
	local function loaded(result, err)
		local valid = result ~= nil and vim.deep_equal(result.base_identity, identity)
		callback(valid, err or (not valid and "Hunk base changed; retry the action" or nil))
	end
	if identity.index_stages then
		return base.conflict_base_async(path, identity.root, identity.relpath, loaded, opts)
	end
	return M.load_base_async(path, loaded, opts)
end

-- Diff targets and blame load on first use; gutter signs need neither.
local function forward(module, name)
	return function(...)
		return require(module)[name](...)
	end
end

M.resolve_diff_target = forward("lazyvcs.backends.git_diff", "resolve_diff_target")
M.load_diff_target_async = forward("lazyvcs.backends.git_diff", "load_diff_target_async")

-- Porcelain NUL records retain literal destination and source path bytes.
function M.parse_status(raw, root, conflicts_only)
	local status = require("lazyvcs.backends.git_status")
	local records, err = status.parse(raw)
	if not records then
		return nil, err
	end
	local items = {}
	for _, item in ipairs(records) do
		local unmerged = status.is_unmerged(item.status)
		if unmerged or not conflicts_only then
			local index, worktree = item.status:sub(1, 1), item.status:sub(2, 2)
			local code = unmerged and "U" or (worktree ~= " " and worktree or index)
			items[#items + 1] = {
				status = code,
				label = status_label(code),
				path = item.path,
				absolute_path = root and util.normalize_literal_path(root .. "/" .. item.path) or item.path,
			}
		end
	end
	return items
end

function M.changed_files(root)
	if not executable.available("git") then
		return nil, "git executable not found"
	end
	local result, err = util.system(
		{ "git", "status", "--porcelain=v1", "-z", "--untracked-files=all" },
		{ cwd = root, text = false }
	)
	if not result then
		return nil, err
	end
	return M.parse_status(result.stdout, root)
end

function M.changed_files_async(path, on_done, opts)
	opts = opts or {}
	local task = Task.new(on_done)
	task:add(M.probe_async(path, function(info, err, extra)
		if not info then
			return task:finish(nil, err or "Not a Git working tree", extra)
		end
		local untracked = opts.conflicts_only and "--untracked-files=no" or "--untracked-files=all"
		task:add(process.bytes({ "git", "status", "--porcelain=v1", "-z", untracked }, {
			cwd = info.root,
			timeout = opts.timeout_ms or ASYNC_TIMEOUT_MS,
		}, function(raw, status_err)
			if not raw then
				return task:finish(nil, status_err)
			end
			task:finish(M.parse_status(raw, info.root, opts.conflicts_only))
		end))
	end, opts))
	return task
end

local function revert_index_error(result, relpath, expected_entry)
	local mode, oid, stage, indexed = result.stdout:match("^(%d+) (%x+) (%d)\t([^%z]+)%z$")
	if result.stdout == "" and not result.stdout_truncated then
		return "File is untracked; nothing to revert"
	end
	if
		result.stdout_truncated
		or result.stderr_truncated
		or stage ~= "0"
		or indexed ~= relpath
		or (mode ~= "100644" and mode ~= "100755" and mode ~= "120000")
	then
		return "Whole-file Discard requires an exact index file; refresh and retry"
	end
	if expected_entry ~= nil and (mode .. " " .. oid) ~= expected_entry then
		return "Git index changed since confirmation; nothing was restored"
	end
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

function M.revert_file(path)
	local root, relpath = process.locate(get_root, path, "Not a Git working tree")
	if not root then
		return nil, relpath
	end
	local result, index_err = util.system(
		{ "git", "ls-files", "--stage", "-z", "--", relpath },
		{ cwd = root, text = false }
	)
	index_err = result and revert_index_error(result, relpath) or index_err
	if not result or index_err then
		return nil, index_err
	end
	local intent, intent_err = require("lazyvcs.backends.git_index").intent_to_add(root, relpath)
	if intent == nil then
		return nil, intent_err
	end
	if intent then
		return nil, "Intent-to-add file has no saved index content; nothing to revert"
	end

	local stat, stat_err = vim.uv.fs_lstat(path)
	local refusal = revert_stat_error(stat, stat_err)
	if refusal then
		return nil, refusal
	end
	-- Windows lstat also calls junctions links. Only symbolic links are eligible.
	if stat and stat.type == "link" and vim.fn.has("win32") == 1 then
		local command, env = util.windows_link_command(path)
		if not util.parse_windows_symlink(util.system(command, { cwd = root, env = env })) then
			return nil, "Whole-file Discard refuses junction or directory link obstruction"
		end
	end
	local current, current_err = util.relpath(root, path)
	if current ~= relpath or util.canonical_path(root) ~= root then
		return nil, current_err or "Repository entry changed before discard; retry the action"
	end
	return util.system({ "git", "restore", "--worktree", "--no-recurse-submodules", "--", relpath }, { cwd = root })
end

function M.revert_file_async(path, on_done, opts)
	opts = opts or {}
	local selectors = require("lazyvcs.process_options")
	local environment = opts.git_environment or selectors.git_selectors()
	return process.locate_async(M, path, on_done, opts, "Not a Git working tree", function(task, root, relpath, timeout)
		if not vim.deep_equal(environment, selectors.git_selectors()) then
			return task:finish(nil, "Git environment changed during Discard; nothing was restored")
		end
		-- A direct call has no confirmation snapshot. Capture its Git directory
		-- before the first index read and verify it again before writing.
		local confirmed = opts.confirmed_repo
		local selection = { canonical = root, directory = confirmed and confirmed.git_dir }
		local index = require("lazyvcs.backends.git_index")
		local inspect, before, retried
		local function perform_restore(after)
			if not vim.deep_equal(environment, selectors.git_selectors()) then
				return task:finish(nil, "Git environment changed during Discard; nothing was restored")
			end
			-- Another client can replace a staged file with an intent entry
			-- while Git checks the directory. Recheck once for unrelated edits.
			if not vim.deep_equal(before, after) then
				if retried then
					return task:finish(nil, "Git index changed during Discard; refresh and retry")
				end
				retried = true
				return inspect(after)
			end
			local current, current_err = util.relpath(root, path)
			if current ~= relpath or util.canonical_path(root) ~= root then
				return task:finish(nil, current_err or "Repository entry changed before discard; retry the action")
			end
			local start = opts.start or util.system_start
			task:add(start({ "git", "restore", "--worktree", "--no-recurse-submodules", "--", relpath }, {
				cwd = root,
				git_selection = selection,
				timeout = timeout,
				preserve_on_shutdown = true,
				scope = "mutation",
			}, function(result, restore_err)
				task:finish(result, restore_err)
			end))
		end
		local function verify(dir, probe)
			if dir ~= selection.directory then
				return task:finish(nil, "Git repository changed since confirmation; nothing was restored")
			end
			probe.metadata = before
			index.stat_async(task, selection, timeout, perform_restore, probe)
		end
		local function restore()
			task:add(index.intent_to_add_async(root, relpath, process.start, function(intent, intent_err)
				if intent == nil then
					return task:finish(nil, intent_err)
				end
				if intent then
					return task:finish(nil, "Intent-to-add file has no saved index content; nothing to revert")
				end
				with_git_dir(task, root, relpath, timeout, verify)
			end, { timeout = timeout, git_selection = selection }))
		end

		local checked = task:guard(function(result, index_err)
			index_err = result and revert_index_error(result, relpath, confirmed and confirmed.git_entry) or index_err
			if index_err or not result then
				return task:finish(nil, index_err)
			end
			local request, submit_err = vim.uv.fs_lstat(path, function(stat_err, stat)
				vim.schedule(util.safe_callback(task:guard(function()
					local refusal = revert_stat_error(stat, stat_err)
					if refusal then
						return task:finish(nil, refusal)
					end
					if stat and stat.type == "link" and vim.fn.has("win32") == 1 then
						local command, env = util.windows_link_command(path)
						return task:add(process.start(command, {
							cwd = root,
							env = env,
							timeout = timeout,
						}, function(link)
							if not util.parse_windows_symlink(link) then
								return task:finish(
									nil,
									"Whole-file Discard refuses junction or directory link obstruction"
								)
							end
							restore()
						end))
					end
					restore()
				end)))
			end)
			if not request then
				return task:finish(nil, "Cannot verify whole-file Discard target: " .. tostring(submit_err))
			end
		end)
		inspect = function(stat)
			if
				confirmed
				and confirmed.git_metadata
				and (
					not vim.deep_equal(stat.config, confirmed.git_metadata.config)
					or not vim.deep_equal(stat.worktrees, confirmed.git_metadata.worktrees)
					or not vim.deep_equal(stat.markers, confirmed.git_metadata.markers)
					or not vim.deep_equal(stat.commondir, confirmed.git_metadata.commondir)
				)
			then
				return task:finish(nil, "Git repository changed since confirmation; nothing was restored")
			end
			before = stat
			task:add(
				process.start(
					{ "git", "ls-files", "--stage", "-z", "--", relpath },
					{ cwd = root, timeout = timeout, git_selection = selection },
					checked
				)
			)
		end
		local function begin(dir, probe)
			selection.directory = dir
			local explicit = probe and probe.explicit or (confirmed and confirmed.git_explicit) or false
			index.stat_async(
				task,
				selection,
				timeout,
				inspect,
				nil,
				{ explicit_worktree = explicit, relpath = relpath }
			)
		end
		if selection.directory then
			return begin(selection.directory)
		end
		with_git_dir(task, root, relpath, timeout, begin)
	end)
end

M.blame_lines = forward("lazyvcs.backends.git_blame", "blame_lines")
M.blame_lines_async = forward("lazyvcs.backends.git_blame", "blame_lines_async")
M.parse_blame_entries = forward("lazyvcs.backends.git_blame", "parse_blame_entries")
M.parse_blame_metadata = forward("lazyvcs.backends.git_blame", "parse_blame_metadata")
M.line_revision = forward("lazyvcs.backends.git_blame", "line_revision")
M.line_revision_async = forward("lazyvcs.backends.git_blame", "line_revision_async")

local function revision_log_command(revision)
	return {
		"git",
		"show",
		"--no-ext-diff",
		"--no-color",
		"--stat",
		"--format=medium",
		"--encoding=UTF-8",
		"--end-of-options",
		tostring(revision),
		"--",
	}
end

function M.revision_log(path, revision)
	local root, err = process.locate(get_root, path, "Not a Git working tree")
	if not root then
		return nil, err
	end
	return util.system_lines(revision_log_command(revision), { cwd = root })
end

function M.revision_log_async(path, revision, on_done, opts)
	return process.locate_async(M, path, on_done, opts, "Not a Git working tree", function(task, root, _, timeout)
		task:add(
			process.lines(revision_log_command(revision), { cwd = root, timeout = timeout }, function(lines, log_err)
				task:finish(lines, log_err)
			end)
		)
	end)
end

return M
