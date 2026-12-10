-- Commit from the sidebar: edit or generate the message, then commit after a
-- fresh status check. The message reaches Git or SVN through a private file.
local ai = require("lazyvcs.source_control.ai")
local commit_drafts = require("lazyvcs.source_control.commit_drafts")
local config = require("lazyvcs.config")
local input = require("lazyvcs.source_control.input")
local jobs = require("lazyvcs.source_control.jobs")
local model = require("lazyvcs.source_control.model")
local picker = require("lazyvcs.picker")
local repo_jobs = require("lazyvcs.source_control.repo_jobs")
local session_state = require("lazyvcs.state")
local sidebar_state = require("lazyvcs.source_control.sidebar_state")
local util = require("lazyvcs.util")

local M = {}

local draft_record = commit_drafts.draft_record
local cancel_ticket = commit_drafts.cancel_ticket
local set_commit_draft = commit_drafts.set_commit_draft
local begin_commit_generation = commit_drafts.begin_commit_generation
local finish_commit_generation = commit_drafts.finish_commit_generation
local navigate = sidebar_state.navigate
local window_exists = sidebar_state.window_exists
local current_repo = sidebar_state.current_repo
local navigate_if_visible = sidebar_state.navigate_if_visible
local confirm_mutation = repo_jobs.confirm_mutation
local repo_is_busy = repo_jobs.repo_is_busy
local notify_repo_busy = repo_jobs.notify_repo_busy
local set_repo_job = repo_jobs.set_repo_job
local start_repo_job = repo_jobs.start_repo_job
local start_command = repo_jobs.start_command

