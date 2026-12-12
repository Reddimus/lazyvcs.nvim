return function(ctx)
	local h, api = ctx.helpers, vim.api
	local native, model, ops, sidebar =
		require("lazyvcs.source_control.native"),
		require("lazyvcs.source_control.model"),
		require("lazyvcs.source_control.ops"),
		require("sidebar_helpers")
	local function settled(s)
		ctx.wait_for(function()
			return not s.lazyvcs_discovering and not s.lazyvcs_hydration_active
		end, "summary not ready", 15000)
	end
	local function open(svn)
		h.setup({ source_control = { remote_refresh = "manual", auto_expand_width = false } })
		local f = svn and h.make_svn_fixture() or h.make_git_fixture()
		h.write_file(f.root .. "/new.txt", "new\n")
		local s = native.open({ path = f.root })
		settled(s)
		return s, f
	end
	local function details(s, root)
		ops.open_repo(s, { type = "repo_changes", path = root, extra = { repo_root = root } }, function() end)
		ctx.wait_for(function()
			return s.lazyvcs_repo_cache[root].details_loaded
		end, "details not ready", 15000)
		s.lazyvcs_expanded[root .. "::section::changes"] = true
		native.render(s)
	end
	local function key(s, lhs)
		for _, map in ipairs(api.nvim_buf_get_keymap(s.bufnr, "n")) do
			if map.lhs:lower() == lhs:lower() then
				return map.callback()
			end
		end
		error("missing mapping " .. lhs)
	end
	local function select(s, predicate)
		for i, node in ipairs(s.lazyvcs_line_nodes) do
			if predicate(node) then
				api.nvim_win_set_cursor(s.winid, { i, 0 })
				return
			end
		end
		error("node missing")
	end
	local function refresh(svn)
		local s, f = open(svn)
		details(s, f.root)
		s.lazyvcs_expanded[f.root .. "::section::untracked"] = false
		local expanded = vim.deepcopy(s.lazyvcs_expanded)
		local old_summary, old_detail = sidebar.delay_load("summary"), sidebar.delay_load("details")
		s.lazyvcs_repo_cache[f.root].summary_loaded = false
		s.lazyvcs_repo_cache[f.root].details_loaded = false
		native.navigate(s)
		ops.open_repo(s, {
			type = "repo_changes",
			path = f.root,
			extra = { repo_root = f.root },
			is_expanded = function()
				return false
			end,
		}, function() end)
		ctx.wait_for(function()
			return old_summary.ready() and old_detail.ready()
		end, "obsolete reads not ready", 15000)
		old_summary.restore()
		old_detail.restore()
		s.lazyvcs_expanded = vim.deepcopy(expanded)
		h.write_file(f.file, "refreshed contents\n")
		key(s, "R")
		settled(s)
		ctx.wait_for(function()
			return s.lazyvcs_repo_cache[f.root].details_loaded
		end, "refresh did not restore expanded details", 15000)
		local current = s.lazyvcs_repo_cache[f.root]
		old_summary.release()
		old_detail.release()
		assert(s.lazyvcs_repo_cache[f.root] == current, "obsolete callback replaced refreshed cache")
		assert(vim.deep_equal(expanded, s.lazyvcs_expanded), "refresh changed section expansion")
		select(s, function(node)
			return node.type == "file" and node.extra.relpath == "sample.txt"
		end)
	end
	local function prompt(svn)
		local s, f = open(svn)
		s.lazyvcs_expanded[model.repo_changes_id(f.root)] = true
		native.render(s)
		select(s, function(node)
			return node.name == "Press <CR> to load changes"
		end)
		local details_gate = sidebar.delay_load("details")
		key(s, "<CR>")
		assert(details_gate.calls == 1, "Enter on load prompt did not request details")
		assert(s.lazyvcs_expanded[model.repo_changes_id(f.root)], "load prompt collapsed repository")
		ops.open_repo(s, { type = "repo_changes", path = f.root, extra = { repo_root = f.root } }, function() end)
		assert(
			details_gate.calls == 1 and not s.lazyvcs_expanded[model.repo_changes_id(f.root)],
			"pending load was duplicated or could not be collapsed"
		)
		s.lazyvcs_expanded[model.repo_changes_id(f.root)] = true
		details_gate.wait("details not delivered").release()
		assert(s.lazyvcs_repo_cache[f.root].details_loaded)
		local node = s.lazyvcs_line_nodes[1]
		s.lazyvcs_line_nodes[1] = { type = "message", name = "Informational", extra = { repo_root = f.root } }
		api.nvim_win_set_cursor(s.winid, { 1, 0 })
		key(s, "<CR>")
		s.lazyvcs_line_nodes[1] = node
		assert(details_gate.calls == 1, "informational message requested details")
		-- Enter on the repository also loads missing details without collapsing it.
		s.lazyvcs_repo_cache[f.root].details_loaded = false
		ops.open_repo(s, { type = "repo_changes", path = f.root, extra = { repo_root = f.root } }, function() end)
		assert(
			details_gate.calls == 2 and s.lazyvcs_expanded[model.repo_changes_id(f.root)],
			"repository Enter collapsed missing details"
		)
		details_gate.wait("second details not delivered")
		api.nvim_win_set_buf(s.winid, api.nvim_create_buf(false, true))
		details_gate.release()
		assert(not s.lazyvcs_repo_cache[f.root].loading_details, "displaced sidebar retained pending details")
		native.open({ path = f.root })
		assert(details_gate.calls == 3, "reopened sidebar did not resume displaced details")
		details_gate.wait("resumed details not delivered").release()
		assert(s.lazyvcs_repo_cache[f.root].details_loaded)
	end
	local function failed_details(svn)
		local s, f = open(svn)
		local id = model.repo_changes_id(f.root)
		s.lazyvcs_expanded[id] = true
		native.render(s)
		local calls, warnings = 0, 0
		h.stub(model, "load_repo_details_async", function(_, _, _, done)
			calls = calls + 1
			vim.schedule(function()
				done(nil, "Status output was truncated")
			end)
		end)
		h.stub(require("lazyvcs.util"), "notify", function(message)
			assert(message == "Status output was truncated")
			warnings = warnings + 1
		end)
		local function enter()
			select(s, function(node)
				return node.type == "repo_changes" and node.extra.repo_root == f.root
			end)
			key(s, "<CR>")
		end
		enter()
		ctx.wait_for(function()
			return s.lazyvcs_repo_cache[f.root].detail_error ~= nil
		end, "detail failure did not settle", 1000)
		enter()
		assert(not s.lazyvcs_expanded[id], "failed repository could not be collapsed")
		assert(calls == 1 and warnings == 1, "collapse retried a persistent detail failure")
		enter()
		ctx.wait_for(function()
			return warnings == 2
		end, "collapsed repository did not retry", 1000)
		select(s, function(node)
			return node.extra and node.extra.action == "retry_repo" and node.name:find("Retry <CR>:", 1, true)
		end)
		key(s, "<CR>")
		if svn then
			-- SVN reads the expanded details with the retried summary's status.
			ctx.wait_for(function()
				local repo = s.lazyvcs_repo_cache[f.root]
				return repo and repo.details_loaded and repo.detail_error == nil
			end, "error row did not explicitly retry", 15000)
			assert(calls == 2 and warnings == 2, "retry read SVN status twice")
			assert(s.lazyvcs_expanded[id], "explicit retry collapsed repository")
			return
		end
		ctx.wait_for(function()
			return warnings == 3
		end, "error row did not explicitly retry", 1000)
		assert(calls == 3 and s.lazyvcs_expanded[id], "explicit retry collapsed repository")
	end
	local function busy_details(svn)
		local s, f = open(svn)
		local runtime = require("lazyvcs.state")
		local id = model.repo_changes_id(f.root)
		s.lazyvcs_expanded[id] = true
		runtime.set_repo_job(f.root, { status = "running", label = "Update" })
		native.render(s)
		local calls = 0
		h.defer(function()
			runtime.clear_repo_job(f.root)
		end)
		h.stub(model, "load_repo_details_async", function()
			calls = calls + 1
		end)
		select(s, function(node)
			return node.type == "repo_changes" and node.extra.repo_root == f.root
		end)
		key(s, "<CR>")
		assert(not s.lazyvcs_expanded[id], "busy repository could not be collapsed")
		assert(calls == 0, "busy repository started a detail load")
	end
	local function resumed_loading(svn)
		local s, f = open(svn)
		s.lazyvcs_expanded[model.repo_changes_id(f.root)] = true
		native.render(s)
		local details_gate = sidebar.delay_load("details")
		ops.load_repo_details(s, f.root)
		details_gate.wait("initial details not ready")
		api.nvim_win_set_buf(s.winid, api.nvim_create_buf(false, true))
		details_gate.release()
		native.open({ path = f.root })
		assert(details_gate.calls == 2 and s.lazyvcs_repo_cache[f.root].loading_details, "details were not resumed")
		ctx.wait_for(function()
			local lines = table.concat(api.nvim_buf_get_lines(s.bufnr, 0, -1, false), "\n")
			return lines:find("Loading changes...", 1, true) and not lines:find("Press <CR> to load changes", 1, true)
		end, "resumed request did not render loading text", 1000)
		details_gate.wait("resumed details not ready").release()
	end
	local cases = {}
	for _, svn in ipairs({ false, true }) do
		local prefix = svn and "test_svn_source_control_" or "test_source_control_"
		for name, fn in pairs({
			failed_details_collapse_without_retry = failed_details,
			busy_details_collapse_without_loading = busy_details,
			resumed_details_render_loading = resumed_loading,
		}) do
			cases[#cases + 1] = {
				prefix .. name,
				function()
					fn(svn)
				end,
			}
		end
		cases[#cases + 1] = {
			prefix .. "refresh_restores_expanded_details",
			function()
				refresh(svn)
			end,
		}
		cases[#cases + 1] = {
			prefix .. "load_prompt_loads_without_collapsing",
			function()
				prompt(svn)
			end,
		}
	end
	for _, case in ipairs(cases) do
		local fn = h.scoped(case[2])
		case[2] = function()
			local ok, err = xpcall(fn, debug.traceback)
			pcall(native.close)
			vim.cmd("silent! only!")
			assert(ok, err)
		end
	end
	return cases
end
