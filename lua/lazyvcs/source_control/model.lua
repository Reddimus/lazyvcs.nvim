-- Repository discovery and status loading for the sidebar. The status records,
-- their parsers, and the node tree live in repo_status, status_parse, and tree;
-- this module re-exports them so callers keep one entry point.
local util = require("lazyvcs.util")
local Task = require("lazyvcs.backends.task")
local svn_xml = require("lazyvcs.backends.xml")
local repo_status = require("lazyvcs.source_control.repo_status")
local status_parse = require("lazyvcs.source_control.status_parse")
local tree = require("lazyvcs.source_control.tree")

local M = {}

M.repo_selector_id = tree.repo_selector_id
M.repo_changes_id = tree.repo_changes_id
M.collect = tree.collect
M.make_error = repo_status.make_error
M.make_placeholder = repo_status.make_placeholder
M.merge_summary = repo_status.merge_summary
M.merge_details = repo_status.merge_details
M.with_remote_snapshot = repo_status.with_remote_snapshot
M.refresh_cache = repo_status.refresh_cache

-- The launcher reserves half of a shared output budget for stdout.
local STATUS_OUTPUT_LIMIT = 64 * 1024 * 1024

local function truncated_output_error(result, command)
	if result and result.stdout_truncated then
		return command .. " output was truncated; repository state was not loaded"
	end
end

local uv = vim.uv

local function join(...)
	return table.concat({ ... }, "/")
end

local normalize = util.normalize_literal_path

-- Canonicalize repository roots once at identity boundaries, not for every scanned
-- directory or changed file.
local canonical_root = util.canonical_path

local basename = vim.fs.basename

local parse_svn_info_xml = svn_xml.parse_info
local sync_badge = repo_status.sync_badge
local svn_branch_from_info = status_parse.svn_branch_from_info
local git_cap_metadata = status_parse.git_cap_metadata
local build_git_summary = status_parse.build_git_summary
local build_git_detail = status_parse.build_git_detail
local build_svn_summary = status_parse.build_svn_summary
local build_svn_detail = status_parse.build_svn_detail

local function annotate_repos(root, repos)
	local name_counts = {}
	for _, repo in ipairs(repos) do
		name_counts[repo.name] = (name_counts[repo.name] or 0) + 1
	end

	for _, repo in ipairs(repos) do
		repo.relpath = util.relative_literal_path(root, repo.root) or repo.name
		if name_counts[repo.name] > 1 then
			repo.path_label = repo.relpath
		else
			local parent = vim.fs.dirname(repo.relpath)
			repo.path_label = parent and parent ~= "." and parent ~= repo.relpath and parent or nil
		end
	end
end

