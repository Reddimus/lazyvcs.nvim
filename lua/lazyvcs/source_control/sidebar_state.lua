-- Sidebar state shared by the source-control operations: the selected node and
-- repository, cache invalidation, and repaint. native.lua installs the
-- `lazyvcs_*` hooks these call; a bare state table gets the fallbacks.
local jobs = require("lazyvcs.source_control.jobs")
local model = require("lazyvcs.source_control.model")
local persist = require("lazyvcs.source_control.persist")

local M = {}

local function current_node(state)
	if state.lazyvcs_get_node then
		return state.lazyvcs_get_node(state)
	end
	return nil
end

local function navigate(state)
	if state.lazyvcs_render then
		return state.lazyvcs_render(state)
	end
end

local function window_exists(state)
	if state.lazyvcs_window_exists then
		return state.lazyvcs_window_exists(state)
	end
	return true
end

local function repo_root_for_node(node)
	if not node then
		return nil
	end
	if node.extra and node.extra.repo_root then
		return node.extra.repo_root
	end
	if node.path then
		return node.path
	end
	if type(node.get_id) == "function" then
		return node:get_id()
	end
	return nil
end

local function current_repo(state, node)
	local repo_root = repo_root_for_node(node or current_node(state))
	if not repo_root then
		return nil
	end
	return state.lazyvcs_repo_cache and state.lazyvcs_repo_cache[repo_root] or nil
end

local function repo_generation(state, repo_root)
	state.lazyvcs_repo_generations = state.lazyvcs_repo_generations or {}
	return state.lazyvcs_repo_generations[repo_root] or 0
end

local function summary_progress(state, settled)
	local progress = state.lazyvcs_hydration_progress
	if settled and state.lazyvcs_hydration_active then
		local remaining = state.lazyvcs_hydration_pending - 1
		return remaining, remaining > 0 and progress or nil
	end
	local pending = 0
	progress = progress or { roots = {}, total = 0 }
	for root, repo in pairs(state.lazyvcs_repo_cache or {}) do
		if repo.loading_summary then
			pending = pending + 1
			if not progress.roots[root] then
				progress.roots[root] = true
				progress.total = progress.total + 1
			end
		end
	end
	return pending, pending > 0 and progress.total > 1 and progress or nil
end

function M.update_summary_progress(state, settled)
	local previous = state.lazyvcs_hydration_progress
	local pending, progress = summary_progress(state, settled)
	state.lazyvcs_hydration_pending = pending
	state.lazyvcs_hydration_active = pending > 0
	state.lazyvcs_hydration_progress = progress
	if progress ~= previous then
		return progress
	end
end

-- The repositories a hydration reset covers: `repo_root`, or every known one.
local function hydration_roots(state, repo_root)
	if repo_root then
		return { [repo_root] = true }
	end
	local roots = {}
	for _, repo in ipairs(state.lazyvcs_repo_specs or {}) do
		roots[repo.root] = true
	end
	for root in pairs(state.lazyvcs_repo_cache or {}) do
		roots[root] = true
	end
	return roots
end

-- Retire a repository's pending detail loads and its summary loading marks.
local function retire_repo_loads(state, root)
	state.lazyvcs_repo_generations = state.lazyvcs_repo_generations or {}
	state.lazyvcs_repo_generations[root] = (state.lazyvcs_repo_generations[root] or 0) + 1
	local cached = state.lazyvcs_repo_cache and state.lazyvcs_repo_cache[root] or nil
	if cached then
		cached.loading_summary = false
		cached.refreshing_summary = false
	end
end

local function invalidate_hydration(state, repo_root, reason)
	if type(state.lazyvcs_invalidate_hydration) == "function" then
		return state.lazyvcs_invalidate_hydration(state, repo_root, reason)
	end

	state.lazyvcs_hydration_generation = (state.lazyvcs_hydration_generation or 0) + 1
	state.lazyvcs_summary_generations = state.lazyvcs_summary_generations or {}
	for root in pairs(hydration_roots(state, repo_root)) do
		state.lazyvcs_summary_generations[root] = (state.lazyvcs_summary_generations[root] or 0) + 1
		retire_repo_loads(state, root)
	end
	return jobs.cancel(function(job)
		return job.owner == state
			and (job.scope == "hydration" or job.scope == "details:" .. job.root)
			and (not repo_root or job.root == repo_root)
	end, reason or "hydration invalidated")
end

local function repo_changes_expanded(state, node, repo)
	if node and type(node.is_expanded) == "function" then
		return node:is_expanded()
	end
	local id = model.repo_changes_id(repo.root)
	return state.lazyvcs_expanded and state.lazyvcs_expanded[id] == true
end

local function set_repo_changes_expanded(state, repo, expanded)
	local id = model.repo_changes_id(repo.root)
	state.lazyvcs_expanded = state.lazyvcs_expanded or {}
	state.lazyvcs_force_expand = state.lazyvcs_force_expand or {}
	state.lazyvcs_expanded[id] = expanded == true
	if not expanded then
		state.lazyvcs_force_expand[id] = nil
	end
	persist.save_state(state)
	navigate(state)
end

local function restart_source(state, remote_refresh)
	invalidate_hydration(state, nil, "source restarted")
	state.lazyvcs_repo_cache = model.refresh_cache(state.lazyvcs_repo_cache)
	state.lazyvcs_loading_details = {}
	state.lazyvcs_remote_refresh = remote_refresh ~= false
	persist.save_state(state)
	navigate(state)
end

local function navigate_if_visible(state)
	if state.path and window_exists(state) then
		navigate(state)
	end
end

local function invalidate_repo(state, repo_root, remote_refresh, reason)
	state.lazyvcs_repo_cache = state.lazyvcs_repo_cache or {}
	invalidate_hydration(state, repo_root, reason or "repository invalidated")
	state.lazyvcs_repo_cache[repo_root] = nil
	state.lazyvcs_loading_details = state.lazyvcs_loading_details or {}
	state.lazyvcs_loading_details[repo_root] = nil
	if remote_refresh ~= false then
		state.lazyvcs_remote_refresh_roots = state.lazyvcs_remote_refresh_roots or {}
		state.lazyvcs_remote_refresh_roots[repo_root] = true
	end
	persist.save_state(state)
end

local function clear_repo_details_loading(state, repo_root)
	state.lazyvcs_loading_details = state.lazyvcs_loading_details or {}
	state.lazyvcs_loading_details[repo_root] = nil
	local cached = state.lazyvcs_repo_cache and state.lazyvcs_repo_cache[repo_root] or nil
	if cached then
		cached.loading_details = false
	end
end

local function refresh_repo(state, repo_root, remote_refresh)
	require("lazyvcs.backends").invalidate(repo_root)
	invalidate_repo(state, repo_root, remote_refresh, "repository refreshed")
	navigate_if_visible(state)
end

M.current_node = current_node
M.navigate = navigate
M.window_exists = window_exists
M.current_repo = current_repo
M.repo_generation = repo_generation
M.invalidate_hydration = invalidate_hydration
M.hydration_roots = hydration_roots
M.retire_repo_loads = retire_repo_loads
M.repo_changes_expanded = repo_changes_expanded
M.set_repo_changes_expanded = set_repo_changes_expanded
M.restart_source = restart_source
M.navigate_if_visible = navigate_if_visible
M.invalidate_repo = invalidate_repo
M.clear_repo_details_loading = clear_repo_details_loading
M.refresh_repo = refresh_repo

return M
