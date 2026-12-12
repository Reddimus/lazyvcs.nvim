-- Inline and split blame, and the sign column, on real Git and SVN fixtures.
return function(ctx)
	local h, wait_for, timeout = ctx.helpers, ctx.wait_for, ctx.async_timeout_ms
	local eq, api = h.eq, vim.api
	local signs = require("lazyvcs.signs")

	local function inline_state()
		return require("lazyvcs.blame")._test_inline_state()
	end

	local function inline_marks(bufnr, details)
		return api.nvim_buf_get_extmarks(bufnr, inline_state().namespace, 0, -1, { details = details })
	end

	local function inline_text(bufnr)
		local mark = inline_marks(bufnr, true)[1]
		return mark and mark[4].virt_text and mark[4].virt_text[1][1] or nil
	end

	local function sign_marks()
		return api.nvim_buf_get_extmarks(0, signs._test_state().namespace, 0, -1, { details = true })
	end

	-- Refreshes signs for the current buffer and returns what the refresh reported.
	local function refresh_signs()
		-- `svn cat -r BASE` is slower than its Git counterpart, so use the long timeout.
		return h.await(function(done)
			signs.refresh(0, true, done)
		end, "async signs refresh did not finish", timeout)
	end

	-- Opens the fixture with inline blame on `line` through `entry` (lazyvcs or lazyvcs.blame),
	-- waits for its single annotation, clears it, and returns the source window.
	local function check_inline_blame(fixture, line, entry, msg)
		vim.cmd.edit(vim.fn.fnameescape(fixture.file))
		local source_win, source_buf = api.nvim_get_current_win(), api.nvim_get_current_buf()
		api.nvim_win_set_cursor(source_win, { line, 0 })
		assert(entry.blame())
		wait_for(function()
			local found = inline_marks(source_buf, true)
			return #found == 1 and found[1][4].virt_text and found[1][4].virt_text[1][2] == "LazyVcsBlame"
		end, msg, 5000)
		eq(api.nvim_get_current_win(), source_win)
		eq(api.nvim_win_get_cursor(source_win), { line, 0 })
		entry.blame_clear()
		eq(#inline_marks(source_buf), 0)
	end

	-- Opens the SVN fixture with blame_lines_async replaced by `fake` and starts inline blame.
	local function svn_inline_blame(opts, fake, line)
		require("lazyvcs").setup({ blame = vim.tbl_extend("force", { persist = false, delay_ms = 0 }, opts) })
		h.stub(require("lazyvcs.backends.svn"), "blame_lines_async", fake)
		local fixture = h.make_svn_fixture()
		vim.cmd.edit(vim.fn.fnameescape(fixture.file))
		if line then
			api.nvim_win_set_cursor(0, { line, 0 })
		end
		local source_buf, source_win = api.nvim_get_current_buf(), api.nvim_get_current_win()
		assert(require("lazyvcs.blame").blame())
		h.defer(require("lazyvcs.blame").blame_clear)
		return source_buf, source_win
	end

	local function wait_inline_text(bufnr, text, msg)
		wait_for(function()
			return inline_text(bufnr) == text
		end, msg, timeout)
	end

	-- A blame request that hands its callback to `held` and never finishes on its own.
	local function held_blame(held)
		return function(_, on_done)
			held.callback = on_done
			return { kill = function() end }
		end
	end

	return {
		h.case("test_git_blame_inline_virtual_text", function()
			require("lazyvcs").setup({
				blame = { persist = false, delay_ms = 0, format = "{author} {revision}", max_width = 40 },
			})
			check_inline_blame(
				h.make_git_fixture(),
				1,
				require("lazyvcs"),
				"git inline blame virtual text should render"
			)
		end),
		h.case("test_svn_blame_inline_virtual_text", function()
			require("lazyvcs").setup({
				blame = { persist = false, delay_ms = 0, format = "{author} r{revision}", max_width = 40 },
				signs = { debounce_ms = 10 },
			})
			local blame = require("lazyvcs.blame")
			check_inline_blame(h.make_svn_fixture(), 2, blame, "inline blame virtual text should render")
		end),
		h.case("test_svn_blame_inline_delays_loading_indicator", function()
			local held = {}
			local source_buf = svn_inline_blame({ loading_delay_ms = 1000 }, held_blame(held))
			wait_for(function()
				local view = inline_state().views[source_buf]
				return view and view.loading and held.callback
			end, "inline blame should start loading", timeout)
			eq(inline_text(source_buf), nil, "inline blame should stay quiet before loading delay")
			held.callback({ "     7 alice        2026-04-01 12:34:56 +0000 (Wed, 01 Apr 2026) line one" })
			wait_for(function()
				return inline_text(source_buf) ~= nil
			end, "inline blame result should render", timeout)
		end),
		h.case("test_svn_blame_inline_loading_indicator_and_uncommitted_line", function()
			local held = {}
			local source_buf = svn_inline_blame({
				loading_delay_ms = 10,
				loading_text = "Blame loading...",
				uncommitted_text = "Uncommitted line",
				format = "{author} r{revision}",
				max_width = 40,
			}, held_blame(held), 2)
			wait_inline_text(
				source_buf,
				"  Blame loading...",
				"inline blame loading indicator should render after delay"
			)
			held.callback({
				"     7 alice        2026-04-01 12:34:56 +0000 (Wed, 01 Apr 2026) line one",
				"      -          -                                            -     local line",
			})
			wait_inline_text(
				source_buf,
				"  Uncommitted line",
				"inline blame should render a friendly uncommitted label"
			)
		end),
		h.case("test_svn_blame_inline_loading_indicator_follows_cursor", function()
			local source_buf, source_win =
				svn_inline_blame({ loading_delay_ms = 10, loading_text = "Blame loading..." }, held_blame({}), 1)
			wait_inline_text(
				source_buf,
				"  Blame loading...",
				"inline blame loading indicator should render after delay"
			)
			api.nvim_win_set_cursor(source_win, { 3, 0 })
			api.nvim_exec_autocmds("CursorMoved", { buffer = source_buf })
			local marks = inline_marks(source_buf)
			eq(#marks, 1)
			eq(marks[1][2] + 1, 3, "loading inline blame should follow the cursor immediately once visible")
		end),
		h.case("test_svn_blame_inline_failure_does_not_retry_on_cursor_move", function()
			local calls = 0
			h.stub(require("lazyvcs.util"), "notify", function() end)
			local source_buf, source_win = svn_inline_blame({}, function(_, on_done)
				calls = calls + 1
				vim.schedule(function()
					on_done(nil, "simulated blame failure")
				end)
				return { kill = function() end }
			end)
			wait_for(function()
				local view = inline_state().views[source_buf]
				return view and view.error
			end, "inline blame failure should be recorded", timeout)
			eq(calls, 1)
			for line = 1, 3 do
				api.nvim_win_set_cursor(source_win, { line, 0 })
				api.nvim_exec_autocmds("CursorMoved", { buffer = source_buf })
			end
			-- Watch long enough for a wrongly scheduled refetch to start.
			local refetched = vim.wait(50, function()
				return calls > 1
			end, 5)
			assert(
				not refetched and calls == 1,
				"failed inline blame should not refetch until the buffer is invalidated"
			)
		end),
		h.case("test_svn_blame_split_is_fixed_width_and_muted", function()
			require("lazyvcs").setup({
				blame = {
					mode = "split",
					uncommitted_text = "Uncommitted line",
					split_min_width = 20,
					split_max_width = 24,
				},
			})
			local fixture = h.make_svn_fixture()
			vim.cmd.edit(vim.fn.fnameescape(fixture.file))
			local source_win, source_buf = api.nvim_get_current_win(), api.nvim_get_current_buf()
			local util, blame = require("lazyvcs.util"), require("lazyvcs.blame")
			util.set_win_option(source_win, "scrollbind", false)
			util.set_win_option(source_win, "cursorbind", false)
			local local_statuscolumn = vim.wo[source_win].statuscolumn
			h.defer(function()
				if api.nvim_win_is_valid(source_win) then
					vim.wo[source_win].statuscolumn = local_statuscolumn
				end
			end)
			h.stub(vim.o, "statuscolumn", "%l ")
			blame.blame_split()
			wait_for(function()
				local view = blame._test_blame_views()[source_buf]
				return view and not view.loading and api.nvim_win_is_valid(view.winid)
			end, "split blame should open", 5000)
			local view = blame._test_blame_views()[source_buf]
			local wo = vim.wo[view.winid]
			eq(api.nvim_get_current_win(), source_win)
			assert(wo.winfixwidth, "split blame should use fixed width")
			assert(api.nvim_win_get_width(view.winid) <= 24, "split blame should respect max width")
			assert(wo.winhighlight:match("LazyVcsBlame"), "split blame should use muted highlights")
			eq(
				{ wo.number, wo.relativenumber, wo.signcolumn, wo.foldcolumn, wo.wrap, wo.list, wo.spell },
				{ false, false, "no", "0", false, false, false }
			)
			eq({ wo.scrollbind, wo.cursorbind, wo.statuscolumn }, { true, true, "" })
			eq({ vim.wo[source_win].scrollbind, vim.wo[source_win].cursorbind }, { true, true })
			eq(vim.wo[source_win].statuscolumn, "%l ")
			local blame_lines = api.nvim_buf_get_lines(view.bufnr, 0, -1, false)
			assert(vim.tbl_contains(blame_lines, "Uncommitted line"), "split blame should label uncommitted rows")
			blame.blame_split()
			eq({ vim.wo[source_win].scrollbind, vim.wo[source_win].cursorbind }, { false, false })
		end),
		h.case("test_blame_inline_follows_cursor_without_waiting", function()
			-- persist = false keeps this responsiveness test from touching the toggle store.
			require("lazyvcs").setup({ blame = { persist = false, delay_ms = 0, format = "{author} r{revision}" } })
			local fixture = h.make_svn_fixture()
			vim.cmd.edit(vim.fn.fnameescape(fixture.file))
			local source_buf, source_win = api.nvim_get_current_buf(), api.nvim_get_current_win()
			api.nvim_win_set_cursor(source_win, { 1, 0 })
			local blame = require("lazyvcs.blame")
			assert(blame.blame())
			-- Wait once for the initial async `svn blame` fetch to populate the cache.
			wait_for(function()
				local view = inline_state().views[source_buf]
				return view and view.entries ~= nil
			end, "inline blame data should load", 5000)
			local function mark_lines()
				return vim.tbl_map(function(mark)
					return mark[2] + 1
				end, inline_marks(source_buf))
			end
			-- With data cached the overlay must follow on this very tick, so assert
			-- immediately without any vim.wait.
			api.nvim_win_set_cursor(source_win, { 3, 0 })
			api.nvim_exec_autocmds("CursorMoved", { buffer = source_buf })
			eq(mark_lines(), { 3 }, "cached inline blame should follow the cursor immediately")
			blame.blame_clear()
			eq(#mark_lines(), 0)
		end),
		h.case("test_svn_signs_render_and_revert_without_live_diff", function()
			require("lazyvcs").setup({
				debounce_ms = 10,
				source_control = { confirm_mutations = false },
				signs = { debounce_ms = 10 },
			})
			vim.cmd.edit(vim.fn.fnameescape(h.make_svn_fixture().file))
			local actions = require("lazyvcs.actions")
			eq(#assert(refresh_signs()).hunks, 1)
			assert(#sign_marks() > 0, "SVN signs should render extmarks")
			api.nvim_win_set_cursor(0, { 1, 0 })
			actions.next_hunk()
			eq(api.nvim_win_get_cursor(0)[1], 2)
			actions.revert_hunk()
			wait_for(function()
				return vim.deep_equal(api.nvim_buf_get_lines(0, 0, -1, false), { "one", "two", "three" })
			end, "SVN hunk should restore after eligibility validation", timeout)
		end),
		h.case("test_svn_signs_preview_diff_window", function()
			require("lazyvcs").setup({ signs = { debounce_ms = 10 } })
			vim.cmd.edit(vim.fn.fnameescape(h.make_svn_fixture().file))
			local source_buf = api.nvim_get_current_buf()
			eq(signs.preview_diff(), true)
			wait_for(function()
				local current = api.nvim_get_current_buf()
				return current ~= source_buf and vim.bo[current].filetype == "diff"
			end, "SVN signs preview should open after signs finish loading", timeout)
			vim.cmd.close()
			eq(require("lazyvcs").preview_diff(), true)
			assert(vim.bo.filetype == "diff", "cached preview should open synchronously")
			h.feed("<Esc>")
			eq(api.nvim_get_current_buf(), source_buf)
		end),
		h.case("test_svn_added_file_signs_and_live_diff", function()
			require("lazyvcs").setup({ debounce_ms = 10, use_gitsigns = false, signs = { debounce_ms = 10 } })
			vim.cmd.edit(vim.fn.fnameescape(h.make_svn_added_fixture().file))
			local state = assert(refresh_signs())
			eq({ state.base_label, state.base_lines, #state.hunks }, { "EMPTY", {}, 1 })
			eq({ state.hunks[1].base_count, state.hunks[1].current_count }, { 0, 2 })
			eq(#sign_marks(), 2, "SVN added files should render every line as an added hunk")
			local session = ctx.open_diff()
			eq({ session.backend, session.base_label, session.base_lines, #session.hunks }, { "svn", "EMPTY", {}, 1 })
			require("lazyvcs.actions").close()
		end),
		h.case("test_svn_signs_ignore_untracked_files", function()
			require("lazyvcs").setup({ debounce_ms = 10, use_gitsigns = false, signs = { debounce_ms = 10 } })
			vim.cmd.edit(vim.fn.fnameescape(h.make_svn_transfer_fixture().untracked))
			local state, err = refresh_signs()
			eq(state, nil)
			-- Untracked eligibility is decided during backend loading. Assert that no state or signs
			-- survive.
			if err ~= nil then
				assert(
					err:match("not found") or err:match("not tracked") or err:match("E200009"),
					"unexpected error for an untracked SVN file: " .. tostring(err)
				)
			end
			eq(#sign_marks(), 0, "SVN untracked files should not render signs or load a base")
		end),
	}
end
