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

function M.setup(source)
	require("helpers").setup({
		blame = { persist = false },
		source_control = vim.tbl_extend(
			"force",
			{ remote_refresh = "manual", auto_expand_width = false },
			source or {}
		),
	})
end

function M.guarded(fn)
	return function()
		M.setup()
		local ok, err = xpcall(fn, debug.traceback)
		pcall(require("lazyvcs.source_control.native").close)
		vim.cmd("silent! tabonly!")
		vim.cmd("silent! only!")
		if not ok then
			error(err, 0)
		end
	end
end

function M.settled(state, message)
	assert(
		vim.wait(15000, function()
			return not state.lazyvcs_discovering and not state.lazyvcs_hydration_active
		end, 10),
		message or "sidebar status did not load"
	)
	return state
end

function M.open(root, message)
	return M.settled(require("lazyvcs.source_control.native").open({ path = root }), message)
end

function M.load_details(state, root)
	local changes = { type = "repo_changes", path = root, extra = { repo_root = root } }
	require("lazyvcs.source_control.ops").open_repo(state, changes, function() end)
	assert(
		vim.wait(15000, function()
			return state.lazyvcs_repo_cache[root].details_loaded
		end, 10),
		"details not ready"
	)
end

function M.select_node(state, predicate)
	for line, node in ipairs(state.lazyvcs_line_nodes) do
		if predicate(node) then
			vim.api.nvim_win_set_cursor(state.winid, { line, 0 })
			return node
		end
	end
	error("sidebar node not found")
end

function M.press(bufnr, lhs)
	for _, mapping in ipairs(vim.api.nvim_buf_get_keymap(bufnr, "n")) do
		if mapping.lhs == lhs or (lhs:sub(1, 1) == "<" and mapping.lhs:lower() == lhs:lower()) then
			return mapping.callback()
		end
	end
	error("sidebar mapping not found: " .. lhs)
end

function M.key(state, lhs, predicate)
	if predicate then
		M.select_node(state, predicate)
	end
	return M.press(state.bufnr, lhs)
end

function M.enter_file(ctx, root, path, predicate, row_message, session_message)
	local state = require("lazyvcs").source_control_open({ path = root })
	ctx.wait_for(function()
		return state.lazyvcs_repo_cache and state.lazyvcs_repo_cache[root] and not state.lazyvcs_discovering
	end, "sidebar discovery", 15000)
	require("lazyvcs.source_control.ops").load_repo_details(state, root)
	state.lazyvcs_force_expand = state.lazyvcs_force_expand or {}
	state.lazyvcs_force_expand[require("lazyvcs.source_control.model").repo_changes_id(root)] = true
	require("lazyvcs.source_control.native").navigate(state)
	local row
	ctx.wait_for(function()
		for line, node in pairs(state.lazyvcs_line_nodes or {}) do
			if node.type == "file" and node.path == path and (not predicate or predicate(node)) then
				row = line
				return true
			end
		end
	end, row_message, 15000)
	vim.api.nvim_set_current_win(state.winid)
	vim.api.nvim_win_set_cursor(state.winid, { row, 0 })
	ctx.helpers.feed("<CR>")
	local session
	ctx.wait_for(function()
		for _, candidate in ipairs(require("lazyvcs.state").list()) do
			if candidate.source_path == path and candidate.phase == "active" then
				session = candidate
				return true
			end
		end
	end, session_message, 15000)
	return session
end

return M
