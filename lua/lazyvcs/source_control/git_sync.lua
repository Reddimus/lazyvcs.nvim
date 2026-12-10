-- Git push, publish, pull, and sync. Each resolves the current branch and its
-- upstream just before the network mutation; pull and sync only fast-forward.
local buffer_guard = require("lazyvcs.source_control.buffer_guard")
local confirm = require("lazyvcs.source_control.confirm")
local repo_jobs = require("lazyvcs.source_control.repo_jobs")
local util = require("lazyvcs.util")

local M = {}

local start_command = repo_jobs.start_command
local current_repo_job = repo_jobs.current_repo_job
local close_sessions_for_repo = repo_jobs.close_sessions_for_repo

local function parse_git_branch_state(line)
	line = line or ""
	return {
		ahead = tonumber(line:match("ahead (%d+)") or "0") or 0,
		behind = tonumber(line:match("behind (%d+)") or "0") or 0,
		has_upstream = line:match("%.%.%.") ~= nil,
		gone = line:find("[gone]", 1, true) ~= nil,
	}
end

local function parse_git_remotes(stdout)
	local seen = {}
	local remotes = {}
	for _, line in ipairs(util.split_lines(stdout or "")) do
		local remote = util.trim(line)
		if remote ~= "" and not seen[remote] then
			seen[remote] = true
			remotes[#remotes + 1] = remote
		end
	end
	return remotes
end

local function select_publish_remote(remotes)
	for _, remote in ipairs(remotes) do
		if remote == "origin" then
			return remote
		end
	end
	if #remotes == 1 then
		return remotes[1]
	end
	return nil
end

local function start_git_status(repo, on_done)
	start_command(
		repo,
		"git_status",
		{ "git", "status", "--branch", "--porcelain=v1", "--untracked-files=no", "--ignored=no" },
		function(status_result, status_err, raw)
			if status_err then
				return on_done(nil, status_err, raw)
			end

			local lines = util.split_lines(status_result.stdout)
			local branch_state = parse_git_branch_state(lines[1])
			on_done(branch_state, nil)
		end
	)
end

local function start_git_current_branch(repo, on_done)
	start_command(repo, "git_current_branch", { "git", "branch", "--show-current" }, function(result, err, raw)
		if err then
			return on_done(nil, err, raw)
		end
		local branch = util.trim(result and result.stdout or "")
		if branch == "" then
			return on_done(nil, "Cannot mutate detached HEAD in " .. repo.name .. ". Check out a branch first.", raw)
		end
		on_done(branch, nil)
	end)
end

local function start_git_upstream(repo, branch_name, on_done)
	start_command(repo, "git_upstream", {
		"git",
		"for-each-ref",
		"--format=%(refname)%00%(upstream)%00%(upstream:remotename)%00%(upstream:remoteref)",
		"refs/heads/" .. branch_name,
	}, function(upstream, upstream_err, raw)
		if upstream_err then
			return on_done(nil, upstream_err, raw)
		end

		local value = upstream and upstream.stdout or ""
		if value == "" then
			return on_done({ missing = true }, nil)
		end
		local ref, full, remote, branch = value:match("^([^%z]+)%z([^%z]*)%z([^%z]*)%z([^%z\n]*)\n?$")
		if ref == "refs/heads/" .. branch_name and full == "" and remote == "" and branch == "" then
			return on_done({ missing = true }, nil)
		end
		if
			ref ~= "refs/heads/" .. branch_name
			or not full
			or not full:match("^refs/")
			or remote == ""
			or not branch:match("^refs/")
		then
			return on_done(
				nil,
				"Invalid or incomplete upstream metadata for " .. repo.name .. "; refresh and retry.",
				raw
			)
		end
		on_done({ remote = remote, branch = branch, full = full }, nil)
	end)
end

local function git_push_args(remote, refspec, set_upstream)
	local args = { "git", "push" }
	if set_upstream then
		args[#args + 1] = "--set-upstream"
	end
	vim.list_extend(args, { "--", remote, refspec })
	return args
end

local function confirm_git_intent(repo, branch, upstream, label, on_ready, on_done)
	local push_intent = require("lazyvcs.source_control.push_intent")
	start_command(repo, "git_push_policy", push_intent.policy_args(), function(result, err, raw)
		if err then
			return on_done(nil, err, raw)
		end
		if result.stdout_truncated then
			return on_done(nil, "Cannot verify push.default; refresh and retry.", raw)
		end
		local policy = util.trim(result.stdout or "")
		local target = upstream.missing and "refs/heads/" .. branch or upstream.branch
		local failure = push_intent.policy_error(branch, target, policy)
		if failure then
			return on_done(nil, failure)
		end
		local intent = {
			branch = branch,
			remote = upstream.remote,
			target = target,
			full = upstream.full,
			missing = upstream.missing,
			policy = policy,
		}
		local owner = current_repo_job(repo.root)
		return confirm.mutation({
			prompt = label
				.. " refs/heads/"
				.. branch
				.. " -> "
				.. intent.remote
				.. " "
				.. target
				.. " in "
				.. repo.name
				.. "?",
		}, function()
			if current_repo_job(repo.root) ~= owner then
				return
			end
			on_ready(intent)
		end, function()
			if current_repo_job(repo.root) ~= owner then
				return
			end
			on_done(nil, "Cancelled", { code = 130, stdout = "", stderr = "Cancelled", cancelled = true })
		end)
	end)
end

local function push_with_intent(repo, branch, upstream, on_done)
	return confirm_git_intent(repo, branch, upstream, upstream.missing and "Publish" or "Push", function(intent)
		start_command(
			repo,
			upstream.missing and "git_publish" or "git_push",
			git_push_args(intent.remote, "refs/heads/" .. branch .. ":" .. intent.target, upstream.missing),
			on_done,
			{
				branch_ref = "refs/heads/" .. branch,
				git_remote_intent = intent,
			}
		)
	end, on_done)
end

local function start_git_fast_forward(repo, branch, upstream, ask, on_done)
	local plan = require("lazyvcs.source_control.push_intent")
	local intent = {
		kind = "fast_forward",
		branch = branch,
		remote = upstream.remote,
		target = upstream.branch,
		full = upstream.full,
	}
	start_command(repo, "git_upstream_target", plan.target_args(intent), function(result, err, raw)
		if err then
			return on_done(nil, err, raw)
		end
		local oid = util.trim(result.stdout or "")
		if result.stdout_truncated or not plan.valid_oid(oid) then
			return on_done(nil, "Cannot verify fetched upstream commit; refresh and retry.", raw)
		end
		intent.oid = oid
		local owner = current_repo_job(repo.root)
		local function start()
			if current_repo_job(repo.root) ~= owner then
				return
			end
			if ask then
				if not buffer_guard.check(repo.root) then
					return on_done(
						nil,
						"Cancelled",
						{ code = 130, stdout = "", stderr = "Cancelled", cancelled = true }
					)
				end
				close_sessions_for_repo(repo.root)
			end
			start_command(repo, "git_merge", { "git", "merge", "--ff-only", oid }, on_done, {
				guard_modified_buffers = true,
				branch_ref = "refs/heads/" .. branch,
				git_remote_intent = intent,
			})
		end
		if not ask then
			return start()
		end
		return confirm.mutation(
			{
				prompt = "Fast-forward refs/heads/"
					.. branch
					.. " from "
					.. upstream.remote
					.. " "
					.. upstream.branch
					.. " ("
					.. oid:sub(1, 12)
					.. ") in "
					.. repo.name
					.. "?",
			},
			start,
			function()
				if current_repo_job(repo.root) ~= owner then
					return
				end
				on_done(nil, "Cancelled", { code = 130, stdout = "", stderr = "Cancelled", cancelled = true })
			end
		)
	end)
end

local function start_git_publish(repo, on_done, expected_branch)
	start_command(repo, "git_remotes", { "git", "remote" }, function(remote_result, remote_err, raw)
		if remote_err then
			return on_done(nil, remote_err, raw)
		end

		local remotes = parse_git_remotes(remote_result and remote_result.stdout or "")
		local remote = select_publish_remote(remotes)
		if not remote then
			if #remotes == 0 then
				return on_done(nil, "Cannot publish " .. repo.name .. " because it has no Git remotes.", raw)
			end
			return on_done(
				nil,
				"Cannot publish " .. repo.name .. " because it has multiple Git remotes and no origin remote.",
				raw
			)
		end

		-- Resolve the branch immediately before the destructive network mutation;
		-- the cached sidebar model may be stale or the branch may have changed in
		-- another terminal while the remote list was loading.
		start_git_current_branch(repo, function(branch, branch_err, branch_raw)
			if branch_err then
				return on_done(nil, branch_err, branch_raw)
			end
			if expected_branch and branch ~= expected_branch then
				return on_done(nil, "Branch changed while preparing to publish; retry the action.")
			end
			start_git_upstream(repo, branch, function(upstream, upstream_err, upstream_raw)
				if upstream_err then
					return on_done(nil, upstream_err, upstream_raw)
				end
				if upstream.missing then
					upstream.remote = remote
				end
				return push_with_intent(repo, branch, upstream, on_done)
			end)
		end)
	end)
end

local function start_git_push(repo, on_done)
	start_git_current_branch(repo, function(branch, branch_err, branch_raw)
		if branch_err then
			return on_done(nil, branch_err, branch_raw)
		end
		start_git_upstream(repo, branch, function(upstream, upstream_err, upstream_raw)
			if upstream_err then
				return on_done(nil, upstream_err, upstream_raw)
			end
			if upstream.missing then
				return start_git_publish(repo, on_done)
			end

			return push_with_intent(repo, branch, upstream, on_done)
		end)
	end)
end

local function start_git_integrate(repo, sync, on_done)
	start_git_current_branch(repo, function(branch, branch_err, branch_raw)
		if branch_err then
			return on_done(nil, branch_err, branch_raw)
		end
		start_git_upstream(repo, branch, function(upstream, upstream_err, upstream_raw)
			if upstream_err then
				return on_done(nil, upstream_err, upstream_raw)
			end
			if upstream.missing then
				if sync then
					return start_git_publish(repo, on_done, branch)
				end
				return on_done(nil, "Branch " .. branch .. " has no upstream to fast-forward from.")
			end
			local function integrate()
				start_command(
					repo,
					"git_fetch",
					{ "git", "fetch", "--prune", "--quiet", "--", upstream.remote },
					function(_, fetch_err, fetch_raw)
						if fetch_err then
							return on_done(nil, fetch_err, fetch_raw)
						end
						start_git_current_branch(repo, function(current, current_err, current_raw)
							if current_err then
								return on_done(nil, current_err, current_raw)
							end
							if current ~= branch then
								return on_done(nil, "Branch changed while fetching; retry the action.")
							end
							start_git_status(repo, function(branch_state, status_err, status_raw)
								if status_err then
									return on_done(nil, status_err, status_raw)
								end
								if branch_state.gone then
									return on_done(
										nil,
										"Upstream branch "
											.. upstream.remote
											.. "/"
											.. upstream.branch:gsub("^refs/heads/", "")
											.. " is gone. Push to publish or unset upstream."
									)
								end
								if branch_state.ahead > 0 and branch_state.behind > 0 then
									return on_done(
										nil,
										"Pull and Sync only fast-forward. This branch has diverged; explicitly merge or rebase, then retry Sync."
									)
								end
								if branch_state.behind > 0 then
									return start_git_fast_forward(repo, branch, upstream, sync, on_done)
								end
								if sync and branch_state.ahead > 0 then
									return push_with_intent(repo, branch, upstream, on_done)
								end
								on_done({ code = 0, stdout = "", stderr = "" }, nil)
							end)
						end)
					end
				)
			end
			return integrate()
		end)
	end)
end

M.start_git_push = start_git_push
M.start_git_integrate = start_git_integrate

return M
