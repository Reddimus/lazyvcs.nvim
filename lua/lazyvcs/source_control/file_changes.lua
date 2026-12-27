-- Actions on one changed file: open its diff, stage, unstage, and discard.
local buffer_guard = require("lazyvcs.source_control.buffer_guard")
local config = require("lazyvcs.config")
local repo_jobs = require("lazyvcs.source_control.repo_jobs")
local sidebar_state = require("lazyvcs.source_control.sidebar_state")
local util = require("lazyvcs.util")

local M = {}

local current_node = sidebar_state.current_node
local current_repo = sidebar_state.current_repo
local navigate_if_visible = sidebar_state.navigate_if_visible
local confirm_mutation = repo_jobs.confirm_mutation
local repo_is_busy = repo_jobs.repo_is_busy
local notify_repo_busy = repo_jobs.notify_repo_busy
local start_simple_repo_job = repo_jobs.start_simple_repo_job

function M.cancel_diff_target(state, _reason)
	local task = state.lazyvcs_diff_target_task
	state.lazyvcs_diff_target_generation = (state.lazyvcs_diff_target_generation or 0) + 1
	state.lazyvcs_diff_target_task = nil
	state.lazyvcs_diff_target_root = nil
	if task then
		local cancel = task.cancel or task.kill
		if type(cancel) == "function" then
			pcall(cancel, task, 15)
		end
	end
end

function M.open_change(state, node)
	node = node or current_node(state)
	if not node or node.type ~= "file" then
		return
	end
	local repo = current_repo(state, node)
	if repo then
		local busy, job = repo_is_busy(repo.root)
		if busy then
			return notify_repo_busy(repo, job)
		end
	end
	if not repo then
		util.notify("Unable to resolve the repository for this change", vim.log.levels.WARN)
		return
	end

	if (node.extra or {}).change_kind == "untracked" then
		local stat = vim.uv.fs_lstat(node.path)
		if stat and stat.type == "directory" then
			return util.notify(
				"Directory changes cannot open as file diffs; open the directory's repository or select a file.",
				vim.log.levels.INFO
			)
		end
	end
	local backends = require("lazyvcs.backends")
	local target = vim.tbl_extend("force", vim.deepcopy(node.extra or {}), {
		vcs = repo.vcs,
		root = repo.root,
		repo_root = repo.root,
		path = node.path,
	})
	M.cancel_diff_target(state, "target replaced")
	local origin_win = vim.api.nvim_get_current_win()
	local origin_path = state.path
	local editor_target = require("lazyvcs.editor_target")
	local destination = editor_target.capture(state.editor_winid, origin_win)
	local generation = state.lazyvcs_diff_target_generation
	state.lazyvcs_diff_target_root = repo.root
	navigate_if_visible(state)

	local completed = false
	local task = backends.load_diff_target_async(target, function(loaded, load_err)
		completed = true
		if state.lazyvcs_diff_target_generation ~= generation then
			return
		end
		local owner_valid = not state.lazyvcs_target_owner_valid or state.lazyvcs_target_owner_valid(state)
		local destination_valid = editor_target.valid(destination)
		if not owner_valid or state.path ~= origin_path or not destination_valid then
			M.cancel_diff_target(state, "target owner changed")
			return
		end
		state.lazyvcs_diff_target_task = nil
		state.lazyvcs_diff_target_root = nil
		navigate_if_visible(state)
		if not loaded then
			util.notify(load_err or "Unable to load the selected diff target", vim.log.levels.ERROR)
			return
		end
		local function open_loaded(comparison)
			local actions = require("lazyvcs.actions")
			destination.preserve_focus = vim.api.nvim_get_current_win() ~= origin_win
			local ok, open_err = pcall(actions.open_target, comparison, destination)
			if not ok then
				util.notify(tostring(open_err):gsub("[\r\n]+", " "), vim.log.levels.ERROR)
			end
		end
		local side = not (loaded.property_only and loaded.property_patch)
				and loaded.editable_side == "right"
				and loaded.right
			or nil
		if side and side.modifiable and side.path then
			local editable_bufnr = vim.fn.bufadd(side.path)
			local buffer_path = util.buf_path(editable_bufnr)
			if buffer_path ~= side.path then
				local Task = require("lazyvcs.backends.task")
				local verify_task = Task.new(function(match, verify_err)
					if state.lazyvcs_diff_target_generation ~= generation then
						return
					end
					local still_owner = not state.lazyvcs_target_owner_valid or state.lazyvcs_target_owner_valid(state)
					if not still_owner or state.path ~= origin_path or not editor_target.valid(destination) then
						M.cancel_diff_target(state, "target owner changed")
						return
					end
					state.lazyvcs_diff_target_task = nil
					state.lazyvcs_diff_target_root = nil
					navigate_if_visible(state)
					if verify_err then
						util.notify(tostring(verify_err):gsub("[\r\n]+", " "), vim.log.levels.WARN)
						return
					end
					loaded._verified_editable_buf = {
						bufnr = editable_bufnr,
						buffer_path = buffer_path,
						side_path = side.path,
						match = match == true,
					}
					open_loaded(loaded)
				end)
				local verify_timeout = config.get().source_control.background.status_timeout_ms
				if verify_timeout and verify_timeout > 0 then
					verify_task:set_deadline(
						math.min(math.ceil(verify_timeout), 2147483646),
						"Buffer path verification timed out"
					)
				end
				state.lazyvcs_diff_target_task = verify_task
				state.lazyvcs_diff_target_root = repo.root
				navigate_if_visible(state)
				util.canonical_entry_path_async(verify_task, side.path, true, function(target)
					if not target then
						verify_task:finish(false)
						return
					end
					util.canonical_entry_path_async(verify_task, buffer_path, true, function(buf_target)
						verify_task:finish(buf_target == target)
					end)
				end)
				return
			end
		end
		open_loaded(loaded)
	end, {
		timeout_ms = config.get().source_control.background.status_timeout_ms,
	})
	if not completed then
		state.lazyvcs_diff_target_task = task
	end
	return task
