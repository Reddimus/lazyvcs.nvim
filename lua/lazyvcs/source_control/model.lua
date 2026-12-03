local config = require("lazyvcs.config")
local runtime_state = require("lazyvcs.state")
local util = require("lazyvcs.util")
local Task = require("lazyvcs.backends.task")
local svn_xml = require("lazyvcs.backends.xml")
local remote_snapshots = require("lazyvcs.source_control.remote_refresh")

---@class lazyvcs.RepositoryStatus
---@field root string
---@field name string
---@field vcs string
---@field sections table[]
---@field counts table
---@field sync table
---@field summary_loaded boolean
---@field details_loaded boolean
---@field details_fresh? boolean Summary carries current details; merge_summary clears it.
---@field loading_summary? boolean
---@field loading_details? boolean
---@field refreshing_summary? boolean
---@field draft? string
---@field order? number
---@field relpath? string
---@field path_label? string
---@field remote_snapshot? table[]
---@field remote_local? {items: table[], version: number}
---@field remote_unknown? boolean
---@field remote_version? integer
---@field error? string
---@field remote_error? string
---@field detail_error? string
---@field incomplete? boolean
---@field summary_incomplete? boolean
---@field detail_incomplete? boolean
---@field counts_complete? boolean
---@field has_remotes? boolean
---@field branch? string
---@field upstream? string
---@field upstream_gone? boolean
---@field detached? boolean
---@field unborn? boolean

local M = {}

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

-- Normalize changed paths without resolving symlinks. The versioned entry is the link
-- itself; per-file realpath calls also slow status parsing.
local function normalize(path)
	return util.normalize_literal_path(path)
end

-- Canonicalize repository roots once at identity boundaries, not for every scanned
-- directory or changed file.
local canonical_root = util.canonical_path

local function basename(path)
	return vim.fs.basename(path)
end

local function file_exists(path)
	return uv.fs_stat(path) ~= nil
end

local parse_svn_status_xml = svn_xml.parse_status
local parse_svn_info_xml = svn_xml.parse_info