local function start_commit_command(repo, message, on_done)
	local args = repo.vcs == "git" and { "git", "-c", "i18n.commitEncoding=UTF-8", "commit", "-F", "-" }
		or { "svn", "commit", "-F", "-" }
	if repo.vcs == "svn" then
		args[#args + 1] = "--encoding"
		args[#args + 1] = "UTF-8"
		args[#args + 1] = util.svn_target(repo.root)
	end
	return start_command(repo, repo.vcs .. "_commit", args, on_done, {
		start = function(command, process_opts, on_exit)
			local message_index
			for index, arg in ipairs(command) do
				if arg == "-F" then
					message_index = index + 1
					break
				end
			end
			if not message_index or not command[message_index] then
				on_exit(nil, "Commit command is missing the -F message file argument")
				return
			end
			local commit_files = require("lazyvcs.source_control.commit_files")
			local file, file_err = commit_files.create(message)
			if not file then
				on_exit(nil, file_err)
				return
			end
			local function cleanup()
				commit_files.release(file)
			end
			command[message_index] = file.path
			process_opts.preserve_on_shutdown = process_opts.preserve_on_shutdown and file.persistent
			local started, handle = pcall(util.system_start, command, process_opts, function(...)
				cleanup()
				on_exit(...)
			end)
			if not started then
				cleanup()
				on_exit(nil, util.truncate((tostring(handle):gsub("[\r\n]+", " ")), 512))
				return
			end
			commit_files.attach(file, handle)
			return handle
		end,
	})
end

function M.edit_commit_message(state, node)
	local repo = current_repo(state, node)
	if not repo then
		return
	end
	local busy, job = repo_is_busy(repo.root)
	if busy and job then
		return notify_repo_busy(repo, job)
	end

	input.open(state, repo, state.lazyvcs_commit_drafts[repo.root] or "", function(value)
		if value == nil then
			return
		end
		set_commit_draft(state, repo.root, util.trim(value))
		navigate(state)
	end)
end

function M.generate_commit_message(state, node)
	local repo = current_repo(state, node)
	if not repo then
		return
	end
	local busy, job = repo_is_busy(repo.root)
	if busy then
		return notify_repo_busy(repo, job)
	end
	local ticket = begin_commit_generation(state, repo.root)
	if state.lazyvcs_repaint then
		state.lazyvcs_repaint(state)
	end
	local function finish(message, err)
		local record = draft_record(state, repo.root)
		if not ticket.active or record.current ~= ticket or record.revision ~= ticket.revision then
			return
		end
		if err then
			if finish_commit_generation(ticket) then
				ai.notify_error(repo.root, err)
			end
			return
		end
		local draft = util.trim((state.lazyvcs_commit_drafts or {})[repo.root] or "")
		if message and util.trim(message) ~= "" and draft ~= "" and draft ~= message then
			return picker.select(
				{ "Replace", "Keep" },
				{ prompt = "Replace commit draft with: " .. util.truncate_display(message, 60) .. "?" },
				function(choice)
					if
						finish_commit_generation(ticket, choice == "Replace" and message or nil)
						and state.lazyvcs_repaint
					then
						state.lazyvcs_repaint(state)
					end
				end
			)
		end
		finish_commit_generation(ticket, message)
	end
	local ok, task, err = pcall(ai.generate, repo, finish, {
		owner = state,
		on_cancel = function()
			finish_commit_generation(ticket)
		end,
	})
	if not ok or not task then
		finish(nil, ok and err or task)
		return
	end
	ticket.task = task
	if not ticket.active then
		cancel_ticket(ticket)
	end
end

function M.commit_repo(state, node)
	local repo = current_repo(state, node)
	if not repo then
		return
	end
	local message = util.trim(state.lazyvcs_commit_drafts[repo.root] or "")
	if message == "" then
		util.notify("Commit message is empty", vim.log.levels.WARN)
		return
	end
	local busy, job = repo_is_busy(repo.root)
	if busy then
		return notify_repo_busy(repo, job)
	end
	local draft_revision = draft_record(state, repo.root).revision

	local origin_path = state.path
	local preparing = { status = "running", action = "commit", label = "Preparing commit...", owner = state }
	set_repo_job(state, repo.root, preparing)
	preparing = session_state.get_repo_job(repo.root)

	model.load_repo_summary_async(repo, { remote_refresh = false }, function(args, opts, done)
		return jobs.command(repo, "commit_preflight", args, {
			owner = state,
			scope = "commit_preflight",
			priority = 100,
			timeout_ms = config.get().source_control.background.status_timeout_ms,
			output_limit_bytes = opts.output_limit_bytes,
		}, done)
	end, function(fresh, err)
		if session_state.get_repo_job(repo.root) ~= preparing then
			return
		end
		session_state.clear_repo_job(repo.root)
		if state.lazyvcs_tearing_down or not window_exists(state) or state.path ~= origin_path then
			return
		end
		navigate_if_visible(state)
		if not fresh or fresh.incomplete or fresh.error then
			return util.notify(
				"Commit status failed; refresh and retry: " .. tostring(err or fresh and fresh.error),
				vim.log.levels.WARN
			)
		end
		repo = fresh
		if repo.counts.local_changes == 0 then
			util.notify(
				repo.vcs == "git" and "No local Git changes to commit" or "No local SVN changes to commit",
				vim.log.levels.WARN
			)
			return
		end
		local function start_commit(stage_all)
			confirm_mutation(state, "Commit changes in " .. repo.name .. "?", function()
				if state.lazyvcs_tearing_down or not window_exists(state) or state.path ~= origin_path then
					return
				end
				local busy_now, current_job = repo_is_busy(repo.root)
				if busy_now then
					return notify_repo_busy(repo, current_job)
				end
				if stage_all then
					start_repo_job(state, repo, {
						action = "commit",
						label = "Committing...",
						sync_text = "Commit",
						remote_refresh = repo.vcs == "svn",
						clear_draft = true,
						draft_revision = draft_revision,
						start = function(resolve, reject)
							start_command(repo, "git_stage_all", { "git", "add", "-A" }, function(_, add_err, add_raw)
								if add_err then
									return reject(add_err, add_raw)
								end
								start_commit_command(repo, message, function(result, commit_err, commit_raw)
									if commit_err then
										return reject(commit_err, commit_raw)
									end
									resolve(result, commit_raw)
								end)
							end, { git_require_resolved = true })
						end,
					})
					return
				end
				start_repo_job(state, repo, {
					action = "commit",
					label = "Committing...",
					sync_text = "Commit",
					remote_refresh = repo.vcs == "svn",
					clear_draft = true,
					draft_revision = draft_revision,
					start = function(resolve, reject)
						start_commit_command(repo, message, function(result, commit_err, commit_raw)
							if commit_err then
								return reject(commit_err, commit_raw)
							end
							resolve(result, commit_raw)
						end)
					end,
				})
			end)
		end
		if repo.vcs == "git" and repo.counts.staged == 0 then
			picker.select({
				"Stage all and commit",
				"Cancel",
			}, {
				prompt = "No staged changes in " .. repo.name,
				snacks = {
					layout = "select",
					matcher = { sort_empty = true },
				},
			}, function(choice)
				if choice ~= "Stage all and commit" or state.lazyvcs_tearing_down or not window_exists(state) then
					return
				end
				start_commit(true)
			end)
			return
		end
		start_commit(false)
	end)
end

return M