end

function M.stage_file(state, node)
	node = node or current_node(state)
	if not node or node.type ~= "file" then
		return
	end
	local repo = current_repo(state, node)
	if not repo or repo.vcs ~= "git" then
		util.notify("Stage is only supported for Git file nodes", vim.log.levels.WARN)
		return
	end
	local busy, job = repo_is_busy(repo.root)
	if busy then
		return notify_repo_busy(repo, job)
	end
	local relpath = node.extra.relpath
	local args = node.extra.deleted and { "git", "add", "-A", "--", relpath } or { "git", "add", "--", relpath }
	confirm_mutation(state, "Stage " .. relpath .. " in " .. repo.name .. "?", function()
		start_simple_repo_job(
			state,
			repo,
			{
				action = "stage_file",
				label = "Staging " .. relpath .. "...",
				sync_text = "Stage",
				remote_refresh = false,
			},
			"git_stage_file",
			args,
			{
				git_stage = { { path = node.path, relpath = relpath } },
				guard_paths = { node.path },
				guard_relpaths = { relpath },
			}
		)
	end)
end

local function git_index_paths(node)
	local paths = { node.extra.relpath }
	local index = node.extra.index_status or (node.extra.status or ""):sub(1, 1)
	if index == "R" and node.extra.renamed_from then
		paths[#paths + 1] = node.extra.renamed_from
	end
	return paths, index
end

function M.unstage_file(state, node)
	node = node or current_node(state)
	if not node or node.type ~= "file" then
		return
	end
	local repo = current_repo(state, node)
	if not repo or repo.vcs ~= "git" then
		util.notify("Unstage is only supported for Git file nodes", vim.log.levels.WARN)
		return
	end
	if
		not node.extra
		or not node.extra.relpath
		or node.extra.section == "untracked"
		or node.extra.section == "remote"
	then
		util.notify("Unstage is only supported for tracked Git changes", vim.log.levels.WARN)
		return
	end
	local busy, job = repo_is_busy(repo.root)
	if busy then
		return notify_repo_busy(repo, job)
	end
	local relpath = node.extra.relpath
	local paths, index = git_index_paths(node)
	local addition = index == "A" or node.extra.intent_to_add == true
	local args = addition and { "git", "rm", "--cached", "-f", "--" } or { "git", "restore", "--staged", "--" }
	vim.list_extend(args, paths)
	confirm_mutation(state, "Unstage " .. relpath .. " in " .. repo.name .. "?", function()
		start_simple_repo_job(
			state,
			repo,
			{
				action = "unstage_file",
				label = "Unstaging " .. relpath .. "...",
				sync_text = "Unstage",
				remote_refresh = false,
			},
			"git_unstage_file",
			args,
			{
				git_addition = addition and relpath or nil,
				git_unstage = not addition and paths or nil,
			}
		)
	end)
end

function M.revert_file(state, node)
	node = node or current_node(state)
	if not node or node.type ~= "file" then
		return
	end
	local repo = current_repo(state, node)
	if not repo then
		return
	end
	local busy, job = repo_is_busy(repo.root)
	if busy then
		return notify_repo_busy(repo, job)
	end
	local relpath, path_err = util.relpath(repo.root, node.path)
	if not relpath or relpath ~= node.extra.relpath then
		return util.notify(
			path_err or "Selected repository entry changed; refresh and retry discard",
			vim.log.levels.WARN
		)
	end
	local section = node.extra.section
	if section == "remote" then
		return util.notify(
			"Cannot discard incoming remote SVN changes; update or compare instead.",
			vim.log.levels.WARN
		)
	end
	local change_kind = node.extra.change_kind
	local status = node.extra.status or ""
	if repo.vcs == "git" and (node.extra.intent_to_add or status == " A") then
		return util.notify(
			"Discard refuses intent-to-add content not stored in Git; unstage or delete it explicitly.",
			vim.log.levels.WARN
		)
	end
	local relpaths = repo.vcs == "git" and section == "staged" and git_index_paths(node) or { relpath }
	local paths = { node.path }
	for index = 2, #relpaths do
		local path = util.normalize_literal_path(repo.root .. "/" .. relpaths[index])
		local relative, err = util.relpath(repo.root, path)
		if relative ~= relpaths[index] then
			return util.notify(err or "Rename source changed; refresh and retry discard", vim.log.levels.WARN)
		end
		paths[#paths + 1] = path
	end
	if not buffer_guard.check(repo.root, paths) then
		return
	end
	local action
	local prompt
	local args
	if repo.vcs == "git" and (section == "untracked" or change_kind == "untracked") then
		action = "delete_untracked"
		prompt = "Delete untracked " .. relpath .. " from " .. repo.name .. "?"
		args = {
			"git",
			"--literal-pathspecs",
			"status",
			"--porcelain=v1",
			"-z",
			"--untracked-files=normal",
			"--",
			relpath,
		}
	elseif repo.vcs == "git" and section == "staged" then
		action = "discard_staged"
		prompt = "Discard staged and working tree changes for "
			.. table.concat(relpaths, " and ")
			.. " in "
			.. repo.name
			.. "?"
		args = status:sub(1, 1) == "A" and { "git", "rm", "-f", "--", relpath }
			or vim.list_extend(
				{ "git", "restore", "--no-recurse-submodules", "--source=HEAD", "--staged", "--worktree", "--" },
				relpaths
			)
	elseif repo.vcs == "git" and section == "merge" then
		action = "discard_staged"
		prompt = "Restore " .. relpath .. " to HEAD, replacing index and working tree changes in " .. repo.name .. "?"
		args = { "git", "restore", "--no-recurse-submodules", "--source=HEAD", "--staged", "--worktree", "--", relpath }
	elseif repo.vcs == "git" then
		action = "discard_unstaged"
		prompt = "Discard unstaged changes for " .. relpath .. " in " .. repo.name .. "?"
		args = { "git", "restore", "--no-recurse-submodules", "--worktree", "--", relpath }
	elseif change_kind == "untracked" then
		util.notify(
			"Deleting unversioned SVN paths is not supported safely; delete the path explicitly.",
			vim.log.levels.WARN
		)
		return
	else
		action = "svn_revert"
		prompt = "Discard local SVN changes for " .. relpath .. " in " .. repo.name .. "?"
		args = { "svn", "revert", "--", util.svn_wc_target(relpath) }
	end
	local function discard(subtrees, svn_discard)
		if not buffer_guard.check(repo.root, paths, subtrees) then
			return
		end
		confirm_mutation(state, prompt, function()
			local git_head_restore = repo.vcs == "git"
					and action == "discard_staged"
					and not (section == "staged" and status:sub(1, 1) == "A")
					and relpaths
				or nil
			start_simple_repo_job(
				state,
				repo,
				{
					action = action,
					label = "Discarding " .. relpath .. "...",
					sync_text = "Discard",
					remote_refresh = false,
					checktime = true,
				},
				action,
				args,
				{
					guard_modified_buffers = true,
					guard_paths = paths,
					guard_relpaths = relpaths,
					guard_subtrees = subtrees,
					svn_discard = svn_discard,
					git_addition = repo.vcs == "git" and section == "staged" and status:sub(1, 1) == "A" and relpath
						or nil,
					git_conflict = repo.vcs == "git" and section == "merge" and relpath or nil,
					git_head_restore = git_head_restore,
					tracked_discard = action ~= "delete_untracked" and vim.tbl_map(function(index)
						return {
							path = paths[index],
							relpath = relpaths[index],
							directory = svn_discard and svn_discard.kind == "dir",
						}
					end, vim.fn.range(1, #paths)) or nil,
					git_untracked_delete = action == "delete_untracked" and { path = node.path, relpath = relpath }
						or nil,
				}
			)
		end)
	end
	if repo.vcs ~= "svn" then
		return discard(action == "delete_untracked" and paths or nil)
	end
	local origin_path = state.path
	repo_jobs.start_command(
		repo,
		"svn_discard_info",
		{ "svn", "info", "--xml", "--depth", "empty", "--", util.svn_wc_target(relpath) },
		function(result, err, raw)
			if
				(raw and raw.cancelled)
				or state.lazyvcs_tearing_down
				or not sidebar_state.window_exists(state)
				or state.path ~= origin_path
			then
				return
			end
			if err then
				return util.notify((tostring(err):gsub("[\r\n]+", " ")), vim.log.levels.ERROR)
			end
			local info = require("lazyvcs.backends.xml").parse_info(result.stdout)
			if not info or not info.kind or not info.schedule then
				return util.notify("Unable to classify SVN discard target; refresh and retry.", vim.log.levels.WARN)
			end
			local recursive = info.kind == "dir"
				and (info.schedule == "delete" or info.schedule == "add" or info.schedule == "replace")
			if recursive then
				prompt = "Discard SVN directory " .. relpath .. " and its descendants in " .. repo.name .. "?"
				args = { "svn", "revert", "--depth", "infinity", "--", util.svn_wc_target(relpath) }
			end
			discard(
				recursive and paths or nil,
				{ relpath = relpath, recursive = recursive, kind = info.kind, schedule = info.schedule }
			)
		end,
		-- This preflight runs before start_repo_job advances the generation, so
		-- cancelling it must not mark later Discard preflights stale.
		{ generation = false }
	)
end

return M
