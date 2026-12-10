-- Runs repository mutations as tracked jobs: one running job per repository,
-- generations that retire stale results, the preflight guards and base-change
-- notifications around each command, and the refresh after it finishes.
local buffer_guard = require("lazyvcs.source_control.buffer_guard")
local commit_drafts = require("lazyvcs.source_control.commit_drafts")
local confirm = require("lazyvcs.source_control.confirm")
local config = require("lazyvcs.config")
local jobs = require("lazyvcs.source_control.jobs")
local mutation_start = require("lazyvcs.source_control.mutation_start")
local session_state = require("lazyvcs.state")
local sidebar_state = require("lazyvcs.source_control.sidebar_state")
local util = require("lazyvcs.util")

local remote_snapshots = require("lazyvcs.source_control.remote_refresh")

local M = {}
local mutation_generations = {}

local navigate_if_visible = sidebar_state.navigate_if_visible

local function confirm_mutation(_, message, on_confirm)
	return confirm.mutation({
		prompt = message,
	}, on_confirm)
end

local function close_sessions_for_repo(repo_root)
	local actions = require("lazyvcs.actions")
	for _, session in ipairs(session_state.list()) do
		if session.root == repo_root then
			actions.close(session)
		end
	end
end

local function current_repo_job(repo_root)
	return session_state.get_repo_job(repo_root)
end

local function repo_is_busy(repo_root)
	local job = current_repo_job(repo_root)
	return job and job.status == "running", job
end

local function notify_repo_busy(repo, job)
	util.notify((job and job.label or "Repository action") .. " already running for " .. repo.name, vim.log.levels.INFO)
end

local function clear_repo_job_errors(repo_root)
	session_state.clear_repo_job_errors(repo_root)
end

local function set_repo_job(state, repo_root, job)
	session_state.set_repo_job(repo_root, job)
	navigate_if_visible(state)
end

local function repository_changed(state, root, remote_refresh, cancelled)
	if state.lazyvcs_repository_changed then
		return state.lazyvcs_repository_changed(state, root, remote_refresh, cancelled)
	end
	sidebar_state.invalidate_repo(state, root, remote_refresh)
	navigate_if_visible(state)
end

