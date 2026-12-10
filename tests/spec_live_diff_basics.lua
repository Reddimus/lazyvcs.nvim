-- Live diff layout, alignment, transfer between buffers, and plugin-owned splits.
return function(ctx)
	local h, wait_for, open_diff, timeout = ctx.helpers, ctx.wait_for, ctx.open_diff, ctx.async_timeout_ms
	local eq, api, diff_window_count = h.eq, vim.api, h.diff_window_count
	local state = require("lazyvcs.state")

	local function actions()
		return require("lazyvcs.actions")
	end

	-- Sets lazyvcs up for live diffs, builds make()'s fixture, and edits its `key` file.
	local function edit_fixture(make, key, opts)
		require("lazyvcs").setup(vim.tbl_extend("force", { debounce_ms = 10 }, opts or {}))
		local fixture = make()
		vim.cmd.edit(vim.fn.fnameescape(fixture[key or "file"]))
		return fixture
	end

	-- A Git repository with `name` committed as `base` and rewritten as `current`.
	local function edit_git_file(name, base, current)
		local root = h.tempdir()
		h.git_init(root)
		local file = root .. "/" .. name
		h.write_file(file, table.concat(base, "\n") .. "\n")
		h.exec({ "git", "add", name }, root)
		h.exec({ "git", "commit", "-m", "init" }, root)
		h.write_file(file, table.concat(current, "\n") .. "\n")
		vim.cmd.edit(vim.fn.fnameescape(file))
	end

	-- Adds or removes `flag` in 'diffopt' until the case ends.
	local function diffopt_flag(flag, enabled)
		local entries = vim.tbl_filter(function(entry)
			return entry ~= flag
		end, vim.split(vim.o.diffopt, ",", { plain = true }))
		if enabled then
			entries[#entries + 1] = flag
		end
		h.stub(vim.o, "diffopt", table.concat(entries, ","))
	end

	-- Restores `win`'s wrap options when the case ends, if it still exists.
	local function keep_wrap_options(win)
		local saved =
			{ wrap = vim.wo[win].wrap, linebreak = vim.wo[win].linebreak, breakindent = vim.wo[win].breakindent }
		h.defer(function()
			if api.nvim_win_is_valid(win) then
				for name, value in pairs(saved) do
					vim.wo[win][name] = value
				end
			end
		end)
	end

	local function diff_hl_id(winid, line)
		return api.nvim_win_call(winid, function()
			return vim.fn.diff_hlID(line, 1)
		end)
	end

	local function assert_window_options(session, expected_wrap)
		for _, winid in ipairs({ session.editable_win, session.base_win }) do
			local wo = vim.wo[winid]
			eq(
				{ wo.diff, wo.scrollbind, wo.wrap, wo.linebreak, wo.breakindent },
				{ true, true, expected_wrap, true, true }
			)
		end
	end

	local function assert_transfer_session_matches(session, base_lines, changed_line, unchanged_line)
		eq(api.nvim_buf_get_lines(session.base_bufnr, 0, -1, false), base_lines)
		eq(diff_window_count(), 2, "transferred session should leave exactly two diff windows")
		assert(vim.wo[session.editable_win].diff, "editable window should stay in diff mode after transfer")
		assert(vim.wo[session.base_win].diff, "base window should stay in diff mode after transfer")
		assert(diff_hl_id(session.editable_win, changed_line) ~= 0, "changed line should be highlighted")
		assert(diff_hl_id(session.base_win, changed_line) ~= 0, "base changed line should be highlighted")
		eq(diff_hl_id(session.editable_win, unchanged_line), 0, "unchanged editable line should not be highlighted")
		eq(diff_hl_id(session.base_win, unchanged_line), 0, "unchanged base line should not be highlighted")
	end

	-- Shows `path` in the editable window and returns the live session that follows it,
	-- checking its backend when one is given.
	local function transfer_to(path, backend, msg)
		vim.cmd.badd(vim.fn.fnameescape(path))
		vim.cmd.buffer(vim.fn.fnameescape(path))
		wait_for(function()
			local live = state.current()
			return live ~= nil and live.source_path == path
		end, msg, timeout)
		local live = assert(state.current())
		if backend then
			eq(live.backend, backend)
		end
		return live
	end

	-- Replaces Aerial with stubs until the case ends, reloading the modules that bind it.
	local function install_aerial_stubs()
		local refetch_calls = {}
		local util_stub = {
			detach_calls = 0,
			suspends = 0,
			resumes = 0,
			is_ignored_win = function(_)
				return false
			end,
		}
		h.defer(function()
			package.loaded["lazyvcs.integrations.aerial"] = nil
			package.loaded["lazyvcs.layout"] = nil
			package.loaded["lazyvcs.actions"] = nil
		end)
		h.stub(package.loaded, "aerial", {
			refetch_symbols = function(bufnr)
				refetch_calls[#refetch_calls + 1] = bufnr
			end,
		})
		h.stub(package.loaded, "aerial.util", util_stub)
		h.stub(package.loaded, "aerial.backends", {
			get_attached_backend = function()
				return "test"
			end,
			get_backend_by_name = function()
				return {
					detach = function()
						util_stub.detach_calls = util_stub.detach_calls + 1
					end,
				}
			end,
		})
		package.loaded["lazyvcs.integrations.aerial"] = nil
		package.loaded["lazyvcs.layout"] = nil
		package.loaded["lazyvcs.actions"] = nil
		local integration = require("lazyvcs.integrations.aerial")
		local suspend, resume = integration.suspend_win, integration.resume_win
		---@diagnostic disable-next-line: duplicate-set-field
		integration.suspend_win = function(win)
			util_stub.suspends = util_stub.suspends + 1
			return suspend(win)
		end
		---@diagnostic disable-next-line: duplicate-set-field
		integration.resume_win = function(win)
			util_stub.resumes = util_stub.resumes + 1
			return resume(win)
		end
		-- Close the views, including a transfer's replacement, while the stubbed
		-- modules are still loaded; the reset above runs after this.
		h.defer(function()
			for _, session in ipairs(state.list()) do
				pcall(require("lazyvcs.actions").close, session)
			end
		end)
		return refetch_calls, util_stub
	end

	local function check_wrap(followwrap)
		diffopt_flag("followwrap", followwrap)
		require("lazyvcs").setup({ debounce_ms = 10 })
		vim.cmd.enew()
		local editable_buf, editable_win = api.nvim_get_current_buf(), api.nvim_get_current_win()
		keep_wrap_options(editable_win)
		api.nvim_buf_set_name(editable_buf, vim.fs.normalize(vim.fn.tempname()) .. "/wrap-sample.txt")
		api.nvim_buf_set_lines(editable_buf, 0, -1, false, {
			"a long editable line that can wrap in a narrow live diff window",
			"two changed",
			"three",
		})
		vim.wo[editable_win].wrap, vim.wo[editable_win].linebreak, vim.wo[editable_win].breakindent = true, true, true
		local layout = require("lazyvcs.layout")
		local session = {
			editable_bufnr = editable_buf,
			editable_win = editable_win,
			backend = "git",
			root = vim.fs.normalize(vim.fn.tempname()),
			relpath = "wrap-sample.txt",
			base_label = "base",
			base_lines = { "a long base line that can wrap in a narrow live diff window", "two", "three" },
			opts = vim.deepcopy(require("lazyvcs.config").get()),
		}
		local closed = false
		h.defer(function()
			if not closed then
				pcall(layout.close, session)
			end
		end)
		layout.open(session)
		assert_window_options(session, followwrap)
		layout.close(session)
		closed = true
		local wo = vim.wo[editable_win]
		eq({ wo.wrap, wo.linebreak, wo.breakindent }, { true, true, true })
	end

	-- Pair long and short lines on opposite sides to expose accumulated wrapping offsets.
	local function open_wrapped_mismatch_session()
		local base, current = {}, {}
		for i = 1, 24 do
			base[i] = string.format("line %02d", i)
			current[i] = base[i]
		end
		base[11], current[11] = "AAAA " .. string.rep("alpha beta gamma delta ", 20), "AAAA short"
		base[12], current[12] = "BBBB short", "BBBB " .. string.rep("omega psi chi phi ", 20)
		edit_git_file("wrapped.txt", base, current)
		vim.wo.wrap, vim.wo.linebreak = true, true
		return open_diff()
	end

	---Screen row at which `lnum` is drawn, relative to the window's own first row.
	---`screenpos` and not `nvim_win_text_height`: the latter attributes virtual rows
	---to the line below them, which is exactly the padding being asserted here.
	local function pane_screen_row(winid, lnum)
		local pos = vim.fn.screenpos(winid, lnum, 1)
		assert(pos and type(pos.row) == "number" and pos.row > 0, "alignment sample is not visible: " .. lnum)
		return pos.row - 1 - api.nvim_win_get_position(winid)[1]
	end

	local function comparison_for_file(path, root)
		return {
			backend = "git",
			kind = "working",
			path = path,
			root = root,
			relpath = vim.fs.basename(path),
			editable_side = "right",
			left = { label = "BASE", lines = { "base" }, modifiable = false },
			right = { label = "WORKING", path = path, modifiable = true },
		}
	end

	local function readonly_comparison(root)
		return {
			backend = "git",
			kind = "commit",
			root = root,
			relpath = "sample.txt",
			left = { label = "LEFT", lines = { "left" }, modifiable = false },
			right = { label = "RIGHT", lines = { "right" }, modifiable = false },
		}
	end

	local function fake_git_load_result(path, root)
		return {
			name = "git",
			impl = require("lazyvcs.backends.git"),
			root = root,
			relpath = vim.fs.basename(path),
			tracked = true,
			base_label = "BASE",
			base_lines = { "base" },
		}
	end

	-- Closes the live diff on bufnr() when the case ends, if one is still open.
	local function close_live_at_end(bufnr)
		h.defer(function()
			local target = bufnr()
			if target and state.get(target) then
				pcall(actions().close, target)
			end
		end)
	end

	-- Writes `names` into a fresh directory and returns it with their paths.
	local function files(...)
		local root, paths = h.tempdir(), {}
		for _, name in ipairs({ ... }) do
			paths[#paths + 1] = vim.fs.joinpath(root, name)
			h.write_file(paths[#paths], name:gsub("%.txt$", "") .. "\n")
		end
		return root, unpack(paths)
	end

	-- Opens a scratch tab whose window starts in diff mode with `path`, closed when the
	-- case ends, and opens a comparison over it. Later loads are held in `pending`.
	local function transfer_from_diff_tab(root, path, pending)
		vim.cmd.tabnew()
		local tab = api.nvim_get_current_tabpage()
		h.defer(function()
			if api.nvim_tabpage_is_valid(tab) then
				pcall(api.nvim_set_current_tabpage, tab)
				pcall(vim.api.nvim_command, "tabclose!")
			end
		end)
		vim.cmd.edit(vim.fn.fnameescape(path))
		vim.cmd("diffthis")
		local session
		close_live_at_end(function()
			return session and session.editable_bufnr
		end)
		session = assert(actions().open_target(comparison_for_file(path, root)))
		assert(session.editable_had_diff, "the transfer fixture should capture a preexisting diff window")
		h.stub(require("lazyvcs.backends"), "load_async", function(target, on_done)
			pending.load = { path = target, on_done = on_done }
			return { kill = function() end }
		end)
		api.nvim_set_current_win(session.editable_win)
		return session
	end

	-- Shows `path` in the current window and waits until a load for it is held.
	local function show_pending(path, pending, msg)
		local previous = pending.load
		vim.cmd.badd(vim.fn.fnameescape(path))
		vim.cmd.buffer(vim.fn.fnameescape(path))
		wait_for(function()
			return pending.load ~= nil and pending.load ~= previous
		end, msg)
		return pending.load
	end

	-- A sidebar buffer in the only window, which comparisons open beside.
	local function sidebar_buffer()
		require("lazyvcs").setup({ signs = { enabled = false } })
		vim.cmd("silent! only")
		vim.cmd.enew()
		vim.bo.filetype = "lazyvcs-source-control"
		return api.nvim_get_current_buf()
	end

	-- Waits until the open session's panes are within one column of each other.
	local function wait_balanced(msg)
		wait_for(function()
			local live = state.current()
			return live
				and math.abs(api.nvim_win_get_width(live.editable_win) - api.nvim_win_get_width(live.base_win)) <= 1
		end, msg, timeout)
	end

	return {
		h.case("test_live_diff_places_base_window_on_the_left", function()
			edit_fixture(h.make_git_fixture)
			local session = open_diff()
			local base_col = api.nvim_win_get_position(session.base_win)[2]
			local editable_col = api.nvim_win_get_position(session.editable_win)[2]
			assert(
				base_col < editable_col,
				"base/OLD window should sit left of the editable/NEW window (old -> new, left -> right)"
			)
			actions().close()
		end),
		h.case("test_live_diff_scrollbinds_panes_and_restores_editable_window", function()
			require("lazyvcs").setup({ debounce_ms = 10 })
			vim.cmd.enew()
			local editable_buf, editable_win = api.nvim_get_current_buf(), api.nvim_get_current_win()
			api.nvim_buf_set_name(editable_buf, vim.fs.normalize(vim.fn.tempname()) .. "/scrollbind-sample.txt")
			api.nvim_buf_set_lines(editable_buf, 0, -1, false, { "one", "two changed", "three", "four", "five" })
			require("lazyvcs.util").set_win_option(editable_win, "scrollbind", false)
			local layout = require("lazyvcs.layout")
			local session = {
				editable_bufnr = editable_buf,
				editable_win = editable_win,
				backend = "git",
				root = vim.fs.normalize(vim.fn.tempname()),
				relpath = "scrollbind-sample.txt",
				base_label = "base",
				base_lines = { "one", "two", "three", "four", "five" },
				opts = vim.deepcopy(require("lazyvcs.config").get()),
			}
			layout.open(session)
			eq({ vim.wo[session.editable_win].scrollbind, vim.wo[session.base_win].scrollbind }, { true, true })
			layout.close(session)
			eq(vim.wo[editable_win].scrollbind, false)
		end),
		h.case("test_live_diff_followwrap_preserves_wrapping_and_restores_editable_window", function()
			check_wrap(true)
		end),
		h.case("test_live_diff_without_followwrap_uses_native_nowrap_and_restores_editable_window", function()
			check_wrap(false)
		end),
		h.case("test_live_diff_align_pairs_corresponding_text_into_units", function()
			local align = require("lazyvcs.align")
			local function only_side(units, side, other)
				for _, unit in ipairs(units) do
					if unit[side] and not unit[other] then
						return unit
					end
				end
			end
			local units = align.pair_units({}, 3, 3)
			eq(#units, 3, "identical buffers pair every line one to one")
			eq({ units[2].base[1], units[2].current[1] }, { 2, 2 })

			units = align.pair_units({ { base_start = 3, base_count = 1, current_start = 3, current_count = 1 } }, 5, 5)
			eq(#units, 5, "a changed line does not desynchronise the pairing after it")
			eq({ units[3].base[1], units[3].current[1] }, { 3, 3 }, "the changed line is its own unit")
			eq({ units[5].base[1], units[5].current[1] }, { 5, 5 }, "lines after the change realign")

			-- vim.diff "indices" form: count 0 means the range is empty and `start` is
			-- the line the change sits after, so the anchor is still unchanged text.
			units = align.pair_units({ { base_start = 2, base_count = 0, current_start = 3, current_count = 2 } }, 4, 6)
			local insertion =
				assert(only_side(units, "current", "base"), "a pure insertion yields a unit with no base side")
			eq(insertion.current[1], 3)
			units = align.pair_units({ { base_start = 3, base_count = 2, current_start = 2, current_count = 0 } }, 6, 4)
			local deletion =
				assert(only_side(units, "base", "current"), "a pure deletion yields a unit with no current side")
			eq(deletion.base[1], 3)
		end),
		h.case("test_live_diff_align_puts_wrapped_lines_on_the_same_screen_row", function()
			if #api.nvim_list_uis() == 0 then
				assert(
					require("ui_helpers").run_case(
						"live_diff",
						"test_live_diff_align_puts_wrapped_lines_on_the_same_screen_row"
					)
				)
				return
			end
			diffopt_flag("followwrap", true)
			require("lazyvcs").setup({ debounce_ms = 10, base_window = { align_wrapped = "auto" } })
			local session = open_wrapped_mismatch_session()
			close_live_at_end(function()
				return session and session.editable_bufnr
			end)
			eq(vim.wo[session.base_win].wrap, true, "followwrap should leave the base pane wrapped")
			eq(vim.wo[session.editable_win].wrap, true, "followwrap should leave the editable pane wrapped")
			eq(vim.wo[session.base_win].cursorbind, true, "cursor_sync defaults on")
			eq(
				vim.wo[session.base_win].smoothscroll,
				false,
				"smoothscroll must stay off while alignment owns the padding"
			)
			for _, win in ipairs({ session.base_win, session.editable_win }) do
				api.nvim_win_call(win, function()
					vim.cmd("normal! ggzRzt")
				end)
			end
			local align = require("lazyvcs.align")
			align.apply(session)
			vim.cmd("redraw")
			-- Lines 13..24 are identical on both sides, so after the mismatched
			-- pair above them they must face each other again.
			local positions = {}
			for _, lnum in ipairs({ 13, 16, 20 }) do
				local base_row = pane_screen_row(session.base_win, lnum)
				local edit_row = pane_screen_row(session.editable_win, lnum)
				positions[lnum] = { base_row, edit_row }
				eq(
					base_row,
					edit_row,
					string.format("line %d base=%s edit=%s", lnum, tostring(base_row), tostring(edit_row))
				)
			end
			-- A second pass must not stack more padding on top of the first.
			eq(align.apply(session), false, "an unchanged plan should not be re-applied")
			vim.cmd("redraw")
			for _, lnum in ipairs({ 13, 16, 20 }) do
				eq({
					pane_screen_row(session.base_win, lnum),
					pane_screen_row(session.editable_win, lnum),
				}, positions[lnum], "alignment should be idempotent")
			end
			local editable_bufnr = session.editable_bufnr
			actions().close()
			session = nil
			eq(
				#api.nvim_buf_get_extmarks(editable_bufnr, align.namespace(), 0, -1, {}),
				0,
				"closing the session should clear the alignment namespace"
			)
		end),
		h.case("test_live_diff_align_off_leaves_native_binding_in_charge", function()
			diffopt_flag("followwrap", true)
			require("lazyvcs").setup({ debounce_ms = 10 })
			local session = open_wrapped_mismatch_session()
			close_live_at_end(function()
				return session and session.editable_bufnr
			end)
			eq(require("lazyvcs.align").apply(session), false, "alignment must not run when it is switched off")
			eq(vim.wo[session.base_win].scrollbind, true, "the default keeps Neovim's own binding in charge")
			local editable_win = session.editable_win
			local had_wrap = vim.wo[editable_win].wrap
			actions().close()
			session = nil
			eq(vim.wo[editable_win].wrap, had_wrap, "window options should be restored on close")
		end),
		h.case("test_live_diff_sync_scroll_catches_unfocused_pane", function()
			require("lazyvcs").setup({ debounce_ms = 10 })
			local base, current = {}, {}
			for i = 1, 120 do
				base[i] = string.format("line %03d base", i)
				current[i] = string.format("line %03d current", i)
			end
			edit_git_file("scroll.txt", base, current)
			local session = open_diff()
			local source = actions()._test_scroll_event_source
			api.nvim_set_current_win(session.editable_win)
			api.nvim_win_call(session.base_win, function()
				vim.wo[session.base_win].scrollbind = false
				api.nvim_win_set_cursor(session.base_win, { 25, 0 })
				vim.fn.winrestview({ topline = 25, lnum = 25, col = 0, curswant = 0 })
				vim.wo[session.base_win].scrollbind = true
			end)
			local function toplines()
				return {
					api.nvim_win_call(session.editable_win, vim.fn.winsaveview).topline,
					api.nvim_win_call(session.base_win, vim.fn.winsaveview).topline,
				}
			end
			eq(toplines(), { 1, 25 }, "test setup should scroll only the unfocused pane")
			local base_key, editable_key = tostring(session.base_win), tostring(session.editable_win)
			-- Shaped like a real WinScrolled `v:event`: keyed by window-ID strings,
			-- plus the "all" aggregate Neovim always includes.
			eq(
				source(session, { all = { topline = 24 }, [base_key] = { topline = 24 } }),
				session.base_win,
				"only the unfocused pane moved, so it is the source"
			)
			eq(
				source(session, { all = { topline = 24 }, [editable_key] = { topline = 24 } }),
				session.editable_win,
				"only the focused pane moved, so it is the source"
			)
			-- Both panes moving used to return nil, on the assumption that native
			-- binding had already produced a correct result. That silently declined
			-- every genuine misalignment, so it now follows the focused pane.
			api.nvim_set_current_win(session.editable_win)
			eq(
				source(
					session,
					{ all = { topline = 24 }, [base_key] = { topline = 24 }, [editable_key] = { topline = 24 } }
				),
				session.editable_win,
				"both panes moved, so the focused pane wins"
			)
			-- An event naming neither pane belongs to some other window entirely.
			eq(
				source(session, { all = { topline = 3 }, ["9999"] = { topline = 3 } }),
				nil,
				"an unrelated window is not a source"
			)
			assert(require("lazyvcs.layout").sync_scroll(session, session.base_win))
			local lines = toplines()
			eq(lines[1], lines[2], "sync_scroll should catch the focused pane up")
			actions().close()
		end),
		h.case("test_live_diff_async_open_does_not_reclaim_navigated_window", function()
			require("lazyvcs").setup({ signs = { enabled = false } })
			vim.cmd("silent! only")
			local root, first, second = files("first.txt", "second.txt")
			vim.cmd.edit(vim.fn.fnameescape(first))
			local Task = require("lazyvcs.backends.task")
			local deferred
			local first_bufnr = api.nvim_get_current_buf()
			close_live_at_end(function()
				return first_bufnr
			end)
			h.stub(require("lazyvcs.backends"), "load_async", function(_, on_done)
				deferred = Task.new(on_done)
				return deferred
			end)
			local task = assert(actions().open({ silent = true }))
			assert(task ~= deferred and task:is_active(), "open should own its backend read")
			vim.cmd.edit(vim.fn.fnameescape(second))
			local second_bufnr = api.nvim_get_current_buf()
			deferred:finish(fake_git_load_result(first, root))
			assert(not task:is_active() and not deferred:is_active(), "obsolete open should cancel its read owner")
			eq(api.nvim_get_current_buf(), second_bufnr, "async completion must not restore the source buffer")
			eq(state.get(first_bufnr), nil, "navigation must prevent the stale diff session from opening")
			eq(diff_window_count(), 0)
		end),
		h.case("test_live_diff_cancelled_open_task_allows_future_open", function()
			require("lazyvcs").setup({ signs = { enabled = false } })
			vim.cmd("silent! only")
			local root, path = files("open-cancel.txt")
			vim.cmd.edit(vim.fn.fnameescape(path))
			local Task = require("lazyvcs.backends.task")
			local tasks, opened = {}, nil
			close_live_at_end(function()
				return opened and opened.editable_bufnr
			end)
			h.stub(require("lazyvcs.backends"), "load_async", function(_, on_done)
				tasks[#tasks + 1] = Task.new(on_done)
				return tasks[#tasks]
			end)
			local first_task = actions().open({ silent = true })
			assert(assert(first_task):kill(), "the first open task should be cancellable")
			local second_task = actions().open({
				silent = true,
				on_open = function(session)
					opened = session
				end,
			})
			assert(second_task ~= first_task, "a cancelled task must not remain cached as the pending open")
			eq(#tasks, 2, "a later open must start a fresh backend request")
			assert(assert(second_task):finish(fake_git_load_result(path, root)))
			assert(opened, "the replacement open should create a live diff session")
		end),
		h.case("test_live_diff_close_during_inflight_transfer_does_not_reopen", function()
			require("lazyvcs").setup({ signs = { enabled = false } })
			vim.cmd("silent! only")
			local root, first, second = files("transfer-first.txt", "transfer-second.txt")
			vim.cmd.edit(vim.fn.fnameescape(first))
			local pending
			local session = assert(actions().open_target(comparison_for_file(first, root)))
			close_live_at_end(function()
				return session.editable_bufnr
			end)
			h.stub(require("lazyvcs.backends"), "load_async", function(path, on_done)
				pending = { path = path, on_done = on_done, killed = false }
				function pending:kill()
					self.killed = true
					return true
				end
				return pending
			end)
			api.nvim_set_current_win(session.editable_win)
			vim.cmd.badd(vim.fn.fnameescape(second))
			vim.cmd.buffer(vim.fn.fnameescape(second))
			wait_for(function()
				return pending ~= nil
			end, "transfer should start a deferred backend request")
			local owner = state.peek_pending_transfer(session.editable_win).handle
			assert(owner ~= pending and owner:is_active(), "transfer should own its backend read")
			actions().close()
			assert(
				owner.cancelled and pending.killed,
				"closing the session must cancel its owner and in-flight transfer"
			)
			eq(state.get(session.editable_bufnr), nil)
			eq(state.peek_pending_transfer(session.editable_win), nil)
			eq(diff_window_count(), 0)
			pending.on_done(fake_git_load_result(second, root))
			eq(state.current(), nil, "a late transfer callback must not register a replacement session")
			eq(diff_window_count(), 0, "a late transfer callback must not resurrect the diff layout")
			eq(#api.nvim_tabpage_list_wins(0), 1)
		end),
		h.case("test_live_diff_close_restores_exact_buffer_mapping", function()
			require("lazyvcs").setup({ signs = { enabled = false } })
			vim.cmd("silent! only")
			vim.cmd.edit(vim.fn.fnameescape(h.make_git_fixture().file))
			local bufnr = api.nvim_get_current_buf()
			vim.keymap.set("n", "q", function()
				return "<CR>"
			end, {
				buffer = bufnr,
				expr = true,
				nowait = true,
				remap = true,
				replace_keycodes = false,
				script = true,
				silent = true,
			})
			local original = vim.fn.maparg("q", "n", false, true)
			actions().close(open_diff().editable_bufnr)
			local restored = vim.fn.maparg("q", "n", false, true)
			-- The round trip is the actual guarantee: whatever maparg() reported before
			-- must come back identical afterwards.
			eq(restored, original, "mapping round trip: " .. vim.inspect({ original = original, restored = restored }))
			-- Neovim 0.11 omits replace_keycodes from maparg() entirely while 0.12
			-- reports it, so pin the concrete values only where the running version
			-- exposes them.
			if original.replace_keycodes ~= nil then
				eq(restored.replace_keycodes, 0)
			end
			if original.script ~= nil then
				eq(restored.script, 1)
			end
		end),
		h.case("test_live_diff_failed_transfer_resets_preexisting_diff_state", function()
			require("lazyvcs").setup({ signs = { enabled = false } })
			local root, first, second = files("first.txt", "second.txt")
			local pending = {}
			local session = transfer_from_diff_tab(root, first, pending)
			local load = show_pending(second, pending, "failed transfer should start an async backend request")
			eq(load.path, second)
			load.on_done(nil, "not tracked")
			wait_for(function()
				return state.get(session.editable_bufnr) == nil
			end, "failed transfer should close the stale session", timeout)
			eq(diff_window_count(), 0, "failed transfer should clear captured diff state")
		end),
		h.case("test_live_diff_rapid_transfer_late_exit_resets_preexisting_diff_state", function()
			require("lazyvcs").setup({ signs = { enabled = false } })
			local root, first, second, third = files("first.txt", "second.txt", "third.txt")
			local pending = {}
			local session = transfer_from_diff_tab(root, first, pending)
			local stale = show_pending(second, pending, "rapid transfer should start an async backend request")
			local latest = show_pending(third, pending, "latest target should start another load")
			stale.on_done(fake_git_load_result(second, root))
			assert(state.get(session.editable_bufnr) == session, "stale result must not retire current owner")
			latest.on_done(fake_git_load_result(third, root))
			wait_for(function()
				local live = state.current()
				return live and live.source_path == third
			end, "latest target should win", timeout)
			eq(state.current().base_win, session.base_win, "transfer should reuse base pane")
			eq(diff_window_count(), 2, "latest target should preserve diff binding")
			actions().close()
		end),
		h.case("test_source_control_comparison_closes_plugin_created_editor_split", function()
			local sidebar_buf = sidebar_buffer()
			local session = assert(actions().open_target(readonly_comparison(vim.fn.getcwd())))
			assert(session.owned_editor_win, "comparison should record the editor split it created")
			eq(#api.nvim_tabpage_list_wins(0), 3, "comparison should own an editor split plus its base split")
			actions().close(session.editable_bufnr)
			eq(#api.nvim_tabpage_list_wins(0), 1, "closing comparison should close both plugin-owned splits")
			eq(api.nvim_get_current_buf(), sidebar_buf)
		end),
		h.case("test_source_control_comparison_failure_closes_plugin_created_editor_split", function()
			local sidebar_buf = sidebar_buffer()
			h.stub(require("lazyvcs.layout"), "open", function()
				error("forced comparison layout failure")
			end)
			local ok, result = pcall(actions().open_target, readonly_comparison(vim.fn.getcwd()))
			assert(ok, tostring(result))
			eq(result, nil)
			eq(#api.nvim_tabpage_list_wins(0), 1, "failed comparison should close its plugin-owned editor split")
			eq(api.nvim_get_current_buf(), sidebar_buf)
		end),
		h.case("test_source_control_comparison_bufread_error_closes_plugin_created_editor_split", function()
			local sidebar_buf = sidebar_buffer()
			local root, path = files("bufread-error.txt")
			local group = api.nvim_create_augroup("lazyvcs_test_comparison_bufread_error", { clear = true })
			h.defer(function()
				pcall(api.nvim_del_augroup_by_id, group)
			end)
			api.nvim_create_autocmd("BufReadPost", {
				group = group,
				callback = function(args)
					if vim.fs.normalize(api.nvim_buf_get_name(args.buf)) == path then
						error("forced comparison BufReadPost failure")
					end
				end,
			})
			local ok, result = pcall(actions().open_target, comparison_for_file(path, root))
			assert(ok, tostring(result))
			eq(result, nil)
			eq(#api.nvim_tabpage_list_wins(0), 1, "BufReadPost failure must close the plugin-created editor split")
			eq(api.nvim_get_current_buf(), sidebar_buf)
		end),
		h.case("test_aerial_integration_suspends_window_and_restores_buffer_state", function()
			local refetch_calls, util_stub = install_aerial_stubs()
			local aerial = require("lazyvcs.integrations.aerial")
			local current_buf = api.nvim_get_current_buf()
			local buf = api.nvim_create_buf(false, true)
			api.nvim_buf_set_var(buf, "aerial_backends", { "treesitter", "lsp" })
			local saved = aerial.disable_buffer(buf)
			eq(api.nvim_buf_get_var(buf, "aerial_backends"), {})
			aerial.restore_buffer(saved)
			eq(api.nvim_buf_get_var(buf, "aerial_backends"), { "treesitter", "lsp" })
			local winid = api.nvim_get_current_win()
			aerial.suspend_win(winid)
			local ignored, message = util_stub.is_ignored_win(winid)
			eq(ignored, true)
			assert(
				type(message) == "string" and message:match("lazyvcs suspended Aerial"),
				"suspended windows should report lazyvcs ignore reason"
			)
			aerial.resume_win(winid)
			eq(select(1, util_stub.is_ignored_win(winid)), false)
			aerial.refetch_buffer(current_buf)
			wait_for(function()
				return #refetch_calls == 1
			end, "Aerial refetch did not run", timeout)
			eq(refetch_calls[1], current_buf)
		end),
		h.case("test_git_integration", function()
			edit_fixture(h.make_git_fixture, nil, { source_control = { confirm_mutations = false } })
			local session = open_diff()
			eq(session.backend, "git")
			assert(vim.wo[session.editable_win].diff, "editable window should be in diff mode")
			assert(vim.wo[session.base_win].diff, "base window should be in diff mode")
			api.nvim_set_current_win(session.editable_win)
			api.nvim_win_set_cursor(session.editable_win, { 2, 0 })
			actions().revert_hunk()
			wait_for(function()
				return vim.deep_equal(api.nvim_buf_get_lines(session.editable_bufnr, 0, -1, false), session.base_lines)
			end, "hunk revert did not restore the base lines", timeout)
			actions().close()
			assert(state.get(session.editable_bufnr) == nil, "session should be cleared after close")
		end),
		h.case("test_git_reopen_tolerates_stale_base_buffer_name", function()
			edit_fixture(h.make_git_fixture)
			local base_name = api.nvim_buf_get_name(open_diff().base_bufnr)
			actions().close()
			local stale = api.nvim_create_buf(false, true)
			api.nvim_buf_set_name(stale, base_name)
			local reopened = open_diff()
			eq(api.nvim_buf_get_lines(reopened.base_bufnr, 0, -1, false), reopened.base_lines)
			assert(diff_window_count() == 2, "reopened session should restore a two-window diff")
			assert(
				not require("lazyvcs.util").buf_is_valid(stale),
				"stale hidden base buffer should be replaced before reopening"
			)
			actions().close()
		end),
		h.case("test_git_sessions_with_same_relpath_in_different_repos_do_not_collide", function()
			edit_fixture(h.make_git_fixture)
			local first_session = open_diff()
			local first_tab = api.nvim_get_current_tabpage()
			vim.cmd.tabnew()
			vim.cmd.edit(vim.fn.fnameescape(h.make_git_fixture().file))
			local second_session = open_diff()
			assert(first_session.base_bufnr ~= second_session.base_bufnr, "sessions should not share base buffers")
			assert(
				api.nvim_buf_get_name(first_session.base_bufnr) ~= api.nvim_buf_get_name(second_session.base_bufnr),
				"repo-aware base buffer names should differ across repos"
			)
			actions().close()
			vim.cmd.tabclose()
			api.nvim_set_current_tabpage(first_tab)
			actions().close(first_session.editable_bufnr)
		end),
		h.case("test_git_buffer_transfer_reopens_session", function()
			diffopt_flag("followwrap", true)
			local fixture = edit_fixture(h.make_git_transfer_fixture, "file1")
			local editable_win = api.nvim_get_current_win()
			keep_wrap_options(editable_win)
			vim.wo[editable_win].wrap, vim.wo[editable_win].linebreak, vim.wo[editable_win].breakindent =
				true, true, true
			h.defer(function()
				if state.current() then
					pcall(actions().close, state.current().editable_bufnr)
				end
			end)
			local first_session = open_diff()
			assert_window_options(first_session, true)
			local second_session =
				transfer_to(fixture.file2, "git", "live diff should transfer to the second Git buffer")
			assert(second_session.editable_bufnr ~= first_session.editable_bufnr, "should reopen on the new buffer")
			assert_transfer_session_matches(second_session, fixture.base2, 4, 2)
			assert_window_options(second_session, true)
			local third_session =
				transfer_to(fixture.file1, "git", "live diff should transfer back to the first Git buffer")
			assert_transfer_session_matches(third_session, fixture.base1, 2, 4)
			assert_window_options(third_session, true)
			actions().close()
		end),
		h.case("test_git_buffer_transfer_refetches_aerial_after_reopen", function()
			local refetch_calls, util_stub = install_aerial_stubs()
			local fixture = edit_fixture(h.make_git_transfer_fixture, "file1")
			local first_session = open_diff()
			eq(select(1, util_stub.is_ignored_win(first_session.editable_win)), false)
			local function counts()
				return { util_stub.detach_calls, util_stub.suspends, util_stub.resumes }
			end
			local before = counts()
			api.nvim_set_current_win(first_session.base_win)
			api.nvim_set_current_win(first_session.editable_win)
			eq(counts(), before, "focus must not detach, suspend, or resume Aerial")
			vim.cmd.badd(vim.fn.fnameescape(fixture.file2))
			vim.cmd.buffer(vim.fn.fnameescape(fixture.file2))
			wait_for(function()
				local live = state.current()
				return live ~= nil and live.source_path == fixture.file2 and #refetch_calls > 0
			end, "transfer did not refetch Aerial symbols", timeout)
			local second_session = assert(state.current())
			eq(
				counts(),
				{ before[1] + 1, before[2] + 1, before[3] + 1 },
				"transfer must detach, suspend, and resume Aerial once"
			)
			eq(refetch_calls[#refetch_calls], second_session.editable_bufnr)
			eq(select(1, util_stub.is_ignored_win(second_session.editable_win)), false)
			assert(diff_window_count() == 2, "transfer with Aerial stub should preserve the two-window diff layout")
			actions().close()
		end),
		h.case("test_git_rebalance_restores_configured_width", function()
			edit_fixture(h.make_git_fixture)
			local session = open_diff()
			pcall(require("lazyvcs.compat").win_set_width, session.base_win, 20)
			actions().rebalance(session.base_bufnr)
			local live = assert(state.current())
			local editable_width, base_width =
				api.nvim_win_get_width(live.editable_win), api.nvim_win_get_width(live.base_win)
			assert(math.abs(editable_width - base_width) <= 1, "rebalance should restore the configured width")
			actions().close()
		end),
		h.case("test_git_win_resized_rebalances_active_diff_pair", function()
			edit_fixture(h.make_git_fixture)
			local session = open_diff()
			pcall(require("lazyvcs.compat").win_set_width, session.base_win, 20)
			api.nvim_exec_autocmds("WinResized", {})
			wait_balanced("WinResized should restore the configured width")
			actions().close()
		end),
		h.case("test_git_base_window_leader_q_closes_session", function()
			h.stub(vim.g, "mapleader", " ")
			edit_fixture(h.make_git_fixture)
			local session = open_diff()
			local function count_close_maps(bufnr)
				return #vim.tbl_filter(function(map)
					return map.desc == "lazyvcs close diff view"
				end, api.nvim_buf_get_keymap(bufnr, "n"))
			end
			eq(count_close_maps(session.editable_bufnr), 1)
			eq(count_close_maps(session.base_bufnr), 2)
			api.nvim_set_current_win(session.base_win)
			h.feed("<leader>q")
			wait_for(function()
				return state.get(session.base_bufnr) == nil
			end, "<leader>q did not close the session", timeout)
		end),
		h.case("test_markdown_transfer_sets_editor_guards_and_reopens_cleanly", function()
			local fixture = edit_fixture(h.make_git_markdown_transfer_fixture, "file1")
			eq(open_diff().source_path, fixture.file1)
			local markdown_session = transfer_to(fixture.file2, nil, "live diff should transfer to the Markdown buffer")
			eq(vim.b[markdown_session.editable_bufnr].snacks_scope, false)
			eq(vim.b[markdown_session.editable_bufnr].snacks_indent, false)
			assert(diff_window_count() == 2, "markdown transfer should keep a two-window diff layout")
			transfer_to(fixture.file1, nil, "live diff should transfer back to the Lua buffer")
			assert(diff_window_count() == 2, "switching back from markdown should keep the diff layout stable")
			actions().close()
		end),
		h.case("test_svn_integration", function()
			edit_fixture(
				h.make_svn_fixture,
				nil,
				{ use_gitsigns = false, source_control = { confirm_mutations = false } }
			)
			local session = open_diff()
			eq(session.backend, "svn")
			api.nvim_set_current_win(session.editable_win)
			api.nvim_win_set_cursor(session.editable_win, { 2, 0 })
			actions().revert_hunk()
			wait_for(function()
				return vim.deep_equal(api.nvim_buf_get_lines(session.editable_bufnr, 0, -1, false), session.base_lines)
			end, "hunk revert did not restore the base lines", timeout)
			actions().close()
		end),
		h.case("test_svn_buffer_transfer_reopens_session", function()
			local fixture = edit_fixture(h.make_svn_transfer_fixture, "file1", { use_gitsigns = false })
			local first_session = open_diff()
			local second_session =
				transfer_to(fixture.file2, "svn", "live diff should transfer to the second SVN buffer")
			assert(second_session.editable_bufnr ~= first_session.editable_bufnr, "should reopen on the new buffer")
			assert_transfer_session_matches(second_session, fixture.base2, 4, 2)
			local third_session =
				transfer_to(fixture.file1, "svn", "live diff should transfer back to the first SVN buffer")
			assert_transfer_session_matches(third_session, fixture.base1, 2, 4)
			actions().close()
		end),
		h.case("test_svn_buffer_transfer_handles_added_and_untracked_files", function()
			local fixture = edit_fixture(h.make_svn_transfer_fixture, "file1", { use_gitsigns = false })
			local first_session = open_diff()
			local added_session = transfer_to(fixture.added, "svn", "live diff should transfer to the added SVN file")
			eq({ added_session.base_label, added_session.base_lines }, { "EMPTY", {} })
			eq(diff_window_count(), 2, "SVN added file transfer should keep the live diff layout")
			local tracked_session =
				transfer_to(fixture.file2, "svn", "live diff should transfer to the tracked SVN file")
			assert_transfer_session_matches(tracked_session, fixture.base2, 4, 2)
			vim.cmd.badd(vim.fn.fnameescape(fixture.untracked))
			vim.cmd.buffer(vim.fn.fnameescape(fixture.untracked))
			wait_for(function()
				return state.get(first_session.editable_bufnr) == nil
					and state.get(added_session.editable_bufnr) == nil
					and state.get(tracked_session.editable_bufnr) == nil
					and diff_window_count() == 0
			end, "SVN untracked transfer should close every session and clear tab diff state", timeout)
			assert(state.current() and state.current().paused, "SVN untracked transfer should pause the view")
			eq(#api.nvim_tabpage_list_wins(0), 2, "SVN untracked transfer should retain a paused base split")
		end),
		h.case("test_transfer_to_unsupported_buffer_closes_session", function()
			edit_fixture(h.make_git_transfer_fixture, "file1")
			local first_session = open_diff()
			vim.cmd.enew()
			wait_for(function()
				return state.get(first_session.editable_bufnr) == nil and diff_window_count() == 0
			end, "unsupported buffer transfer should close the old session and clear tab diff state", timeout)
			eq(#api.nvim_tabpage_list_wins(0), 1, "base window should close on unsupported buffer transfer")
		end),
	}
end
