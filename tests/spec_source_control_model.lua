-- Sidebar tree collection, hydration, job scheduling, and native rendering.
return function(ctx)
	local h, wait_for, timeout = ctx.helpers, ctx.wait_for, ctx.async_timeout_ms
	local eq, api, sidebar = h.eq, vim.api, require("sidebar_helpers")
	local model, ops = require("lazyvcs.source_control.model"), require("lazyvcs.source_control.ops")
	local jobs, session_state = require("lazyvcs.source_control.jobs"), require("lazyvcs.state")
	local native = require("lazyvcs.source_control.native")

	-- Sets up a depth-3 scan that hides clean repositories, builds make()'s fixture, and
	-- discovers it. Returns the fixture, its repository specs keyed by root, and the specs.
	local function discovered(make)
		require("lazyvcs").setup({ source_control = { scan_depth = 3, show_clean = false } })
		local fixture = make()
		local specs, by_root = h.discover(fixture.root, 3), {}
		for _, spec in ipairs(specs) do
			by_root[spec.root] = spec
		end
		return fixture, by_root, specs
	end

	-- Collects the tree for a state over `fixture`'s two Git repositories, loading
	-- `kinds` ("summary" or "details") for the dirty and clean ones.
	local function two_repo_tree(fields, dirty_kind, clean_kind)
		local fixture, by_root, specs = discovered(h.make_git_source_control_fixture)
		local state = sidebar.state(fixture.root, specs, fields)
		if dirty_kind then
			state.lazyvcs_repo_cache[fixture.git_dirty] = assert(sidebar.load(dirty_kind, by_root[fixture.git_dirty]))
			state.lazyvcs_repo_cache[fixture.git_clean] = assert(sidebar.load(clean_kind, by_root[fixture.git_clean]))
		end
		return model.collect(state, { root = fixture.root, scan_depth = 3 }), state
	end

	-- Asserts that no two nodes under `root` share an id.
	local function assert_unique_ids(root, msg)
		local seen, duplicates = {}, {}
		local function walk(node)
			duplicates[node.id] = seen[node.id] or nil
			seen[node.id] = true
			for _, child in ipairs(node.children or {}) do
				walk(child)
			end
		end
		walk(root)
		eq(next(duplicates), nil, msg)
	end

	-- A one-worker SVN scheduler whose children are fakes that exit only when told to,
	-- forced by timeouts and cancellation the way real children are.
	local function fake_svn_jobs()
		require("lazyvcs").setup({ source_control = { background = { svn_workers = 1 } } })
		local repo = { root = vim.fn.getcwd(), name = "repo", vcs = "svn" }
		local processes, started = {}, {}
		local function start(args, opts, on_exit)
			local name = args[1]
			local process = { name = name, signals = {}, exited = false }
			local timeout_timer, kill_timer, forced
			local function close_timer(timer)
				if timer and not timer:is_closing() then
					timer:stop()
					timer:close()
				end
			end
			local function force(kind, reason)
				if process.exited or forced then
					return false
				end
				local message, raw
				if kind == "timeout" then
					message = string.format("Timed out after %dms: %s", opts.timeout, name)
					raw = { code = 124, stdout = "", stderr = message, timed_out = true, reason = "timeout" }
				else
					message = "Cancelled: " .. tostring(reason or "cancelled")
					raw =
						{ code = 130, stdout = "", stderr = message, cancelled = true, reason = reason or "cancelled" }
				end
				forced = { err = message, raw = raw }
				process.signals[#process.signals + 1] = 15
				if type(opts.on_terminate) == "function" then
					opts.on_terminate(nil, message, raw)
				end
				if opts.kill_grace_ms and opts.kill_grace_ms > 0 then
					kill_timer = vim.defer_fn(function()
						kill_timer = nil
						if not process.exited then
							process.signals[#process.signals + 1] = 9
						end
					end, opts.kill_grace_ms)
				end
				return true
			end
			function process:kill(signal)
				self.signals[#self.signals + 1] = signal
				return true
			end
			function process:cancel(cancel_reason)
				return force("cancelled", cancel_reason)
			end
			function process:exit(result, err, raw)
				assert(not self.exited, "fake child process exited more than once")
				self.exited = true
				close_timer(timeout_timer)
				close_timer(kill_timer)
				if forced then
					on_exit(nil, forced.err, forced.raw)
				else
					on_exit(result or { code = 0, stdout = "", stderr = "" }, err, raw)
				end
			end
			processes[name] = process
			started[#started + 1] = name
			if opts.timeout and opts.timeout > 0 then
				timeout_timer = vim.defer_fn(function()
					timeout_timer = nil
					force("timeout")
				end, opts.timeout)
			end
			return process
		end
		local kinds = {}
		-- Cancel what a failed case left queued, then let running fakes exit.
		h.defer(function()
			jobs.cancel(function(job)
				return kinds[job.kind]
			end, "test cleanup")
			for _, process in pairs(processes) do
				if not process.exited then
					pcall(process.exit, process)
				end
			end
		end)
		-- Queues `name`, then a follower that waits for its worker slot.
		local function enqueue(name, opts, on_done)
			kinds[name], kinds["after-" .. name] = true, true
			jobs.command(repo, name, { name }, vim.tbl_extend("force", { start = start, scope = name }, opts), on_done)
			jobs.command(repo, "after-" .. name, { "after-" .. name }, { start = start, scope = "after-" .. name })
		end
		local function cancel(name)
			return jobs.cancel(function(job)
				return job.kind == name
			end, "test")
		end
		return processes, started, enqueue, cancel
	end

	local stop = {
		kill = function(self, signal)
			self.signals[#self.signals + 1] = signal
			return true
		end,
		cancel = function(self, reason)
			self.cancel_count, self.cancel_reason = self.cancel_count + 1, reason
			return true
		end,
	}

	-- Stubs `loader` with fake children keyed by repository root, stopped through
	-- `method` ("kill" or "cancel"), which exit when the case ends. `finish(repo)`
	-- builds the loaded repository.
	local function fake_loader(loader, kind, method, finish)
		require("lazyvcs").setup({ source_control = { background = { git_workers = 4 } } })
		local processes = {}
		h.stub(require("lazyvcs.util"), "system_start", function(args, _, on_exit)
			local root = args[2]
			local process = { root = root, signals = {}, cancel_count = 0, exited = false, [method] = stop[method] }
			function process:exit(result, err, raw)
				assert(not self.exited, "fake " .. kind .. " child exited more than once")
				self.exited = true
				on_exit(result or { code = 0, stdout = "", stderr = "" }, err, raw)
			end
			processes[root] = processes[root] or {}
			processes[root][#processes[root] + 1] = process
			return process
		end)
		h.stub(model, loader, function(repo, _, run_command, on_done)
			return run_command({ kind, repo.root }, { kind = kind, timeout_ms = 0 }, function(_, err)
				if err then
					return on_done(nil, err)
				end
				on_done(finish(repo), nil)
			end)
		end)
		h.defer(function()
			for _, children in pairs(processes) do
				for _, process in ipairs(children) do
					if not process.exited then
						pcall(process.exit, process)
					end
				end
			end
		end)
		return processes
	end

	local function fake_details()
		return fake_loader("load_repo_details_async", "details", "cancel", function(repo)
			return vim.tbl_extend("force", repo, { details_loaded = true, loading_details = false, sections = {} })
		end)
	end

	local function fake_details_state(repo)
		return {
			lazyvcs_repo_cache = { [repo.root] = vim.tbl_extend("force", {}, repo) },
			lazyvcs_repo_generations = {},
			lazyvcs_loading_details = {},
			lazyvcs_get_node = function()
				return sidebar.changes_node(repo.root)
			end,
		}
	end

	local function fake_summaries()
		return fake_loader("load_repo_summary_async", "hydrate", "kill", function(repo)
			return vim.tbl_extend("force", model.make_placeholder(repo, {}), {
				summary_loaded = true,
				loading_summary = false,
				refreshing_summary = false,
			})
		end)
	end

	local function fake_hydration_state(repos)
		local state = {
			path = vim.fn.getcwd(),
			lazyvcs_repo_specs = repos,
			lazyvcs_repo_cache = {},
			lazyvcs_repo_generations = {},
			lazyvcs_loading_details = {},
			lazyvcs_window_exists = function()
				return true
			end,
			lazyvcs_invalidate_hydration = native._test_invalidate_hydration,
		}
		state.lazyvcs_render = function(current)
			native._test_start_summary_hydration(current, false)
		end
		return state
	end

	-- A cached Git repository at /tmp/repo with one local change, for open_repo cases.
	local function dirty_tmp_repo(details_loaded, fields)
		local repo = {
			root = "/tmp/repo",
			name = "repo",
			vcs = "git",
			order = 1,
			counts = { local_changes = 1, staged = 0, remote = 0 },
			sync = { status = "dirty" },
			details_loaded = details_loaded,
		}
		local id = model.repo_changes_id(repo.root)
		return repo,
			id,
			vim.tbl_extend("force", { path = "/tmp", lazyvcs_repo_cache = { [repo.root] = repo } }, fields(id))
	end

	local function expanded_node(root, expanded)
		return sidebar.changes_node(root, {
			is_expanded = function()
				return expanded
			end,
		})
	end

	-- Loads the summary of an SVN or Git repository from canned command output.
	local function canned_summary(repo, outputs)
		local pending, summary = {}, nil
		model.load_repo_summary_async(repo, {}, function(args, opts, on_done)
			pending[#pending + 1] = { args = args, opts = opts, on_done = on_done }
		end, function(result)
			summary = result
		end)
		for index, stdout in ipairs(outputs) do
			eq(#pending, index)
			eq(summary, nil, "summary callback should not run until command output arrives")
			pending[index].on_done({ code = 0, stdout = stdout, stderr = "" })
		end
		return assert(summary, "summary did not load")
	end

	-- Opens the native sidebar on a Git fixture and returns its state once discovered.
	local function open_native(opts, focus)
		require("lazyvcs").setup({
			source_control = vim.tbl_extend(
				"force",
				{ ui = "native", scan_depth = 1, show_clean = true, remote_refresh = "manual" },
				opts or {}
			),
		})
		local fixture = h.make_git_fixture()
		require("lazyvcs").source_control_open({ path = fixture.root, focus = focus })
		h.defer(require("lazyvcs").source_control_close)
		return ctx.wait_for_discovery(assert(native._state(), "missing native state")), fixture
	end

	local function staged_names(root)
		return vim.system({ "git", "diff", "--cached", "--name-only" }, { cwd = root, text = true }):wait().stdout
	end

	local cases = {
		h.case("test_source_control_discovery_error_is_rendered_in_sidebar", function()
			require("lazyvcs").setup({ source_control = { remote_refresh = "manual", width = 100 } })
			local state = sidebar.state("/workspace", {}, {
				bufnr = api.nvim_create_buf(false, true),
				lazyvcs_expanded = {},
				lazyvcs_discovery_error = "simulated scan failure",
			})
			native.render(state)
			assert(
				h.buf_text(state.bufnr):match("Repository discovery failed: simulated scan failure"),
				"the native sidebar should surface asynchronous discovery failures"
			)
			local error_node = assert(state.lazyvcs_line_nodes[2])
			eq({ error_node.type, error_node.extra.error, error_node.extra.discovery_error }, { "message", true, true })
		end),
		h.case("test_source_control_collects_dirty_nested_repos", function()
			local fixture, by_root, specs = discovered(h.make_mixed_source_control_fixture)
			local state = sidebar.state(fixture.root, specs)
			state.lazyvcs_repo_cache[fixture.git_dirty] = assert(sidebar.load("details", by_root[fixture.git_dirty]))
			state.lazyvcs_repo_cache[fixture.git_clean] = assert(sidebar.load("summary", by_root[fixture.git_clean]))
			state.lazyvcs_repo_cache[fixture.svn_wc] = assert(sidebar.load("details", by_root[fixture.svn_wc]))
			local root = model.collect(state, { root = fixture.root, scan_depth = 3 })
			eq(#root.children, 2, "source control should render repositories and changes sections")
			local repositories, changes = root.children[1], root.children[2]
			eq({ repositories.type, repositories.name }, { "view_section", "Repositories (3)" })
			eq({ changes.type, changes.name }, { "view_section", "Changes (2)" })
			for index = 1, 3 do
				eq(repositories.children[index].type, "repo_selector")
			end
			eq({ repositories.children[1].name, repositories.children[3].name }, { "git-dirty", "projects" })
			local git, svn = changes.children[1], changes.children[2]
			eq(
				{ git.type, git.name, git.extra.vcs, git.extra.counts.local_changes },
				{ "repo_changes", "git-dirty", "git", 1 }
			)
			eq(
				{ git.children[1].type, git.children[2].type, git.children[3].type },
				{ "commit_input", "action_button", "section" }
			)
			eq(
				{ svn.type, svn.name, svn.extra.vcs, svn.extra.counts.local_changes },
				{ "repo_changes", "projects", "svn", 1 }
			)
		end),
		h.case("test_source_control_progressive_collect_shows_unhydrated_repos", function()
			local root = two_repo_tree()
			eq(root.children[1].name, "Repositories (2)")
			eq(root.children[2].name, "Changes (2)")
			for _, node in ipairs(root.children[1].children) do
				eq({ node.type, node.extra.sync.status }, { "repo_selector", "loading" })
			end
		end),
		h.case("test_source_control_busy_repo_marks_nodes_disabled", function()
			require("lazyvcs").setup({
				source_control = { scan_depth = 1, show_clean = true, always_show_repositories = true },
			})
			local fixture = h.make_git_fixture()
			local state = sidebar.expanded(fixture.root)
			session_state.set_repo_job(
				fixture.root,
				{ status = "running", action = "sync", label = "Syncing...", sync_text = "Sync" }
			)
			h.defer(function()
				session_state.clear_repo_job(fixture.root)
			end)
			local root = model.collect(state, { root = fixture.root, scan_depth = 1 })
			local repo_selector = assert(sidebar.find(root, "repo_selector"))
			local repo_changes = assert(sidebar.find(root, "repo_changes"))
			eq({ repo_selector.extra.disabled, repo_selector.extra.sync.status }, { true, "busy" })
			eq({ repo_changes.extra.disabled, repo_changes.children[1].extra.disabled }, { true, true })
			eq(repo_changes.children[2].name, "Syncing...")
			eq(assert(sidebar.find(root, "file")).extra.disabled, true)
		end),
		h.case("test_source_control_async_summary_waits_for_command_callback", function()
			local summary = canned_summary(
				{ root = "/tmp/repo", name = "repo", vcs = "git", order = 1 },
				{ "## main...origin/main [ahead 1]\n M lua/file.lua\n", "origin\n" }
			)
			eq({ summary.branch, summary.counts.local_changes, summary.sync.status }, { "main", 1, "outgoing" })
		end),
		h.case("test_source_control_background_refresh_preserves_cached_badges", function()
			require("lazyvcs").setup({ source_control = { show_clean = true, always_show_repositories = true } })
			local repo = { root = "/tmp/repo", name = "repo", vcs = "git", order = 1 }
			local state = sidebar.state("/tmp", { repo }, {
				lazyvcs_hydration_active = true,
				lazyvcs_hydration_pending = 1,
				lazyvcs_repo_cache = {
					[repo.root] = vim.tbl_extend("force", repo, {
						branch = "develop",
						counts = { local_changes = 2, staged = 0, remote = 2 },
						sync = { text = "2↓", status = "incoming", highlight = "DiagnosticInfo" },
						summary_loaded = true,
						loading_summary = true,
					}),
				},
			})
			local root = model.collect(state, { root = "/tmp", scan_depth = 1 })
			local selector = assert(sidebar.find(root, "repo_selector"))
			eq(
				{ selector.extra.sync.text, selector.extra.sync.status, selector.extra.refreshing_summary },
				{ "2↓", "incoming", true }
			)
			eq(root.extra.hydration_pending, 1)
			eq({ root.children[1].extra.hydration_pending, root.children[2].extra.hydration_pending }, {})
		end),
		h.case("test_source_control_unloaded_repo_still_shows_loading_badge", function()
			require("lazyvcs").setup({ source_control = { show_clean = true, always_show_repositories = true } })
			local repo = { root = "/tmp/repo", name = "repo", vcs = "git", order = 1 }
			local state = sidebar.state("/tmp", { repo }, {
				lazyvcs_repo_cache = {
					[repo.root] = vim.tbl_extend("force", model.make_placeholder(repo, {}), { loading_summary = true }),
				},
			})
			local selector =
				assert(sidebar.find(model.collect(state, { root = "/tmp", scan_depth = 1 }), "repo_selector"))
			eq(
				{ selector.extra.sync.text, selector.extra.sync.status, selector.extra.refreshing_summary },
				{ "…", "loading", false }
			)
		end),
		h.case("test_source_control_jobs_prioritize_user_work_over_background_refresh", function()
			require("lazyvcs").setup({ source_control = { background = { git_workers = 1 } } })
			jobs.clear_history()
			local repo = { root = vim.fn.getcwd(), name = "repo", vcs = "git" }
			local started, pending, order = {}, {}, {}
			local function enqueue(name, priority)
				jobs.command(repo, name, { name }, {
					priority = priority,
					start = function(args, _, on_done)
						started[#started + 1], pending[args[1]] = args[1], on_done
						return { kill = function() end }
					end,
				}, function()
					order[#order + 1] = name
				end)
			end
			local function finish(name)
				local callback = assert(pending[name], "missing fake process callback for " .. name)
				pending[name] = nil
				callback({ code = 0, stdout = name .. "\n", stderr = "" })
			end
			enqueue("active", 0)
			enqueue("background", -10)
			enqueue("user", 10)
			eq(started, { "active" }, "the worker limit should leave later work queued")
			finish("active")
			eq(started, { "active", "user" }, "user work should start before background refresh")
			finish("user")
			eq(started, { "active", "user", "background" })
			finish("background")
			eq(order, { "active", "user", "background" })
		end),
		h.case("test_source_control_jobs_cancel_holds_worker_until_delayed_exit", function()
			local processes, started, enqueue, cancel = fake_svn_jobs()
			local done, callback_err, callback_raw = 0, nil, nil
			enqueue("cancel-delayed", { kill_grace_ms = 100 }, function(_, err, raw)
				done, callback_err, callback_raw = done + 1, err, raw
			end)
			eq(started, { "cancel-delayed" })
			eq(cancel("cancel-delayed"), 1)
			eq(done, 1, "cancel should complete logically exactly once")
			assert(
				callback_err and callback_err:match("Cancelled"),
				"cancel should report its logical result immediately"
			)
			assert(
				callback_raw and callback_raw.cancelled,
				"cancel callback should receive the forced cancellation result"
			)
			eq(processes["cancel-delayed"].signals, { 15 })
			eq(started, { "cancel-delayed" }, "the queued job must wait for the cancelled child to exit")
			vim.defer_fn(function()
				processes["cancel-delayed"]:exit({ code = 143, signal = 15, stdout = "", stderr = "" })
			end, 10)
			wait_for(function()
				return #started == 2
			end, "the worker slot should release after the cancelled child is reaped")
			eq(done, 1, "the late exit must not complete the cancelled job twice")
			eq(started, { "cancel-delayed", "after-cancel-delayed" })
			processes["after-cancel-delayed"]:exit()
		end),
		h.case("test_source_control_jobs_cancel_forces_kill_after_grace_before_reap", function()
			local processes, started, enqueue, cancel = fake_svn_jobs()
			local done = 0
			enqueue("cancel-kill", { kill_grace_ms = 10 }, function()
				done = done + 1
			end)
			cancel("cancel-kill")
			eq(done, 1)
			wait_for(function()
				return vim.deep_equal(processes["cancel-kill"].signals, { 15, 9 })
			end, "an uncooperative child should receive KILL after the grace period")
			eq(started, { "cancel-kill" }, "KILL delivery must not release the worker before process exit")
			processes["cancel-kill"]:exit({ code = 137, signal = 9, stdout = "", stderr = "" })
			eq(started, { "cancel-kill", "after-cancel-kill" })
			eq(done, 1, "forced KILL followed by exit must still complete once")
			processes["after-cancel-kill"]:exit()
		end),
		h.case("test_source_control_jobs_timeout_racing_late_exit_completes_once", function()
			local processes, started, enqueue = fake_svn_jobs()
			local done, forced, callback_err = 0, nil, nil
			enqueue("timeout-late", { timeout_ms = 10, kill_grace_ms = 100 }, function(_, err, raw)
				done, forced, callback_err = done + 1, raw, err
			end)
			wait_for(function()
				return done == 1
			end, "timeout callback should fire")
			assert(callback_err and callback_err:match("Timed out"), "timeout should report immediately")
			assert(forced and forced.timed_out, "timeout callback should receive the forced timeout result")
			eq(started, { "timeout-late" }, "timing out must not free a live child's worker slot")
			processes["timeout-late"]:exit({ code = 0, stdout = "late success", stderr = "" })
			eq(started, { "timeout-late", "after-timeout-late" })
			eq(done, 1, "a successful late exit must not override or repeat the timeout result")
			processes["after-timeout-late"]:exit()
		end),
		h.case("test_source_control_jobs_cancel_racing_late_exit_completes_once", function()
			local processes, started, enqueue, cancel = fake_svn_jobs()
			local done = 0
			enqueue("cancel-race", { kill_grace_ms = 100 }, function()
				done = done + 1
			end)
			cancel("cancel-race")
			eq(started, { "cancel-race" }, "cancellation must hold the worker until the racing exit is reaped")
			vim.schedule(function()
				processes["cancel-race"]:exit({ code = 0, stdout = "late success", stderr = "" })
			end)
			wait_for(function()
				return #started == 2
			end, "late exit should reap the cancelled child")
			eq(done, 1, "cancel racing process exit must complete exactly once")
			processes["after-cancel-race"]:exit()
		end),
		h.case("test_source_control_jobs_generation_isolated_for_equal_tostring_owners", function()
			local repo = { root = vim.fn.getcwd(), name = "repo", vcs = "git" }
			local owner_meta = {
				__tostring = function()
					return "shared-owner-label"
				end,
			}
			local results = {}
			for index, generation in ipairs({ 5, 1 }) do
				jobs.command(repo, "owner-" .. index, { "owner-" .. index }, {
					owner = setmetatable({}, owner_meta),
					scope = "generation-test",
					generation = generation,
					start = function(_, _, on_exit)
						on_exit({ code = 0, stdout = "", stderr = "" })
						return { kill = function() end }
					end,
				}, function(_, err, raw)
					results[#results + 1] = { err = err, raw = raw }
				end)
			end
			eq(#results, 2)
			eq(results[1].err, nil)
			eq(results[2].err, nil, "distinct owners with identical tostring values must not share generations")
			assert(not results[2].raw.cancelled, "the second owner's lower generation must not be considered stale")
		end),
		h.case("test_source_control_details_cancel_clears_cached_loading_flag_and_requeues", function()
			local processes = fake_details()
			local repo =
				{ root = vim.fs.joinpath(vim.fn.getcwd(), "details-requeue"), name = "details-requeue", vcs = "git" }
			local state = fake_details_state(vim.tbl_extend("force", repo, { details_loaded = false }))
			local function cached()
				return state.lazyvcs_repo_cache[repo.root]
			end
			ops.open_repo(state)
			eq(#processes[repo.root], 1)
			assert(cached().loading_details and state.lazyvcs_loading_details[repo.root])
			eq(ops.cancel_repo(state), 1)
			eq({ cached().loading_details, state.lazyvcs_loading_details[repo.root] }, { false })
			ops.open_repo(state)
			eq(#processes[repo.root], 2, "expanding after cancellation must queue a replacement details load")
			assert(cached().loading_details)
			processes[repo.root][1]:exit({ code = 143, signal = 15, stdout = "", stderr = "" })
			assert(
				cached().loading_details,
				"the cancelled child's late exit must not clear its replacement loading state"
			)
			processes[repo.root][2]:exit()
			assert(cached().details_loaded)
		end),
		h.case("test_source_control_details_cancel_isolated_between_sidebar_owners", function()
			local processes = fake_details()
			local repo = {
				root = vim.fs.joinpath(vim.fn.getcwd(), "shared-details"),
				name = "shared-details",
				vcs = "git",
				details_loaded = false,
			}
			local first, second = fake_details_state(repo), fake_details_state(repo)
			ops.open_repo(first)
			ops.open_repo(second)
			local children = processes[repo.root]
			eq(#children, 2)
			eq(ops.cancel_repo(first), 1, "cancelling one sidebar must select only its details job")
			eq(children[1].cancel_count, 1)
			eq(children[2].cancel_count, 0, "the sibling sidebar's child must not be cancelled")
			eq(first.lazyvcs_repo_cache[repo.root].loading_details, false)
			assert(second.lazyvcs_repo_cache[repo.root].loading_details)
			children[2]:exit()
			assert(second.lazyvcs_repo_cache[repo.root].details_loaded)
			eq(second.lazyvcs_repo_cache[repo.root].error, nil)
			children[1]:exit({ code = 143, signal = 15, stdout = "", stderr = "" })
		end),
		h.case(
			"test_source_control_hydration_cancel_one_of_two_repositories_stays_cancelled_without_stranding",
			function()
				local processes = fake_summaries()
				local root = vim.fn.getcwd()
				local repo_a = { root = vim.fs.joinpath(root, "repo-a"), name = "repo-a", vcs = "git" }
				local repo_b = { root = vim.fs.joinpath(root, "repo-b"), name = "repo-b", vcs = "git" }
				local state = fake_hydration_state({ repo_a, repo_b })
				local function cached(repo)
					return state.lazyvcs_repo_cache[repo.root]
				end
				native._test_start_summary_hydration(state, false)
				eq({ #processes[repo_a.root], #processes[repo_b.root] }, { 1, 1 })
				assert(cached(repo_a).loading_summary and cached(repo_b).loading_summary)
				state.lazyvcs_get_node = function()
					return { path = repo_a.root }
				end
				ops.cancel_repo(state)
				eq(#processes[repo_a.root], 1, "the cancelled repository must not restart hydration")
				eq(#processes[repo_b.root], 1, "the other repository must keep its original hydration")
				eq(processes[repo_a.root][1].signals, { 15 })
				eq(processes[repo_b.root][1].signals, {}, "cancelling repo A must not signal repo B")
				assert(cached(repo_b).loading_summary, "repo B must remain in flight")
				processes[repo_b.root][1]:exit()
				assert(cached(repo_b).summary_loaded, "repo B should finish normally")
				processes[repo_a.root][1]:exit({ code = 143, signal = 15, stdout = "", stderr = "" })
				assert(not cached(repo_a).loading_summary, "repo A must remain stopped")
				assert(not cached(repo_a).summary_loaded, "repo A's stale exit must not load status")
				native._test_start_summary_hydration(state, false)
				eq(#processes[repo_a.root], 1, "navigation must not retry repo A")
				eq({ state.lazyvcs_hydration_pending, state.lazyvcs_hydration_active }, { 0, false })
			end
		),
		h.case("test_source_control_hydration_cancel_isolated_between_sidebar_owners", function()
			local processes = fake_summaries()
			local repo = { root = vim.fs.joinpath(vim.fn.getcwd(), "shared-repo"), name = "shared-repo", vcs = "git" }
			local first, second = fake_hydration_state({ repo }), fake_hydration_state({ repo })
			first.lazyvcs_get_node = function()
				return { path = repo.root }
			end
			native._test_start_summary_hydration(first, false)
			native._test_start_summary_hydration(second, false)
			local children = processes[repo.root]
			eq(#children, 2)
			ops.cancel_repo(first)
			eq(#children, 2, "the cancelled owner must not enqueue a replacement")
			eq(children[1].signals, { 15 })
			eq(children[2].signals, {}, "the second sidebar owner's child must not be signalled")
			assert(second.lazyvcs_repo_cache[repo.root].loading_summary)
			children[2]:exit()
			assert(second.lazyvcs_repo_cache[repo.root].summary_loaded)
			eq(second.lazyvcs_hydration_pending, 0)
			children[1]:exit({ code = 143, signal = 15, stdout = "", stderr = "" })
			assert(not first.lazyvcs_repo_cache[repo.root].summary_loaded, "stale owner result was accepted")
			native._test_start_summary_hydration(first, false)
			eq(#children, 2, "the first owner must stay cancelled")
			eq({ first.lazyvcs_hydration_pending, first.lazyvcs_hydration_active }, { 0, false })
		end),
		h.case("test_source_control_svn_summary_uses_compact_branch_label", function()
			local summary = canned_summary({ root = "/tmp/projects", name = "projects", vcs = "svn", order = 1 }, {
				[[<?xml version="1.0" encoding="UTF-8"?><status><target path="/tmp/projects"></target></status>]],
				[[<?xml version="1.0" encoding="UTF-8"?>
	<info><entry revision="1"><url>svn://example/svn/projects/branches/private/devuser/RP-2927</url><repository><root>svn://example/svn</root></repository></entry></info>]],
			})
			eq(summary.branch, "private/devuser/RP-2927")
		end),
		h.case("test_source_control_single_repo_root_uses_unique_node_ids", function()
			require("lazyvcs").setup({ source_control = { scan_depth = 1, show_clean = true } })
			local fixture = h.make_git_fixture()
			local specs = h.discover(fixture.root, 1)
			local state = sidebar.state(fixture.root, specs)
			state.lazyvcs_repo_cache[fixture.root] = assert(sidebar.load("summary", specs[1]))
			local root = model.collect(state, { root = fixture.root, scan_depth = 1 })
			assert_unique_ids(root, "single-repo source control tree should not generate duplicate node ids")
			local changes = root.children[1]
			eq({ changes.type, changes.id }, { "view_section", fixture.root .. "::changes" })
			eq(
				{ changes.children[1].type, changes.children[1].id },
				{ "repo_changes", model.repo_changes_id(fixture.root) }
			)
			assert(changes.id ~= changes.children[1].id, "view section and repo node ids must differ")
		end),
		h.case("test_source_control_duplicate_repo_names_use_root_identity", function()
			require("lazyvcs").setup({ source_control = { scan_depth = 3, show_clean = true } })
			-- Resolve fixture paths once so macOS symlinks match canonical repository identities.
			local workspace = h.tempdir()
			local repo_a, repo_b = workspace .. "/team-a/service", workspace .. "/team-b/service"
			vim.fn.mkdir(repo_a .. "/.git", "p")
			vim.fn.mkdir(repo_b .. "/.git", "p")
			local specs = h.discover(workspace, 3)
			table.sort(specs, function(a, b)
				return a.root < b.root
			end)
			eq(#specs, 2, "both same-named repositories should be discovered")
			eq(
				{ specs[1].name, specs[1].root, specs[1].path_label },
				{ "service", vim.fs.normalize(repo_a), "team-a/service" }
			)
			eq(
				{ specs[2].name, specs[2].root, specs[2].path_label },
				{ "service", vim.fs.normalize(repo_b), "team-b/service" }
			)
			local state = sidebar.state(
				workspace,
				specs,
				{ lazyvcs_repo_visibility = { [specs[1].root] = true, [specs[2].root] = true } }
			)
			for _, spec in ipairs(specs) do
				state.lazyvcs_repo_cache[spec.root] = model.make_placeholder(spec, {})
			end
			local root = model.collect(state, { root = workspace, scan_depth = 3 })
			assert_unique_ids(root, "duplicate repo names should not generate duplicate node ids")
			local repositories = assert(sidebar.section(root, "repositories"))
			local changes = assert(sidebar.section(root, "changes"))
			eq({ #repositories.children, #changes.children }, { 2, 2 })
			for index, spec in ipairs(specs) do
				local selector, repo_changes = repositories.children[index], changes.children[index]
				eq({
					selector.name,
					selector.id,
					selector.extra.repo_root,
					selector.extra.path_label,
					selector.extra.visible,
				}, { "service", model.repo_selector_id(spec.root), spec.root, spec.path_label, true })
				eq(
					{ repo_changes.name, repo_changes.id, repo_changes.extra.repo_root, repo_changes.extra.path_label },
					{ "service", model.repo_changes_id(spec.root), spec.root, spec.path_label }
				)
			end
		end),
		h.case("test_source_control_can_show_clean_repos", function()
			local root = two_repo_tree({ lazyvcs_show_clean = true }, "summary", "summary")
			eq(root.children[1].name, "Repositories (2)")
			eq(root.children[2].name, "Changes (2)")
			eq({ root.children[2].children[1].name, root.children[2].children[2].name }, { "git-dirty", "git-clean" })
		end),
		h.case("test_source_control_toggle_repo_visibility_keeps_a_visible_repo", function()
			-- Both repositories start visible, and hiding one must leave the other.
			local root, state = two_repo_tree({ lazyvcs_show_clean = true }, "summary", "summary")
			local first_repo = root.children[1].children[1]
			state.lazyvcs_get_node = function()
				return first_repo
			end
			state.lazyvcs_render = function() end
			ops.toggle_repo_visibility(state)
			local visible = {}
			local tree = model.collect(state, { root = state.path, scan_depth = 3 })
			for _, selector in ipairs(assert(sidebar.section(tree, "repositories")).children) do
				visible[selector.extra.repo_root] = selector.extra.visible
			end
			eq(visible[first_repo.extra.repo_root], false, "the toggled repository should be hidden")
			visible[first_repo.extra.repo_root] = nil
			assert(vim.tbl_contains(vim.tbl_values(visible), true), "another repository should stay visible")
		end),
		h.case("test_source_control_toggle_repo_visibility_ignores_section_rows", function()
			local root, state = two_repo_tree({ lazyvcs_render = function() end })
			local visibility_before = vim.deepcopy(state.lazyvcs_repo_visibility)
			for _, section in ipairs({ "repositories", "changes" }) do
				local ok, err = pcall(ops.toggle_repo_visibility, state, assert(sidebar.section(root, section)))
				assert(ok, tostring(err))
			end
			eq(state.lazyvcs_repo_visibility, visibility_before)
		end),
		h.case("test_source_control_repo_actions_ignore_non_repo_rows", function()
			local root, state = two_repo_tree({ lazyvcs_render = function() end })
			local section = assert(sidebar.section(root, "repositories"))
			for _, action in ipairs({
				ops.focus_repo,
				ops.open_repo,
				ops.switch_repo,
				ops.run_primary_action,
				ops.repo_action_picker,
				ops.sync_repo,
				ops.generate_commit_message,
				ops.open_change,
				ops.stage_file,
				ops.unstage_file,
				ops.revert_file,
				ops.commit_repo,
			}) do
				local ok, err = pcall(action, state, section)
				assert(ok, tostring(err))
			end
		end),
	}

	-- Stages two files through the sidebar: confirming the first with "do not ask again"
	-- must let the second run without a prompt.
	local function confirm_session_choice()
		require("lazyvcs").setup({ source_control = { scan_depth = 1, show_clean = true, confirm_mutations = true } })
		local root = h.tempdir()
		h.exec({ "git", "init" }, root)
		h.write_file(root .. "/changed.txt", "changed\n")
		local repo_root = require("lazyvcs.util").canonical_path(root)
		local state = native.open({ path = root })
		wait_for(function()
			local repo = state.lazyvcs_repo_cache[repo_root]
			return not state.lazyvcs_discovering and repo and repo.vcs == "git" and repo.summary_loaded
		end, "confirmation repository did not load", timeout)
		local node =
			{ type = "file", path = root .. "/changed.txt", extra = { repo_root = repo_root, relpath = "changed.txt" } }
		ops.stage_file(state, node)
		h.feed("2")
		wait_for(function()
			return staged_names(root):match("changed%.txt") ~= nil
		end, "stage confirmation did not run git add", timeout)
		wait_for(function()
			return session_state.get_repo_job(repo_root) == nil
		end, "first mutation did not settle", timeout)
		h.write_file(root .. "/second.txt", "another change\n")
		local second = vim.deepcopy(node)
		second.path, second.extra.relpath = root .. "/second.txt", "second.txt"
		ops.stage_file(state, second)
		wait_for(function()
			return staged_names(root):find("second.txt", 1, true) ~= nil
		end, "session confirmation prompted again or skipped the second mutation", timeout)
	end

	vim.list_extend(cases, {
		h.case("test_source_control_confirm_session_choice_disables_more_prompts", confirm_session_choice),
		h.case("test_source_control_confirm_session_with_aliased_temp_root", function()
			local parent = h.tempdir()
			vim.fn.mkdir(parent .. "/real", "p")
			local alias = parent .. "/alias"
			local junction = vim.fn.has("win32") == 1 and { junction = true } or { dir = true }
			local linked, link_err = vim.uv.fs_symlink(parent .. "/real", alias, junction)
			assert(linked, link_err)
			local tempname, calls = vim.fn.tempname, 0
			h.stub(vim.fn, "tempname", function()
				calls = calls + 1
				return calls == 1 and alias .. "/repo" or tempname()
			end)
			confirm_session_choice()
			assert(calls > 0, "fixture did not use the aliased temporary path")
		end),
		h.case("test_source_control_tree_view_groups_files_into_folders", function()
			require("lazyvcs").setup({
				source_control = { scan_depth = 3, show_clean = true, changes_view_mode = "tree" },
			})
			-- Resolved at creation; see the note in the duplicate-repo-names spec.
			local root = h.tempdir()
			h.git_init(root)
			vim.fn.mkdir(root .. "/src/module", "p")
			h.write_file(root .. "/src/module/app.lua", "return 1\n")
			h.exec({ "git", "add", "src/module/app.lua" }, root)
			h.exec({ "git", "commit", "-m", "init" }, root)
			h.write_file(root .. "/src/module/app.lua", "return 2\n")
			local specs = h.discover(root, 1)
			local state = sidebar.state(root, specs)
			state.lazyvcs_repo_cache[root] = assert(sidebar.load("details", specs[1], { changes_sort = "path" }))
			local function section()
				local changes = model.collect(state, { root = root, scan_depth = 1 }).children[1]
				return changes.children[1].children[3], changes
			end
			local folded, changes = section()
			eq(changes.name, "Changes (1)")
			eq({ folded.type, folded.children[1].type }, { "section", "lazy_placeholder" })
			state.lazyvcs_expanded = { [folded.id] = true }
			local folder = section().children[1]
			eq({ folder.type, folder.name }, { "folder", "src/module" })
			eq({ folder.children[1].type, folder.children[1].extra.relpath }, { "file", "src/module/app.lua" })
		end),
		h.case("test_source_control_hides_clean_repo_after_summary_hydration", function()
			local root = two_repo_tree(nil, "summary", "summary")
			eq(root.children[1].name, "Repositories (2)")
			eq(root.children[2].name, "Changes (1)")
			eq(root.children[2].children[1].name, "git-dirty")
			eq(#root.children[2].children, 1)
		end),
		h.case("test_source_control_open_repo_recreates_force_expand_after_intermediate_navigate", function()
			local repo, id, state = dirty_tmp_repo(false, function()
				return {}
			end)
			local navigate_count = 0
			state.lazyvcs_get_node = function()
				return sidebar.changes_node(repo.root)
			end
			state.lazyvcs_render = function()
				navigate_count = navigate_count + 1
			end
			h.stub(model, "load_repo_details_async", function(_, _, _, on_done)
				on_done(vim.tbl_extend("force", repo, { details_loaded = true, sections = {} }))
			end)
			ops.open_repo(state)
			eq(state.lazyvcs_repo_cache[repo.root].details_loaded, true)
			assert(navigate_count >= 1, "open_repo should render after details load")
			assert(state.lazyvcs_force_expand[id], "open_repo should keep force-expand state")
		end),
		h.case("test_source_control_open_repo_loads_expanded_stale_node", function()
			local repo, id, state = dirty_tmp_repo(false, function(id)
				return { lazyvcs_expanded = { [id] = true }, lazyvcs_force_expand = { [id] = true } }
			end)
			local loaded = false
			h.stub(model, "load_repo_details_async", function()
				loaded = true
			end)
			ops.open_repo(state, expanded_node(repo.root, true))
			eq({ state.lazyvcs_expanded[id], state.lazyvcs_force_expand[id], loaded }, { true, true, true })
		end),
		h.case("test_source_control_open_repo_expands_loaded_collapsed_node", function()
			local repo, id, state = dirty_tmp_repo(true, function(id)
				return { lazyvcs_expanded = { [id] = false } }
			end)
			local render_count = 0
			state.lazyvcs_render = function()
				render_count = render_count + 1
			end
			-- A plain row without get_id.
			ops.open_repo(state, {
				type = "repo_changes",
				path = repo.root,
				extra = { repo_root = repo.root },
				is_expanded = function()
					return false
				end,
			})
			eq({ state.lazyvcs_expanded[id], render_count }, { true, 1 })
		end),
		h.case("test_source_control_open_repo_can_collapse_while_busy", function()
			local repo, id, state = dirty_tmp_repo(true, function(id)
				return { lazyvcs_expanded = { [id] = true } }
			end)
			session_state.set_repo_job(
				repo.root,
				{ status = "running", action = "sync", label = "Syncing...", sync_text = "Sync" }
			)
			h.defer(function()
				session_state.clear_repo_job(repo.root)
			end)
			ops.open_repo(state, expanded_node(repo.root, true))
			eq(state.lazyvcs_expanded[id], false)
		end),
		h.case("test_source_control_native_render_consumes_force_expand", function()
			require("lazyvcs").setup({ source_control = { scan_depth = 1, show_clean = true } })
			local fixture = h.make_git_fixture()
			local specs = h.discover(fixture.root, 1)
			local root = specs[1].root
			local repo_id = model.repo_changes_id(root)
			local state = sidebar.state(fixture.root, specs, {
				bufnr = api.nvim_create_buf(false, true),
				lazyvcs_expanded = {},
				lazyvcs_force_expand = { [repo_id] = true },
				lazyvcs_repo_cache = { [root] = assert(sidebar.load("details", specs[1], { changes_sort = "path" })) },
				lazyvcs_repo_visibility = { [root] = true },
			})
			native.render(state)
			local text = h.buf_text(state.bufnr)
			assert(text:match("Commit message") and text:match("sample%.txt"), text)
			eq({ state.lazyvcs_expanded[repo_id], state.lazyvcs_force_expand[repo_id] }, { true, nil })
		end),
		h.case("test_source_control_native_open_can_preserve_current_window", function()
			local original_win = api.nvim_get_current_win()
			local state = open_native(nil, false)
			eq(api.nvim_get_current_win(), original_win, "focus=false open should preserve the active window")
			local sidebar_winid = state.winid
			require("lazyvcs").source_control_close()
			assert(not api.nvim_win_is_valid(sidebar_winid), "sidebar window should close")
		end),
		h.case("test_source_control_native_smart_e_toggles_auto_width_and_restores_cursor", function()
			h.stub(vim.o, "columns", 100)
			local state = open_native({ width = 24, auto_expand_max_width_ratio = 0.5 })
			require("lazyvcs.compat").win_set_width(state.winid, 24)
			native.render(state)
			api.nvim_set_current_win(state.winid)
			api.nvim_win_set_cursor(state.winid, { 1, 3 })
			native.dispatch("smart_e")
			eq(api.nvim_win_get_cursor(state.winid), { 1, 3 }, "auto-fit should preserve sidebar cursor")
			assert(api.nvim_win_get_width(state.winid) > 24, "auto-fit should expand for long visible text")
			assert(api.nvim_win_get_width(state.winid) <= 50, "auto-fit should respect max width ratio")
			native.dispatch("smart_e")
			eq(api.nvim_win_get_width(state.winid), 24, "auto-fit should restore the previous user width")
		end),
		h.case("test_source_control_native_render_preserves_active_window_and_repo_meta_spacing", function()
			local editor_win = api.nvim_get_current_win()
			local state = open_native({ width = 80 }, false)
			local spec = assert(state.lazyvcs_repo_specs[1], "missing repo spec")
			state.lazyvcs_repo_cache[spec.root] = {
				root = spec.root,
				name = spec.name,
				vcs = "git",
				order = 1,
				relpath = spec.relpath,
				path_label = spec.path_label,
				branch = "feature/spacing-check",
				sections = {},
				counts = { local_changes = 2, staged = 0, remote = 0 },
				sync = { text = "Publish Branch", status = "publish", highlight = "DiagnosticInfo" },
				summary_loaded = true,
				details_loaded = true,
				loading_details = false,
				loading_summary = false,
			}
			require("lazyvcs.compat").win_set_width(state.winid, 80)
			native.render(state)
			eq(api.nvim_get_current_win(), editor_win, "render should not steal focus from the editor")
			local repo_line
			for _, line in ipairs(api.nvim_buf_get_lines(state.bufnr, 0, -1, false)) do
				repo_line = repo_line or line:find("feature/spacing%-check") and line
			end
			assert(repo_line, "expected rendered repo branch metadata")
			local name_start = assert(repo_line:find(spec.name, 1, true), repo_line)
			eq(
				repo_line:sub(name_start + #spec.name, name_start + #spec.name),
				" ",
				"repo name and branch metadata should not touch"
			)
		end),
		h.case("test_source_control_native_invalidated_cache_rehydrates", function()
			local state = open_native({ confirm_mutations = false })
			local spec = assert(state.lazyvcs_repo_specs[1], "missing repo spec")
			local function hydrated(generation)
				local cached = state.lazyvcs_repo_cache[spec.root]
				return cached
					and cached.summary_loaded == true
					and cached.loading_summary ~= true
					and (not generation or state.lazyvcs_hydration_generation > generation)
			end
			wait_for(function()
				return hydrated()
			end, "initial native hydration should load repo summary", timeout)
			local generation = state.lazyvcs_hydration_generation
			ops.refresh(state, false)
			local placeholder = state.lazyvcs_repo_cache[spec.root]
			assert(
				placeholder and placeholder.loading_summary == true,
				"invalidated cache should render a loading placeholder"
			)
			wait_for(function()
				return hydrated(generation)
			end, "native navigate should restart hydration after cache invalidation", timeout)
		end),
		h.case("test_svn_status_xml_ignores_external_banner_noise", function()
			local status_xml = [[<?xml version="1.0" encoding="UTF-8"?>
<status>
<target path=".">
<entry path="src/local/config/rdu-armv8.config">
<wc-status item="normal" props="none"></wc-status>
<repos-status item="modified" props="none"></repos-status>
</entry>
<entry path="src/local/bootloader/diagnostics/UBoot">
<wc-status item="external" props="none"></wc-status>
</entry>
<entry path="src/local/bootloader/diagnostics/ZiiDiagProtocol">
<wc-status item="external" props="none"></wc-status>
</entry>
</target>
</status>]]
			local repo = {
				root = "/tmp/factory",
				name = "factory",
				vcs = "svn",
				order = 1,
				relpath = "platform/factory",
				path_label = "platform",
			}
			local completed, detail, load_err = false, nil, nil
			model.load_repo_details_async(
				repo,
				{ remote_refresh = true, changes_sort = "path" },
				function(args, _, on_done)
					on_done({ code = 0, stdout = args[2] == "status" and status_xml or "", stderr = "" })
					return { kill = function() end }
				end,
				function(result, err)
					detail, load_err, completed = result, err, true
				end
			)
			assert(completed, "the fake async SVN runner should resolve the detail load")
			eq(load_err, nil)
			detail = assert(detail)
			eq({ detail.counts.local_changes, detail.counts.remote, #detail.sections }, { 0, 1, 1 })
			eq(detail.sections[1].id, "remote")
			eq(detail.sections[1].items[1].extra.relpath, "src/local/config/rdu-armv8.config")
		end),
		h.case("test_source_control_open_change_reopens_without_base_buffer_collision", function()
			require("lazyvcs").setup({ debounce_ms = 10, source_control = { scan_depth = 1, show_clean = true } })
			local fixture = h.make_git_fixture()
			local state, tree = sidebar.expanded(fixture.root)
			local file_node = assert(sidebar.find(tree, "file"))
			ops.open_change(state, file_node)
			wait_for(function()
				return session_state.current() ~= nil
			end, "source-control comparison should finish loading", timeout)
			local base_name = api.nvim_buf_get_name(assert(session_state.current()).base_bufnr)
			require("lazyvcs.actions").close()
			local stale = api.nvim_create_buf(false, true)
			api.nvim_buf_set_name(stale, base_name)
			ops.open_change(state, file_node)
			wait_for(function()
				return session_state.current() ~= nil and h.diff_window_count() == 2
			end, "source-control comparison should reopen after loading", timeout)
			local reopened = assert(session_state.current())
			eq(api.nvim_buf_get_lines(reopened.base_bufnr, 0, -1, false), reopened.base_lines)
			assert(not require("lazyvcs.util").buf_is_valid(stale), "stale base buffer should be cleaned before reopen")
			require("lazyvcs.actions").close()
		end),
		h.case("test_source_control_open_change_reuses_active_diff_window", function()
			require("lazyvcs").setup({ debounce_ms = 10, source_control = { scan_depth = 1, show_clean = true } })
			local fixture = h.make_git_transfer_fixture()
			local state, tree = sidebar.expanded(fixture.root)
			local files = {}
			local function collect_files(node)
				files[#files + 1] = node.type == "file" and node or nil
				for _, child in ipairs(node.children or {}) do
					collect_files(child)
				end
			end
			collect_files(tree)
			assert(#files >= 2, "fixture should expose at least two changed file nodes")
			local function open_and_wait(file, msg)
				ops.open_change(state, file)
				wait_for(function()
					local live = session_state.current()
					return live ~= nil and live.source_path == file.path and h.diff_window_count() == 2
				end, msg, timeout)
				return assert(session_state.current())
			end
			local editable_win = open_and_wait(files[1], "the first VCS click should open a comparison").editable_win
			local second_session = open_and_wait(files[2], "repeated VCS clicks should replace the active comparison")
			local util = require("lazyvcs.util")
			assert(util.win_is_valid(second_session.editable_win), "editable diff window should stay valid")
			assert(util.win_is_valid(second_session.base_win), "base diff window should stay valid")
			eq(second_session.editable_win, editable_win)
			require("lazyvcs.actions").close()
		end),
	})
	return cases
end
