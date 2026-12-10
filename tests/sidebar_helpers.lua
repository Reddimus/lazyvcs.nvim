-- Builders for source-control sidebar states, trees, and repository loads.
local M = {}

-- A model runner that starts real processes in `cwd`.
function M.runner(cwd)
	return function(args, opts, on_done)
		opts = opts or {}
		return require("lazyvcs.util").system_start(args, { cwd = opts.cwd or cwd, timeout = opts.timeout_ms }, on_done)
	end
end

-- Loads `repo`'s "summary" or "details" with real processes; returns the result and error.
function M.load(kind, repo, opts)
	local model = require("lazyvcs.source_control.model")
	return require("helpers").await(function(done)
		model["load_repo_" .. kind .. "_async"](repo, opts or {}, M.runner(repo.root), done)
	end, "async repository load did not finish", 5000)
end

-- A sidebar state over discovered `specs` rooted at `root`, plus `fields`.
function M.state(root, specs, fields)
	return vim.tbl_extend(
		"force",
		{ path = root, lazyvcs_commit_drafts = {}, lazyvcs_repo_specs = specs, lazyvcs_repo_cache = {} },
		fields or {}
	)
end

-- The first node of type `wanted` under `node`, depth first.
function M.find(node, wanted)
	if node.type == wanted then
		return node
	end
	for _, child in ipairs(node.children or {}) do
		local found = M.find(child, wanted)
		if found then
			return found
		end
	end
end

-- The tree's "repositories" or "changes" view section.
function M.section(tree, section)
	for _, child in ipairs(tree.children or {}) do
		if child.type == "view_section" and child.extra and child.extra.section == section then
			return child
		end
	end
end

-- The sidebar node for a repository's Changes row, plus `fields`.
function M.changes_node(root, fields)
	return vim.tbl_extend("force", {
		type = "repo_changes",
		path = root,
		extra = { repo_root = root },
		get_id = function()
			return root
		end,
	}, fields or {})
end

-- A sidebar state for the repository at `root` with its Changes row expanded and its
-- details loaded. Returns the state, the collected tree, and the discovered specs.
function M.expanded(root)
	local model = require("lazyvcs.source_control.model")
	local specs = require("helpers").discover(root, 1)
	local state = M.state(root, specs, {
		lazyvcs_changes_sort = "path",
		lazyvcs_force_expand = { [model.repo_changes_id(root)] = true },
	})
	state.lazyvcs_repo_cache[root] = assert(M.load("details", specs[1], { changes_sort = "path" }))
	return state, model.collect(state, { root = root, scan_depth = 1 }), specs
end

return M
