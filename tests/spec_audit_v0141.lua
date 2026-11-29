return function(ctx)
	local api, h, open_diff, wait_for = vim.api, ctx.helpers, ctx.open_diff, ctx.wait_for
	local util = require("lazyvcs.util")

	local function eq(actual, expected, msg)
		assert(
			vim.deep_equal(actual, expected),
			string.format("%s: expected %s, got %s", msg or "mismatch", vim.inspect(expected), vim.inspect(actual))
		)
	end

	local function keys(seq)
		api.nvim_feedkeys(api.nvim_replace_termcodes(seq, true, false, true), "xt", false)
	end

	return {
		{
			"test_core_window_controls_angle_bracket_mapleader",
			function()
				local controls = require("lazyvcs.window_controls")
				local compat = require("lazyvcs.compat")
				local saved_leader, saved_local = vim.g.mapleader, vim.g.maplocalleader
				local buf = api.nvim_create_buf(false, true)
				local owner = {}
				local hits = {}
				local ok, err = xpcall(function()
					api.nvim_win_set_buf(0, buf)
					vim.g.mapleader = "<Space>"
					vim.g.maplocalleader = "<Tab>"
					local function old_q()
						hits[#hits + 1] = "old_q"
					end
					local function leased_q()
						hits[#hits + 1] = "leased_q"
					end
					local function leased_w()
						hits[#hits + 1] = "leased_w"
					end
					compat.keymap_set("n", "<leader>q", old_q, { buffer = buf, silent = true })
					controls.register(owner, function(_, cur_buf)
						if cur_buf ~= buf then
							return nil
						end
						return {
							{ key = "<leader>q", callback = leased_q },
							{ key = "<localleader>w", callback = leased_w },
						}
					end, 100)
					keys("<leader>q")
					keys("<localleader>w")
					eq(hits, { "leased_q", "leased_w" })
					controls.unregister(owner)
					keys("<leader>q")
					eq(hits, { "leased_q", "leased_w", "old_q" })
					assert(
						vim.tbl_isempty(vim.fn.maparg("<localleader>w", "n", false, true)),
						"<localleader>w remained mapped"
					)
				end, debug.traceback)
				pcall(controls.unregister, owner)
				vim.g.mapleader = saved_leader
				vim.g.maplocalleader = saved_local
				if api.nvim_buf_is_valid(buf) then
					pcall(api.nvim_buf_delete, buf, { force = true })
				end
				assert(ok, err)
			end,
		},
		{
			"test_core_align_contiguous_runs_and_cache_clear",
			function()
				local align = require("lazyvcs.align")
				local saved_cols, saved_lines = vim.o.columns, vim.o.lines
				vim.o.columns, vim.o.lines = 40, 20
				require("lazyvcs").setup({
					signs = { enabled = false },
					base_window = { align_wrapped = "auto" },
				})
				local base_buf = api.nvim_create_buf(false, true)
				local edit_buf = api.nvim_create_buf(false, true)
				local base_win = api.nvim_get_current_win()
				api.nvim_win_set_buf(base_win, base_buf)
				vim.cmd("vsplit")
				local edit_win = api.nvim_get_current_win()
				api.nvim_win_set_buf(edit_win, edit_buf)
				local session
				local ok, err = xpcall(function()
					local base_lines, edit_lines = {}, {}
					for i = 1, 20 do
						base_lines[i] = i == 3 and string.rep("base ", 25) or ("same " .. i)
						edit_lines[i] = i == 3 and "edit short" or ("same " .. i)
					end
					api.nvim_buf_set_lines(base_buf, 0, -1, false, base_lines)
					api.nvim_buf_set_lines(edit_buf, 0, -1, false, edit_lines)
					vim.wo[base_win].wrap = true
					vim.wo[edit_win].wrap = true
					session = {
						phase = "active",
						base_win = base_win,
						editable_win = edit_win,
						base_bufnr = base_buf,
						editable_bufnr = edit_buf,
						opts = { base_window = { align_wrapped = "auto" } },
						hunks = {
							{ base_start = 3, base_count = 1, current_start = 3, current_count = 1 },
							{ base_start = 4, base_count = 1, current_start = 4, current_count = 1 },
						},
					}
					assert(align.apply(session) == true, "align.apply should succeed with wrapped panes")
					assert(type(session._align_hunks) == "table" and #session._align_hunks == 1)
					assert(#api.nvim_buf_get_extmarks(edit_buf, align.namespace(), 0, -1, {}) > 0)
					align.clear(session)
					assert(session._align_hunks == nil and session._align_hunks_src == nil)
					assert(#api.nvim_buf_get_extmarks(edit_buf, align.namespace(), 0, -1, {}) == 0)
				end, debug.traceback)
				if session then
					pcall(align.clear, session)
				end
				if api.nvim_win_is_valid(edit_win) and #api.nvim_list_wins() > 1 then
					pcall(api.nvim_win_close, edit_win, true)
				end
				for _, b in ipairs({ base_buf, edit_buf }) do
					if api.nvim_buf_is_valid(b) then
						pcall(api.nvim_buf_delete, b, { force = true })
					end
				end
				vim.o.columns, vim.o.lines = saved_cols, saved_lines
				assert(ok, err)
			end,
		},
		{
			"test_live_diff_close_keeps_editor_win_placeholder_and_detaches_on_lines",
			function()
				local actions = require("lazyvcs.actions")
				local backends = require("lazyvcs.backends")
				local state = require("lazyvcs.state")
				local f = h.make_git_fixture()
				require("lazyvcs").setup({ debounce_ms = 10, signs = { enabled = false }, blame = { persist = false } })

				-- Verify `on_lines` detaches cleanly once live diff closes with no pending transfer.
				local attach_orig = api.nvim_buf_attach
				local on_lines_calls = 0
				local ok1, err1 = xpcall(function()
					---@diagnostic disable-next-line: duplicate-set-field
					api.nvim_buf_attach = function(bufnr, send_buffer, opts)
						if type(opts) == "table" and type(opts.on_lines) == "function" then
							local orig_on_lines = opts.on_lines
							opts.on_lines = function(...)
								on_lines_calls = on_lines_calls + 1
								return orig_on_lines(...)
							end
						end
						return attach_orig(bufnr, send_buffer, opts)
					end
					vim.cmd.edit(vim.fn.fnameescape(f.file))
					local s = open_diff()
					local src_buf = s.editable_bufnr
					api.nvim_buf_set_lines(src_buf, 0, 1, false, { "live edit" })
					assert(on_lines_calls >= 1, "on_lines should fire while active")
					actions.close(s)
					local after_close = on_lines_calls
					api.nvim_buf_set_lines(src_buf, 0, 1, false, { "first edit after close" })
					assert(on_lines_calls == after_close + 1, "expected one final detach callback")
					api.nvim_buf_set_lines(src_buf, 0, 1, false, { "second edit after close" })
					assert(on_lines_calls == after_close + 1, "on_lines stayed attached after detach")
				end, debug.traceback)
				api.nvim_buf_attach = attach_orig
				assert(ok1, err1)

				-- Verify opening a second comparison target calls close_session(keep_editor_win=true), swaps in a wipe
				-- placeholder before deleting the owned editable_bufnr, and keeps editor_win alive cleanly.
				h.write_file(f.file, "staged edit\n")
				h.exec({ "git", "add", "sample.txt" }, f.root)
				local other_file = f.root .. "/second.txt"
				h.write_file(other_file, "second base\n")
				h.exec({ "git", "add", "second.txt" }, f.root)
				h.exec({ "git", "commit", "-m", "second base" }, f.root)
				h.write_file(other_file, "second staged\n")
				h.exec({ "git", "add", "second.txt" }, f.root)

				local function load_staged(relpath)
					local comparison, done
					backends.load_diff_target_async({
						vcs = "git",
						root = f.root,
						relpath = relpath,
						section = "staged",
					}, function(res)
						comparison, done = res, true
					end)
					wait_for(function()
						return done
					end, "staged comparison target " .. relpath, 15000)
					return assert(comparison)
				end

				local target1 = assert(actions.open_target(load_staged("sample.txt")))
				wait_for(function()
					return target1.phase == "active"
				end, "target1 live diff did not activate", 15000)
				assert(target1.owned_editable_buf == true)
				target1.owned_editor_win = true
				local win = target1.editable_win
				local owned_buf = target1.editable_bufnr
				local swapped_bufs = {}
				local orig_set_buf = api.nvim_win_set_buf
				local ok2, err2 = xpcall(function()
					---@diagnostic disable-next-line: duplicate-set-field
					api.nvim_win_set_buf = function(w, b)
						if w == win then
							swapped_bufs[#swapped_bufs + 1] = b
						end
						return orig_set_buf(w, b)
					end
					api.nvim_set_current_win(win)
					local target2 = assert(actions.open_target(load_staged("second.txt")))
					wait_for(function()
						return target2.phase == "active"
					end, "target2 live diff did not activate", 15000)
					assert(api.nvim_win_is_valid(win) and target2.editable_win == win)
					assert(not api.nvim_buf_is_valid(owned_buf), "owned editable buffer should be deleted")
					assert(
						#swapped_bufs >= 1
							and swapped_bufs[1] ~= owned_buf
							and swapped_bufs[1] ~= target2.editable_bufnr
					)
					assert(not api.nvim_buf_is_valid(swapped_bufs[1]), "placeholder buffer should wipe when replaced")
					assert(not state.get(owned_buf))
					actions.close(target2)
				end, debug.traceback)
				api.nvim_win_set_buf = orig_set_buf
				assert(ok2, err2)
			end,
		},
		{
			"test_live_diff_layout_exact_buffer_lookup_and_rail_save_options",
			function()
				local layout = require("lazyvcs.layout")
				local actions = require("lazyvcs.actions")
				local f = h.make_git_fixture()
				require("lazyvcs").setup({ debounce_ms = 10, signs = { enabled = false }, blame = { persist = false } })

				-- Bracket/glob characters in filenames must not collide with `vim.fn.bufnr` pattern matching.
				local wild_match = f.root .. "/wild-a.txt"
				local wild_bracket = f.root .. "/wild-[a].txt"
				h.write_file(wild_match, "base a\n")
				h.write_file(wild_bracket, "base bracket\n")
				h.exec({ "git", "add", "wild-a.txt", "wild-[a].txt" }, f.root)
				h.exec({ "git", "commit", "-m", "wild" }, f.root)
				h.write_file(wild_match, "changed a\n")
				h.write_file(wild_bracket, "changed bracket\n")
				local b1 = vim.fn.bufadd(wild_match)
				vim.fn.bufload(b1)
				api.nvim_win_set_buf(0, b1)
				local s1 = open_diff()
				vim.cmd("tabnew")
				local empty_tab_buf = api.nvim_get_current_buf()
				local b2 = vim.fn.bufadd(wild_bracket)
				vim.fn.bufload(b2)
				api.nvim_win_set_buf(0, b2)
				pcall(api.nvim_buf_delete, empty_tab_buf, { force = true })
				local s2 = open_diff()
				assert(b1 ~= b2 and s1.editable_bufnr == b1 and s2.editable_bufnr == b2)
				assert(
					s1.base_bufnr ~= s2.base_bufnr
						and api.nvim_buf_get_name(s1.base_bufnr) ~= api.nvim_buf_get_name(s2.base_bufnr)
						and api.nvim_buf_get_name(s2.base_bufnr):find("wild-[a].txt", 1, true) ~= nil
				)
				actions.close(s2)
				if #api.nvim_list_tabpages() > 1 then
					vim.cmd("tabclose!")
				end
				actions.close(s1)

				-- `prepare_sessions_save` must apply uncollapsed user options rather than leaking collapsed rail values.
				vim.o.columns, vim.o.lines = 160, 40
				vim.wo.number = true
				local f2 = h.make_git_fixture()
				h.write_file(f2.root .. "/untracked_rail.txt", "rail line\n")
				vim.cmd.edit(vim.fn.fnameescape(f2.root .. "/untracked_rail.txt"))
				local s_rail = open_diff()
				wait_for(function()
					return s_rail.phase == "active" and s_rail.rail ~= nil
				end, "untracked live_diff did not collapse base rail", 15000)
				assert(vim.wo[s_rail.base_win].number == false)
				s_rail.base_window_options.number = true
				s_rail.base_applied_options.number = false
				s_rail.rail.before.number = true
				local tx = {}
				layout.prepare_sessions_save({ s_rail }, tx)
				assert(vim.wo[s_rail.base_win].number == true, "prepare_sessions_save leaked collapsed rail option")
				layout.finish_sessions_save(tx)
				actions.close(s_rail)
			end,
		},
		{
			"test_core_compare_worktree_navigation_diffopt_and_literal_tilde",
			function()
				local compare = require("lazyvcs.compare")
				local text = require("lazyvcs.compare_text")
				text.setup()
				local saved_diffopt = vim.o.diffopt
				local tilde_dir = h.tempdir() .. "/~literal"
				vim.fn.mkdir(tilde_dir, "p")
				local tilde_file = tilde_dir .. "/tilde.txt"
				h.write_file(tilde_file, "one\ntwo\nthree\n")

				local ok, err = xpcall(function()
					vim.cmd.edit(vim.fn.fnameescape(tilde_file))
					local tbuf = api.nvim_get_current_buf()
					vim.bo[tbuf].fixendofline = true
					vim.bo[tbuf].binary = false
					vim.bo[tbuf].endoffile = true
					vim.bo[tbuf].endofline = false
					vim.cmd("write!")
					assert(vim.v.errmsg == "", "literal tilde write caused error: " .. vim.v.errmsg)
					assert(vim.bo[tbuf].endofline == true and vim.bo[tbuf].endoffile == false)

					local f = h.make_git_fixture()
					h.write_file(f.file, "one\n   two\nthree\n")
					h.exec({ "git", "add", "sample.txt" }, f.root)
					h.exec({ "git", "commit", "-m", "spaces" }, f.root)
					h.write_file(f.file, "one\ntwo\nthree\n")
					vim.cmd.edit(vim.fn.fnameescape(f.file))
					local s = assert(compare.open({ path = f.root, base = "HEAD" }))
					wait_for(function()
						return s.preview_result ~= nil
							and s.worktree ~= nil
							and s.navigation ~= nil
							and not s.navigation.pending
					end, "compare worktree did not initialize", 15000)
					local initial_count = s.navigation and s.navigation.saved and #s.navigation.saved or 0
					assert(initial_count == 1, "expected 1 whitespace hunk initially: " .. initial_count)
					vim.cmd("set diffopt=internal,filler,closeoff,iwhiteall")
					wait_for(function()
						return s.navigation ~= nil
							and not s.navigation.pending
							and s.navigation.saved ~= nil
							and #s.navigation.saved == 0
					end, "diffopt=iwhiteall did not recompute live worktree navigation", 5000)
					compare.close(s)
				end, debug.traceback)
				vim.o.diffopt = saved_diffopt
				assert(ok, err)
			end,
		},
		{
			"test_signs_changed_buffer_path_flushes_waiters_and_non_size_reason",
			function()
				local signs = require("lazyvcs.signs")
				require("lazyvcs").setup({ signs = { enabled = true, debounce_ms = 0 } })

				local scratch = api.nvim_create_buf(false, true)
				vim.bo[scratch].buftype = "nofile"
				api.nvim_win_set_buf(0, scratch)
				local non_size_called, non_size_res, non_size_err = false, nil, nil
				signs.refresh(scratch, true, function(res, err)
					non_size_called, non_size_res, non_size_err = true, res, err
				end, true)
				assert(non_size_called and non_size_res == nil and non_size_err == nil)

				local f = h.make_git_fixture()
				local big_lines = {}
				for i = 1, 2000 do
					big_lines[i] = string.format("line-%04d-%s", i, string.rep("x", 20))
				end
				h.write_file(f.file, table.concat(big_lines, "\n") .. "\n")
				h.exec({ "git", "add", "sample.txt" }, f.root)
				h.exec({ "git", "commit", "-m", "large base" }, f.root)
				big_lines[10] = "changed-line-10"
				h.write_file(f.file, table.concat(big_lines, "\n") .. "\n")
				vim.cmd.edit(vim.fn.fnameescape(f.file))
				local buf = api.nvim_get_current_buf()
				local initial_done = false
				signs.refresh(buf, true, function()
					initial_done = true
				end, true)
				wait_for(function()
					return initial_done
				end, "initial signs load did not finish", 10000)

				-- Path 1: `debounce_ms = 0` rename mid-compute triggers `clear()`, which must flush waiters cleanly.
				api.nvim_buf_set_lines(buf, 0, 1, false, { "edited-line-1" })
				local waiter_done, waiter_err = false, "sentinel"
				signs.refresh(buf, false, function(_, err)
					waiter_done, waiter_err = true, err
				end, true)
				local other = f.root .. "/renamed_midflight.txt"
				h.write_file(other, "small\n")
				vim.cmd("noautocmd file " .. vim.fn.fnameescape(other))
				wait_for(function()
					return waiter_done
				end, "signs compute waiter did not flush after buffer rename (clear path)", 10000)
				assert(waiter_err == nil, "unexpected waiter error on clear path: " .. tostring(waiter_err))

				-- Path 2: `debounce_ms = 60000` lets async diff work finish after rename, exercising `current_path ~= state.path`.
				require("lazyvcs").setup({ signs = { enabled = true, debounce_ms = 60000 } })
				local f2 = h.make_git_fixture()
				h.write_file(f2.file, table.concat(big_lines, "\n") .. "\n")
				h.exec({ "git", "add", "sample.txt" }, f2.root)
				h.exec({ "git", "commit", "-m", "large base 2" }, f2.root)
				big_lines[11] = "changed-line-11"
				h.write_file(f2.file, table.concat(big_lines, "\n") .. "\n")
				vim.cmd.edit(vim.fn.fnameescape(f2.file))
				local buf2 = api.nvim_get_current_buf()
				local initial2_done = false
				signs.refresh(buf2, true, function()
					initial2_done = true
				end, true)
				wait_for(function()
					return initial2_done
				end, "second initial signs load did not finish", 10000)

				api.nvim_buf_set_lines(buf2, 0, 1, false, { "edited-line-2" })
				local waiter2_done, waiter2_err = false, "sentinel"
				signs.refresh(buf2, false, function(_, err)
					waiter2_done, waiter2_err = true, err
				end, true)
				local other2 = f2.root .. "/renamed_midflight_2.txt"
				h.write_file(other2, "small 2\n")
				vim.cmd("noautocmd file " .. vim.fn.fnameescape(other2))
				wait_for(function()
					return waiter2_done
				end, "signs compute waiter did not flush after async diff rename", 10000)
				assert(waiter2_err == nil, "unexpected waiter error after async diff rename: " .. tostring(waiter2_err))
			end,
		},
		{
			"test_blame_split_repurposed_window_and_selection_tabstops",
			function()
				local blame = require("lazyvcs.blame")
				local selection = require("lazyvcs.blame_selection")
				local f = h.make_git_fixture()
				h.write_file(f.file, "plain line\n\ta\tbc\td\n")
				h.exec({ "git", "add", "sample.txt" }, f.root)
				h.exec({ "git", "commit", "-m", "tabs" }, f.root)

				vim.cmd.edit(vim.fn.fnameescape(f.file))
				local src_buf = api.nvim_get_current_buf()
				vim.bo[src_buf].tabstop = 4
				vim.bo[src_buf].vartabstop = "4,8"

				assert(blame.blame_split())
				wait_for(function()
					local view = blame._test_blame_views()[src_buf]
					return view and view.winid and api.nvim_win_is_valid(view.winid) and not view.loading
				end, "split blame view did not render", 10000)
				local view = blame._test_blame_views()[src_buf]
				local user_buf = api.nvim_create_buf(false, true)
				api.nvim_buf_set_lines(user_buf, 0, -1, false, { "keep me untouched" })
				api.nvim_win_set_buf(view.winid, user_buf)
				blame.refresh(src_buf)
				wait_for(function()
					return blame._test_blame_views()[src_buf] == nil
				end, "repurposed blame split view should close on refresh", 10000)
				eq(api.nvim_buf_get_lines(user_buf, 0, -1, false), { "keep me untouched" })

				local req = assert(selection.open(1, 2))
				wait_for(function()
					return not req.loading and #api.nvim_buf_get_lines(req.buf, 0, -1, false) >= 2
				end, "blame selection report did not load", 10000)
				local rendered = table.concat(api.nvim_buf_get_lines(req.buf, 0, -1, false), "\n")
				assert(rendered:find("plain line", 1, true), rendered)
				assert(rendered:find("    a       bc      d", 1, true), rendered)
			end,
		},
		{
			"test_core_patch_index_text_counts_hunk_lines",
			function()
				local patch = require("lazyvcs.patch")
				local f = h.make_git_fixture()
				h.write_file(f.file, "added one\nadded two\n")
				h.write_file(f.root .. "/deleted.txt", "gone\nline\n")
				h.exec({ "git", "add", "deleted.txt" }, f.root)
				h.exec({ "git", "commit", "-m", "patch fixture" }, f.root)
				h.exec({ "git", "rm", "deleted.txt" }, f.root)
				h.write_file(f.file, "one\ntwo\nchanged three\nadded four\n")
				patch.open({ path = f.root })
				wait_for(function()
					for _, win in ipairs(api.nvim_list_wins()) do
						local wb = vim.wo[win].winbar
						if wb and wb:find("files +", 1, true) then
							return true
						end
					end
					return false
				end, "patch window did not render summary counts", 10000)
				local winbar = ""
				for _, win in ipairs(api.nvim_list_wins()) do
					local wb = vim.wo[win].winbar or ""
					if wb:find("files +", 1, true) then
						winbar = wb
					end
				end
				-- deleted.txt deletes 2 lines (`gone`, `line`); sample.txt replaces 1 (`three`) and adds 1 (`added four`).
				assert(winbar:find("2 files +2 -3", 1, true), "unexpected patch counts in winbar: " .. winbar)
			end,
		},
		{
			"test_core_system_result_output_limit_and_system_lines_truncation",
			function()
				local cmd = {
					vim.v.progpath,
					"--headless",
					"-u",
					"NONE",
					"-c",
					"lua io.write(string.rep('x', 500)); vim.cmd('qa!')",
				}
				local res, err = util.system_result(cmd, { output_limit_bytes = 256, text = true })
				assert(res and err == nil)
				assert(res.stdout_truncated == true, "output_limit_bytes must flag truncation")
				assert(#res.stdout <= 128, "stdout exceeded output_limit_bytes: " .. #res.stdout)

				local res_alias = util.system_result(cmd, { output_limit = 256, text = true })
				assert(res_alias and res_alias.stdout_truncated == true)
				assert(#res_alias.stdout <= 128)

				local lines, lines_err = util.system_lines(cmd, { output_limit_bytes = 256, text = true })
				assert(lines == nil and type(lines_err) == "string" and lines_err:find("truncated", 1, true))
			end,
		},
		{
			"test_core_backend_cache_key_literal_tilde_and_eviction",
			function()
				local backends = require("lazyvcs.backends")
				local root_parent = h.tempdir()
				local tilde_repo = root_parent .. "/~repo_cache"
				vim.fn.mkdir(tilde_repo, "p")
				h.exec({ "git", "init", "-b", "main" }, tilde_repo)
				h.exec({ "git", "config", "user.email", "test@example.com" }, tilde_repo)
				h.exec({ "git", "config", "user.name", "Test" }, tilde_repo)
				h.write_file(tilde_repo .. "/file.txt", "hello\n")
				h.exec({ "git", "add", "file.txt" }, tilde_repo)
				h.exec({ "git", "commit", "-m", "init" }, tilde_repo)

				backends.invalidate()
				local b, resolved_root = backends.resolve(tilde_repo .. "/file.txt")
				assert(b and b.name == "git" and util.canonical_path(resolved_root) == util.canonical_path(tilde_repo))
				assert(backends.resolve_cached(tilde_repo .. "/file.txt") ~= nil)
				backends.invalidate(tilde_repo .. "/file.txt")
				assert(backends.resolve_cached(tilde_repo .. "/file.txt") == nil)

				-- Fill past 512 probe slots and verify cache lookup/eviction stays clean.
				for i = 1, 530 do
					local dir = root_parent .. "/slot_" .. i
					vim.fn.mkdir(dir, "p")
					backends.resolve(dir .. "/a.txt")
				end
				assert(backends.resolve(tilde_repo .. "/file.txt").name == "git")
			end,
		},
		{
			"test_svn_backend_leading_dash_and_at_paths",
			function()
				h.require_svn("test_svn_backend_leading_dash_and_at_paths")
				local backends = require("lazyvcs.backends")
				local f = h.make_svn_fixture()
				local special = f.root .. "/-dash@v2.txt"
				local wc_target = util.svn_wc_target(special)
				h.write_file(special, "r1 line\n")
				h.exec({ "svn", "add", wc_target }, f.root)
				h.exec({ "svn", "commit", "-m", "add special", wc_target }, f.root)
				h.write_file(special, "r1 line\nr2 line\n")
				h.exec({ "svn", "commit", "-m", "modify special", wc_target }, f.root)
				h.exec({ "svn", "update" }, f.root)
				h.write_file(special, "r1 line\nworking edit\n")

				backends.invalidate()
				local base_done, base_lines, base_err
				backends.load_base_async(special, function(val, err)
					base_done, base_lines, base_err = true, val, err
				end)
				wait_for(function()
					return base_done
				end, "load_base_async special path", 10000)
				assert(base_lines and base_lines.base_bytes == "r1 line\nr2 line\n", tostring(base_err))
				local sync_base, sync_err = backends.load_base(special)
				assert(sync_base and sync_base.base_bytes == "r1 line\nr2 line\n", tostring(sync_err))

				local versioned_done, versioned
				backends.is_versioned_async(special, function(ok_val)
					versioned_done, versioned = true, ok_val
				end)
				wait_for(function()
					return versioned_done
				end, "is_versioned_async special path", 10000)
				assert(versioned == true)

				local blame_done, blame_rows, blame_err
				backends.blame_lines_async(special, function(rows, err)
					blame_done, blame_rows, blame_err = true, rows, err
				end)
				wait_for(function()
					return blame_done
				end, "blame_lines_async special path", 10000)
				assert(blame_rows and #blame_rows == 2, tostring(blame_err))

				local log_done, log_rows, log_err
				backends.revision_log_async(special, "HEAD", function(rows, err)
					log_done, log_rows, log_err = true, rows, err
				end)
				wait_for(function()
					return log_done
				end, "revision_log_async special path", 10000)
				assert(log_rows and table.concat(log_rows, "\n"):find("modify special", 1, true), tostring(log_err))

				local payload_done, payload, payload_err
				backends.load_async(special, function(val, err)
					payload_done, payload, payload_err = true, val, err
				end)
				wait_for(function()
					return payload_done
				end, "load_async special path", 10000)
				assert(payload and payload.base_bytes == "r1 line\nr2 line\n", tostring(payload_err))
			end,
		},
		{
			"test_source_control_single_repo_refresh_isolates_remote_refresh",
			function()
				local model = require("lazyvcs.source_control.model")
				local native = require("lazyvcs.source_control.native")
				local ops = require("lazyvcs.source_control.ops")
				local parent = h.tempdir()
				local function make_repo(name)
					local root = parent .. "/" .. name
					vim.fn.mkdir(root, "p")
					h.exec({ "git", "init", "-b", "main" }, root)
					h.exec({ "git", "config", "user.email", "test@example.com" }, root)
					h.exec({ "git", "config", "user.name", "Test" }, root)
					h.write_file(root .. "/a.txt", "base\n")
					h.exec({ "git", "add", "a.txt" }, root)
					h.exec({ "git", "commit", "-m", "init" }, root)
					return util.canonical_path(root)
				end
				local repo_a = make_repo("repo-a")
				local repo_b = make_repo("repo-b")
				local calls = {}
				local orig_load = model.load_repo_summary_async
				local ok, err = xpcall(function()
					---@diagnostic disable-next-line: duplicate-set-field
					model.load_repo_summary_async = function(repo, opts, run, done)
						calls[#calls + 1] = { root = repo.root, remote = opts and opts.remote_refresh == true or false }
						return orig_load(repo, opts, run, done)
					end
					native.open({ path = parent })
					local s = native._state()
					wait_for(function()
						return s
							and s.lazyvcs_repo_cache[repo_a]
							and s.lazyvcs_repo_cache[repo_a].summary_loaded
							and s.lazyvcs_repo_cache[repo_b]
							and s.lazyvcs_repo_cache[repo_b].summary_loaded
					end, "both repos did not load initial summaries", 15000)
					calls = {}
					ops.run_primary_action(s, {
						path = repo_a,
						extra = { repo_root = repo_a, action = "refresh" },
					})
					wait_for(function()
						return s.lazyvcs_repo_cache[repo_a] and s.lazyvcs_repo_cache[repo_a].summary_loaded
					end, "single-repo refresh did not complete", 15000)
					local saw_a, saw_b = false, false
					for _, call in ipairs(calls) do
						if call.root == repo_a and call.remote then
							saw_a = true
						elseif call.root == repo_b then
							saw_b = true
						end
					end
					assert(saw_a, "expected remote_refresh on refreshed repo A")
					assert(not saw_b, "single-repo refresh spilled over to sibling repo B")
				end, debug.traceback)
				model.load_repo_summary_async = orig_load
				pcall(native.close)
				assert(ok, err)
			end,
		},
		{
			"test_source_control_unstage_git_intent_to_add_on_unborn_branch",
			function()
				local ops = require("lazyvcs.source_control.ops")
				local jobs = require("lazyvcs.source_control.jobs")
				local confirm = require("lazyvcs.source_control.confirm")
				local root = h.tempdir()
				h.exec({ "git", "init", "-b", "main" }, root)
				h.exec({ "git", "config", "user.email", "test@example.com" }, root)
				h.exec({ "git", "config", "user.name", "Test" }, root)
				h.write_file(root .. "/ita.txt", "intent\n")
				h.exec({ "git", "add", "-N", "ita.txt" }, root)

				local saved_confirm = confirm.mutation
				local ok, err = xpcall(function()
					---@diagnostic disable-next-line: duplicate-set-field
					confirm.mutation = function(_, on_yes)
						on_yes()
					end
					local can_root = util.canonical_path(root)
					local state = {
						lazyvcs_repo_cache = {
							[can_root] = { root = can_root, vcs = "git", name = "unborn" },
						},
					}
					ops.unstage_file(state, {
						type = "file",
						path = can_root .. "/ita.txt",
						extra = {
							repo_root = can_root,
							relpath = "ita.txt",
							section = "unstaged",
							status = " A",
							index_status = " ",
							intent_to_add = true,
						},
					})
					wait_for(function()
						return not jobs.has_active_repo(can_root)
					end, "intent-to-add unstage job did not settle", 10000)
					local porcelain = h.exec({ "git", "status", "--porcelain=v1" }, root)
					assert(
						porcelain:find("?? ita.txt", 1, true),
						"expected ita.txt to return to untracked: " .. porcelain
					)
				end, debug.traceback)
				confirm.mutation = saved_confirm
				assert(ok, err)
			end,
		},
		{
			"test_source_control_sync_fast_forward_guard_cancels_cleanly",
			function()
				require("lazyvcs").setup({
					use_gitsigns = false,
					signs = { enabled = false },
					blame = { persist = false },
					source_control = { confirm_mutations = false, sync_button_behavior = "direct" },
				})
				local ops = require("lazyvcs.source_control.ops")
				local buffer_guard = require("lazyvcs.source_control.buffer_guard")
				local jobs = require("lazyvcs.source_control.jobs")
				local actions = require("lazyvcs.actions")
				local f = h.make_git_fixture()
				local remote = h.tempdir()
				h.exec({ "git", "init", "--bare", remote }, f.root)
				h.exec({ "git", "remote", "add", "origin", remote }, f.root)
				h.exec({ "git", "push", "-u", "origin", "HEAD" }, f.root)
				local clone = h.tempdir()
				h.exec({ "git", "clone", remote, clone }, f.root)
				h.exec({ "git", "config", "user.email", "test@example.com" }, clone)
				h.exec({ "git", "config", "user.name", "Test" }, clone)
				h.write_file(clone .. "/sample.txt", "upstream commit\n")
				h.exec({ "git", "add", "sample.txt" }, clone)
				h.exec({ "git", "commit", "-m", "upstream" }, clone)
				h.exec({ "git", "push" }, clone)

				vim.cmd.edit(vim.fn.fnameescape(f.file))
				local live_session = open_diff()
				local orig_check = buffer_guard.check
				local guard_called = false
				local ok, err = xpcall(function()
					---@diagnostic disable-next-line: duplicate-set-field
					buffer_guard.check = function()
						guard_called = true
						return false
					end
					local can_root = util.canonical_path(f.root)
					local state = {
						lazyvcs_repo_cache = {
							[can_root] = { root = can_root, vcs = "git", name = "repo", has_remotes = true },
						},
					}
					ops.sync_repo(state, { path = can_root })
					wait_for(function()
						return guard_called and not jobs.has_active_repo(can_root)
					end, "fast-forward guard did not cancel sync cleanly", 15000)
					assert(
						require("lazyvcs.state").get(live_session.editable_bufnr) ~= nil,
						"refused sync closed live diff"
					)
				end, debug.traceback)
				buffer_guard.check = orig_check
				pcall(actions.close, live_session)
				assert(ok, err)
			end,
		},
		{
			"test_source_control_switch_cancel_colorscheme_and_write_pending",
			function()
				local switch = require("lazyvcs.source_control.switch")
				local native = require("lazyvcs.source_control.native")
				local notified = {}
				local root = util.canonical_path(h.tempdir())
				switch.open_async({ root = root, vcs = "git", name = "repo" }, {
					is_stale = function()
						return false
					end,
					on_ready = function() end,
					notify = function(msg, level)
						notified[#notified + 1] = { msg = msg, level = level }
					end,
					select = function() end,
				}, function(_, _, cb)
					cb(nil, "Cancelled", { code = 130, stdout = "", stderr = "Cancelled", cancelled = true })
				end)
				eq(#notified, 0, "cancelled switch emitted error notification")

				vim.cmd("hi clear LazyVcsSection")
				api.nvim_exec_autocmds("ColorScheme", {})
				local hl = api.nvim_get_hl(0, { name = "LazyVcsSection", link = true })
				assert(not vim.tbl_isempty(hl), "ColorScheme did not restore LazyVcsSection highlight")

				local f = h.make_git_fixture()
				native.open({ path = f.root })
				local state = native._state()
				wait_for(function()
					return state
						and api.nvim_win_is_valid(state.winid)
						and state.lazyvcs_repo_cache[util.canonical_path(f.root)]
				end, "sidebar did not open", 15000)
				local captured_help
				local orig_show = util.show_text
				local orig_load = require("lazyvcs.source_control.model").load_repo_summary_async
				local ok, err = xpcall(function()
					---@diagnostic disable-next-line: duplicate-set-field
					util.show_text = function(_, body)
						captured_help = table.concat(body, "\n")
					end
					api.nvim_set_current_win(state.winid)
					keys("?")
					assert(
						captured_help
							and captured_help:find("q: close", 1, true)
							and not captured_help:find("q/Esc", 1, true)
					)

					-- Hold tab 1's summary refresh in flight, trigger write_pending, and verify it reloads tab 1 only.
					local can_root = util.canonical_path(f.root)
					local model = require("lazyvcs.source_control.model")
					vim.cmd("tabnew")
					native.open({ path = f.root })
					local state2 = native._state()
					wait_for(function()
						return state2
							and state2.lazyvcs_repo_cache[can_root]
							and state2.lazyvcs_repo_cache[can_root].summary_loaded
					end, "second tab sidebar did not load", 15000)

					local release_tab1
					local reload_calls = {}
					---@diagnostic disable-next-line: duplicate-set-field
					model.load_repo_summary_async = function(repo, opts, run, done)
						reload_calls[#reload_calls + 1] = repo.root
						if #reload_calls == 1 then
							return orig_load(repo, opts, run, function(val, lerr)
								release_tab1 = function()
									done(val, lerr)
								end
							end)
						end
						return orig_load(repo, opts, run, done)
					end
					api.nvim_set_current_win(state.winid)
					state.lazyvcs_repo_cache[can_root].loading_summary = false
					native.refresh(false)
					wait_for(function()
						return release_tab1 ~= nil and state.lazyvcs_repo_cache[can_root].loading_summary == true
					end, "held summary did not finish fetching", 15000)
					native.local_repository_changed(can_root)
					assert(state.lazyvcs_write_pending and state.lazyvcs_write_pending[can_root] == true)
					wait_for(function()
						return state2.lazyvcs_repo_cache[can_root]
							and state2.lazyvcs_repo_cache[can_root].summary_loaded
					end, "tab 2 initial local reload did not settle", 15000)
					state2.lazyvcs_write_pending = { [can_root] = true }
					local before_release = #reload_calls
					release_tab1()
					wait_for(function()
						return #reload_calls > before_release
							and state.lazyvcs_repo_cache[can_root].summary_loaded
							and not (state.lazyvcs_write_pending and state.lazyvcs_write_pending[can_root])
					end, "write_pending reload did not settle for active tab", 15000)
					assert(
						state2.lazyvcs_write_pending[can_root] == true,
						"tab 1 completion cleared tab 2 pending flag"
					)
				end, debug.traceback)
				util.show_text = orig_show
				require("lazyvcs.source_control.model").load_repo_summary_async = orig_load
				if #api.nvim_list_tabpages() > 1 then
					pcall(native.close)
					pcall(vim.cmd.tabclose, "!")
				end
				pcall(native.close)
				assert(ok, err)
			end,
		},
	}
end
