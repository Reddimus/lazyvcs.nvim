-- Builds the sidebar's node tree from discovered repositories and their cached
-- status: repository rows, commit input, action buttons, and change sections.
local config = require("lazyvcs.config")
local runtime_state = require("lazyvcs.state")
local util = require("lazyvcs.util")
local repo_status = require("lazyvcs.source_control.repo_status")
local status_parse = require("lazyvcs.source_control.status_parse")

local M = {}

local normalize = util.normalize_literal_path
local canonical_root = util.canonical_path
local basename = vim.fs.basename
local sync_badge = repo_status.sync_badge
local placeholder_status = repo_status.make_placeholder
local sort_items = status_parse.sort_items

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
