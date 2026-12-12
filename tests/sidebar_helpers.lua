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
	end, "async repository load did not finish")
end

function M.delay_load(kind, opts)
	opts = opts or {}
	local model = require("lazyvcs.source_control.model")
	local helpers = require("helpers")
	local field = "load_repo_" .. kind .. "_async"
	local pending = {}
	local gate = { calls = 0 }
	local original
	original = helpers.stub(model, field, function(repo, load_opts, run, done)
		if opts.on_call then
			opts.on_call(repo, load_opts)
		end
		if opts.when and not opts.when(repo, load_opts) then
			return original(repo, load_opts, run, done)
		end
		gate.calls = gate.calls + 1
		if opts.stage == "start" then
			pending[#pending + 1] = function()
				return original(repo, load_opts, run, done)
			end
			return
		end
		return original(repo, load_opts, run, function(value, err)
			pending[#pending + 1] = function()
				done(value, err)
			end
		end)
	end)
	function gate.ready()
		return #pending > 0
	end
	function gate.wait(message)
		assert(vim.wait(15000, gate.ready, 10), message)
		return gate
	end
	function gate.release()
		return assert(table.remove(pending, 1), kind .. " load not ready")()
	end
	function gate.restore()
		model[field] = original
	end
	return gate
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
