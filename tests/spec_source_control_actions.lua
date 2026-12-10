-- Sidebar repository actions: stage, commit, sync, publish, and branch switching.
return function(ctx)
	local h, wait_for, timeout = ctx.helpers, ctx.wait_for, ctx.async_timeout_ms
	local eq, sidebar = h.eq, require("sidebar_helpers")
	local model, ops = require("lazyvcs.source_control.model"), require("lazyvcs.source_control.ops")
	local switch, util, session_state =
		require("lazyvcs.source_control.switch"), require("lazyvcs.util"), require("lazyvcs.state")

	local function git(root, ...)
		return util.trim(h.exec(vim.list_extend({ "git" }, { ... }), root))
	end

	-- Waits until `check()` holds and the repository's job has settled.
	local function settled(root, check, msg)
		wait_for(function()
			return check() and session_state.get_repo_job(root) == nil
		end, msg, timeout)
	end

	-- The query lazyvcs runs to read a branch's upstream.
	local function upstream(branch)
		return "git for-each-ref --format=%(refname)%00%(upstream)%00%(upstream:remotename)%00%(upstream:remoteref) refs/heads/"
			.. branch
	end

	-- Runs one Git sync (no action) or sidebar action against canned replies keyed by the
	-- joined argv. Returns the commands it ran, the repository job, and notifications.
	local function run_sync(opts)
		require("lazyvcs").setup({
			source_control = {
				confirm_mutations = false,
				sync_button_behavior = opts.action == nil and "direct" or nil,
			},
		})
		local root = vim.fs.normalize(vim.fn.tempname())
		local notices = {}
		local repo = {
			root = root,
			name = "repo",
			vcs = "git",
			branch = opts.branch,
			counts = { local_changes = 0, staged = 0, remote = opts.remote or 0 },
			sync = { status = opts.status },
		}
		local state = { path = root, lazyvcs_commit_drafts = {}, lazyvcs_repo_cache = { [root] = repo } }
		local node = sidebar.changes_node(root, {
			type = opts.action and "action_button" or "repo_changes",
			extra = { repo_root = root, action = opts.action },
		})
		local calls = h.stub_replies(opts.responses)
		h.stub(util, "notify", function(message)
			notices[#notices + 1] = message
		end)
		h.defer(function()
			session_state.clear_repo_job(root)
		end)
		if opts.action then
			ops.run_primary_action(state, node)
		else
			ops.sync_repo(state, node)
		end
		eq(calls, opts.calls)
		return session_state.get_repo_job(root), notices, calls
	end

	local function check_fast_forward(action)
		local tip = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
		local verify, head =
			"git rev-parse --verify refs/remotes/origin/develop^{commit}", "git symbolic-ref --quiet HEAD"
		local status = "git status --branch --porcelain=v1 --untracked-files=no --ignored=no"
		local job, _, calls = run_sync({
			action = action,
			branch = "develop",
			remote = 1,
			status = "incoming",
			responses = {
				[verify] = tip .. "\n",
				["git branch --show-current"] = "develop\n",
				[head] = "refs/heads/develop\n",
				[upstream("develop")] = "refs/heads/develop\0refs/remotes/origin/develop\0origin\0refs/heads/develop\n",
				["git fetch --prune --quiet -- origin"] = "",
				[status] = "## develop...origin/develop [behind 1]\n",
				["git merge --ff-only " .. tip] = "",
			},
			calls = {
				"git branch --show-current",
				upstream("develop"),
				"git fetch --prune --quiet -- origin",
				"git branch --show-current",
				status,
				verify,
				head,
				upstream("develop"),
				verify,
				head,
				"git merge --ff-only " .. tip,
			},
		})
		local label = action and "pull action" or "sync"
		assert(not table.concat(calls, "\n"):match("git pull"), label .. " should not run bare git pull")
		eq(job, nil)
	end

	-- Publishing a branch without an upstream pushes it to `remote`, chosen from `remotes`.
	local function check_publish(action, remotes, remote)
		local push = "git push --set-upstream -- " .. remote .. " refs/heads/feature/new:refs/heads/feature/new"
		local config, head = "git config --get --default simple push.default", "git symbolic-ref --quiet HEAD"
		eq(
			run_sync({
				action = action,
				branch = "feature/new",
				status = "publish",
				responses = {
					[config] = "simple\n",
					["git branch --show-current"] = "feature/new\n",
					[head] = "refs/heads/feature/new\n",
					[upstream("feature/new")] = "refs/heads/feature/new\0\0\0\n",
					["git remote"] = remotes,
					[push] = "",
				},
				calls = {
					"git branch --show-current",
					upstream("feature/new"),
					"git remote",
					"git branch --show-current",
					upstream("feature/new"),
					config,
					head,
					upstream("feature/new"),
					"git remote",
					config,
					head,
					push,
				},
			}),
			nil
		)
	end

	-- A branch without an upstream whose remotes leave no push target fails before pushing.
	local function publish_failure(remotes)
		local job, notices = run_sync({
			action = "push",
			branch = "feature/new",
			status = "publish",
			responses = {
				["git branch --show-current"] = "feature/new\n",
				[upstream("feature/new")] = "",
				["git remote"] = remotes,
			},
			calls = { "git branch --show-current", upstream("feature/new"), "git remote" },
		})
		job = assert(job)
		eq(job.status, "error")
		return job, notices
	end

	-- Pushing `feature/local` to its configured upstream on the `fork` remote, after a
	-- sync's fetch and status check when `fetch` is set.
	local function check_configured_push(action, fetch)
		local config, head = "git config --get --default simple push.default", "git symbolic-ref --quiet HEAD"
		local status = "git status --branch --porcelain=v1 --untracked-files=no --ignored=no"
		local push = "git push -- fork refs/heads/feature/local:refs/heads/feature/shared"
		local calls = { "git branch --show-current", upstream("feature/local") }
		if fetch then
			vim.list_extend(calls, { "git fetch --prune --quiet -- fork", "git branch --show-current", status })
		end
		vim.list_extend(calls, { config, head, upstream("feature/local"), config, head, push })
		local job = run_sync({
			action = action,
			branch = "feature/local",
			status = "outgoing",
			responses = {
				[config] = "upstream\n",
				["git branch --show-current"] = "feature/local\n",
				[head] = "refs/heads/feature/local\n",
				[upstream("feature/local")] = "refs/heads/feature/local\0refs/remotes/fork/feature/shared\0fork\0refs/heads/feature/shared\n",
				["git fetch --prune --quiet -- fork"] = fetch and "" or nil,
				[status] = fetch and "## feature/local...fork/feature/shared [ahead 2]\n" or nil,
				[push] = "",
			},
			calls = calls,
		})
		eq(job, nil)
	end

	-- Opens the switch picker on `repo`, choosing the first item `pick` accepts, and
	-- waits for the mutation. `counts` tracks the mutation hooks.
	local function run_pick(repo, counts, pick, input_value)
		local expected_after = counts.after + 1
		switch.open_async(repo, {
			select = function(items, _, on_choice)
				on_choice(assert(vim.iter(items):find(pick), "picker item not found"))
			end,
			input = function(_, on_submit)
				on_submit(input_value)
			end,
			before_mutation = function()
				counts.before = counts.before + 1
				return true
			end,
			after_mutation = function()
				counts.after = counts.after + 1
			end,
			notify = function() end,
		}, sidebar.runner(repo.root))
		wait_for(function()
			return counts.after == expected_after
		end, "async switch mutation did not finish", 5000)
	end

	local function flatten_chunks(chunks)
		local text = {}
		for _, chunk in ipairs(chunks or {}) do
			if type(chunk[1]) == "string" then
				text[#text + 1] = chunk[1]
			end
		end
		return table.concat(text)
	end

	local function collect_switch_targets(repo)
		return h.await(function(done)
			switch.collect_async(repo, sidebar.runner(repo.root), done)
		end, "async switch-target collection did not finish", 5000)
	end

	return {
		h.case("test_source_control_git_file_actions_commit_and_sync", function()
			require("lazyvcs").setup({
				debounce_ms = 10,
				source_control = {
					scan_depth = 1,
					show_clean = true,
					confirm_mutations = false,
					sync_button_behavior = "direct",
				},
			})
			local fixture = h.make_git_fixture()
			local root = fixture.root
			local state, tree, specs = sidebar.expanded(root)
			state.lazyvcs_render = function() end
			local function reload(kind)
				state.lazyvcs_repo_cache[root] = assert(sidebar.load("details", specs[1], { changes_sort = "path" }))
				return assert(sidebar.find(model.collect(state, { root = root, scan_depth = 1 }), kind))
			end
			local function staged()
				return git(root, "diff", "--cached", "--name-only")
			end
			local file_node = assert(sidebar.find(tree, "file"))
			eq(file_node.extra.section, "changes", "fixture change should be an unstaged tracked file")
			ops.revert_file(state, file_node)
			settled(root, function()
				-- Git checkout briefly removes the file. Retry missing-file reads instead of throwing
				-- from the wait predicate.
				local ok, lines = pcall(vim.fn.readfile, fixture.file)
				return ok and vim.deep_equal(lines, { "one", "two", "three" })
			end, "git discard should finish in the background")
			h.write_file(fixture.file, "one\nchanged\nthree\n")
			ops.stage_file(state, reload("file"))
			settled(root, function()
				return staged():match("sample.txt") ~= nil
			end, "git stage should finish in the background")
			ops.unstage_file(state, reload("file"))
			settled(root, function()
				return staged() == ""
			end, "git unstage should finish in the background")
			ops.stage_file(state, reload("file"))
			settled(root, function()
				return staged():match("sample.txt") ~= nil
			end, "git restage should finish in the background")
			local repo_node = reload("repo_changes")
			state.lazyvcs_commit_drafts[root] = "fixture commit"
			ops.commit_repo(state, repo_node)
			settled(root, function()
				return git(root, "log", "-1", "--pretty=%s") == "fixture commit"
			end, "git commit should finish in the background")
			eq(git(root, "status", "--short"), "")

			local remote = h.make_git_remote_fixture()
			local remote_specs = h.discover(remote.root, 1)
			local remote_state = sidebar.state(remote.root, remote_specs)
			remote_state.lazyvcs_repo_cache[remote.root] =
				assert(sidebar.load("summary", remote_specs[1], { remote_refresh = false }))
			ops.sync_repo(remote_state, sidebar.changes_node(remote.root))
			settled(remote.root, function()
				return git(remote.root, "--git-dir", remote.origin, "rev-parse", "refs/heads/main")
					== git(remote.root, "rev-parse", "HEAD")
			end, "git sync should finish in the background")
		end),
		h.case("test_source_control_git_sync_uses_explicit_upstream_fast_forward", function()
			check_fast_forward(nil)
		end),
		h.case("test_source_control_git_pull_action_uses_explicit_upstream_fast_forward", function()
			check_fast_forward("pull")
		end),
		h.case("test_source_control_git_sync_pushes_to_configured_upstream", function()
			check_configured_push(nil, true)
		end),
		h.case("test_source_control_git_publish_branch_sets_upstream_to_origin", function()
			check_publish("push", "fork\norigin\n", "origin")
		end),
		h.case("test_source_control_git_sync_without_upstream_publishes_branch", function()
			check_publish(nil, "origin\n", "origin")
		end),
		h.case("test_source_control_git_push_uses_configured_upstream", function()
			check_configured_push("push", false)
		end),
		h.case("test_source_control_git_publish_falls_back_to_single_remote", function()
			check_publish("push", "fork\n", "fork")
		end),
		h.case("test_source_control_git_publish_requires_unambiguous_remote", function()
			local job, notices = publish_failure("fork\nupstream\n")
			assert(job.error:match("multiple Git remotes and no origin remote"), job.error)
			assert(notices[1]:match("Cannot publish") and notices[1]:match("Show Last Error"), notices[1])
			assert(vim.fn.strdisplaywidth(notices[1]) < vim.o.columns, "failure summary exceeds one screen row")
		end),
		h.case("test_source_control_git_publish_requires_a_remote", function()
			local job, notices = publish_failure("")
			assert(job.error:match("has no Git remotes"), job.error)
			assert(notices[1]:match("has no Git remotes"), notices[1])
		end),
		h.case("test_source_control_git_publish_rejects_detached_head", function()
			local job, notices = run_sync({
				action = "push",
				branch = "HEAD",
				status = "publish",
				responses = { ["git branch --show-current"] = "" },
				calls = { "git branch --show-current" },
			})
			job = assert(job)
			eq(job.status, "error")
			assert(job.error:match("detached HEAD"), job.error)
			assert(notices[1]:match("detached HEAD"), notices[1])
		end),
		h.case("test_source_control_svn_commit_and_update", function()
			require("lazyvcs").setup({
				debounce_ms = 10,
				use_gitsigns = false,
				source_control = {
					scan_depth = 1,
					show_clean = true,
					confirm_mutations = false,
					sync_button_behavior = "direct",
				},
			})
			local commit = h.make_svn_fixture()
			local commit_specs = h.discover(commit.root, 1)
			local commit_state = sidebar.state(commit.root, commit_specs, { lazyvcs_changes_sort = "path" })
			commit_state.lazyvcs_render = function() end
			commit_state.lazyvcs_repo_cache[commit.root] =
				assert(sidebar.load("details", commit_specs[1], { changes_sort = "path" }))
			local commit_tree = model.collect(commit_state, { root = commit.root, scan_depth = 1 })
			commit_state.lazyvcs_commit_drafts[commit.root] = "svn fixture commit"
			ops.commit_repo(commit_state, assert(sidebar.find(commit_tree, "repo_changes")))
			settled(commit.root, function()
				return commit_state.lazyvcs_commit_drafts[commit.root] == ""
			end, "svn commit should finish in the background")
			eq(util.trim(h.exec({ "svn", "status" }, commit.root)), "")
			assert(
				h.exec({ "svn", "log", "-l", "1", h.file_url(commit.repo) }, commit.root):match("svn fixture commit")
			)

			local update = h.make_svn_update_fixture()
			local update_specs = h.discover(update.root, 1)
			local update_state = sidebar.state(update.root, update_specs)
			update_state.lazyvcs_render = function() end
			update_state.lazyvcs_repo_cache[update.root] =
				assert(sidebar.load("summary", update_specs[1], { remote_refresh = false }))
			ops.sync_repo(update_state, sidebar.changes_node(update.root))
			settled(update.root, function()
				local ok, lines = pcall(vim.fn.readfile, update.file)
				return ok and vim.deep_equal(lines, { "one", "updated", "three" })
			end, "svn update should finish in the background")
		end),
		h.case("test_source_control_busy_repo_blocks_repo_actions", function()
			require("lazyvcs").setup({
				source_control = { scan_depth = 1, show_clean = true, sync_button_behavior = "direct" },
			})
			local fixture = h.make_git_fixture()
			local state, tree = sidebar.expanded(fixture.root)
			local messages = {}
			session_state.set_repo_job(
				fixture.root,
				{ status = "running", action = "sync", label = "Syncing...", sync_text = "Sync" }
			)
			h.defer(function()
				session_state.clear_repo_job(fixture.root)
			end)
			h.stub(util, "notify", function(msg)
				messages[#messages + 1] = msg
			end)
			ops.sync_repo(state, assert(sidebar.find(tree, "repo_changes")))
			ops.open_change(state, assert(sidebar.find(tree, "file")))
			assert(messages[1] and messages[1]:match("Syncing"), "busy repo should notify when actions are blocked")
			assert(messages[2] and messages[2]:match("Syncing"), "busy repo should block opening file diffs")
		end),
		h.case("test_source_control_git_switch_collects_refs", function()
			require("lazyvcs").setup({ source_control = { scan_depth = 1, show_clean = true } })
			local fixture = h.make_git_switch_fixture()
			local context = assert(collect_switch_targets({ root = fixture.root, name = "clone", vcs = "git" }))
			local kinds = {}
			for _, ref in ipairs(context.refs) do
				kinds[ref.ref_kind] = kinds[ref.ref_kind] or {}
				kinds[ref.ref_kind][ref.short] = true
			end
			assert(kinds.local_branch["main"], "git switch picker should include local branches")
			assert(kinds.local_branch["feature/local"], "git switch picker should include local feature branches")
			assert(kinds.remote_branch["origin/feature/remote"], "git switch picker should include remote branches")
			assert(kinds.tag["v1.0.0"], "git switch picker should include tags")
			eq(context.head.current_branch, "main")
		end),
		h.case("test_source_control_git_switch_picker_is_vscode_like", function()
			local function ref(kind, short, hash, date, subject, current)
				return {
					ref_kind = kind,
					short = short,
					short_hash = hash,
					relative_date = date,
					author = "Ada",
					subject = subject,
					current = current,
				}
			end
			local items = switch._test_git_picker_items({
				refs = {
					ref("remote_branch", "origin/feature/remote", "2222222", "2 days ago", "Remote work"),
					ref("local_branch", "main", "1111111", "1 day ago", "Main work", true),
					ref("tag", "v1.0.0", "3333333", "3 days ago", "Release"),
				},
			})
			eq(
				{ items[1].action, items[2].action, items[3].action },
				{ "git_create_branch", "git_create_branch_from", "git_checkout_detached" }
			)
			eq({ items[4].kind, items[5].kind, items[6].kind }, { "local_branch", "remote_branch", "tag" })
			local command_line = switch._test_format_picker_item(items[1], false)
			assert(command_line:match("^%+ Create new branch%.%.%."), command_line)
			local current_chunks = switch._test_format_picker_item(items[4], true)
			assert(type(current_chunks) == "table", "current branch should format as chunks")
			local current_line = flatten_chunks(current_chunks)
			assert(not current_line:match("^%s*%d+%."), current_line)
			assert(current_line:find("✓", 1, true) and current_line:find("main", 1, true), current_line)
			local remote_chunks = switch._test_format_picker_item(items[5], true)
			assert(type(remote_chunks) == "table", "remote branch should format as chunks")
			local remote_line = flatten_chunks(remote_chunks)
			assert(remote_line:find("Remote branch at 2222222", 1, true), remote_line)
			local category
			for _, chunk in ipairs(remote_chunks) do
				category = category or chunk.virt_text and chunk.virt_text[1] and chunk.virt_text[1][1]
			end
			eq(category, "remote branches", "remote branch category should be right-aligned virtual text")
		end),
		h.case("test_source_control_git_switch_snacks_picker_omits_indices", function()
			local captured
			h.stub(package.loaded, "snacks.picker", {
				pick = function(opts)
					local items = opts.finder()
					captured = {
						title = opts.title,
						layout = opts.layout,
						first_line = flatten_chunks(opts.format(items[1])),
						second_line = flatten_chunks(opts.format(items[2])),
					}
					return {}
				end,
			})
			local fixture = h.make_git_switch_fixture()
			local repo = { root = fixture.root, name = "clone", vcs = "git" }
			switch.open_async(repo, {
				input = function(_, _) end,
				notify = function() end,
			}, sidebar.runner(repo.root))
			wait_for(function()
				return captured ~= nil
			end, "async Git switch targets should reach the Snacks picker", 5000)
			eq({ captured.title, captured.layout.preset }, { "Checkout branch or tag for clone", "vscode" })
			assert(not captured.first_line:match("^%s*%d+%."), captured.first_line)
			assert(captured.first_line:match("^%+ Create new branch%.%.%."), captured.first_line)
			assert(not captured.second_line:match("^%s*%d+%."), captured.second_line)
		end),
		h.case("test_source_control_git_switch_executes_checkout_flows", function()
			require("lazyvcs").setup({ source_control = { scan_depth = 1, show_clean = true } })
			local fixture = h.make_git_switch_fixture()
			local repo, counts = { root = fixture.root, name = "clone", vcs = "git" }, { before = 0, after = 0 }
			local function pick(kind, short, input)
				run_pick(repo, counts, function(item)
					return item.kind == kind and (item.short == short or item.action == short)
				end, input)
			end
			pick("local_branch", "feature/local")
			eq(git(fixture.root, "branch", "--show-current"), "feature/local")
			pick("remote_branch", "origin/feature/remote")
			eq(git(fixture.root, "branch", "--show-current"), "feature/remote")
			eq(
				git(fixture.root, "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}"),
				"origin/feature/remote"
			)
			pick("tag", "v1.0.0")
			eq(git(fixture.root, "branch", "--show-current"), "")
			eq(git(fixture.root, "describe", "--tags", "--exact-match", "HEAD"), "v1.0.0")
			pick("command", "git_create_branch", "feature/new-ui")
			eq(git(fixture.root, "branch", "--show-current"), "feature/new-ui")
			eq(counts, { before = 4, after = 4 })
		end),
		h.case("test_source_control_switch_open_async_uses_async_default_mutation", function()
			local command, exit_callback, after_count = nil, nil, 0
			h.stub(switch, "collect_async", function(_, _, on_done)
				on_done({
					vcs = "svn",
					info = { url = "https://example.test/svn/trunk" },
					items = {
						{
							kind = "svn_branch",
							label = "branches/next",
							target_url = "https://example.test/svn/branches/next",
						},
					},
				}, nil)
				return require("lazyvcs.backends.task").new()
			end)
			h.stub(util, "system", function()
				error("switch.open_async must not call the synchronous system runner")
			end)
			h.stub(util, "system_start", function(args, _, on_exit)
				command, exit_callback = args, on_exit
				return { kill = function() end }
			end)
			switch.open_async({ root = vim.fn.getcwd(), name = "repo", vcs = "svn" }, {
				select = function(items, _, on_choice)
					on_choice(items[1])
				end,
				notify = function() end,
				after_mutation = function()
					after_count = after_count + 1
				end,
			})
			eq(command, {
				"svn",
				"switch",
				"--ignore-ancestry",
				"--",
				"https://example.test/svn/branches/next@",
				vim.fn.getcwd(),
			})
			eq(after_count, 0, "async switch completion must wait for the process callback")
			assert(exit_callback, "async switch should retain the process callback")
			exit_callback({ code = 0, stdout = "", stderr = "" }, nil, { code = 0, stdout = "", stderr = "" })
			eq(after_count, 1)
		end),
		h.case("test_source_control_svn_switch_supports_standard_and_manual_layouts", function()
			require("lazyvcs").setup({ source_control = { scan_depth = 1, show_clean = true } })
			local standard = h.make_svn_switch_fixture()
			local counts = { before = 0, after = 0 }
			run_pick({ root = standard.root, name = "projects", vcs = "svn" }, counts, function(item)
				return item.kind == "svn_branch" and item.label == "release"
			end)
			eq(util.trim(h.exec({ "svn", "info", "--show-item", "url" }, standard.root)), standard.release_url)
			eq(counts, { before = 1, after = 1 })
			local manual = h.make_svn_fixture()
			local context = assert(collect_switch_targets({ root = manual.root, name = "sample", vcs = "svn" }))
			eq(#context.items, 1)
			eq(context.items[1].action, "svn_switch_url")
		end),
		h.case("test_source_control_switch_repo_closes_matching_sessions_and_refreshes_repo", function()
			require("lazyvcs").setup({
				source_control = { scan_depth = 1, show_clean = true, confirm_mutations = false },
			})
			local fixture = h.make_git_fixture()
			local state = sidebar.state(fixture.root, h.discover(fixture.root, 1), {
				lazyvcs_repo_cache = {
					[fixture.root] = { root = fixture.root, name = "repo" },
					["/tmp/other"] = { root = "/tmp/other", name = "other" },
				},
				lazyvcs_loading_details = {},
			})
			local closed = {}
			h.stub(session_state, "sessions", {
				[11] = { root = fixture.root, editable_bufnr = 11 },
				[22] = { root = "/tmp/other", editable_bufnr = 22 },
			})
			h.stub(session_state, "buffer_index", {})
			h.stub(switch, "open_async", function(repo, opts)
				opts.on_complete()
				opts.on_ready(repo)
				opts.before_mutation(repo)
				opts.run_mutation(repo, { short = "main" }, { "git", "switch", "main" }, { cwd = repo.root })
			end)
			h.stub(require("lazyvcs.actions"), "close", function(session)
				assert(type(session) == "table", "repository cleanup must target the exact view")
				closed[#closed + 1] = session.editable_bufnr
			end)
			h.stub(util, "system_start", function(_, _, on_exit)
				on_exit({ code = 0, stdout = "", stderr = "" }, nil)
				return {}
			end)
			ops.switch_repo(state, sidebar.changes_node(fixture.root))
			settled(fixture.root, function()
				return state.lazyvcs_repo_cache[fixture.root] == nil
			end, "switch repo should invalidate cache after async completion")
			eq(closed, { 11 })
			assert(state.lazyvcs_repo_cache["/tmp/other"], "other repo cache should stay intact")
		end),
	}
end