local function svn_branch_from_info(raw)
	local info = parse_svn_info_xml(raw)
	if not info or not info.url or info.url == "" then
		return "svn"
	end

	local rel = tostring(info.url)
	if info.root and info.root ~= "" and rel:sub(1, #info.root) == info.root then
		rel = rel:sub(#info.root + 2)
	end
	rel = rel:gsub("^projects/", ""):gsub("%%(%x%x)", function(byte)
		return string.char(tonumber(byte, 16))
	end)
	if rel == "trunk" then
		return "trunk"
	end
	local branch = rel:match("^branches/(.+)$")
	if branch then
		return branch
	end
	return rel ~= "" and rel or "svn"
end

local function resolve_svn_entry_path(repo_root, entry_path)
	local absolute = entry_path:sub(1, 1) == "/"
	if vim.fn.has("win32") == 1 then
		absolute = absolute or entry_path:match("^%a:[/\\]") ~= nil or entry_path:sub(1, 1) == "\\"
	end
	local path = normalize(absolute and entry_path or join(repo_root, entry_path))
	return path, util.relative_literal_path(repo_root, path) or entry_path
end

function M.repo_selector_id(root)
	return normalize(root) .. "::selector"
end

function M.repo_changes_id(root)
	return normalize(root) .. "::repo_changes"
end

local function section_node_id(root, id)
	return normalize(root) .. "::section::" .. id
end

local function folder_node_id(root, section, path)
	return string.format("%s::folder::%s::%s", normalize(root), section, path)
end

local function sync_badge(text, status, highlight)
	return {
		text = text,
		status = status,
		highlight = highlight,
	}
end

local function make_counts(previous)
	local counts = {
		local_changes = previous and previous.counts and previous.counts.local_changes or 0,
		staged = previous and previous.counts and previous.counts.staged or 0,
		conflicts = previous and previous.counts and previous.counts.conflicts or 0,
		remote = previous and previous.counts and previous.counts.remote or 0,
	}
	if previous and previous.incomplete then
		counts.complete = false
	end
	return counts
end

local function placeholder_status(repo, previous)
	return {
		root = repo.root,
		name = repo.name,
		vcs = repo.vcs,
		order = repo.order,
		relpath = repo.relpath,
		path_label = repo.path_label,
		branch = previous and previous.branch or nil,
		has_remotes = previous and previous.has_remotes,
		upstream = previous and previous.upstream or nil,
		detached = previous and previous.detached or false,
		unborn = previous and previous.unborn or false,
		upstream_gone = previous and previous.upstream_gone or false,
		remote_snapshot = previous and previous.remote_snapshot or nil,
		remote_local = previous and previous.remote_local or nil,
		remote_unknown = previous and previous.remote_unknown or false,
		remote_error = previous and previous.remote_error or nil,
		sections = previous and previous.sections or {},
		counts = make_counts(previous),
		sync = previous and previous.sync or sync_badge("…", "loading", "Comment"),
		error = previous and previous.error or nil,
		incomplete = previous and previous.incomplete or false,
		summary_incomplete = previous and previous.summary_incomplete or false,
		detail_incomplete = previous and previous.detail_incomplete or false,
		counts_complete = not (previous and previous.incomplete),
		summary_loaded = previous and previous.summary_loaded or false,
		details_loaded = previous and previous.details_loaded or false,
		loading_details = previous and previous.loading_details or false,
		loading_summary = previous and previous.loading_summary or false,
		refreshing_summary = previous and previous.refreshing_summary or false,
	}
end

---@param status lazyvcs.RepositoryStatus
---@return lazyvcs.RepositoryStatus
local function present_status(status)
	status = vim.tbl_extend("force", {}, status)
	status.sync = vim.tbl_extend("force", {}, status.sync or {})
	local job = runtime_state.get_repo_job(status.root)
	if not job then
		status.job = nil
		return status
	end

	status.job = job
	if job.status == "running" then
		status.sync = sync_badge(job.sync_text or job.label or "Busy", "busy", "LazyVcsBusy")
		status.error = nil
	elseif job.status == "error" then
		status.sync = sync_badge("!", "error", "DiagnosticError")
		-- Keep mutation errors in status.job; a status reload cannot resolve them.
	end
	return status
end

function M.make_error(repo, previous, err, opts)
	opts = opts or {}
	local status = placeholder_status(repo, previous)
	status.sync = vim.tbl_extend("force", status.sync, sync_badge("!", "error", "DiagnosticError"))
	status.error = err
	status.remote_error = opts.remote_refresh and err or nil
	status.summary_loaded = true
	status.loading_details = false
	status.loading_summary = false
	status.refreshing_summary = false
	return status
end

function M.make_placeholder(repo, previous)
	return placeholder_status(repo, previous)
end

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

local function parse_git_branch(line)
	local branch = util.trim((line or ""):gsub("^##%s*", ""))
	local upstream
	local upstream_gone = false
	local ahead = 0
	local behind = 0
	local branch_name = branch
	local detached = false
	local unborn = false

	local initial = branch:match("^No commits yet on (.+)$") or branch:match("^Initial commit on (.+)$")
	if initial then
		branch_name = initial
		unborn = true
	elseif
		branch:match("^HEAD %(no branch%)$")
		or branch:match("^HEAD %(detached at .+%)$")
		or branch:match("^HEAD %(detached from .+%)$")
	then
		branch_name = "HEAD"
		detached = true
	end

	if not detached then
		local lhs, rhs, suffix = branch_name:match("^(.-)%.%.%.([^ ]+)(.*)$")
		if lhs and rhs then
			branch_name = lhs
			upstream = rhs
			upstream_gone = suffix:find("[gone]", 1, true) ~= nil
			ahead = tonumber((suffix or ""):match("ahead (%d+)") or "0") or 0
			behind = tonumber((suffix or ""):match("behind (%d+)") or "0") or 0
		end
	end

	return {
		branch = branch_name,
		upstream = upstream,
		upstream_gone = upstream_gone,
		ahead = ahead,
		behind = behind,
		detached = detached,
		unborn = unborn,
	}
end

local function parse_git_summary(lines)
	local branch_info = {
		branch = "HEAD",
		upstream = nil,
		ahead = 0,
		behind = 0,
		detached = true,
		unborn = false,
	}
	if lines[1] then
		branch_info = parse_git_branch(lines[1])
	end

	local counts = {
		local_changes = 0,
		staged = 0,
		conflicts = 0,
		remote = 0,
	}
	local seen = {}

	for idx = 2, #lines do
		local line = lines[idx]
		if line ~= "" then
			local relpath = line:sub(4)
			if not seen[relpath] then
				seen[relpath] = true
				counts.local_changes = counts.local_changes + 1
			end
			local index = line:sub(1, 1)
			if require("lazyvcs.backends.git_status").is_unmerged(line:sub(1, 2)) then
				counts.conflicts = counts.conflicts + 1
			end
			if
				index ~= " "
				and index ~= "?"
				and not require("lazyvcs.backends.git_status").is_unmerged(line:sub(1, 2))
			then
				counts.staged = counts.staged + 1
			end
		end
	end

	return branch_info, counts
end

local function git_kind_from_char(char, fallback)
	local map = {
		M = "modified",
		A = "added",
		D = "deleted",
		R = "renamed",
		C = "renamed",
		T = "modified",
		U = "conflict",
		["?"] = "untracked",
		["!"] = "conflict",
	}
	return map[char] or fallback or "modified"
end

local function git_sort_weight(item)
	local map = {
		conflict = 1,
		deleted = 2,
		modified = 3,
		renamed = 4,
		replaced = 4,
		added = 5,
		untracked = 6,
		ignored = 8,
		remote = 7,
	}
	return map[item.extra.change_kind] or 99
end

local function sort_items(items, sort_key)
	table.sort(items, function(a, b)
		if sort_key == "status" then
			local aw = git_sort_weight(a)
			local bw = git_sort_weight(b)
			if aw ~= bw then
				return aw < bw
			end
			return a.extra.relpath < b.extra.relpath
		end
		if sort_key == "name" then
			local an = vim.fs.basename(a.extra.relpath)
			local bn = vim.fs.basename(b.extra.relpath)
			if an ~= bn then
				return an < bn
			end
		end
		return a.extra.relpath < b.extra.relpath
	end)
end

local function make_file_item(repo, section, opts)
	return {
		id = string.format("%s::%s::%s::%s", repo.root, section, opts.relpath, opts.status or opts.change_kind),
		type = "file",
		name = opts.display_name or opts.relpath,
		path = opts.path,
		extra = {
			repo_root = repo.root,
			vcs = repo.vcs,
			relpath = opts.relpath,
			change_kind = opts.change_kind,
			status = opts.status,
			index_status = opts.index_status,
			intent_to_add = opts.intent_to_add or false,
			section = section,
			deleted = opts.deleted or false,
			renamed_from = opts.renamed_from,
			wc_item = opts.wc_item,
			wc_props = opts.wc_props,
			repos_item = opts.repos_item,
			repos_props = opts.repos_props,
			base_revision = opts.base_revision,
			property_only = opts.property_only or false,
		},
	}
end

local function build_git_sync(branch_info, counts, fetch_error)
	if fetch_error then
		return sync_badge("!", "error", "DiagnosticError")
	end
	if branch_info.upstream_gone then
		return sync_badge("Upstream gone", "upstream_gone", "DiagnosticWarn")
	end
	if
		not branch_info.upstream
		and branch_info.has_remotes ~= false
		and not branch_info.unborn
		and not branch_info.detached
		and branch_info.branch
		and branch_info.branch ~= ""
		and branch_info.branch ~= "HEAD"
	then
		return sync_badge("Publish", "publish", "DiagnosticInfo")
	end
	if branch_info.behind > 0 and branch_info.ahead > 0 then
		return sync_badge(
			string.format("%d↓ %d↑", branch_info.behind, branch_info.ahead),
			"diverged",
			"DiagnosticWarn"
		)
	end
	if branch_info.behind > 0 then
		return sync_badge(string.format("%d↓", branch_info.behind), "incoming", "DiagnosticInfo")
	end
	if branch_info.ahead > 0 then
		return sync_badge(string.format("%d↑", branch_info.ahead), "outgoing", "DiagnosticHint")
	end
	if counts.local_changes > 0 then
		return sync_badge("", "dirty", "Comment")
	end
	return sync_badge("", "synced", "Comment")
end

local function build_git_summary(repo, opts, status_stdout, fetch_error)
	opts = opts or {}
	local previous = opts.previous or {}
	local branch_info, counts = parse_git_summary(util.split_lines(status_stdout))
	branch_info.has_remotes = opts.has_remotes
	if branch_info.has_remotes == nil then
		branch_info.has_remotes = previous.has_remotes
	end

	return {
		root = repo.root,
		name = repo.name,
		vcs = repo.vcs,
		order = repo.order,
		relpath = repo.relpath,
		path_label = repo.path_label,
		branch = branch_info.branch,
		has_remotes = branch_info.has_remotes,
		detached = branch_info.detached,
		unborn = branch_info.unborn,
		upstream = branch_info.upstream,
		upstream_gone = branch_info.upstream_gone,
		sections = previous.sections or {},
		counts = counts,
		sync = vim.tbl_extend("force", build_git_sync(branch_info, counts, fetch_error), {
			ahead = branch_info.ahead,
			behind = branch_info.behind,
			fetch_error = fetch_error,
		}),
		error = nil,
		summary_loaded = true,
		details_loaded = previous.details_loaded or false,
		loading_details = false,
		loading_summary = false,
	}
end

local function git_status_entries(raw)
	local entries = vim.split(raw or "", "\0", { plain = true, trimempty = true })
	local gitlinks = {}
	local index = 1
	while index <= #entries do
		local entry = entries[index]
		local kind = entry:sub(1, 1)
		local count = ({ ["1"] = 8, ["2"] = 9, u = 10 })[kind]
		if count then
			local fields, offset = {}, 1
			for _ = 1, count do
				local boundary = entry:find(" ", offset, true)
				if not boundary then
					break
				end
				fields[#fields + 1] = entry:sub(offset, boundary - 1)
				offset = boundary + 1
			end
			if #fields == count then
				local path = entry:sub(offset)
				for mode = 4, kind == "u" and 7 or 6 do
					if fields[mode] == "160000" then
						gitlinks[path] = true
					end
				end
				entries[index] = fields[2]:gsub("%.", " ") .. " " .. path
				if kind == "2" then
					index = index + 1
				end
			end
		elseif entry:sub(1, 2) == "? " then
			entries[index] = "?? " .. entry:sub(3)
		elseif entry:sub(1, 2) == "! " then
			entries[index] = "!! " .. entry:sub(3)
		elseif entry:sub(1, 2) == "# " then
			table.remove(entries, index)
			index = index - 1
		elseif entry:sub(1, 2):find("[RC]") then
			index = index + 1
		end
		index = index + 1
	end
	return entries, gitlinks
end

local function parse_git_entries(root, raw, sort_key)
	local sections = {
		merge = { id = "merge", label = "Merge Changes", items = {} },
		staged = { id = "staged", label = "Staged Changes", items = {} },
		changes = { id = "changes", label = "Changes", items = {} },
		untracked = { id = "untracked", label = "Untracked Changes", items = {} },
	}
	local counts = {
		local_changes = 0,
		staged = 0,
		conflicts = 0,
		remote = 0,
	}

	local items, gitlinks = git_status_entries(raw)
	local records, err = require("lazyvcs.backends.git_status").parse(
		table.concat(items, "\0") .. (#items > 0 and (raw or ""):sub(-1) == "\0" and "\0" or "")
	)
	if not records then
		return nil, nil, err
	end
	local seen = {}
	for _, entry in ipairs(records) do
		local status, relpath, renamed_from = entry.status, entry.path, entry.renamed_from
		local index, worktree = status:sub(1, 1), status:sub(2, 2)

		if not seen[relpath] then
			seen[relpath] = true
			counts.local_changes = counts.local_changes + 1
		end

		local abs_path = normalize(join(root, relpath))
		if status == "??" then
			sections.untracked.items[#sections.untracked.items + 1] = make_file_item(
				{ root = root, vcs = "git" },
				"untracked",
				{
					path = abs_path,
					relpath = relpath,
					status = status,
					change_kind = "untracked",
				}
			)
		elseif require("lazyvcs.backends.git_status").is_unmerged(status) then
			counts.conflicts = counts.conflicts + 1
			sections.merge.items[#sections.merge.items + 1] = make_file_item({ root = root, vcs = "git" }, "merge", {
				path = abs_path,
				relpath = relpath,
				status = status,
				change_kind = "conflict",
				display_name = renamed_from and string.format("%s <- %s", relpath, renamed_from) or relpath,
				renamed_from = renamed_from,
			})
		else
			if index ~= " " and index ~= "?" then
				counts.staged = counts.staged + 1
				sections.staged.items[#sections.staged.items + 1] = make_file_item(
					{ root = root, vcs = "git" },
					"staged",
					{
						path = abs_path,
						relpath = relpath,
						status = index .. " ",
						index_status = index,
						change_kind = git_kind_from_char(index, "modified"),
						deleted = index == "D" and not file_exists(abs_path),
						display_name = renamed_from and string.format("%s <- %s", relpath, renamed_from) or relpath,
						renamed_from = renamed_from,
					}
				)
			end

			if worktree ~= " " then
				sections.changes.items[#sections.changes.items + 1] = make_file_item(
					{ root = root, vcs = "git" },
					"changes",
					{
						path = abs_path,
						relpath = relpath,
						status = " " .. worktree,
						intent_to_add = index == " " and worktree == "A",
						index_status = index,
						change_kind = git_kind_from_char(worktree, "modified"),
						deleted = worktree == "D" and not file_exists(abs_path),
						display_name = renamed_from and string.format("%s <- %s", relpath, renamed_from) or relpath,
						renamed_from = renamed_from,
					}
				)
			end
		end
	end

	local ordered = {}
	for _, id in ipairs({ "merge", "staged", "changes", "untracked" }) do
		if #sections[id].items > 0 then
			for _, item in ipairs(sections[id].items) do
				item.extra.gitlink = gitlinks[item.extra.relpath] or false
			end
			sort_items(sections[id].items, sort_key)
			ordered[#ordered + 1] = sections[id]
		end
	end

	return ordered, counts
end

local function build_git_detail(repo, opts, status_stdout, raw_stdout)
	opts = opts or {}
	local previous = opts.previous or {}
	local fetch_error = opts.fetch_error or (previous.sync and previous.sync.fetch_error)
	local summary = build_git_summary(repo, opts, status_stdout, fetch_error)
	local sort_key = opts.changes_sort or config.get().source_control.changes_sort
	local sections, counts, err = parse_git_entries(repo.root, raw_stdout, sort_key)
	if not sections then
		return nil, err
	end
	summary.sections = sections
	summary.counts = counts
	summary.sync = vim.tbl_extend(
		"force",
		build_git_sync({
			ahead = summary.sync.ahead or 0,
			behind = summary.sync.behind or 0,
			upstream = summary.upstream,
			upstream_gone = summary.upstream_gone,
			branch = summary.branch,
			has_remotes = summary.has_remotes,
			-- Both are required by the publish test in `build_git_sync`. Dropping
			-- them made a repo with no commits yet ("unborn") offer Publish
			-- Branch, whose push fails with "src refspec does not match any".
			unborn = summary.unborn,
			detached = summary.detached,
		}, counts, summary.sync.fetch_error),
		{
			ahead = summary.sync.ahead or 0,
			behind = summary.sync.behind or 0,
			fetch_error = summary.sync.fetch_error,
		}
	)
	summary.details_loaded = true
	summary.loading_details = false
	return summary
end

local function build_svn_sync(counts)
	if counts.local_changes > 0 and counts.remote > 0 then
		return sync_badge(
			string.format("%d↓ %d↑", counts.remote, counts.local_changes),
			"diverged",
			"DiagnosticWarn"
		)
	elseif counts.remote > 0 then
		return sync_badge(string.format("%d↓", counts.remote), "incoming", "DiagnosticInfo")
	elseif counts.local_changes > 0 then
		return sync_badge(string.format("%d↑", counts.local_changes), "outgoing", "DiagnosticHint")
	end
	return sync_badge("", "synced", "Comment")
end

local function svn_props_changed(value)
	return value ~= nil and value ~= "" and value ~= "none" and value ~= "normal"
end

local function svn_local_changed(entry)
	if not entry or entry.wc_item == "external" then
		return false
	end
	return entry.tree_conflicted == true
		or (entry.wc_item ~= "normal" and entry.wc_item ~= "none")
		or svn_props_changed(entry.wc_props)
end

local function svn_remote_changed(entry)
	if not entry or entry.wc_item == "external" then
		return false
	end
	return (entry.repos_item ~= "normal" and entry.repos_item ~= "none") or svn_props_changed(entry.repos_props)
end

local function svn_change_kind(item, remote)
	local kinds = {
		added = "added",
		conflicted = "conflict",
		deleted = "deleted",
		ignored = "ignored",
		incomplete = "conflict",
		merged = "modified",
		missing = "deleted",
		modified = remote and "remote" or "modified",
		obstructed = "conflict",
		replaced = "replaced",
		unversioned = "untracked",
	}
	return kinds[item]
end

local build_svn_detail

local function build_svn_summary(repo, opts, status_stdout, info_stdout)
	opts = opts or {}
	local previous = opts.previous or {}
	local detail = build_svn_detail(repo, opts, status_stdout, info_stdout)
	if opts.include_details then
		-- One status read lists every change, so publish the details it already has.
		detail.detail_incomplete = detail.incomplete == true
		detail.details_fresh = true
		-- Keep the marker for the sidebar's merge into its live cache.
		local summary = M.merge_summary(previous, detail)
		summary.details_fresh = true
		return summary
	end
	detail.sections = previous.sections or {}
	detail.details_loaded = previous.details_loaded or false
	detail.loading_details = previous.loading_details or false
	return M.merge_summary(previous, detail)
end

build_svn_detail = function(repo, opts, status_stdout, info_stdout)
	opts = opts or {}
	local previous = opts.previous or {}
	local entries = parse_svn_status_xml(status_stdout)

	local sections = {
		changes = { id = "changes", label = "Changes", items = {} },
		untracked = { id = "untracked", label = "Unversioned", items = {} },
		remote = { id = "remote", label = "Remote Changes", items = {} },
	}
	local counts = {
		local_changes = 0,
		staged = 0,
		conflicts = 0,
		remote = previous.counts and previous.counts.remote or 0,
	}
	local remote_count = 0
	for _, entry in ipairs(entries) do
		if entry.wc_item ~= "external" and not entry.file_external then
			local abs_path, relpath = resolve_svn_entry_path(repo.root, entry.path)
			local local_property_only = (entry.wc_item == "normal" or entry.wc_item == "none")
				and svn_props_changed(entry.wc_props)
			local kind = svn_change_kind(entry.wc_item, false)
			if entry.tree_conflicted then
				kind = "conflict"
			end
			if local_property_only then
				kind = "modified"
			end
			if svn_local_changed(entry) and kind then
				local section_id = entry.wc_item == "unversioned" and "untracked" or "changes"
				sections[section_id].items[#sections[section_id].items + 1] = make_file_item(
					{ root = repo.root, vcs = "svn" },
					section_id,
					{
						path = abs_path,
						relpath = relpath,
						status = local_property_only and "properties" or entry.wc_item,
						change_kind = kind,
						deleted = kind == "deleted" and not file_exists(abs_path),
						wc_item = entry.wc_item,
						wc_props = entry.wc_props,
						repos_item = entry.repos_item,
						repos_props = entry.repos_props,
						base_revision = entry.revision,
						property_only = local_property_only,
					}
				)
				counts.local_changes = counts.local_changes + 1
				if kind == "conflict" then
					counts.conflicts = counts.conflicts + 1
				end
			end
			if opts.remote_refresh and svn_remote_changed(entry) then
				local remote_property_only = (entry.repos_item == "normal" or entry.repos_item == "none")
					and svn_props_changed(entry.repos_props)
				local remote_kind = svn_change_kind(entry.repos_item, true)
				if remote_property_only then
					remote_kind = "remote"
				end
				sections.remote.items[#sections.remote.items + 1] = make_file_item(
					{ root = repo.root, vcs = "svn" },
					"remote",
					{
						path = abs_path,
						relpath = relpath,
						status = remote_property_only and "properties" or entry.repos_item,
						change_kind = remote_kind or "remote",
						deleted = entry.repos_item == "deleted",
						wc_item = entry.wc_item,
						wc_props = entry.wc_props,
						repos_item = entry.repos_item,
						repos_props = entry.repos_props,
						base_revision = entry.revision,
						property_only = remote_property_only,
					}
				)
				remote_count = remote_count + 1
			end
		end
	end

	counts.remote = opts.remote_refresh and remote_count or counts.remote
	local sort_key = opts.changes_sort or config.get().source_control.changes_sort
	local ordered = {}
	for _, id in ipairs({ "changes", "untracked", "remote" }) do
		if #sections[id].items > 0 then
			sort_items(sections[id].items, sort_key)
			ordered[#ordered + 1] = sections[id]
		end
	end

	local result = {
		root = repo.root,
		name = repo.name,
		vcs = repo.vcs,
		order = repo.order,
		relpath = repo.relpath,
		path_label = repo.path_label,
		branch = svn_branch_from_info(info_stdout),
		sections = ordered,
		counts = counts,
		sync = build_svn_sync(counts),
		error = nil,
		summary_loaded = true,
		details_loaded = true,
		loading_details = false,
		remote_snapshot = opts.remote_refresh and sections.remote.items or previous.remote_snapshot,
	}
	return M.merge_details(nil, result)
end

local function compose_completeness(status)
	status.incomplete = status.summary_incomplete == true or status.detail_incomplete == true
	status.counts_complete = not status.incomplete
	if status.incomplete then
		status.counts.complete = false
	else
		status.counts.complete = nil
	end
	return status
end

local function compose_status(status)
	compose_completeness(status)
	status.counts = make_counts(status)
	if status.vcs == "svn" then
		local sections = {}
		for _, section in ipairs(status.sections or {}) do
			if section.id ~= "remote" then
				sections[#sections + 1] = section
			end
		end
		if status.remote_snapshot then
			status.counts.remote = #status.remote_snapshot
			if #status.remote_snapshot > 0 then
				sections[#sections + 1] = { id = "remote", label = "Remote Changes", items = status.remote_snapshot }
			end
		end
		status.sections = sections
		status.sync = build_svn_sync(status.counts)
	else
		local sync = status.sync or {}
		status.sync = vim.tbl_extend(
			"force",
			build_git_sync({
				branch = status.branch,
				has_remotes = status.has_remotes,
				upstream = status.upstream,
				upstream_gone = status.upstream_gone,
				detached = status.detached,
				unborn = status.unborn,
				ahead = sync.ahead or 0,
				behind = sync.behind or 0,
			}, status.counts, sync.fetch_error),
			{
				ahead = sync.ahead,
				behind = sync.behind,
				fetch_error = sync.fetch_error,
			}
		)
	end
	if status.incomplete then
		status.sync = vim.tbl_extend("force", status.sync, sync_badge("Incomplete", "incomplete", "DiagnosticWarn"))
	elseif status.error or status.remote_error or status.detail_error then
		status.sync = vim.tbl_extend("force", status.sync, sync_badge("!", "error", "DiagnosticError"))
	end
	return status
end

---@param current? lazyvcs.RepositoryStatus
---@param summary lazyvcs.RepositoryStatus
---@return lazyvcs.RepositoryStatus
function M.merge_summary(current, summary)
	current = current or {}
	local result = vim.tbl_extend("force", current, summary)
	if summary.summary_incomplete ~= nil then
		result.summary_incomplete = summary.summary_incomplete == true
	else
		result.summary_incomplete = summary.incomplete == true
	end
	local fresh = summary.details_fresh == true
	result.details_fresh = nil
	if fresh then
		result.detail_incomplete = summary.detail_incomplete == true
	else
		result.detail_incomplete = current.detail_incomplete == true
	end
	for _, field in ipairs({ "branch", "upstream", "upstream_gone", "detached", "unborn", "has_remotes", "sync" }) do
		result[field] = summary[field]
	end
	-- The live cache may have replaced or invalidated the summary's private snapshot.
	result.remote_local = current.remote_local
	result.remote_unknown = current.remote_unknown
	if fresh then
		result.sections = summary.sections
		result.details_loaded = true
		result.detail_error = nil
		result.counts = vim.deepcopy(summary.counts)
	elseif current.details_loaded then
		result.sections = current.sections
		result.details_loaded = true
		result.counts = vim.tbl_extend("force", summary.counts, {
			local_changes = current.counts.local_changes,
			staged = current.counts.staged,
			conflicts = current.counts.conflicts,
		})
	else
		result.counts = vim.deepcopy(summary.counts)
	end
	result.loading_details = current.loading_details or false
	result.loading_summary = false
	result.refreshing_summary = false
	result.error = summary.error
	result.remote_error = summary.remote_error
	result.remote_snapshot = summary.remote_snapshot or current.remote_snapshot
	return compose_status(result)
end

---@param current? lazyvcs.RepositoryStatus
---@param detail lazyvcs.RepositoryStatus
---@return lazyvcs.RepositoryStatus
function M.merge_details(current, detail)
	local result = vim.tbl_extend("force", detail, current or {})
	if detail.detail_incomplete ~= nil then
		result.detail_incomplete = detail.detail_incomplete == true
	else
		result.detail_incomplete = detail.incomplete == true
	end
	result.summary_incomplete = current and current.summary_incomplete == true or false
	if detail.incomplete and not (current and current.summary_loaded) then
		for _, key in ipairs({ "branch", "upstream", "detached", "unborn", "has_remotes" }) do
			result[key] = detail[key]
		end
	end
	result.sections = detail.sections
	result.details_loaded = detail.details_loaded
	result.loading_details = false
	result.detail_error = detail.error
	result.error = current and current.error or nil
	local counts = make_counts(detail)
	result.counts = vim.tbl_extend("force", result.counts or {}, {
		local_changes = counts.local_changes,
		staged = counts.staged,
		conflicts = counts.conflicts,
	})
	result.remote_snapshot = (current or {}).remote_snapshot or detail.remote_snapshot
	return compose_status(result)
end

---Compose current shared incoming metadata without changing local loading flags.
function M.with_remote_snapshot(status, snapshot, unknown)
	if status.vcs ~= "svn" then
		return status
	end
	status = vim.tbl_extend("force", {}, status)
	snapshot = snapshot or status.remote_local
	status.remote_snapshot = snapshot and snapshot.items or nil
	status.remote_version = snapshot and snapshot.version or nil
	status.remote_unknown = not snapshot
		and (
			remote_snapshots.is_dropped(status.root)
			or unknown == true
			or unknown == nil and status.remote_unknown == true
		)
	status.counts = vim.tbl_extend("force", status.counts, { remote = snapshot and #snapshot.items or 0 })
	status = compose_status(status)
	if status.remote_unknown and status.sync.status == "synced" then
		status.sync = sync_badge("?", "unknown", "Comment")
	end
	return status
end

---Retain incoming metadata while manual refresh reloads local details.
function M.refresh_cache(cache)
	local retained = {}
	for root, status in pairs(cache or {}) do
		retained[root] = placeholder_status(status, {
			branch = status.branch,
			upstream = status.upstream,
			has_remotes = status.has_remotes,
			detached = status.detached,
			unborn = status.unborn,
			upstream_gone = status.upstream_gone,
			remote_snapshot = status.remote_snapshot,
			remote_local = status.remote_local,
			remote_unknown = status.remote_unknown,
			counts = { remote = status.remote_snapshot and #status.remote_snapshot or 0 },
		})
	end
	return retained
end

local function mark_node_disabled(node, disabled, busy_label)
	if not disabled or type(node) ~= "table" then
		return node
	end
	node = vim.deepcopy(node)
	local function mark(current)
		current.extra = current.extra or {}
		current.extra.disabled = true
		current.extra.busy_label = busy_label
		for _, child in ipairs(current.children or {}) do
			mark(child)
		end
	end
	mark(node)
	return node
end

local function section_content_signature(repo, section, source_opts)
	local parts = {
		repo.root,
		section.id,
		source_opts.changes_view_mode,
		source_opts.changes_sort,
		tostring(source_opts.compact_folders),
		tostring(#section.items),
	}
	for _, item in ipairs(section.items) do
		local extra = item.extra or {}
		parts[#parts + 1] = table.concat({
			tostring(item.id or ""),
			tostring(extra.relpath or item.path or ""),
			tostring(extra.status or ""),
			tostring(extra.index_status or ""),
			tostring(extra.intent_to_add or false),
			tostring(extra.change_kind or ""),
			tostring(extra.renamed_from or ""),
			tostring(extra.gitlink or false),
			tostring(extra.deleted or false),
			tostring(extra.base_revision or ""),
			tostring(extra.wc_item or ""),
			tostring(extra.wc_props or ""),
			tostring(extra.repos_item or ""),
			tostring(extra.repos_props or ""),
			tostring(extra.property_only or false),
		}, "\31")
	end
	return table.concat(parts, "\30")
end

local function cached_section_children(state, key, build)
	state.lazyvcs_section_cache = state.lazyvcs_section_cache or {
		entries = {},
		order = {},
	}
	local cache = state.lazyvcs_section_cache
	local hit = cache.entries[key]
	if hit then
		for index, cached_key in ipairs(cache.order) do
			if cached_key == key then
				table.remove(cache.order, index)
				break
			end
		end
		cache.order[#cache.order + 1] = key
		return hit
	end

	local value = build()
	cache.entries[key] = value
	cache.order[#cache.order + 1] = key
	local limit = 32
	while #cache.order > limit do
		local expired = table.remove(cache.order, 1)
		cache.entries[expired] = nil
	end
	return value
end

-- Headers are independent metadata. Never parse any partial file records.
local function git_cap_metadata(raw, version)
	if version == 1 then
		local header = raw:match("^(## [^\n]*)\n")
		return header and parse_git_branch(header) or nil
	end
	local headers, offset = {}, 1
	while raw:sub(offset, offset + 1) == "# " do
		local boundary = raw:find("\0", offset, true)
		if not boundary then
			break
		end
		local key, value = raw:sub(offset, boundary - 1):match("^# branch%.(%S+) (.*)$")
		if key then
			headers[key] = value
		end
		offset = boundary + 1
	end
	if not headers.head or not headers.oid then
		return nil
	end
	local branch = headers.head == "(detached)" and "HEAD" or headers.head
	local metadata = { branch = branch, detached = headers.head == "(detached)", unborn = headers.oid == "(initial)" }
	if headers.upstream then
		metadata.upstream = headers.upstream
	end
	if headers.ab then
		local ahead, behind = headers.ab:match("^%+(%d+) %-(%d+)$")
		metadata.ahead, metadata.behind = tonumber(ahead), tonumber(behind)
	end
	return metadata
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

local function repo_visible(repo, show_clean)
	if show_clean then
		return true
	end
	if not repo.summary_loaded then
		return true
	end
	return repo.incomplete == true
		or repo.error ~= nil
		or repo.detail_error ~= nil
		or repo.remote_error ~= nil
		or repo.loading_summary == true
		or repo.loading_details == true
		or repo.sync.status == "error"
		or repo.sync.status == "unknown"
		or repo.sync.status == "incoming"
		or repo.sync.status == "outgoing"
		or repo.sync.status == "diverged"
		or repo.sync.status == "publish"
		or repo.sync.status == "upstream_gone"
		or repo.counts.local_changes > 0
		or repo.counts.remote > 0
end

local function first_interesting_repo(repos, show_clean, overrides)
	for _, repo in ipairs(repos) do
		if overrides[repo.root] ~= false and repo_visible(repo, show_clean) then
			return repo.root
		end
	end
	return nil
end

local function ordered_repositories(repos, sort_key)
	table.sort(repos, function(a, b)
		if sort_key == "name" then
			if a.name ~= b.name then
				return a.name < b.name
			end
			return a.root < b.root
		end
		if sort_key == "path" then
			return a.root < b.root
		end
		return (a.order or 0) < (b.order or 0)
	end)
	return repos
end

local function branch_label(repo)
	if repo.vcs == "git" and repo.branch and repo.branch ~= "" then
		return " " .. repo.branch
	end
	if repo.vcs == "svn" then
		if repo.branch and repo.branch ~= "" and repo.branch ~= "svn" then
			return "svn " .. repo.branch
		end
		return "svn"
	end
	return ""
end

local function primary_action(repo)
	if repo.incomplete then
		return { label = "Retry status", action = "refresh" }
	end
	if repo.job and repo.job.status == "running" then
		return { label = repo.job.label or "Working...", action = repo.job.action or "busy" }
	end
	if repo.vcs == "svn" then
		if repo.counts.remote > 0 then
			return { label = "Update", action = "update" }
		end
		return { label = "Commit", action = "commit" }
	end
	if repo.sync.status == "publish" then
		return { label = "Publish Branch", action = "push" }
	end
	if repo.sync.status == "incoming" or repo.sync.status == "outgoing" or repo.sync.status == "diverged" then
		return { label = "Sync Changes", action = "sync" }
	end
	return { label = "Commit", action = "commit" }
end

local function folder_tree_from_items(repo, section, items, compact)
	local root = { name = "", path = "", folders = {}, files = {} }

	for _, item in ipairs(items) do
		local relpath = item.extra.relpath
		item.name = basename(relpath)
		if item.extra.renamed_from then
			item.name = item.name .. " <- " .. item.extra.renamed_from
		end
		local segments = vim.split(relpath, "/", { plain = true })
		local cursor = root
		local current_path = {}
		for idx = 1, #segments - 1 do
			current_path[#current_path + 1] = segments[idx]
			local key = table.concat(current_path, "/")
			cursor.folders[key] = cursor.folders[key]
				or {
					name = segments[idx],
					path = key,
					folders = {},
					files = {},
				}
			cursor = cursor.folders[key]
		end
		cursor.files[#cursor.files + 1] = item
	end

	local function render_folder(node)
		local label = node.name
		local current = node
		if compact then
			while vim.tbl_count(current.folders) == 1 and #current.files == 0 do
				local _, only = next(current.folders)
				if not only then
					break
				end
				label = label .. "/" .. only.name
				current = only
			end
		end

		local children = {}
		local folders = vim.tbl_values(current.folders)
		table.sort(folders, function(a, b)
			return a.path < b.path
		end)
		for _, folder in ipairs(folders) do
			children[#children + 1] = render_folder(folder)
		end
		for _, file in ipairs(current.files) do
			children[#children + 1] = file
		end

		return {
			id = folder_node_id(repo.root, section.id, current.path),
			type = "folder",
			name = label,
			loaded = true,
			children = children,
			extra = {
				repo_root = repo.root,
				section = section.id,
			},
		}
	end

	local nodes = {}
	local folders = vim.tbl_values(root.folders)
	table.sort(folders, function(a, b)
		return a.path < b.path
	end)
	for _, folder in ipairs(folders) do
		nodes[#nodes + 1] = render_folder(folder)
	end
	for _, file in ipairs(root.files) do
		nodes[#nodes + 1] = file
	end
	return nodes
end

local function make_section_node(repo, section, source_opts, state)
	local id = section_node_id(repo.root, section.id)
	local force_repo = state.lazyvcs_force_expand and state.lazyvcs_force_expand[M.repo_changes_id(repo.root)]
	local expanded = state.lazyvcs_expanded and state.lazyvcs_expanded[id] == true or force_repo == true
	local children
	if expanded then
		local cache_key = section_content_signature(repo, section, source_opts)
		children = cached_section_children(state, cache_key, function()
			local items = vim.deepcopy(section.items)
			sort_items(items, source_opts.changes_sort)
			return source_opts.changes_view_mode == "tree"
					and folder_tree_from_items(repo, section, items, source_opts.compact_folders)
				or items
		end)
	else
		-- Native rendering currently determines expandability from `#children`.
		-- A single inert sentinel keeps the disclosure marker without touching
		-- any file item; the next render materializes real children after expand.
		children = {
			{
				id = id .. "::lazy",
				type = "lazy_placeholder",
				name = "",
				extra = { lazy = true },
			},
		}
	end

	return {
		id = id,
		type = "section",
		name = string.format("%s%s (%d)", repo.incomplete and "Cached " or "", section.label, #section.items),
		loaded = true,
		children = children,
		extra = {
			repo_root = repo.root,
			section_id = section.id,
			lazy = not expanded,
		},
	}
end

local function make_repo_change_children(repo, source_opts, state)
	local draft = repo.draft ~= "" and repo.draft or ""
	local generating = state.lazyvcs_commit_pending and state.lazyvcs_commit_pending[repo.root]
	local placeholder = "Commit message"
	local primary = primary_action(repo)
	local disabled = repo.job and repo.job.status == "running"
	local children = {
		{
			id = repo.root .. "::commit",
			type = "commit_input",
			name = generating and "Generating..." or draft ~= "" and draft or placeholder,
			extra = {
				repo_root = repo.root,
				placeholder = placeholder,
				draft = draft,
				primary_label = primary.label,
				show_input_action_button = source_opts.show_input_action_button and not source_opts.show_action_button,
				disabled = disabled,
				busy_label = primary.label,
			},
		},
	}

	if source_opts.show_action_button then
		children[#children + 1] = {
			id = repo.root .. "::action",
			type = "action_button",
			name = primary.label,
			extra = {
				repo_root = repo.root,
				action = primary.action,
				label = primary.label,
				disabled = disabled,
				busy_label = primary.label,
			},
		}
	end

	local remote_error = (repo.sync and repo.sync.fetch_error) or repo.remote_error
	if source_opts.remote_error_notifications == "inline" and remote_error and remote_error ~= "" then
		children[#children + 1] = {
			id = repo.root .. "::remote_error",
			type = "message",
			name = "Remote refresh failed: " .. tostring(remote_error),
			extra = {
				repo_root = repo.root,
				error = true,
				remote_error = true,
				disabled = disabled,
			},
		}
	end

	local status_error = repo.detail_error or repo.error
	if status_error then
		local loading = repo.loading_summary or repo.loading_details
		children[#children + 1] = {
			id = repo.root .. "::status_error",
			type = "message",
			name = loading and "Loading repository status..."
				or repo.incomplete and "Incomplete; <CR>: retry status (32 MiB cap)"
				or ("Retry <CR>: failed: " .. tostring(status_error):gsub("[\r\n]+", " ")),
			extra = {
				repo_root = repo.root,
				error = true,
				action = not loading and "retry_repo" or nil,
				disabled = disabled,
			},
		}
		if not repo.details_loaded or #repo.sections == 0 then
			return children
		end
	end

	if repo.details_loaded then
		if #repo.sections == 0 then
			children[#children + 1] = {
				id = repo.root .. "::clean",
				type = "message",
				name = (repo.loading_summary or repo.loading_details) and "Loading repository status..."
					or "No changes",
				extra = {
					repo_root = repo.root,
					disabled = disabled,
					busy_label = primary.label,
				},
			}
			return children
		end
		for _, section in ipairs(repo.sections) do
			children[#children + 1] =
				mark_node_disabled(make_section_node(repo, section, source_opts, state), disabled, primary.label)
		end
		return children
	end

	local message, action
	if disabled then
		message = primary.label
	elseif repo.loading_details then
		message = "Loading changes..."
	elseif
		state.lazyvcs_cancelled_summaries
		and state.lazyvcs_cancelled_summaries[repo.root]
		and not repo.summary_loaded
	then
		message = "R: retry status (cancelled)"
	elseif repo.loading_summary or not repo.summary_loaded then
		message = "Loading repository status..."
	elseif repo.counts.local_changes == 0 and repo.counts.remote == 0 then
		message = "Working tree clean"
	else
		message = "Press <CR> to load changes"
		action = "load_repo_details"
	end

	children[#children + 1] = {
		id = repo.root .. "::loading",
		type = "message",
		name = message,
		extra = {
			repo_root = repo.root,
			action = action,
			disabled = disabled,
			busy_label = primary.label,
		},
	}
	return children
end

local function normalize_visibility_state(state, repos, _source_opts)
	local available = {}
	for _, repo in ipairs(repos) do
		available[repo.root] = true
	end

	state.lazyvcs_repo_visibility_overrides = state.lazyvcs_repo_visibility_overrides or {}
	for root, _ in pairs(vim.deepcopy(state.lazyvcs_repo_visibility_overrides)) do
		if not available[root] and not state.lazyvcs_discovery_incomplete then
			state.lazyvcs_repo_visibility_overrides[root] = nil
		end
	end
	state.lazyvcs_repo_visibility = {}

	local missing_focus = state.lazyvcs_focused_repo
		and not available[state.lazyvcs_focused_repo]
		and state.lazyvcs_discovery_incomplete
	if state.lazyvcs_focused_repo and not available[state.lazyvcs_focused_repo] and not missing_focus then
		state.lazyvcs_focused_repo = nil
	end

	if state.lazyvcs_selection_mode == "single" then
		local focused = state.lazyvcs_focused_repo
		local override = focused and state.lazyvcs_repo_visibility_overrides[focused]
		local focused_repo
		for _, repo in ipairs(repos) do
			if repo.root == focused then
				focused_repo = repo
				break
			end
		end
		if
			not focused_repo
			or override == false
			or (override == nil and not repo_visible(focused_repo, state.lazyvcs_show_clean))
		then
			focused = nil
			for _, repo in ipairs(repos) do
				if state.lazyvcs_repo_visibility_overrides[repo.root] == true then
					focused = repo.root
					break
				end
			end
			focused = focused
				or first_interesting_repo(repos, state.lazyvcs_show_clean, state.lazyvcs_repo_visibility_overrides)
		end
		if not missing_focus then
			state.lazyvcs_focused_repo = focused
		end
		if focused then
			state.lazyvcs_repo_visibility[focused] = true
		end
		return
	end

	for _, repo in ipairs(repos) do
		local explicit = state.lazyvcs_repo_visibility_overrides[repo.root]
		if explicit ~= nil then
			state.lazyvcs_repo_visibility[repo.root] = explicit
		else
			state.lazyvcs_repo_visibility[repo.root] = repo_visible(repo, state.lazyvcs_show_clean)
		end
	end

	if
		not missing_focus
		and (not state.lazyvcs_focused_repo or not state.lazyvcs_repo_visibility[state.lazyvcs_focused_repo])
	then
		state.lazyvcs_focused_repo = nil
		for _, repo in ipairs(repos) do
			if state.lazyvcs_repo_visibility[repo.root] then
				state.lazyvcs_focused_repo = repo.root
				break
			end
		end
	end
end

local function apply_remote_error_notifications(state, repos, source_opts)
	state.lazyvcs_remote_error_notified = state.lazyvcs_remote_error_notified or {}
	local available = {}
	local generation = state.lazyvcs_hydration_generation or 0
	for _, repo in ipairs(repos) do
		available[repo.root] = true
		local remote_error = (repo.sync and repo.sync.fetch_error) or repo.remote_error
		if source_opts.remote_error_notifications == "notify" and remote_error and remote_error ~= "" then
			local signature = tostring(generation) .. "\0" .. tostring(remote_error)
			if state.lazyvcs_remote_error_notified[repo.root] ~= signature then
				state.lazyvcs_remote_error_notified[repo.root] = signature
				util.notify(
					string.format("Remote refresh failed for %s: %s", repo.name, remote_error),
					vim.log.levels.WARN
				)
			end
		elseif not remote_error then
			state.lazyvcs_remote_error_notified[repo.root] = nil
		end
	end
	for root in pairs(vim.deepcopy(state.lazyvcs_remote_error_notified)) do
		if not available[root] then
			state.lazyvcs_remote_error_notified[root] = nil
		end
	end
end

local function make_repo_selector_node(repo, state)
	return {
		id = M.repo_selector_id(repo.root),
		path = repo.root,
		type = "repo_selector",
		name = repo.name,
		loaded = true,
		extra = {
			repo_root = repo.root,
			vcs = repo.vcs,
			branch = branch_label(repo),
			sync = repo.sync,
			counts = repo.counts,
			path_label = repo.path_label,
			visible = state.lazyvcs_repo_visibility[repo.root] == true,
			focused = state.lazyvcs_focused_repo == repo.root,
			disabled = repo.job and repo.job.status == "running",
			refreshing_summary = repo.refreshing_summary,
		},
	}
end

local function make_repo_changes_node(repo, source_opts, state)
	return {
		id = M.repo_changes_id(repo.root),
		path = repo.root,
		type = "repo_changes",
		name = repo.name,
		loaded = true,
		children = make_repo_change_children(repo, source_opts, state),
		extra = {
			repo_root = repo.root,
			vcs = repo.vcs,
			branch = branch_label(repo),
			sync = repo.sync,
			counts = repo.counts,
			path_label = repo.path_label,
			disabled = repo.job and repo.job.status == "running",
			refreshing_summary = repo.refreshing_summary,
		},
	}
end

function M.collect(state, opts)
	opts = opts or {}
	local source_opts = vim.tbl_extend("force", config.get().source_control, {
		show_clean = state.lazyvcs_show_clean,
		selection_mode = state.lazyvcs_selection_mode,
		changes_view_mode = state.lazyvcs_changes_view_mode,
		changes_sort = state.lazyvcs_changes_sort,
	})
	local root = canonical_root(opts.root or state.path or vim.fn.getcwd())
	-- Rendering only consumes discovered specs. A synchronous fallback would block the UI
	-- and bypass async discovery.
	local repo_specs = state.lazyvcs_repo_specs or {}
	local repo_cache = state.lazyvcs_repo_cache or {}
	local drafts = state.lazyvcs_commit_drafts or {}

	state.lazyvcs_repo_specs = repo_specs
	state.lazyvcs_repo_cache = repo_cache

	local loaded = {}
	for _, spec in ipairs(repo_specs) do
		local status = present_status(repo_cache[spec.root] or placeholder_status(spec))
		if (state.lazyvcs_cancelled_summaries or {})[spec.root] and not status.summary_loaded then
			status.sync = sync_badge("Cancelled", "cancelled", "Comment")
		elseif status.loading_summary and status.summary_loaded then
			status.refreshing_summary = true
		elseif
			status.loading_summary and not (status.vcs == "svn" and (status.remote_snapshot or status.remote_unknown))
		then
			status.sync = sync_badge("…", "loading", "LazyVcsBusy")
			status.refreshing_summary = false
		end
		status.draft = drafts[spec.root] or ""
		status.order = spec.order
		status.relpath = spec.relpath
		status.path_label = spec.path_label
		loaded[#loaded + 1] = status
	end

	-- Not `a == nil and b or c`: that yields nil, never false, so the default
	-- `show_clean = false` never actually initialised the state.
	if state.lazyvcs_show_clean == nil then
		state.lazyvcs_show_clean = source_opts.show_clean
	end
	state.lazyvcs_selection_mode = state.lazyvcs_selection_mode or source_opts.selection_mode
	state.lazyvcs_changes_view_mode = state.lazyvcs_changes_view_mode or source_opts.changes_view_mode
	state.lazyvcs_changes_sort = state.lazyvcs_changes_sort or source_opts.changes_sort
	source_opts.show_clean = state.lazyvcs_show_clean
	source_opts.selection_mode = state.lazyvcs_selection_mode
	source_opts.changes_view_mode = state.lazyvcs_changes_view_mode
	source_opts.changes_sort = state.lazyvcs_changes_sort

	ordered_repositories(loaded, source_opts.repositories_sort)
	-- Only complete discovery can establish that a saved repository was removed.
	if state.lazyvcs_discovering or state.lazyvcs_discovery_error or state.lazyvcs_discovery_cancelled then
		-- `normalize_visibility_state` owns initialising these; keep them
		-- defined so the render below never indexes a nil table.
		state.lazyvcs_repo_visibility = state.lazyvcs_repo_visibility or {}
		state.lazyvcs_repo_visibility_overrides = state.lazyvcs_repo_visibility_overrides or {}
	else
		normalize_visibility_state(state, loaded, source_opts)
		apply_remote_error_notifications(state, loaded, source_opts)
	end

	local repo_selector_nodes = {}
	for _, repo in ipairs(loaded) do
		repo_selector_nodes[#repo_selector_nodes + 1] = make_repo_selector_node(repo, state)
	end

	local change_nodes = {}
	for _, repo in ipairs(loaded) do
		if state.lazyvcs_repo_visibility[repo.root] then
			change_nodes[#change_nodes + 1] = make_repo_changes_node(repo, source_opts, state)
		end
	end

	local change_count = #change_nodes
	if #change_nodes == 0 then
		local clean_hidden = 0
		for _, repo in ipairs(loaded) do
			if
				state.lazyvcs_repo_visibility_overrides[repo.root] == nil
				and not state.lazyvcs_show_clean
				and not repo_visible(repo, false)
			then
				clean_hidden = clean_hidden + 1
			end
		end
		local complete = not state.lazyvcs_discovering
			and not state.lazyvcs_discovery_cancelled
			and not state.lazyvcs_discovery_error
			and not next(state.lazyvcs_discovery_incomplete or {})
		-- Discovery is asynchronous, so the first render legitimately has no
		-- repositories yet. Saying "none selected" there reads as a result
		-- rather than a pending state.
		change_nodes[#change_nodes + 1] = {
			id = root .. "::changes::empty",
			type = "message",
			name = state.lazyvcs_discovering and "Discovering repositories..."
				or state.lazyvcs_discovery_cancelled and "R: retry discovery (cancelled)"
				or (complete and clean_hidden > 0 and string.format(
					"H: show %d clean %s",
					clean_hidden,
					clean_hidden == 1 and "repository" or "repositories"
				))
				or (complete and #repo_specs == 0 and "No repositories found")
				or (not complete and "Discovery incomplete; press R to retry")
				or "No repositories selected",
			extra = {
				discovering = state.lazyvcs_discovering == true,
				action = complete and clean_hidden > 0 and "show_clean" or nil,
			},
		}
	end

	local children = {}
	local hydration_extra = {
		hydration_active = state.lazyvcs_hydration_active == true,
		hydration_pending = state.lazyvcs_hydration_pending or 0,
	}
	if state.lazyvcs_discovery_error then
		children[#children + 1] = {
			id = root .. "::discovery_error",
			type = "message",
			name = "Repository discovery failed: " .. tostring(state.lazyvcs_discovery_error),
			extra = {
				error = true,
				discovery_error = true,
			},
		}
	end
	local incomplete = state.lazyvcs_discovery_incomplete
	if incomplete and #incomplete > 0 then
		children[#children + 1] = {
			id = root .. "::discovery_incomplete",
			type = "message",
			name = string.format(
				"Could not scan %d %s: %s",
				#incomplete,
				#incomplete == 1 and "directory" or "directories",
				incomplete[1]
			),
			extra = { discovery_incomplete = true },
		}
	end
	if
		#repo_specs > 1
		or source_opts.always_show_repositories
		or (#repo_specs == 1 and state.lazyvcs_repo_visibility_overrides[repo_specs[1].root] == false)
	then
		children[#children + 1] = {
			id = root .. "::repositories",
			type = "view_section",
			name = string.format("Repositories (%d)", #repo_selector_nodes),
			loaded = true,
			children = repo_selector_nodes,
			extra = { section = "repositories" },
		}
	end

	children[#children + 1] = {
		id = root .. "::changes",
		type = "view_section",
		name = string.format("Changes (%d)", change_count),
		loaded = true,
		children = change_nodes,
		extra = { section = "changes" },
	}

	return {
		id = root,
		path = root,
		type = "root",
		name = "Source Control for " .. root,
		loaded = true,
		children = children,
		extra = vim.tbl_extend("force", { repo_count = #repo_selector_nodes }, hydration_extra),
	}
end

return M
