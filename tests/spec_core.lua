-- Configuration, commands, pickers, popups, persistence, and process primitives.
return function(ctx)
	local h, wait_for = ctx.helpers, ctx.wait_for
	local eq, api = h.eq, vim.api
	local util, store = require("lazyvcs.util"), require("lazyvcs.store")
	local cases = {}

	-- Resetting the only hunk between base and current restores base.
	for suffix, row in pairs({
		[""] = { "one two three", "one changed three", "hunk", "restore base lines" },
		_for_insertion = { "one two three", "one inserted two three", "insertion hunk", "remove inserted lines" },
		_for_deletion = { "one two three", "one three", "deletion hunk", "restore deleted lines" },
		_for_top_deletion = { "zero one two", "one two", "top deletion hunk", "restore top-of-file deletions" },
	}) do
		local base, current = vim.split(row[1], " "), vim.split(row[2], " ")
		local name, kind, restored = "test_diff_reset" .. suffix, row[3], row[4]
		cases[#cases + 1] = h.case(name, function()
			local diff = require("lazyvcs.diff")
			eq(#diff.compute_hunks(base, current), 1, "expected one " .. kind)
			local buf = api.nvim_create_buf(false, true)
			api.nvim_buf_set_lines(buf, 0, -1, false, current)
			local base_doc = { lines = base, eol = true, empty = #base == 0 }
			local current_doc = assert(require("lazyvcs.compare_text").capture(buf, 1024 * 1024))
			diff.reset_text_hunk(buf, base_doc, current_doc, diff.compute_text_hunks(base_doc, current_doc)[1])
			eq(api.nvim_buf_get_lines(buf, 0, -1, false), base, "reset_hunk should " .. restored)
		end)
	end

	vim.list_extend(cases, {
		h.case("test_config_normalization", function()
			local config = require("lazyvcs.config")
			local opts = config.setup({
				debounce_ms = 12.9,
				base_window = { width = 40 },
				source_control = {
					scan_depth = 4.9,
					selection_mode = "single",
					changes_view_mode = "tree",
					remote_refresh_interval_ms = 1234.9,
				},
			})
			local sc, ai, blame = opts.source_control, opts.ai.commit_message, opts.blame
			eq({ opts.debounce_ms, opts.base_window.width, sc.scan_depth, sc.show_clean }, { 12, 40, 4, false })
			eq({ sc.auto_expand_width, sc.auto_expand_max_width_ratio, sc.selection_mode }, { false, 0.5, "single" })
			eq({ sc.changes_view_mode, sc.remote_refresh_interval_ms }, { "tree", 1234 })
			eq(ai.provider, "copilotchat")
			eq(ai.provider_order, { "copilotchat", "claude", "codex", "gemini", "copilot_cli" })
			eq(
				{ ai.instructions, ai.timeout_ms, ai.max_context_chars, ai.context },
				{ "", 30000, 12000, "staged_first" }
			)
			eq({ ai.generate_key, ai.insert_generate_key, ai.confirm_privacy }, { "gm", "<C-g>", true })
			eq({ opts.signs.enabled, opts.signs.debounce_ms }, { true, 120 })
			eq({ blame.mode, blame.persist, blame.delay_ms, blame.loading_delay_ms }, { "inline", true, 150, 750 })
			eq({ blame.loading_text, blame.uncommitted_text }, { "Blame loading...", "Uncommitted line" })
			eq({ blame.max_width, blame.split_min_width, blame.split_max_width }, { 80, 20, 37 })
			for option, invalid in pairs({
				["base_window.width"] = { base_window = { width = 0 } },
				["blame.mode"] = { blame = { mode = "bad" } },
				["ai.commit_message.provider"] = { ai = { commit_message = { provider = "bad" } } },
			}) do
				local ok, err = pcall(config.setup, invalid)
				assert(ok == false and tostring(err):match(option), "invalid " .. option .. " should fail validation")
			end
		end),
		h.case("test_source_control_auto_remote_refresh_is_throttled_per_root", function()
			local refresh = require("lazyvcs.source_control.remote_refresh")
			local root = h.tempdir()
			local now = vim.uv.now()
			eq(refresh.claim(root, 60000, now), true)
			eq(refresh.claim(root, 60000, now + 59999), false)
			eq(refresh.claim(root, 60000, now + 60000), true)
			for index = 1, 511 do
				eq(refresh.claim(root .. "/" .. index, 60000, now + 60000), true)
			end
			eq(refresh.claim(root .. "/overflow", 60000, now + 60000), false)
			eq(refresh.claim(root, 60000, now + 60000), false)
			eq(refresh.claim(root .. "/overflow", 60000, now + 120000), true)
			-- Expire the synthetic reservations before integration tests use real time.
			eq(refresh.claim(root, 0, now + 180000), true)
		end),
		h.case("test_source_control_rejects_removed_neotree_ui", function()
			local config = require("lazyvcs.config")
			-- The Neo-tree adapter was removed; the option value must be rejected outright
			-- rather than silently accepted and ignored.
			local ok, err = pcall(config.setup, { source_control = { ui = "neo-tree", remote_refresh = "manual" } })
			assert(not ok, "source_control.ui = 'neo-tree' should be rejected")
			assert(tostring(err):match("'auto' or 'native'"), tostring(err))
			eq(
				config.setup({ source_control = { ui = "native", remote_refresh = "manual" } }).source_control.ui,
				"native"
			)
			local native = require("lazyvcs.source_control.native")
			assert(native._test_should_remote_refresh({ path = "/tmp/workspace" }) == false)
		end),
		h.case("test_optional_integrations_detect_vanilla_and_enhanced_modes", function()
			package.loaded["lazyvcs.integrations.optional"] = nil
			local optional = require("lazyvcs.integrations.optional")
			eq(
				optional.status(function()
					return false
				end).mode,
				"vanilla"
			)
			for _, module in ipairs({
				"snacks.picker.select",
				"fzf-lua",
				"gitsigns",
				"CopilotChat",
				"claude",
				"codex",
				"gemini",
				"copilot",
			}) do
				local status = optional.status(function(candidate)
					return candidate == module
				end)
				eq(status.mode, "enhanced", module .. " should enable enhanced mode")
			end
		end),
		h.case("test_commit_input_generates_message_from_popup", function()
			require("lazyvcs").setup({ ai = { commit_message = { provider = "off" } } })
			local submitted
			local handle = require("lazyvcs.source_control.input").open_text({
				title = " Commit Message: repo ",
				can_generate = true,
				on_generate = function(done)
					done("Add generated commit message")
				end,
			}, function(value)
				submitted = value
			end)
			local footer = api.nvim_win_get_config(handle.winid).footer
			assert(vim.inspect(footer):match("Generate"), "commit popup should expose a generate hint")
			handle.generate()
			wait_for(function()
				return api.nvim_buf_get_lines(handle.bufnr, 0, 1, false)[1] == "Add generated commit message"
			end, "generated commit message was not inserted")
			h.feed("<CR>")
			wait_for(function()
				return submitted ~= nil
			end, "generated commit message was not submitted")
			eq(submitted, "Add generated commit message")
		end),
		h.case("test_ai_commit_message_auto_falls_back_to_next_cli_provider", function()
			require("lazyvcs").setup({
				ai = {
					commit_message = {
						provider = "auto",
						provider_order = { "claude", "codex" },
						instructions = "Use ticket IDs when present.",
						confirm_privacy = false,
					},
				},
			})
			local ai = require("lazyvcs.source_control.ai")
			local calls, codex_stdin = {}, ""
			ai._test_reset_privacy()
			h.defer(ai._test_reset_privacy)
			ai._test_set_executable_checker(function(name)
				return name == "claude" or name == "codex"
			end)
			h.stub(util, "system_start", function(args, opts, on_exit)
				local key = table.concat(args, " ")
				calls[#calls + 1] = key
				if args[1] == "git" and vim.tbl_contains(args, "--staged") then
					eq({ args[2], args[3] }, { "-c", "diff.autoRefreshIndex=false" })
					assert(not vim.tbl_contains(args, "--minimal"), "AI diff forces expensive minimal optimization")
					on_exit({ code = 0, stdout = "diff --git a/app.lua b/app.lua\n+return true\n", stderr = "" }, nil)
				elseif key:match("^claude ") then
					on_exit(nil, "claude failed")
				elseif key:match("^codex %-%-ask%-for%-approval never exec") then
					codex_stdin = opts.stdin
					on_exit({ code = 0, stdout = "Add generated commit message\n\nignored body\n", stderr = "" }, nil)
				else
					error("unexpected command: " .. key)
				end
				return {}
			end)
			local message, err, provider = h.await(function(done)
				local repo = { vcs = "git", root = vim.fs.normalize(vim.fn.tempname()) }
				assert(ai.generate(repo, done), "AI generation should start")
			end, "AI generation did not finish")
			eq({ message, err, provider }, { "Add generated commit message", nil, "codex" })
			assert(codex_stdin:match("Use ticket IDs when present"), "custom instructions should be included")
			assert(codex_stdin:match("diff %-%-git"), "diff context should be included")
			eq(
				calls[1],
				"git -c diff.autoRefreshIndex=false diff --staged --no-ext-diff --no-textconv --no-color --stat --patch --unified=1"
			)
			assert(calls[2]:match("^claude "), "auto provider should try claude first")
			eq(calls[3], "codex --ask-for-approval never exec --skip-git-repo-check --ephemeral --sandbox read-only -")
		end),
		h.case("test_picker_uses_snacks_select_module_when_available", function()
			h.stub(package.loaded, "lazyvcs.picker", nil)
			local calls, selected = {}, nil
			h.stub(package.loaded, "snacks.picker.select", {
				select = function(items, opts, on_choice)
					calls[#calls + 1] = { items = items, opts = opts }
					on_choice(items[1])
				end,
			})
			require("lazyvcs.picker").select({ { label = "first" } }, {
				prompt = "Pick",
				snacks = { layout = "select", matcher = { sort_empty = true } },
			}, function(item)
				selected = item
			end)
			eq(#calls, 1)
			eq(calls[1].opts.prompt, "Pick")
			eq(calls[1].opts.snacks, { layout = "select", matcher = { sort_empty = true } })
			eq(selected, { label = "first" })
		end),
		h.case("test_picker_uses_fzf_lua_when_snacks_select_is_unavailable", function()
			h.stub(package.loaded, "lazyvcs.picker", nil)
			h.stub(package.loaded, "snacks.picker.select", {})
			local captured, selected
			h.stub(package.loaded, "fzf-lua", {
				fzf_exec = function(entries, opts)
					captured = { entries = entries, opts = opts }
					opts.actions.default({ entries[2] })
				end,
			})
			require("lazyvcs.picker").select({ { label = "first" }, { label = "second" } }, {
				prompt = "Choose> ",
			}, function(item)
				selected = item
			end)
			assert(captured, "fzf-lua should receive the shared picker request")
			eq(captured.opts.prompt, "Choose> ")
			assert(captured.entries[1]:match("^00000001\tfirst$"), captured.entries[1])
			assert(captured.entries[2]:match("^00000002\tsecond$"), captured.entries[2])
			eq(selected, { label = "second" })
		end),
		h.case("test_core_backend_task_cancellation_finish_and_late_add", function()
			local Task = require("lazyvcs.backends.task")
			local cancelled_ids, signals = {}, { first = {}, second = {}, late = {} }
			local function handle(method, list)
				return {
					[method] = function(_, signal)
						list[#list + 1] = signal
					end,
				}
			end
			local task = Task.new(function()
				error("a cancelled task must not finish")
			end, {
				cancel_id = function(id)
					cancelled_ids[#cancelled_ids + 1] = id
				end,
			})
			task:add(handle("cancel", signals.first))
			task:add(handle("kill", signals.second))
			task:add(42)
			assert(task:kill(9), "first cancellation should take effect")
			eq({ signals.first, signals.second, cancelled_ids }, { { 9 }, { 9 }, { 42 } })
			eq(task:is_active(), false)
			eq(task:kill(9), false, "cancellation should be idempotent")
			task:add(handle("kill", signals.late))
			eq(signals.late, { 15 }, "a handle added after cancellation should be stopped immediately")

			local finished = {}
			local finish_task = Task.new(function(value)
				finished[#finished + 1] = value
			end)
			assert(finish_task:finish("first"), "the first finish should resolve the task")
			eq(finish_task:finish("second"), false, "finish should be idempotent")
			eq(finished, { "first" })
		end),
		h.case("test_core_json_file_migration_atomic_replace_and_invalid_reads", function()
			local json_file = require("lazyvcs.json_file")
			local root = h.tempdir()
			local path, unreadable, corrupt = root .. "/state.json", root .. "/unreadable.json", root .. "/corrupt.json"
			local legacy = { legacy = true, nested = { value = 4 } }
			h.write_file(path, vim.json.encode(legacy))
			eq(json_file.read(path), legacy, "v0.4.x direct-table state should migrate on read")

			local rename, rename_call = vim.uv.fs_rename, nil
			h.stub(vim.uv, "fs_rename", function(from, to)
				rename_call = { from = from, to = to }
				eq(json_file.read(path), legacy, "the destination should remain readable until the atomic rename")
				return rename(from, to)
			end)
			assert(json_file.write(path, { replacement = "complete" }))
			assert(rename_call and rename_call.from ~= path, "atomic writes should rename a distinct temporary file")
			eq(rename_call.to, path)
			assert(rename_call.from:find(path .. ".tmp.", 1, true) == 1, rename_call.from)
			eq(json_file.read(path), { replacement = "complete" })
			local encoded = vim.json.decode(table.concat(vim.fn.readfile(path), "\n"))
			eq({ encoded.version, encoded.data }, { 1, { replacement = "complete" } })
			eq(vim.fn.glob(path .. ".tmp.*"), "", "successful atomic replacement should not leave a temporary file")

			h.write_file(corrupt, "{ definitely not json")
			eq(json_file.read(corrupt), {}, "corrupt JSON should be ignored")
			h.write_file(unreadable, "{}")
			local open = vim.uv.fs_open
			h.stub(vim.uv, "fs_open", function(candidate, ...)
				if candidate == unreadable then
					return nil, "simulated unreadable file"
				end
				return open(candidate, ...)
			end)
			eq(json_file.read(unreadable), {}, "an unreadable state file should be ignored")
		end),
		h.case("test_source_control_modal_escape_q_and_wipe_finish_once_and_restore_view", function()
			local modal, compat = require("lazyvcs.source_control.modal"), require("lazyvcs.compat")
			for _, close_modal in ipairs({
				function(_)
					h.feed("<Esc>")
				end,
				function(_)
					vim.cmd("q")
				end,
				function(bufnr)
					api.nvim_buf_delete(bufnr, { force = true })
				end,
			}) do
				vim.cmd.enew()
				api.nvim_buf_set_lines(0, 0, -1, false, { "first", "second", "third" })
				local previous_win = api.nvim_get_current_win()
				api.nvim_win_set_cursor(previous_win, { 2, 3 })
				local previous_cursor = api.nvim_win_get_cursor(previous_win)
				local bufnr = api.nvim_create_buf(false, true)
				api.nvim_buf_set_lines(bufnr, 0, -1, false, { "modal" })
				local winid = api.nvim_open_win(bufnr, true, {
					relative = "editor",
					row = 1,
					col = 1,
					width = 20,
					height = 1,
					style = "minimal",
				})
				local finished = {}
				local owner = modal.new({
					bufnr = bufnr,
					winid = winid,
					previous_win = previous_win,
					previous_cursor = previous_cursor,
					cancel_value = "cancel",
					on_finish = function(value)
						finished[#finished + 1] = value
					end,
				})
				compat.keymap_set("n", "<Esc>", function()
					owner:finish("cancel")
				end, { buffer = bufnr, nowait = true })
				close_modal(bufnr)
				wait_for(function()
					return #finished == 1
				end, "modal close path did not finish")
				-- Close events schedule their finish, so a callback queued now runs after them.
				h.await(function(done)
					vim.schedule(done)
				end, "modal close events did not settle")
				eq(finished, { "cancel" }, "overlapping close events must resolve the modal once")
				eq(api.nvim_get_current_win(), previous_win)
				eq(api.nvim_win_get_cursor(previous_win), previous_cursor)
			end
		end),
		h.case("test_core_compat_routes_neovim_011_and_012_apis", function()
			local compat = require("lazyvcs.compat")
			local fn, version, calls = vim.fn, 12, {}
			h.keep(vim, "fn", "keymap", "text", "diff")
			vim.fn = setmetatable({
				has = function(name)
					eq(name, "nvim-0.12")
					return version == 12 and 1 or 0
				end,
			}, { __index = fn })
			vim.keymap = {
				set = function(mode, lhs, rhs, opts)
					calls[#calls + 1] = { action = "set", mode = mode, lhs = lhs, rhs = rhs, opts = opts }
				end,
				del = function(mode, lhs, opts)
					calls[#calls + 1] = { action = "del", mode = mode, lhs = lhs, opts = opts }
				end,
			}
			vim.text = {
				diff = function(a, b, opts)
					return { api = "0.12", a = a, b = b, opts = opts }
				end,
			}
			---@diagnostic disable-next-line: duplicate-set-field
			vim.diff = function()
				error("the 0.12 diff branch should prefer vim.text.diff")
			end
			eq(compat.diff("a", "b", { result_type = "indices" }).api, "0.12")
			local original_opts = { buffer = 7, silent = true }
			compat.keymap_set("n", "x", function() end, original_opts)
			compat.keymap_del("n", "x", original_opts)
			eq({ calls[1].opts, calls[2].opts }, { { buf = 7, silent = true }, { buf = 7, silent = true } })
			eq(original_opts, { buffer = 7, silent = true }, "compat mapping options should be copied")

			version, vim.text = 11, nil
			---@diagnostic disable-next-line: duplicate-set-field
			vim.diff = function(a, b, opts)
				return { api = "0.11", a = a, b = b, opts = opts }
			end
			eq(compat.diff("c", "d", { result_type = "indices" }).api, "0.11")
			compat.keymap_set("n", "y", function() end, { buffer = 8 })
			compat.keymap_del("n", "y", { buffer = 8 })
			eq({ calls[3].opts, calls[4].opts }, { { buffer = 8 }, { buffer = 8 } })
		end),
		h.case("test_source_control_persist_owns_state_serialization_and_apply", function()
			local persist = require("lazyvcs.source_control.persist")
			local saved
			h.stub(persist, "save", function(root, value)
				saved = { root, value }
			end)
			h.stub(persist, "load", function(root)
				eq(root, "/workspace")
				return {
					visible_repos = { "/repo/a" },
					hidden_repos = { "/repo/b" },
					focused_repo = "/repo/a",
					show_clean = true,
					selection_mode = "multiple",
					changes_view_mode = "list",
					changes_sort = "status",
				}
			end)
			persist.save_state({
				path = "/workspace",
				lazyvcs_repo_visibility_overrides = { ["/repo/z"] = true, ["/repo/a"] = true, ["/repo/b"] = false },
				lazyvcs_focused_repo = "/repo/z",
				lazyvcs_show_clean = false,
				lazyvcs_selection_mode = "single",
				lazyvcs_changes_view_mode = "tree",
				lazyvcs_changes_sort = "path",
			})
			eq(saved, {
				"/workspace",
				{
					visible_repos = { "/repo/a", "/repo/z" },
					hidden_repos = { "/repo/b" },
					focused_repo = "/repo/z",
					show_clean = false,
					changes_view_mode = "tree",
					changes_sort = "path",
				},
			})
			local state = {}
			persist.apply_state(state, "/workspace")
			local applied = {}
			for _, key in ipairs({
				"repo_visibility",
				"repo_visibility_overrides",
				"focused_repo",
				"show_clean",
				"selection_mode",
				"changes_view_mode",
				"changes_sort",
			}) do
				applied[key] = state["lazyvcs_" .. key]
			end
			eq(applied, {
				repo_visibility = {},
				repo_visibility_overrides = { ["/repo/a"] = true, ["/repo/b"] = false },
				focused_repo = "/repo/a",
				show_clean = true,
				changes_view_mode = "list",
				changes_sort = "status",
			})
		end),
		h.case("test_source_control_confirm_popup_key_paths", function()
			local confirm = require("lazyvcs.source_control.confirm")
			vim.cmd.enew()
			api.nvim_buf_set_lines(0, 0, -1, false, { "source" })
			local previous_win = api.nvim_get_current_win()
			api.nvim_win_set_cursor(previous_win, { 1, 0 })
			for _, row in ipairs({
				{ "1", "confirm" },
				{ "<CR>", "confirm" },
				{ "2", "confirm_session" },
				{ "3", "cancel" },
				{ "j<CR>", "confirm_session" },
				{ "k<CR>", "cancel" },
				{ "q", "cancel" },
				{ "<Esc>", "cancel" },
			}) do
				local keys, expected, choice = row[1], row[2], nil
				local handle = confirm.open({ prompt = "Sync example?" }, function(result)
					choice = result
				end)
				eq(api.nvim_buf_get_lines(handle.bufnr, 0, -1, false), {
					"Sync example?",
					"",
					"1. Confirm",
					"2. Confirm and do not ask again this session",
					"3. Cancel",
				})
				h.feed(keys)
				wait_for(function()
					return choice ~= nil
				end, "confirmation popup did not resolve")
				eq(choice, expected, keys)
				eq(api.nvim_get_current_win(), previous_win)
				eq(api.nvim_win_get_cursor(previous_win), { 1, 0 })
			end
		end),
	})

	-- Each row is { current_start, current_count, base_start, base_count, lnum?, topline } in a
	-- 22-row window over 200 lines.
	for name, rows in pairs({
		test_compute_target_view_centered_hunk = { { 100, 3, 100, 3, 100, 91 } },
		test_compute_target_view_large_hunk = { { 100, 40, 100, 40, 100, 100 } },
		test_compute_target_view_start_and_end_clamping = { { 3, 2, 3, 2, nil, 1 }, { 198, 2, 198, 2, nil, 179 } },
		test_compute_target_view_for_deletion_hunk = { { 50, 0, 51, 1, 50, 40 } },
	}) do
		cases[#cases + 1] = h.case(name, function()
			for _, row in ipairs(rows) do
				local view = require("lazyvcs.diff").compute_target_view({
					current_start = row[1],
					current_count = row[2],
					base_start = row[3],
					base_count = row[4],
				}, 22, 200)
				if row[5] then
					eq(view.lnum, row[5])
				end
				eq(view.topline, row[6])
			end
		end)
	end

	-- Replaces vim.system with a child that never exits on its own. Returns the
	-- signals it received and a getter for the spawn options and exit callback.
	local function fake_system()
		local signals, spawned = {}, {}
		h.stub(vim, "system", function(_, opts, on_exit)
			spawned.opts, spawned.exit = opts, on_exit
			return {
				kill = function(_, signal)
					signals[#signals + 1] = signal
				end,
			}
		end)
		return signals, spawned
	end

	vim.list_extend(cases, {
		h.case("test_async_system_reports_missing_executable", function()
			local result, err = h.await(function(done)
				util.system_start({ "lazyvcs-definitely-missing-executable" }, {}, done)
			end, "missing async executable should report through callback", 2000)
			eq(result, nil)
			assert(err:match("lazyvcs%-definitely%-missing%-executable"), err)
		end),
		h.case("test_async_system_cancel_waits_for_real_process_exit", function()
			local signals, spawned = fake_system()
			local callback_count, callback_raw = 0, nil
			local handle = assert(util.system_start({ "fake-process" }, { kill_grace_ms = 100 }, function(_, _, raw)
				callback_count, callback_raw = callback_count + 1, raw
			end))
			assert(handle:kill(15))
			eq(signals, { 15 })
			eq(callback_count, 0, "logical cancellation must not masquerade as a process exit")
			spawned.exit({ code = 143, signal = 15, stdout = "", stderr = "" })
			wait_for(function()
				return callback_count == 1
			end, "system callback should run after the fake child exits")
			assert(callback_raw and callback_raw.cancelled)
			eq(callback_count, 1)
		end),
		h.case("test_async_system_owns_timeout_escalation_and_bounded_output", function()
			local signals, spawned = fake_system()
			local terminations, termination_err, termination_raw = 0, nil, nil
			local callback_count, callback_raw = 0, nil
			assert(util.system_start({ "fake-timeout" }, {
				timeout = 10,
				kill_grace_ms = 10,
				output_limit = 256,
				on_terminate = function(_, terminate_err, raw)
					terminations, termination_err, termination_raw = terminations + 1, terminate_err, raw
				end,
			}, function(_, _, raw)
				callback_count, callback_raw = callback_count + 1, raw
			end))
			local opts = spawned.opts
			-- The process owner keeps these options instead of passing them to vim.system.
			eq({ opts.timeout, opts.output_limit, opts.kill_grace_ms, opts.on_terminate }, {})
			assert(type(opts.stdout) == "function" and type(opts.stderr) == "function")
			opts.stdout(nil, string.rep("x", 400))
			opts.stderr(nil, string.rep("y", 400))
			wait_for(function()
				return terminations == 1
			end, "system timeout should report logical termination")
			assert(termination_err and termination_err:match("Timed out"), "logical timeout should report an error")
			assert(
				termination_raw and termination_raw.timed_out,
				"the logical timeout should be reported by the process owner"
			)
			eq(signals, { 15 })
			eq(callback_count, 0, "physical completion must wait for the child exit")
			wait_for(function()
				return vim.deep_equal(signals, { 15, 9 })
			end, "the process owner should escalate TERM to KILL")
			eq(callback_count, 0, "KILL delivery must not masquerade as physical completion")
			spawned.exit({ code = 137, signal = 9, stdout = "", stderr = "" })
			wait_for(function()
				return callback_count == 1
			end, "the timeout callback should run after physical exit")
			assert(callback_raw and callback_raw.timed_out)
			assert(#callback_raw.stdout <= 128, "bounded stdout should honor half the total output limit")
			assert(callback_raw.stdout:match("truncated"), callback_raw.stdout)
			eq(callback_count, 1)
		end),
		h.case("test_store_persists_values_across_reload", function()
			store._test_set_dir(ctx.store_dir)
			store.set("lazyvcs_test_flag", true)
			store.set("lazyvcs_test_name", "sample")
			eq({ store.get("lazyvcs_test_flag"), store.get("lazyvcs_test_name") }, { true, "sample" })
			eq(store.get("lazyvcs_test_missing", "fallback"), "fallback")
			-- Drop the in-memory cache and re-read from disk to prove the values were
			-- actually written, not just memoized.
			store._test_set_dir(ctx.store_dir)
			eq({ store.get("lazyvcs_test_flag"), store.get("lazyvcs_test_name") }, { true, "sample" })
			assert(vim.uv.fs_stat(store.path()), "state file should exist on disk")
			store.set("lazyvcs_test_flag", nil)
			store.set("lazyvcs_test_name", nil)
		end),
		h.case("test_blame_inline_toggle_persists_across_setup", function()
			store._test_set_dir(ctx.store_dir)
			store.set("blame_inline_enabled", true)
			require("lazyvcs").setup({})
			local blame = require("lazyvcs.blame")
			assert(blame._test_inline_enabled(), "persisted inline blame should be restored on setup")
			-- A non-inline mode must ignore the persisted flag.
			require("lazyvcs").setup({ blame = { mode = "off" } })
			assert(not blame._test_inline_enabled(), "non-inline blame mode should not restore the toggle")
			-- Reset shared state so later tests start with blame off.
			store.set("blame_inline_enabled", nil)
			require("lazyvcs").setup({})
			assert(not blame._test_inline_enabled(), "inline blame should be off once the flag is cleared")
		end),
		h.case("test_single_command_replaces_legacy_surface", function()
			require("lazyvcs").setup({})
			eq(vim.fn.exists(":LazyVCS"), 2)
			-- The 47-command surface (casing twins, svnsigns aliases, per-action
			-- commands) collapsed into one dispatcher.
			for _, gone in ipairs({
				":LazyVcsBlame",
				":LazyVCSBlame",
				":LazyVCSBlameSplit",
				":LazyVCSDiffOpen",
				":LazyVCSSourceControlToggle",
				":LazyVcsSourceControlToggle",
				":VcsLiveDiffOpen",
				":SvnBlame",
				":SvnFiles",
			}) do
				eq(vim.fn.exists(gone), 0)
			end
		end),
		h.case("test_command_completion_is_two_level", function()
			require("lazyvcs").setup({})
			local complete = require("lazyvcs.commands")._complete
			local top = complete("", "LazyVCS ")
			for _, name in ipairs({
				"blame",
				"conflicts",
				"diff",
				"files",
				"hunk",
				"preview",
				"profile",
				"revert",
				"sidebar",
				"signs",
			}) do
				assert(vim.tbl_contains(top, name), "missing top-level completion: " .. name)
			end
			eq(complete("bl", "LazyVCS bl"), { "blame" })
			eq(complete("co", "LazyVCS co"), { "compare", "conflicts" })
			local blame_verbs = complete("", "LazyVCS blame ")
			for _, verb in ipairs({ "clear", "log", "split", "toggle" }) do
				assert(vim.tbl_contains(blame_verbs, verb), "missing blame verb: " .. verb)
			end
			eq(complete("", "LazyVCS hunk "), { "next", "prev", "revert", "stage", "unstage" })
			eq(complete("", "LazyVCS conflicts "), { "choose", "files", "list", "next", "prev", "preview" })
			eq(complete("c", "LazyVCS conflicts list c"), { "complete" })
			-- Leaf subcommands take no verbs, and unknown ones yield nothing rather than erroring.
			eq(complete("", "LazyVCS files "), {})
			eq(complete("", "LazyVCS nope "), {})
		end),
		h.case("test_unknown_subcommand_reports_valid_options", function()
			require("lazyvcs").setup({})
			-- Stub util.notify rather than vim.notify: it is what the dispatcher calls.
			local messages = {}
			h.stub(util, "notify", function(msg)
				messages[#messages + 1] = tostring(msg)
			end)
			assert(
				pcall(vim.api.nvim_command, "LazyVCS definitely-not-a-subcommand"),
				"an unknown subcommand must not raise"
			)
			local joined = table.concat(messages, "\n")
			assert(joined:match("Unknown subcommand"), joined)
			assert(joined:match("blame"), "the error should list valid subcommands: " .. joined)
		end),
		h.case("test_setup_is_idempotent_and_respects_sign_toggle", function()
			for _, enabled in ipairs({ true, false, true }) do
				require("lazyvcs").setup({ signs = { enabled = enabled } })
				eq(vim.fn.exists(":LazyVCS"), 2)
			end
		end),
	})
	return cases
end
