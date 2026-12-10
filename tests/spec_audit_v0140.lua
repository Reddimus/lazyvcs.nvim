-- These tests stub vim.uv file functions, whose Neovim 0.13 types are overloaded.
---@diagnostic disable: return-type-mismatch, need-check-nil
return function(ctx)
	local api, h = vim.api, ctx.helpers
	local uv = vim.uv

	local function keys(seq)
		api.nvim_feedkeys(api.nvim_replace_termcodes(seq, true, false, true), "xt", false)
	end

	return {
		{
			"test_svn_require_svn_diagnostics_and_windows_quoted_path",
			function()
				local executable = vim.fn.executable
				local has = vim.fn.has
				local saved_req = vim.env.LAZYVCS_REQUIRE_SVN
				local saved_path = vim.env.PATH
				local saved_pathext = vim.env.PATHEXT

				local ok, err = xpcall(function()
					---@diagnostic disable-next-line: duplicate-set-field
					vim.fn.executable = function(name)
						if name == "svn" or name == "svnadmin" then
							return 0
						end
						return executable(name)
					end

					vim.env.LAZYVCS_REQUIRE_SVN = "1"
					local pass_req, err_req = pcall(h.require_svn, "unit-check")
					assert(not pass_req and type(err_req) == "string", "LAZYVCS_REQUIRE_SVN=1 must throw a hard error")
					assert(err_req:find("SVN required (LAZYVCS_REQUIRE_SVN=1) but unavailable", 1, true), err_req)
					for _, field in ipairs({ "label=unit-check", "executable(svn)=0", "PATH=", "cwd=", "exec_src=" }) do
						assert(err_req:find(field, 1, true), "missing diagnostic field " .. field .. " in: " .. err_req)
					end

					vim.env.LAZYVCS_REQUIRE_SVN = nil
					local pass_skip, err_skip = pcall(h.require_svn, "unit-skip")
					assert(not pass_skip and type(err_skip) == "table" and type(err_skip.lazyvcs_skip) == "string")
					assert(err_skip.lazyvcs_skip:find("unit-skip", 1, true), err_skip.lazyvcs_skip)
					assert(err_skip.lazyvcs_skip:find("executable(svn)=0", 1, true), err_skip.lazyvcs_skip)

					vim.fn.executable = executable
					local dir = h.tempdir() .. "/svn bin"
					vim.fn.mkdir(dir, "p")
					h.write_file(dir .. "/svn.exe", "stub\n")
					h.write_file(dir .. "/svnadmin.exe", "stub\n")
					---@diagnostic disable-next-line: duplicate-set-field
					vim.fn.has = function(feature)
						return feature == "win32" and 1 or has(feature)
					end
					vim.env.PATH = '"' .. dir .. '"'
					vim.env.PATHEXT = ".EXE;.CMD"
					assert(h.svn_on_path() == true, "svn_on_path failed to unquote Windows PATH entry")
					assert(h.require_svn("quoted-win") == true, "require_svn failed quoted Windows PATH fallback")
				end, debug.traceback)

				vim.fn.executable = executable
				vim.fn.has = has
				vim.env.LAZYVCS_REQUIRE_SVN = saved_req
				vim.env.PATH = saved_path
				vim.env.PATHEXT = saved_pathext
				assert(ok, err)
			end,
		},
		{
			"test_core_window_controls_empty_mapleader",
			function()
				local controls = require("lazyvcs.window_controls")
				local saved_leader = vim.g.mapleader
				vim.cmd.tabnew()
				local tab = api.nvim_get_current_tabpage()
				local buf = api.nvim_create_buf(false, true)
				api.nvim_win_set_buf(0, buf)
				local first = api.nvim_get_current_win()
				vim.cmd.vsplit()
				local second = api.nvim_get_current_win()
				local owner = {}

				local ok, err = xpcall(function()
					vim.g.mapleader = ""
					vim.v.errmsg = ""
					local hit = false
					local original = function() end
					vim.keymap.set("n", "q", original, { buffer = buf })
					controls.register(owner, function(win)
						return win == first
								and {
									{
										key = "q",
										callback = function()
											hit = true
										end,
									},
								}
							or nil
					end)
					controls.sync()
					assert(vim.v.errmsg == "", "empty mapleader caused error: " .. vim.v.errmsg)
					api.nvim_set_current_win(first)
					assert(vim.fn.maparg("q", "n", false, true).callback ~= original)
					keys("q")
					assert(hit, "registered control failed under empty mapleader")
					api.nvim_set_current_win(second)
					assert(vim.fn.maparg("q", "n", false, true).callback == original)
				end, debug.traceback)

				controls.unregister(owner)
				vim.g.mapleader = saved_leader
				if api.nvim_tabpage_is_valid(tab) then
					vim.cmd("tabclose! " .. api.nvim_tabpage_get_number(tab))
				end
				if api.nvim_buf_is_valid(buf) then
					api.nvim_buf_delete(buf, { force = true })
				end
				assert(ok, err)
			end,
		},
		{
			"test_core_picker_fzf_cancel_triggers_on_close",
			function()
				local prev_picker = package.loaded["lazyvcs.picker"]
				local prev_snacks = package.loaded["snacks.picker.select"]
				local prev_fzf = package.loaded["fzf-lua"]
				local notify = vim.notify
				package.loaded["lazyvcs.picker"] = nil
				package.loaded["snacks.picker.select"] = {}

				local ok, err = xpcall(function()
					local mode = "close_only"
					package.loaded["fzf-lua"] = {
						fzf_exec = function(entries, opts)
							if mode == "empty_then_close" then
								opts.actions.default({})
							end
							if opts.winopts and opts.winopts.on_close then
								opts.winopts.on_close()
							end
							assert(#entries == 1)
						end,
					}
					local picker = require("lazyvcs.picker")
					for _, current in ipairs({ "close_only", "empty_then_close" }) do
						mode = current
						local count, choice = 0, "unset"
						picker.select({ { label = "only" } }, { prompt = "Pick> " }, function(selected)
							count = count + 1
							choice = selected
						end)
						ctx.wait_for(function()
							return count == 1
						end, current .. " did not invoke callback", 2000)
						vim.wait(30, function()
							return false
						end)
						assert(count == 1, current .. " invoked callback " .. tostring(count) .. " times")
						assert(choice == nil, current .. " passed non-nil choice on cancel")
					end

					mode = "close_only"
					local notices = {}
					---@diagnostic disable-next-line: duplicate-set-field
					vim.notify = function(msg, level)
						notices[#notices + 1] = { msg = msg, level = level }
					end
					vim.v.errmsg = ""
					picker.select({ { label = "only" } }, { prompt = "Pick> " }, function()
						error("boom on cancel")
					end)
					ctx.wait_for(function()
						return #notices == 1
					end, "safe_callback did not catch picker cancel error", 2000)
					assert(vim.v.errmsg == "", "picker cancel error escaped: " .. vim.v.errmsg)
					assert(
						notices[1].level == vim.log.levels.ERROR
							and tostring(notices[1].msg):find("boom on cancel", 1, true),
						vim.inspect(notices)
					)
				end, debug.traceback)

				vim.notify = notify
				package.loaded["lazyvcs.picker"] = prev_picker
				package.loaded["snacks.picker.select"] = prev_snacks
				package.loaded["fzf-lua"] = prev_fzf
				assert(ok, err)
			end,
		},
		{
			"test_source_control_ops_guards_and_error_surface",
			function()
				local ops = require("lazyvcs.source_control.ops")
				local util = require("lazyvcs.util")
				local picker = require("lazyvcs.picker")
				local session = require("lazyvcs.state")
				local f = h.make_git_fixture()
				local start, select, notify = util.system_start, picker.select, vim.notify
				local spawned = 0

				local ok, err = xpcall(function()
					---@diagnostic disable-next-line: duplicate-set-field
					util.system_start = function(args, opts, cb)
						spawned = spawned + 1
						return start(args, opts, cb)
					end
					---@diagnostic disable-next-line: duplicate-set-field
					vim.notify = function() end

					local repo = {
						root = f.root,
						vcs = "git",
						name = "fixture",
						counts = {},
						sync = { fetch_error = "fetch failed: origin unreachable" },
					}
					local state = {
						path = f.root,
						lazyvcs_repo_cache = { [f.root] = repo },
						lazyvcs_commit_drafts = {},
					}

					ops.unstage_file(state, {
						type = "file",
						path = f.file,
						extra = { repo_root = f.root, relpath = "sample.txt", section = "untracked" },
					})
					ops.revert_file(state, {
						type = "file",
						path = f.file,
						extra = { repo_root = f.root, relpath = "sample.txt", section = "remote" },
					})
					assert(spawned == 0, "guarded ops spawned git: " .. tostring(spawned))

					local before = vim.fn.readfile(f.file)
					assert(vim.tbl_contains(before, "changed"))

					local showed_error = false
					---@diagnostic disable-next-line: duplicate-set-field
					picker.select = function(items, _, done)
						for _, item in ipairs(items) do
							if item.action == "show_error" then
								showed_error = true
								return done(item)
							end
						end
						done(nil)
					end
					ops.repo_action_picker(state, { type = "repo", path = f.root })
					assert(showed_error, "fetch_error did not expose Show Last Error")
					local lines = api.nvim_buf_get_lines(0, 0, -1, false)
					api.nvim_win_close(api.nvim_get_current_win(), true)
					assert(table.concat(lines, "\n"):find("origin unreachable", 1, true), vim.inspect(lines))

					ops.cancel_repo({ path = f.root, lazyvcs_repo_cache = {}, lazyvcs_commit_drafts = {} }, {
						path = f.root,
					})
				end, debug.traceback)

				util.system_start, picker.select, vim.notify = start, select, notify
				session.clear_repo_job(f.root)
				assert(ok, err)
			end,
		},
		{
			"test_svn_status_timeout_zero_and_switch_guards",
			function()
				h.require_svn("SVN status timeout and switch tests require SVN")
				local svn = require("lazyvcs.backends.svn")
				local switch = require("lazyvcs.source_control.switch")
				local f = h.make_svn_fixture()

				local done, result, status_err
				svn.changed_files_async(f.root, function(res, err)
					result, status_err, done = res, err, true
				end, { timeout_ms = 0 })
				ctx.wait_for(function()
					return done == true
				end, "svn changed_files_async with timeout_ms=0 did not finish", 15000)
				assert(result and not status_err, tostring(status_err))
				assert(#result >= 1, "expected sample.txt in SVN changed files")

				local collect_res, collect_err
				switch.collect_async({ root = f.root, vcs = "svn", name = "repo" }, function(args, _, cb)
					if args[1] == "svn" and args[2] == "info" then
						return cb({
							code = 0,
							stdout = '<info><entry kind="dir" revision="1"><url>'
								.. h.file_url(f.repo)
								.. "/trunk</url><repository><root>"
								.. h.file_url(f.repo)
								.. "</root></repository></entry></info>",
							stderr = "",
						})
					end
					return cb(nil, "svn: E170013: Unable to connect")
				end, function(res, err)
					collect_res, collect_err = res, err
				end)
				assert(
					not collect_res and tostring(collect_err):find("Unable to connect", 1, true),
					tostring(collect_err)
				)

				local util = require("lazyvcs.util")
				local system_start = util.system_start
				local ok, err = xpcall(function()
					local switch_args, after_called, notice
					---@diagnostic disable-next-line: duplicate-set-field
					util.system_start = function(args, run_opts, cb)
						if args[1] == "svn" and args[2] == "switch" then
							switch_args = args
							cb({ code = 0, stdout = "", stderr = "" })
							return { kill = function() end }
						end
						return system_start(args, run_opts, cb)
					end
					local function run_manual_svn(value)
						switch_args, after_called, notice = nil, false, nil
						switch.open_async({ root = f.root, vcs = "svn", name = "repo" }, {
							select = function(items, _, cb)
								for _, item in ipairs(items) do
									if item.action == "svn_switch_url" then
										return cb(item)
									end
								end
								cb(nil)
							end,
							input = function(_, cb)
								cb(value)
							end,
							notify = function(msg)
								notice = msg
							end,
							after_mutation = function()
								after_called = true
							end,
						}, function(args, run_opts, cb)
							return util.system_start(args, { cwd = f.root, timeout = run_opts.timeout_ms }, cb)
						end)
					end

					for _, invalid in ipairs({ "-r1", "^branches/next" }) do
						run_manual_svn(invalid)
						ctx.wait_for(function()
							return notice ~= nil
						end, "expected validation error for manual SVN target " .. invalid, 15000)
						assert(switch_args == nil, "invalid manual SVN target must not run svn switch: " .. invalid)
					end

					run_manual_svn("^/branches/next")
					ctx.wait_for(function()
						return after_called
					end, "relative SVN target ^/branches/next did not invoke svn switch", 15000)
					assert(notice == nil, "unexpected notice for ^/branches/next: " .. tostring(notice))
					assert(
						vim.deep_equal(switch_args, { "svn", "switch", "--", "^/branches/next", f.root }),
						vim.inspect(switch_args)
					)
				end, debug.traceback)
				util.system_start = system_start
				assert(ok, err)
			end,
		},
		{
			"test_core_comparison_read_file_chunked",
			function()
				local comparison = require("lazyvcs.backends.comparison")
				local Task = require("lazyvcs.backends.task")
				local path = h.tempdir() .. "/chunked.bin"
				local payload = "HEAD\0" .. string.rep("0123456789abcdef\n", 16) .. "TAIL"
				local fd = assert(io.open(path, "wb"))
				assert(fd:write(payload))
				fd:close()

				local orig_read = uv.fs_read
				local reads = 0
				local done, got_bytes, got_err
				local ok, err = xpcall(function()
					---@diagnostic disable-next-line: duplicate-set-field
					uv.fs_read = function(fd, size, offset, cb)
						reads = reads + 1
						return orig_read(fd, math.min(size, 7), offset, cb)
					end
					local task = Task.new(function(bytes, read_err)
						got_bytes, got_err, done = bytes, read_err, true
					end)
					comparison.read_file(task, path, function(...)
						task:finish(...)
					end)
					ctx.wait_for(function()
						return done == true
					end, "comparison.read_file did not finish", 15000)
					assert(got_bytes == payload and not got_err, tostring(got_err))
					assert(reads > 20, "expected multi-chunk reads, got " .. tostring(reads))

					local orig_close, orig_notify = uv.fs_close, vim.notify
					local ok_err, err_msg = xpcall(function()
						local closed_fds, notices = {}, {}
						local bad_task = Task.new(function() end)
						---@diagnostic disable-next-line: duplicate-set-field
						uv.fs_close = function(open_fd)
							closed_fds[open_fd] = true
							---@diagnostic disable-next-line: return-type-mismatch
							return orig_close(open_fd)
						end
						---@diagnostic disable-next-line: duplicate-set-field
						uv.fs_read = function(_, _, _, cb)
							vim.schedule(function()
								---@type any
								local invalid_chunk = true
								cb(nil, invalid_chunk)
							end)
							return {}
						end
						---@diagnostic disable-next-line: duplicate-set-field
						vim.notify = function(msg, level)
							notices[#notices + 1] = { msg = msg, level = level }
						end
						vim.v.errmsg = ""
						comparison.read_file(bad_task, path, function()
							bad_task:finish()
						end)
						ctx.wait_for(function()
							return #notices == 1 and not bad_task:is_active()
						end, "comparison.read_file error did not notify and kill task", 15000)
						assert(vim.v.errmsg == "", "fs_read callback error escaped: " .. vim.v.errmsg)
						assert(
							notices[1].level == vim.log.levels.ERROR
								and tostring(notices[1].msg):find("^Comparison read:") ~= nil,
							vim.inspect(notices)
						)
						assert(next(closed_fds) ~= nil, "fs_read callback error leaked open fd")
					end, debug.traceback)
					uv.fs_close, vim.notify = orig_close, orig_notify
					assert(ok_err, err_msg)
				end, debug.traceback)
				uv.fs_read = orig_read
				assert(ok, err)
			end,
		},
		{
			"test_blame_non_vcs_error_and_timer_cleanup",
			function()
				local blame = require("lazyvcs.blame")
				local config = require("lazyvcs.config")
				local saved_config = vim.deepcopy(config.get())
				require("lazyvcs").setup({ signs = { enabled = false }, blame = { delay_ms = 5000, persist = false } })
				local scratch = api.nvim_create_buf(false, true)
				vim.bo[scratch].buftype = "nofile"
				api.nvim_win_set_buf(0, scratch)
				local plain = h.tempdir() .. "/plain.txt"
				h.write_file(plain, "not versioned\n")
				local notices = {}
				local notify = vim.notify
				local ok, err = xpcall(function()
					---@diagnostic disable-next-line: duplicate-set-field
					vim.notify = function(msg)
						notices[#notices + 1] = msg
					end
					vim.v.errmsg = ""
					assert(not blame.blame(), "blame() must return false on non-file buffer")
					assert(not blame.blame_split(), "blame_split() must return false on non-file buffer")
					assert(#notices >= 2, "expected notifications on non-file blame calls")

					notices = {}
					vim.cmd.edit(vim.fn.fnameescape(plain))
					local plain_buf = api.nvim_get_current_buf()
					blame.blame_split()
					ctx.wait_for(function()
						return #notices >= 1 and blame._test_blame_views()[plain_buf] == nil
					end, "non-VCS blame_split did not notify and close", 15000)
					assert(vim.v.errmsg == "", vim.v.errmsg)

					local f = h.make_git_fixture()
					vim.cmd.edit(vim.fn.fnameescape(f.file))
					local buf = api.nvim_get_current_buf()
					assert(require("lazyvcs.backends").resolve(f.file))
					blame.blame_clear()
					assert(blame.blame())
					local view = blame._test_inline_state().views[buf]
					assert(view ~= nil and view.timer ~= nil, "expected active delay timer on inline blame")
					blame.blame_clear()
					assert(blame._test_inline_state().views[buf] == nil, "blame_clear left inline view/timer active")
				end, debug.traceback)
				vim.notify = notify
				pcall(blame.blame_clear)
				config.setup(saved_config)
				assert(ok, err)
			end,
		},
		{
			"test_core_patch_enter_listed_and_split_winbar",
			function()
				local patch = require("lazyvcs.patch")
				local f = h.make_git_fixture()
				require("lazyvcs.commands").setup()
				vim.cmd.lcd(f.root)
				local task = patch.open({ path = f.root })
				local patch_buf = api.nvim_get_current_buf()
				local patch_win = api.nvim_get_current_win()
				ctx.wait_for(function()
					return task.done
				end, "patch.open did not finish", 15000)

				local ok, err = xpcall(function()
					local rows = api.nvim_buf_get_lines(patch_buf, 0, -1, false)
					local row
					for i, text in ipairs(rows) do
						if text == "+changed" then
							row = i
						end
					end
					assert(row, "missing +changed line in patch buffer")
					api.nvim_win_set_cursor(patch_win, { row, 0 })
					keys("<CR>")
					local target_buf = api.nvim_get_current_buf()
					assert(api.nvim_buf_get_name(target_buf) == f.file)
					assert(vim.bo[target_buf].buflisted, "patch <CR> left opened buffer unlisted")

					vim.cmd("vertical LazyVCS patch")
					local split_win = api.nvim_get_current_win()
					local split_task_buf = api.nvim_get_current_buf()
					ctx.wait_for(function()
						return api.nvim_buf_get_name(split_task_buf):match("^lazyvcs://patch/") ~= nil
							and vim.wo[split_win].winbar ~= ""
							and not vim.wo[split_win].winbar:find("LOADING", 1, true)
					end, "vertical patch split lost its winbar", 15000)
					assert(vim.wo[split_win].winbar ~= "", "vertical patch split winbar was empty")
				end, debug.traceback)

				if package.loaded["lazyvcs.patch"] then
					for _, buf in ipairs(api.nvim_list_bufs()) do
						if api.nvim_buf_get_name(buf):match("^lazyvcs://patch/") then
							pcall(api.nvim_buf_delete, buf, { force = true })
						end
					end
				end
				assert(ok, err)
			end,
		},
		{
			"test_core_compare_collapsed_absent_rail_winbar_and_jump_after_refresh",
			function()
				local compare = require("lazyvcs.compare")
				local util = require("lazyvcs.util")
				local f = h.make_git_fixture()
				local base = {}
				for i = 1, 40 do
					base[i] = "line " .. i
				end
				h.write_file(f.file, table.concat(base, "\n") .. "\n")
				h.exec({ "git", "add", "sample.txt" }, f.root)
				h.exec({ "git", "commit", "-m", "multi-line base" }, f.root)
				base[10] = "changed 10"
				base[35] = "changed 35"
				h.write_file(f.file, table.concat(base, "\n") .. "\n")
				h.write_file(f.root .. "/added.txt", "brand new\n")
				h.exec({ "git", "add", "added.txt" }, f.root)

				require("lazyvcs").setup({ signs = { enabled = false }, blame = { persist = false }, debounce_ms = 10 })
				vim.cmd.edit(vim.fn.fnameescape(f.file))
				local s = assert(compare.open({ path = f.root, base = "HEAD", editable = false }))
				local ok, err = xpcall(function()
					ctx.wait_for(function()
						return s.mode == "text" and s.preview_result and not s.job
					end, "compare did not load", 15000)

					api.nvim_set_current_win(s.sidewin)
					api.nvim_win_set_cursor(s.sidewin, { assert(s.row_by_path["added.txt"]), 0 })
					keys("<CR>")
					ctx.wait_for(function()
						return s.mode == "text"
							and s.shown_item
							and s.shown_item.relpath == "added.txt"
							and not s.preview_job
					end, "added.txt did not load", 15000)
					assert(s.rail and s.rail.win == s.leftwin and not s.rail_expanded, "expected collapsed left rail")
					local left_winbar = tostring(util.get_win_option(s.leftwin, "winbar"))
					assert(
						not left_winbar:find("<fd", 1, true),
						"collapsed rail leaked <fd winbar artifact: " .. left_winbar
					)

					api.nvim_set_current_win(s.sidewin)
					api.nvim_win_set_cursor(s.sidewin, { assert(s.row_by_path["sample.txt"]), 0 })
					keys("<CR>")
					ctx.wait_for(function()
						return s.mode == "text"
							and s.shown_item
							and s.shown_item.relpath == "sample.txt"
							and not s.preview_job
					end, "sample.txt did not load", 15000)
					compare.refresh(s)
					ctx.wait_for(function()
						return not s.job and not s.preview_job and s.mode == "text"
					end, "compare refresh did not finish", 15000)
					api.nvim_set_current_win(s.rightwin)
					api.nvim_win_set_cursor(s.rightwin, { 1, 0 })
					keys("]v")
					assert(
						api.nvim_win_get_cursor(s.rightwin)[1] >= 10,
						"expected ]v to jump to changed hunk after refresh"
					)
				end, debug.traceback)
				pcall(compare.close, s)
				assert(ok, err)
			end,
		},
		{
			"test_core_patch_hunk_keymaps_disable_and_protect_fixed_controls",
			function()
				local patch = require("lazyvcs.patch")
				local config = require("lazyvcs.config")
				local saved_config = vim.deepcopy(config.get())
				local f = h.make_git_fixture()

				local function open_patch_and_wait()
					local task = patch.open({ path = f.root })
					local buf = api.nvim_get_current_buf()
					local win = api.nvim_get_current_win()
					ctx.wait_for(function()
						return task.done
					end, "patch.open did not finish", 15000)
					return buf, win
				end

				local function close_patch(buf)
					if api.nvim_buf_is_valid(buf) then
						pcall(api.nvim_buf_delete, buf, { force = true })
					end
				end

				local ok, err = xpcall(function()
					require("lazyvcs").setup({ keymaps = { next_hunk = false, prev_hunk = false } })
					local disabled_buf, disabled_win = open_patch_and_wait()
					assert(vim.tbl_isempty(vim.fn.maparg("]v", "n", false, true)), "disabled next_hunk remained mapped")
					assert(vim.tbl_isempty(vim.fn.maparg("[v", "n", false, true)), "disabled prev_hunk remained mapped")
					local disabled_winbar = vim.wo[disabled_win].winbar
					assert(
						disabled_winbar:match("<CR> file$") ~= nil,
						"disabled hunk keymaps still shown in winbar: " .. disabled_winbar
					)
					close_patch(disabled_buf)

					require("lazyvcs").setup({ keymaps = { next_hunk = "Y", prev_hunk = "gf" } })
					local protected_buf, protected_win = open_patch_and_wait()
					assert(
						vim.fn.maparg("Y", "n", false, true).desc == "Copy whole patch",
						"keymaps.next_hunk overwrote Y copy control"
					)
					assert(
						vim.fn.maparg("gf", "n", false, true).desc == "Open patch file",
						"keymaps.prev_hunk overwrote gf control"
					)
					local protected_winbar = vim.wo[protected_win].winbar
					assert(
						protected_winbar:match("<CR> file$") ~= nil,
						"conflicting hunk keymaps still shown in winbar: " .. protected_winbar
					)
					close_patch(protected_buf)

					require("lazyvcs").setup({ keymaps = { next_hunk = "]v", prev_hunk = "[v" } })
					local active_buf, active_win = open_patch_and_wait()
					assert(
						vim.wo[active_win].winbar:find("]v/[v hunk", 1, true) ~= nil,
						"default hunk hint missing before reload: " .. vim.wo[active_win].winbar
					)
					require("lazyvcs").setup({ keymaps = { next_hunk = "]x", prev_hunk = "[x" } })
					h.write_file(f.file, "one\nchanged\nextra\nthree\n")
					keys("R")
					ctx.wait_for(function()
						return vim.wo[active_win].winbar:find("+2 -1", 1, true) ~= nil
					end, "patch reload did not finish", 15000)
					local reloaded_winbar = vim.wo[active_win].winbar
					assert(
						reloaded_winbar:find("]v/[v hunk", 1, true) ~= nil,
						"reload hint drifted from installed mappings: " .. reloaded_winbar
					)
					assert(
						not reloaded_winbar:find("]x/[x", 1, true),
						"reload hint advertised unmapped keys: " .. reloaded_winbar
					)
					assert(
						vim.fn.maparg("]v", "n", false, true).desc == "Next patch hunk",
						"existing ]v mapping was not preserved"
					)
					assert(vim.tbl_isempty(vim.fn.maparg("]x", "n", false, true)), "]x should not be mapped on reload")
					close_patch(active_buf)
				end, debug.traceback)

				for _, buf in ipairs(api.nvim_list_bufs()) do
					if api.nvim_buf_get_name(buf):match("^lazyvcs://patch/") then
						pcall(api.nvim_buf_delete, buf, { force = true })
					end
				end
				config.setup(saved_config)
				assert(ok, err)
			end,
		},
	}
end
