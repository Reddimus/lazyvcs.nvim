-- Repository status records: placeholders, error records, sync badges, and the
-- merges that fold summary, detail, and shared remote snapshots into the cache.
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

M.sync_badge = sync_badge
M.build_git_sync = build_git_sync
M.build_svn_sync = build_svn_sync

return M
