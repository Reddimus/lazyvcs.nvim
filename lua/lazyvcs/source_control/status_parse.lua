-- Parses Git and SVN status output into repository status records and the
-- file rows of their change sections.
local config = require("lazyvcs.config")
local util = require("lazyvcs.util")
local svn_xml = require("lazyvcs.backends.xml")
local repo_status = require("lazyvcs.source_control.repo_status")

local M = {}

local uv = vim.uv
-- Normalize changed paths without resolving symlinks. The versioned entry is the link
-- itself; per-file realpath calls also slow status parsing.
local normalize = util.normalize_literal_path
local build_git_sync = repo_status.build_git_sync
local build_svn_sync = repo_status.build_svn_sync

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
	local path = normalize(absolute and entry_path or repo_root .. "/" .. entry_path)
	return path, util.relative_literal_path(repo_root, path) or entry_path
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

local SORT_WEIGHT = {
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

local function git_sort_weight(item)
	return SORT_WEIGHT[item.extra.change_kind] or 99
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

		local abs_path = normalize(root .. "/" .. relpath)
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
		local summary = repo_status.merge_summary(previous, detail)
		summary.details_fresh = true
		return summary
	end
	detail.sections = previous.sections or {}
	detail.details_loaded = previous.details_loaded or false
	detail.loading_details = previous.loading_details or false
	return repo_status.merge_summary(previous, detail)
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
	return repo_status.merge_details(nil, result)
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

M.svn_branch_from_info = svn_branch_from_info
M.git_cap_metadata = git_cap_metadata
M.sort_items = sort_items
M.build_git_summary = build_git_summary
M.build_git_detail = build_git_detail
M.build_svn_summary = build_svn_summary
M.build_svn_detail = build_svn_detail

return M