local function finish_repo_job(state, repo, spec, result, err, raw)
	local current = session_state.get_repo_job(repo.root)
	if not current or current.generation ~= spec.generation then
		return
	end
	if raw and raw.cancelled then
		session_state.clear_repo_job(repo.root)
		repository_changed(state, repo.root, false, true)
		return
	end
	if err then
		session_state.set_repo_job(repo.root, {
			status = "error",
			action = spec.action,
			label = spec.label,
			sync_text = spec.sync_text,
			error = err,
			timed_out = raw and raw.timed_out == true or false,
		})
		repository_changed(state, repo.root, false)
		-- `.` opens repository actions in every sync_button_behavior; `s` may run Sync.
		local suffix = "; .: Show Last Error"
		local width = math.max(1, vim.o.columns - 1)
		local summary = vim.fn.strtrans((tostring(err):gsub("[\r\n]+", " ")))
		util.notify(
			util.truncate_display(util.truncate_display(summary, math.max(0, width - #suffix)) .. suffix, width),
			vim.log.levels.ERROR
		)
		return
	end

	session_state.clear_repo_job(repo.root)
	if repo.vcs == "svn" and spec.action == "commit" and not (result and (result.stdout or ""):find("%S")) then
		util.notify("No revision was created.", vim.log.levels.WARN)
	end
	if
		spec.clear_draft
		and commit_drafts.draft_record(state, repo.root).revision == spec.draft_revision
		and (repo.vcs ~= "svn" or spec.action ~= "commit" or (result and (result.stdout or ""):find("%S")))
	then
		commit_drafts.set_commit_draft(state, repo.root, "")
	end
	if spec.checktime then
		vim.cmd("silent! checktime")
	end
	if type(spec.after_success) == "function" then
		spec.after_success(result)
	end
	repository_changed(state, repo.root, spec.remote_refresh)
end

local function start_repo_job(state, repo, spec)
	local busy, job = repo_is_busy(repo.root)
	if busy then
		notify_repo_busy(repo, job)
		return false
	end
	if spec.guard_modified_buffers and not buffer_guard.check(repo.root) then
		session_state.clear_repo_job(repo.root)
		navigate_if_visible(state)
		return false
	end

	clear_repo_job_errors(repo.root)
	if spec.close_sessions then
		close_sessions_for_repo(repo.root)
	end

	mutation_generations[repo.root] = (mutation_generations[repo.root] or 0) + 1
	spec.generation = mutation_generations[repo.root]
	set_repo_job(state, repo.root, {
		status = "running",
		action = spec.action,
		label = spec.label,
		sync_text = spec.sync_text or spec.label,
		generation = spec.generation,
		owner = repo.root,
	})

	local completed = false
	local function resolve(result, raw)
		if completed then
			return
		end
		completed = true
		finish_repo_job(state, repo, spec, result, nil, raw)
	end
	local function reject(err, raw)
		if completed then
			return
		end
		completed = true
		finish_repo_job(state, repo, spec, nil, err, raw)
	end
	local ok, start_err = pcall(spec.start, resolve, reject)
	if not ok then
		reject(tostring(start_err))
		return false
	end
	return true
end

local read_only_commands = {
	git_status = true,
	git_current_branch = true,
	git_upstream = true,
	git_remotes = true,
	git_push_policy = true,
	git_upstream_target = true,
	git_fetch = true,
	svn_discard_info = true,
}

local function start_command(repo, kind, args, on_done, opts)
	opts = opts or {}
	local timeout = opts.timeout_ms or config.get().source_control.background.mutation_timeout_ms
	local base_mutation = kind == "git_stage_file"
		or kind == "git_unstage_file"
		or kind == "discard_staged"
		or kind == "git_stage_all"
		or kind == "git_commit"
		or kind == "git_merge"
		or kind == "svn_commit"
		or kind == "svn_update"
		or kind == "switch_mutation"
	local process_start = opts.start
	if
		base_mutation
		or opts.guard_modified_buffers
		or opts.branch_ref
		or opts.svn_discard
		or opts.git_untracked_delete
	then
		process_start = function(command, process_opts, on_exit)
			local signs, change, blame_change, live_change
			local guards = vim.tbl_extend("force", {}, opts)
			if base_mutation then
				local paths
				if kind == "git_stage_file" or kind == "git_unstage_file" or kind == "discard_staged" then
					paths = {}
					local after_separator = false
					for _, arg in ipairs(command) do
						if after_separator then
							paths[#paths + 1] = util.normalize_literal_path(repo.root .. "/" .. arg)
						elseif arg == "--" then
							after_separator = true
						end
					end
				end
				signs = require("lazyvcs.signs")
				guards.on_mutation_start = function()
					if opts.on_mutation_start then
						opts.on_mutation_start()
					end
					if repo.vcs == "svn" then
						remote_snapshots.invalidate(repo.root)
					end
					change = signs.begin_base_change(repo.root, paths)
					local actions = package.loaded["lazyvcs.actions"]
					if actions and actions.begin_base_change then
						live_change = actions.begin_base_change(repo.root, paths)
					end
					if
						kind == "git_commit"
						or kind == "svn_commit"
						or kind == "git_merge"
						or kind == "svn_update"
						or kind == "switch_mutation"
					then
						blame_change = require("lazyvcs.blame").begin_history_change(repo.root)
					end
				end
			end
			local function settle_base()
				if live_change then
					local settled = live_change
					live_change = nil
					util.safe_callback(require("lazyvcs.actions").finish_base_change)(settled)
				end
				if change then
					local settled = change
					change = nil
					if repo.vcs == "svn" then
						remote_snapshots.invalidate(repo.root)
					end
					util.safe_callback(signs.finish_base_change)(settled)
				end
				if blame_change then
					local settled = blame_change
					blame_change = nil
					util.safe_callback(require("lazyvcs.blame").finish_history_change)(settled)
				end
			end
			local function settle(result, err, raw)
				settle_base()
				on_exit(result, err, raw)
			end
			-- Custom starters (for example private commit-message files) spawn the command
			-- themselves; without a preflight the base changes when they start.
			if opts.start and not (opts.guard_modified_buffers or opts.branch_ref or opts.svn_discard) then
				if guards.on_mutation_start then
					guards.on_mutation_start()
				end
				local ok, handle = pcall(opts.start, command, process_opts, settle)
				if not ok then
					settle_base()
					error(handle, 0)
				end
				return handle
			end
			return mutation_start.start(repo, command, process_opts, guards, settle)
		end
	end
	return jobs.command(repo, kind, args, {
		cwd = opts.cwd or repo.root,
		timeout_ms = timeout,
		kill_grace_ms = opts.kill_grace_ms,
		output_limit_bytes = opts.output_limit_bytes,
		owner = opts.owner or repo.root,
		scope = opts.scope or (read_only_commands[kind] and kind or "mutation"),
		-- `generation = false` keeps a read-only preflight out of mutation generations.
		generation = opts.generation ~= false and (opts.generation or mutation_generations[repo.root]) or nil,
		priority = opts.priority or 100,
		start = process_start,
	}, function(result, err, raw)
		on_done(result, err, raw)
	end)
end

-- Report a command callback to a job's `resolve` or `reject`.
local function settle(resolve, reject)
	return function(result, err, raw)
		if err then
			return reject(err, raw)
		end
		resolve(result, raw)
	end
end

local function start_simple_repo_job(state, repo, spec, kind, args, opts)
	spec.start = function(resolve, reject)
		start_command(repo, kind, args, settle(resolve, reject), opts)
	end
	return start_repo_job(state, repo, spec)
end

M.confirm_mutation = confirm_mutation
M.close_sessions_for_repo = close_sessions_for_repo
M.current_repo_job = current_repo_job
M.repo_is_busy = repo_is_busy
M.notify_repo_busy = notify_repo_busy
M.clear_repo_job_errors = clear_repo_job_errors
M.set_repo_job = set_repo_job
M.start_repo_job = start_repo_job
M.start_command = start_command
M.start_simple_repo_job = start_simple_repo_job
M.settle = settle

return M