local function merge_enclosing(root, repos, enclosing, kind)
	local seen, merged = {}, {}
	for _, repo in ipairs(repos) do
		repo.root = canonical_root(repo.root)
		if not seen[repo.root] then
			seen[repo.root] = true
			merged[#merged + 1] = repo
		end
	end
	if enclosing then
		enclosing = canonical_root(enclosing)
		if not seen[enclosing] and kind then
			merged[#merged + 1] = { vcs = kind, root = enclosing, name = basename(enclosing) }
		end
	end
	for index, repo in ipairs(merged) do
		repo.order = index
	end
	annotate_repos(root, merged)
	return merged
end

---Incremental, cancellable repository discovery. Directory entries are consumed
---in bounded batches so large workspaces yield back to Neovim between scans.
---Root scan failures return nil, error. Other scan failures return repositories,
---nil, { incomplete = { "<path>: <error>", ... } }.
function M.discover_async(root, max_depth, on_done, opts)
	opts = opts or {}
	root = canonical_root(root)
	max_depth = math.max(0, max_depth or 0)
	local task = Task.new(util.safe_callback(on_done))
	local repos = {}
	local incomplete = {}
	local seen = {}
	local retry = {}
	local stack = {
		{ root = root, depth = 0, entered = false },
	}
	local budget = math.max(1, opts.entry_budget or 128)

	local function finish()
		task:add(require("lazyvcs.backends").resolve_async(root, function(backend, enclosing)
			if task:is_active() then
				task:finish(
					merge_enclosing(root, repos, enclosing, backend and backend.name),
					nil,
					#incomplete > 0 and { incomplete = incomplete } or nil
				)
			end
		end, { timeout_ms = opts.timeout_ms }))
	end

	local step
	step = function()
		if not task:is_active() then
			return
		end
		local consumed = 0
		while #stack > 0 and consumed < budget do
			local frame = stack[#stack]
			if not frame.entered then
				frame.entered = true
				frame.root = normalize(frame.root)
				if seen[frame.root] then
					table.remove(stack)
				else
					seen[frame.root] = true
					frame.children = {}
					uv.fs_scandir(frame.root, function(err, scanner)
						vim.schedule(util.safe_callback(function()
							if not task:is_active() then
								return
							end
							if err or not scanner then
								local message = frame.root .. ": " .. tostring(err or "missing scanner")
								message = message:gsub("[\r\n]+", " ")
								if frame.depth == 0 then
									task:finish(nil, "Cannot scan " .. message)
									return
								end
								local vanished = tostring(err):match("^ENOENT") or tostring(err):match("^ENOTDIR")
								if vanished and not frame.retried then
									retry[#retry + 1] = { root = frame.root, depth = frame.depth, retried = true }
								elseif not vanished then
									incomplete[#incomplete + 1] = message
								end
								table.remove(stack)
								step()
								return
							end
							frame.scanner = scanner
							step()
						end))
					end)
					return
				end
			else
				local name, entry_type = uv.fs_scandir_next(frame.scanner)
				consumed = consumed + 1
				if not name then
					if frame.kind then
						repos[#repos + 1] =
							{ root = frame.root, name = basename(frame.root), vcs = frame.kind, order = #repos + 1 }
					end
					table.remove(stack)
					for index = #frame.children, 1, -1 do
						stack[#stack + 1] = { root = frame.children[index], depth = frame.depth + 1, entered = false }
					end
				elseif name == ".git" then
					frame.kind = "git"
				elseif name == ".svn" or frame.depth < max_depth then
					local kind = entry_type
					if not kind then
						local stat = uv.fs_lstat(join(frame.root, name))
						if stat then
							kind = stat.type
						end
					end
					if name == ".svn" then
						if kind == "directory" then
							frame.kind = frame.kind or "svn"
						end
					elseif kind == "directory" and frame.depth < max_depth then
						frame.children[#frame.children + 1] = join(frame.root, name)
					end
				end
			end
		end
		if #stack == 0 then
			if #retry > 0 then
				stack = retry
				retry = {}
				for _, frame in ipairs(stack) do
					seen[frame.root] = nil
				end
				vim.schedule(util.safe_callback(step))
				return
			end
			return finish()
		end
		vim.schedule(util.safe_callback(step))
	end

	vim.schedule(util.safe_callback(step))
	return task
end

local function status_cap(result, raw)
	local output = result or raw
	return output and output.stdout_truncated and not output.cancelled and not output.timed_out and output or nil
end

local function finish_incomplete(repo, opts, run_command, on_done, scope, output, version)
	local previous = opts.previous or {}
	---@type lazyvcs.RepositoryStatus
	local status =
		M.make_error(repo, previous, "Status incomplete: output exceeded 32 MiB; cached rows and counts may be stale")
	status.incomplete, status.counts_complete = true, false
	status.counts.complete = false
	status.summary_incomplete = scope == "summary" or previous.summary_incomplete
	status.detail_incomplete = scope == "details" or previous.detail_incomplete
	status.sync = sync_badge("Incomplete", "incomplete", "DiagnosticWarn")
	if repo.vcs == "git" then
		local metadata = git_cap_metadata(output.stdout or "", version)
		if metadata then
			if metadata.branch ~= status.branch then
				status.upstream, status.upstream_gone = nil, false
			end
			for _, field in ipairs({ "branch", "upstream", "upstream_gone", "detached", "unborn" }) do
				if metadata[field] ~= nil then
					status[field] = metadata[field]
				end
			end
		end
		return on_done(status)
	end
	run_command({ "svn", "info", "--xml", "--depth", "empty", "--", util.svn_target(repo.root) }, {
		kind = scope,
		timeout_ms = opts.status_timeout_ms,
	}, function(info)
		if info and not info.stdout_truncated then
			local parsed = parse_svn_info_xml(info.stdout)
			if parsed and parsed.url then
				status.branch = svn_branch_from_info(info.stdout)
			end
		end
		on_done(status)
	end)
end

function M.load_repo_summary_async(repo, opts, run_command, on_done)
	opts = opts or {}
	if repo.vcs == "git" then
		local function run_status(status_done)
			run_command({
				"git",
				"status",
				"--branch",
				"--porcelain=v1",
				"--untracked-files=all",
				"--ignored=no",
			}, {
				kind = "summary",
				timeout_ms = opts.status_timeout_ms,
				output_limit_bytes = STATUS_OUTPUT_LIMIT,
			}, function(status, status_err, raw)
				local capped = status_cap(status, raw)
				if capped then
					return finish_incomplete(repo, opts, run_command, on_done, "summary", capped, 1)
				end
				if not status then
					return on_done(nil, status_err)
				end
				status_done(status)
			end)
		end
		local function run_remotes(remotes_done)
			run_command(
				{ "git", "remote" },
				{ kind = "summary", timeout_ms = opts.status_timeout_ms },
				function(remotes, remote_err)
					if not remotes then
						return on_done(nil, remote_err)
					end
					local remotes_truncated_err = truncated_output_error(remotes, "Git remote list")
					if remotes_truncated_err then
						return on_done(nil, remotes_truncated_err)
					end
					opts.has_remotes = util.trim(remotes.stdout) ~= ""
					remotes_done()
				end
			)
		end
		if not opts.remote_refresh then
			run_status(function(status)
				run_remotes(function()
					on_done(build_git_summary(repo, opts, status.stdout, nil))
				end)
			end)
			return
		end
		run_remotes(function()
			if not opts.has_remotes then
				return run_status(function(status)
					on_done(build_git_summary(repo, opts, status.stdout, nil))
				end)
			end
			run_command(
				{ "git", "fetch", "--all", "--prune", "--quiet" },
				{ kind = "remote", timeout_ms = opts.remote_timeout_ms },
				function(_, fetch_err, fetch_raw)
					if
						(fetch_raw and fetch_raw.cancelled) or (fetch_err and tostring(fetch_err):match("^[Cc]ancel"))
					then
						return on_done(nil, fetch_err)
					end
					run_status(function(status)
						on_done(build_git_summary(repo, opts, status.stdout, fetch_err))
					end)
				end
			)
		end)
		return
	end

	local args = { "svn", "status", "--xml", "--ignore-externals" }
	if opts.remote_refresh then
		args[#args + 1] = "-u"
	end
	args[#args + 1] = util.svn_target(repo.root)
	run_command(args, {
		kind = opts.remote_refresh and "remote" or "summary",
		output_limit_bytes = STATUS_OUTPUT_LIMIT,
		timeout_ms = opts.remote_refresh and opts.remote_timeout_ms or opts.status_timeout_ms,
	}, function(status, status_err, raw)
		local capped = status_cap(status, raw)
		if capped then
			return finish_incomplete(repo, opts, run_command, on_done, "summary", capped)
		end
		if not status then
			if opts.remote_refresh and not tostring(status_err):match("^[Cc]ancel") then
				local local_opts = vim.tbl_extend("force", opts, { remote_refresh = false })
				return M.load_repo_summary_async(repo, local_opts, run_command, function(local_status, local_err)
					if local_status then
						local_status.remote_error = status_err
						local_status.sync = sync_badge("!", "error", "DiagnosticError")
					end
					on_done(local_status, local_err)
				end)
			end
			return on_done(nil, status_err)
		end
		run_command(
			{ "svn", "info", "--xml", util.svn_target(repo.root) },
			{ kind = "summary", timeout_ms = opts.status_timeout_ms, output_limit_bytes = STATUS_OUTPUT_LIMIT },
			function(info, info_err)
				if not info then
					return on_done(nil, info_err)
				end
				local info_truncated_err = truncated_output_error(info, "SVN info")
				if info_truncated_err then
					return on_done(nil, info_truncated_err)
				end
				on_done(build_svn_summary(repo, opts, status.stdout, info and info.stdout or nil))
			end
		)
	end)
end

function M.load_repo_details_async(repo, opts, run_command, on_done)
	opts = opts or {}
	if repo.vcs == "git" then
		run_command(
			{ "git", "status", "--branch", "--porcelain=v2", "-z", "--untracked-files=all", "--ignored=no" },
			{ kind = "details", timeout_ms = opts.status_timeout_ms, output_limit_bytes = STATUS_OUTPUT_LIMIT },
			function(files, files_err, raw)
				local capped = status_cap(files, raw)
				if capped then
					return finish_incomplete(repo, opts, run_command, on_done, "details", capped, 2)
				end
				if not files then
					return on_done(nil, files_err)
				end
				local headers = {}
				for record in files.stdout:gmatch("([^%z]+)%z") do
					if record:sub(1, 2) ~= "# " then
						break
					end
					local key, value = record:match("^# branch%.(%S+) (.*)$")
					if key then
						headers[key] = value
					end
				end
				local branch = headers.head == "(detached)" and "HEAD (no branch)" or headers.head or "HEAD"
				if headers.oid == "(initial)" then
					branch = "No commits yet on " .. branch
				end
				if headers.upstream then
					branch = branch .. "..." .. headers.upstream
					if headers.ab then
						local ahead, behind = headers.ab:match("^%+(%d+) %-(%d+)$")
						branch = branch .. string.format(" [ahead %s, behind %s]", ahead or 0, behind or 0)
					elseif headers.oid ~= "(initial)" then
						branch = branch .. " [gone]"
					end
				end
				local function finish()
					on_done(build_git_detail(repo, opts, "## " .. branch .. "\n", files.stdout))
				end
				if opts.has_remotes ~= nil or (opts.previous or {}).has_remotes ~= nil then
					return finish()
				end
				run_command(
					{ "git", "remote" },
					{ kind = "details", timeout_ms = opts.status_timeout_ms },
					function(remotes, err)
						if not remotes then
							return on_done(nil, err)
						end
						local truncated = truncated_output_error(remotes, "Git remote list")
						if truncated then
							return on_done(nil, truncated)
						end
						opts.has_remotes = util.trim(remotes.stdout) ~= ""
						finish()
					end
				)
			end
		)
		return
	end

	local args = { "svn", "status", "--xml", "--ignore-externals" }
	if opts.remote_refresh then
		args[#args + 1] = "-u"
	end
	args[#args + 1] = util.svn_target(repo.root)
	run_command(args, {
		kind = opts.remote_refresh and "remote" or "details",
		output_limit_bytes = STATUS_OUTPUT_LIMIT,
		timeout_ms = opts.remote_refresh and opts.remote_timeout_ms or opts.status_timeout_ms,
	}, function(status, status_err, raw)
		local capped = status_cap(status, raw)
		if capped then
			return finish_incomplete(repo, opts, run_command, on_done, "details", capped)
		end
		if not status then
			return on_done(nil, status_err)
		end
		run_command(
			{ "svn", "info", "--xml", util.svn_target(repo.root) },
			{ kind = "details", timeout_ms = opts.status_timeout_ms, output_limit_bytes = STATUS_OUTPUT_LIMIT },
			function(info, info_err)
				if not info then
					return on_done(nil, info_err)
				end
				local info_truncated_err = truncated_output_error(info, "SVN info")
				if info_truncated_err then
					return on_done(nil, info_truncated_err)
				end
				on_done(build_svn_detail(repo, opts, status.stdout, info and info.stdout or nil))
			end
		)
	end)
end

return M
