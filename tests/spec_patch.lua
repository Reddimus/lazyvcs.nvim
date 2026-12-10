return function(ctx)
	local h, p = ctx.helpers, require("patch_helpers")
	local patch = require("lazyvcs.patch")
	local write, read, keys = h.write_bytes, h.read_bytes, h.feed
	local get, ui, wait, contains, lacks = p.text, p.view, p.wait, p.contains, p.lacks
	local fixture = h.make_git_fixture
	local guarded = h.case_with(function(fn)
		return function()
			local cwd, config = vim.fn.getcwd(), require("lazyvcs.config")
			local original = vim.deepcopy(config.get())
			local group = vim.api.nvim_create_augroup("lazyvcs_patch_tests", { clear = true })
			h.defer(function()
				vim.api.nvim_del_augroup_by_id(group)
				h.wipe_patch_buffers()
				for _, module in ipairs({ "lazyvcs.compare", "lazyvcs.source_control.native" }) do
					if package.loaded[module] then
						pcall(require(module).close)
					end
				end
				vim.cmd.cd(cwd)
				config.setup(original)
			end)
			fn()
		end
	end)
	local cases = {}
	local function case(name, fn)
		cases[#cases + 1] = guarded("test_patch_" .. name, fn)
	end
	-- Opens the sidebar on `root` and waits for its repository to load.
	local function sidebar_on(root)
		local state = require("lazyvcs.source_control.native").open({ path = root })
		wait(function()
			return state.lazyvcs_repo_cache and state.lazyvcs_repo_cache[root] and not state.lazyvcs_discovering
		end)
		return state
	end
	-- Chooses "Show patch" from the sidebar's repository actions, recording the options
	-- it passes to the public patch API, which runs `open` (nothing when nil).
	local function show_patch(state, root, open)
		local public, options = require("lazyvcs"), nil
		h.stub(require("lazyvcs.picker"), "select", function(items, _, done)
			for _, item in ipairs(items) do
				if item.label == "Show patch" then
					return done(item)
				end
			end
		end)
		h.stub(public, "patch", function(opts)
			options = opts
			return open and open(opts)
		end)
		require("lazyvcs.source_control.ops").repo_action_picker(state, { type = "repo", extra = { repo_root = root } })
		return assert(options, "Show patch was not chosen")
	end
	case("git_staged_and_unstaged_against_head", function()
		local f = fixture()
		write(f.root .. "/staged.txt", "staged\n")
		h.exec({ "git", "add", "staged.txt" }, f.root)
		write(f.root .. "/staged.txt", "staged and unstaged\n")
		local text = get(f.root)
		contains(text, "+changed", "+staged and unstaged")
		lacks(text, "+staged\n")
	end)
	case("git_subdirectory_cwd_is_literal_and_root_relative", function()
		local f = fixture()
		local name = vim.fn.has("win32") == 1 and "space é" or "space é*?"
		local dir = f.root .. "/" .. name
		vim.fn.mkdir(dir)
		write(dir .. "/-file.txt", "subtree\n")
		vim.cmd.lcd(dir)
		local text = get(nil)
		contains(text, "b/" .. name .. "/-file.txt")
		lacks(text, "sample.txt")
		assert(get(dir, { include_untracked = false }) == "")
	end)
	case("git_two_repositories_in_path_order", function()
		local f = h.make_git_source_control_fixture()
		write(f.git_clean .. "/new.txt", "second\n")
		local text = get(f.root)
		local a = assert(text:find("# Repository: " .. f.git_dirty, 1, true))
		local b = assert(text:find("# Repository: " .. f.git_clean, 1, true))
		assert(a < b)
		contains(text, "+changed", "+second")
	end)
	case("git_untracked_nested_repository_stays_with_its_owner", function()
		local f = fixture()
		write(f.root .. "/ordinary.txt", "outer ordinary addition\n")
		vim.fn.mkdir(f.root .. "/normal-dir")
		write(f.root .. "/normal-dir/leaf [x].txt", "outer directory leaf\n")
		local inner = f.root .. "/inner"
		h.exec({ "git", "init", inner }, f.root)
		write(inner .. "/staged.txt", "inner staged content\n")
		h.exec({ "git", "add", "staged.txt" }, inner)
		write(inner .. "/new.txt", "inner untracked content\n")
		local listing = h.exec({ "git", "ls-files", "-z", "--others", "--exclude-standard" }, f.root)
		contains(listing, "inner/\0", "normal-dir/leaf [x].txt\0")
		local selected = get(inner)
		contains(selected, "+inner staged content", "+inner untracked content")
		lacks(selected, "sample.txt", "outer ordinary addition")
		local text = get(f.root)
		contains(text, "+changed", "+outer ordinary addition", "+outer directory leaf", "b/normal-dir/leaf [x].txt")
		lacks(text, "inner staged content", "inner untracked content")
	end)
	case("git_unborn_head_staged_files", function()
		local root = h.tempdir()
		h.exec({ "git", "init" }, root)
		write(root .. "/new.txt", "first\n")
		h.exec({ "git", "add", "new.txt" }, root)
		contains(get(root), "+first")
	end)
	case("git_unborn_sha256", function()
		local root = h.tempdir()
		local result = vim.system({ "git", "init", "--object-format=sha256" }, { cwd = root }):wait()
		h.skip_if(result.code ~= 0, "Git does not support SHA-256 repositories")
		write(root .. "/new.txt", "sha256\n")
		h.exec({ "git", "add", "new.txt" }, root)
		contains(get(root), "+sha256")
	end)
	case("git_untracked_on_off_and_ignored", function()
		local f = fixture()
		write(f.root .. "/new.txt", "untracked\n")
		write(f.root .. "/.gitignore", "ignored.txt\n")
		write(f.root .. "/ignored.txt", "ignored\n")
		contains(get(f.root), "+untracked")
		lacks(get(f.root), "b/ignored.txt")
		lacks(get(f.root, { include_untracked = false }), "new.txt")
	end)
	case("git_binary_diagnostic", function()
		local f = fixture()
		write(f.root .. "/binary", "a\0b")
		contains(get(f.root), "Binary files /dev/null and b/binary differ")
	end)
	case("output_cap_stops_commands", function()
		local f = fixture()
		write(f.root .. "/new.txt", "must not read this section\n")
		h.stub(patch, "_test_output_limit", 32)
		local process, calls = require("lazyvcs.backends.process"), {}
		local start = process.start
		h.stub(process, "start", function(args, opts, done)
			calls[#calls + 1] = table.concat(args, " ")
			assert(opts.output_limit_bytes or args[2] == "rev-parse" or args[1] == "svn")
			return start(args, opts, done)
		end)
		local text = get(f.root)
		contains(text, "\n# lazyvcs: output truncated at 16 MiB\n")
		assert(#text <= 32 + 1 + #"# lazyvcs: output truncated at 16 MiB\n")
		lacks(table.concat(calls, "\n"), "ls-files")
	end)
	case("cancel_api_suppresses_callback", function()
		local f = fixture()
		local called = false
		local task = require("lazyvcs").patch({
			path = f.root,
			on_done = function()
				called = true
			end,
		})
		task:cancel()
		-- Give a wrongly delivered result time to arrive.
		vim.wait(100, function()
			return false
		end)
		assert(not called)
	end)
	case("cancel_buffer_close_suppresses_late_result", function()
		local f = fixture()
		local late, child
		h.stub(require("lazyvcs.backends"), "patch_repository_async", function(_, _, _, done)
			late = done
			child = require("lazyvcs.backends.task").new()
			return child
		end)
		local task = patch.open({ path = f.root })
		local buf = vim.api.nvim_get_current_buf()
		wait(function()
			return late ~= nil
		end)
		vim.api.nvim_buf_delete(buf, { force = true })
		late(true)
		assert(task.cancelled and child.cancelled)
	end)
	case("rerun_supersedes_previous_and_reuses_buffer", function()
		local f = fixture()
		local callbacks, appends, children = {}, {}, {}
		h.stub(require("lazyvcs.backends"), "patch_repository_async", function(_, _, opts, done)
			callbacks[#callbacks + 1], appends[#appends + 1] = done, opts.append
			children[#children + 1] = require("lazyvcs.backends.task").new()
			return children[#children]
		end)
		local first = patch.open({ path = f.root })
		local buf, win = vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win()
		wait(function()
			return #callbacks == 1
		end)
		contains(vim.api.nvim_buf_get_lines(buf, 0, -1, false)[1], "Loading patch")
		contains(vim.wo.winbar, "LOADING")
		local second = patch.open({ path = f.root })
		assert(vim.api.nvim_get_current_buf() == buf and vim.api.nvim_get_current_win() == win)
		wait(function()
			return #callbacks == 2
		end)
		assert(first.cancelled and children[1].cancelled)
		appends[2]("new run\n")
		callbacks[2](true)
		appends[1]("stale run\n")
		callbacks[1](true)
		wait(function()
			return second.done
		end)
		assert(vim.api.nvim_buf_get_lines(buf, 0, -1, false)[1] == "new run")
	end)
	case("enter_opens_new_side_line", function()
		local f = fixture()
		local editor = vim.api.nvim_get_current_win()
		p.go_to(select(2, ui(f.root)), "+changed")
		keys("<CR>")
		assert(vim.api.nvim_get_current_win() == editor)
		assert(vim.api.nvim_buf_get_name(0) == f.file)
		assert(vim.api.nvim_win_get_cursor(0)[1] == 2)
		if vim.fn.has("win32") == 0 then
			write(f.file, "one\ntwo\nthree\n")
			assert(vim.uv.fs_chmod(f.file, 493))
			ui(f.root)
			vim.api.nvim_win_set_cursor(0, { 1, 0 })
			keys("gf")
			assert(vim.api.nvim_buf_get_name(0) == f.file)
		end
	end)
	-- Opens each of `lines` in the SVN fixture's patch and checks that <CR> lands on
	-- the first line of the file rather than a text hunk's position.
	local function property_rows_open_first_line(f, lines, msg)
		for _, line in ipairs(lines) do
			local _, rows = ui(f.root)
			contains(vim.wo.winbar, "+1 -1")
			p.go_to(
				vim.tbl_map(function(row)
					return (row:gsub("\r$", ""))
				end, rows),
				line
			)
			keys("<CR>")
			assert(vim.api.nvim_buf_get_name(0) == f.file)
			assert(vim.api.nvim_win_get_cursor(0)[1] == 1, msg)
		end
	end
	case("svn_properties_do_not_count_as_text_or_reuse_hunk_lines", function()
		local f = h.make_svn_fixture()
		h.exec({ "svn", "propset", "test:note", "property value", f.file }, f.root)
		property_rows_open_first_line(f, { "+property value" }, "property row inherited a text hunk position")
	end)
	case("svn_property_header_values_do_not_change_text_counts", function()
		local f = h.make_svn_fixture()
		h.exec({ "svn", "revert", f.file }, f.root)
		local value_file = h.tempdir() .. "/property-value"
		write(value_file, "-- old property\n")
		h.exec({ "svn", "propset", "test:note", "-F", value_file, f.file }, f.root)
		h.exec({ "svn", "commit", "-m", "property baseline", f.file }, f.root)
		write(value_file, "++ new property\n")
		h.exec({ "svn", "propset", "test:note", "-F", value_file, f.file }, f.root)
		write(f.file, "one\nchanged\nthree\n")
		local lines = { "--- old property", "+++ new property" }
		property_rows_open_first_line(f, lines, "property value became a text header")
		write(f.file, "one\ntwo\nthree\n")
		ui(f.root)
		contains(vim.wo.winbar, "+0 -0")
	end)
	case("hunk_navigation_counts", function()
		local f = fixture()
		local base = {}
		for i = 1, 40 do
			base[i] = tostring(i)
		end
		write(f.file, table.concat(base, "\n") .. "\n")
		h.exec({ "git", "add", "sample.txt" }, f.root)
		h.exec({ "git", "commit", "-m", "lines" }, f.root)
		base[2], base[20], base[39] = "a", "b", "c"
		write(f.file, table.concat(base, "\n") .. "\n")
		local _, rows = ui(f.root)
		local hunks = {}
		for i, text in ipairs(rows) do
			hunks[#hunks + 1] = text:match("^@@") and i or nil
		end
		assert(#hunks == 3)
		vim.api.nvim_win_set_cursor(0, { 1, 0 })
		for _, step in ipairs({ { "2]v", 2 }, { "]v", 3 }, { "2[v", 1 } }) do
			keys(step[1])
			assert(vim.api.nvim_win_get_cursor(0)[1] == hunks[step[2]], step[1])
		end
	end)
	-- Y and "aY copy the whole patch text.
	local function check_yank(text)
		keys("Y")
		assert(vim.fn.getreg('"') == text, "Y must copy the whole patch")
		keys('"aY')
		assert(vim.fn.getreg("a") == text, "Y must respect v:register")
	end
	case("yank_and_write_exact_raw_bytes", function()
		local f = fixture()
		write(f.file, "one\r\nchanged\255\r\nthree\r\n")
		local text = get(f.root)
		local buf = ui(f.root)
		check_yank(text)
		local out = h.tempdir() .. "/patch.diff"
		vim.cmd("write! " .. vim.fn.fnameescape(out))
		assert(read(out) == text)
		assert(not vim.bo[buf].modifiable and vim.bo[buf].filetype == "diff")
	end)
	case("regression_yank_operator_and_whole_patch_Y", function()
		local f = fixture()
		local text = get(f.root)
		local _, rows = ui(f.root)
		vim.api.nvim_win_set_cursor(0, { 1, 0 })
		vim.cmd("normal! yy")
		assert(vim.fn.getreg('"') == rows[1] .. "\n", "normal! yy must yank one patch line")
		keys("yy")
		assert(vim.fn.getreg('"') == rows[1] .. "\n", "mapped yy must retain the yank operator")
		check_yank(text)
	end)
	case("regression_sidebar_splits_preferred_editor", function()
		local f = fixture()
		vim.cmd("vnew")
		local editor = vim.api.nvim_get_current_win()
		local state = sidebar_on(f.root)
		assert(state.editor_winid == editor)
		local side = state.winid
		local buf, width, height =
			vim.api.nvim_win_get_buf(side), vim.api.nvim_win_get_width(side), vim.api.nvim_win_get_height(side)
		local pos = vim.fn.win_screenpos(side)
		vim.api.nvim_set_current_win(side)
		local options = show_patch(state, f.root, require("lazyvcs").patch)
		local win = vim.api.nvim_get_current_win()
		assert(vim.api.nvim_win_get_width(win) ~= width, "patch split the sidebar column")
		assert(vim.api.nvim_win_get_width(side) == width and vim.api.nvim_win_get_height(side) == height)
		assert(vim.api.nvim_win_get_buf(side) == buf and vim.deep_equal(vim.fn.win_screenpos(side), pos))
		assert(vim.fn.win_screenpos(win)[2] == vim.fn.win_screenpos(editor)[2])
		assert(vim.fn.win_screenpos(win)[1] < vim.fn.win_screenpos(editor)[1])
		assert(options.editor_winid == editor, "Show patch must pass the sidebar's editor")
	end)
	case("regression_compare_opens_new_tab", function()
		local f = fixture()
		local compare = require("lazyvcs.compare")
		local s = assert(compare.open({ path = f.root, base = "HEAD", editable = false }))
		wait(function()
			return s.preview_result and not s.preview_job and not s.job
		end)
		vim.api.nvim_set_current_win(s.rightwin)
		local tab, wins = vim.api.nvim_get_current_tabpage(), vim.api.nvim_tabpage_list_wins(0)
		local tabs = #vim.api.nvim_list_tabpages()
		ui(f.root)
		assert(vim.api.nvim_get_current_tabpage() ~= tab, "patch must leave the Compare tab")
		assert(#vim.api.nvim_list_tabpages() == tabs + 1)
		assert(vim.deep_equal(vim.api.nvim_tabpage_list_wins(tab), wins), "patch changed Compare windows")
		compare.close(s)
	end)
	case("regression_vertical_splits_current_plugin_window", function()
		local f = fixture()
		local state = require("lazyvcs.source_control.native").open({ path = f.root })
		vim.api.nvim_set_current_win(state.winid)
		local tab, pos = vim.api.nvim_get_current_tabpage(), vim.fn.win_screenpos(state.winid)
		local height = vim.api.nvim_win_get_height(state.winid)
		require("lazyvcs.commands").setup()
		vim.cmd("vertical LazyVCS patch " .. vim.fn.fnameescape(f.root))
		local win = vim.api.nvim_get_current_win()
		assert(vim.api.nvim_get_current_tabpage() == tab)
		assert(vim.fn.win_screenpos(win)[1] == pos[1] and vim.api.nvim_win_get_height(win) == height)
		assert(vim.api.nvim_win_get_height(state.winid) == height)
		assert(vim.fn.win_screenpos(win)[2] ~= vim.fn.win_screenpos(state.winid)[2])
	end)
	case("regression_clears_inherited_window_options", function()
		local f = fixture()
		local origin = vim.api.nvim_get_current_win()
		local util = require("lazyvcs.util")
		local names = { "winbar", "statusline", "winfixwidth", "scrollbind", "cursorbind", "diff" }
		local original, defaults = util.capture_win_options(origin, names), {}
		for _, name in ipairs(names) do
			defaults[name] = vim.api.nvim_get_option_value(name, { win = origin, scope = "global" })
		end
		h.defer(function()
			util.diff_off(origin)
			for name, value in pairs(defaults) do
				vim.api.nvim_set_option_value(name, value, { win = origin, scope = "global" })
			end
			util.set_win_options(origin, original)
		end)
		-- :set and vim.wo set the defaults copied by :new as well as local values.
		for name, value in pairs({
			winbar = "COMPARE | WORKTREE",
			statusline = "LIVE DIFF",
			winfixwidth = true,
			scrollbind = true,
			cursorbind = true,
			diff = true,
		}) do
			vim.wo[origin][name] = value
		end
		local inherited
		vim.api.nvim_create_autocmd("FileType", {
			group = "lazyvcs_patch_tests",
			pattern = "diff",
			callback = function()
				if vim.api.nvim_buf_get_name(0):match("^lazyvcs://patch/") then
					inherited = util.capture_win_options(vim.api.nvim_get_current_win(), names)
				end
			end,
		})
		ui(f.root, { smods = { vertical = true } })
		assert(
			inherited and inherited.winbar == "" and inherited.statusline == "",
			"patch inherited a window label: " .. vim.inspect(inherited)
		)
		assert(
			not inherited.winfixwidth and not inherited.scrollbind and not inherited.cursorbind and not inherited.diff
		)
	end)
	case("regression_winbar_cleared_after_enew", function()
		local f = fixture()
		local buf = ui(f.root)
		local win = vim.api.nvim_get_current_win()
		contains(vim.wo[win].winbar, "PATCH |")
		-- Reproduce a winbar provider carrying its last render across BufWinEnter.
		local title = vim.wo[win].winbar
		vim.api.nvim_create_autocmd("BufWinEnter", {
			group = "lazyvcs_patch_tests",
			once = true,
			callback = function()
				require("lazyvcs.util").set_win_option(win, "winbar", title)
			end,
		})
		vim.cmd("enew")
		wait(function()
			return vim.wo[win].winbar == ""
		end, "PATCH winbar survived :enew", 1000)
		assert(not vim.api.nvim_buf_is_valid(buf), "hidden patch buffer must be wiped")
	end)
	for vcs, make in pairs({ git = fixture, svn = h.make_svn_fixture }) do
		case("regression_" .. vcs .. "_repository_root_path", function()
			local f = make()
			assert(require("lazyvcs.util").relative_literal_path(f.root, f.root) == ".")
			contains(get(f.root), "+changed")
		end)
	end
	case("git_apply_check_at_head", function()
		local f = fixture()
		for _, name in ipairs({ "space é.txt", "-leading.txt", "empty.txt" }) do
			write(f.root .. "/" .. name, name == "empty.txt" and "" or "new\nlast")
		end
		local text = get(f.root)
		local parent = h.tempdir()
		h.exec({ "git", "clone", f.root, parent .. "/clone" }, parent)
		write(parent .. "/patch.diff", text)
		h.exec({ "git", "apply", "--check", parent .. "/patch.diff" }, parent .. "/clone")
	end)
	case("no_changes_and_no_callback_window", function()
		local f = fixture()
		write(f.file, "one\ntwo\nthree\n")
		local wins = #vim.api.nvim_list_wins()
		assert(get(f.root) == "")
		assert(#vim.api.nvim_list_wins() == wins)
		local _, rows = ui(f.root)
		assert(rows[1] == "")
		contains(vim.wo.winbar, "No changes under " .. f.root)
	end)
	case("not_a_repository", function()
		local root = h.tempdir()
		local text, err = p.collect(root)
		assert(text == nil and err == "No Git or SVN working copy under " .. root, err)
		local errors = {}
		h.stub(vim, "notify", function(message, level)
			errors[#errors + 1] = { message, level }
		end)
		local _, rows = ui(root)
		assert(rows[1] == err)
		assert(errors[#errors][2] == vim.log.levels.ERROR)
	end)
	case("command_modifiers_completion_and_default_split", function()
		local f = fixture()
		vim.cmd.lcd(f.root)
		require("lazyvcs.commands").setup()
		local editor = vim.api.nvim_get_current_win()
		vim.cmd("LazyVCS patch")
		assert(vim.fn.win_screenpos(vim.api.nvim_get_current_win())[1] < vim.fn.win_screenpos(editor)[1])
		vim.api.nvim_buf_delete(0, { force = true })
		local tabs = #vim.api.nvim_list_tabpages()
		vim.cmd("tab LazyVCS patch")
		assert(#vim.api.nvim_list_tabpages() == tabs + 1)
		vim.api.nvim_buf_delete(0, { force = true })
		vim.cmd("vertical LazyVCS patch")
		assert(vim.api.nvim_win_get_width(vim.api.nvim_get_current_win()) < vim.o.columns)
		vim.api.nvim_buf_delete(0, { force = true })
		vim.fn.mkdir(f.root .. "/directory")
		write(f.root .. "/not-directory", "file\n")
		local completions = require("lazyvcs.commands")._complete("", "LazyVCS patch ")
		assert(vim.tbl_contains(completions, "directory/"))
		assert(not vim.tbl_contains(completions, "not-directory"))
	end)
	case("config_include_untracked_validation", function()
		local config = require("lazyvcs.config")
		config.setup({ patch = { include_untracked = false } })
		assert(config.get().patch.include_untracked == false)
		local f = fixture()
		write(f.root .. "/new.txt", "untracked\n")
		lacks(get(f.root), "new.txt")
		contains(get(f.root, { include_untracked = true }), "new.txt")
		assert(not pcall(config.setup, { patch = { include_untracked = "yes" } }))
		assert(not pcall(config.setup, { patch = false }))
	end)
	case("svn_modified_added_unversioned_and_dry_run", function()
		local f = h.make_svn_transfer_fixture()
		write(f.root .. "/binary", "a\0b")
		write(f.root .. "/no-eol.txt", "no newline")
		local text = get(f.root)
		contains(
			text,
			"Index: alpha.txt",
			"Index: added.txt",
			"Index: scratch.txt",
			"Index: binary",
			"Cannot display: file marked as a binary type.",
			"\\ No newline at end of file"
		)
		lacks(get(f.root, { include_untracked = false }), "Index: scratch.txt")
		local parent = h.tempdir()
		local url = vim.trim(h.exec({ "svn", "info", "--show-item", "url" }, f.root))
		h.exec({ "svn", "checkout", url, parent .. "/pristine" }, parent)
		write(parent .. "/patch.diff", text)
		local output = h.exec({ "svn", "patch", "--dry-run", parent .. "/patch.diff" }, parent .. "/pristine")
		lacks(output, "C         ")
		contains(output, "scratch.txt")
	end)
	case("svn_subdirectory_cwd_and_unversioned_tree_ignores", function()
		local f = h.make_svn_transfer_fixture()
		vim.fn.mkdir(f.root .. "/sub")
		write(f.root .. "/sub/tracked", "old\n")
		h.exec({ "svn", "add", "sub" }, f.root)
		h.exec({ "svn", "commit", "-m", "add subtree fixture" }, f.root)
		write(f.root .. "/sub/tracked", "new\n")
		vim.fn.mkdir(f.root .. "/sub/unversioned")
		write(f.root .. "/sub/unversioned/child", "child\n")
		write(f.root .. "/sub/unversioned/ignored.o", "ignore\n")
		vim.cmd.lcd(f.root .. "/sub")
		local text = get(nil)
		contains(text, "Index: sub/tracked", "Index: sub/unversioned/child")
		lacks(text, "ignored.o", "Index: alpha.txt")
	end)
	case("relative_lua_path_and_command_literal_completion", function()
		local f = fixture()
		vim.fn.mkdir(f.root .. "/literal $PATCH_UNSET é")
		write(f.root .. "/literal $PATCH_UNSET é/-new", "literal\n")
		vim.cmd.lcd(f.root)
		contains(get("literal $PATCH_UNSET é"), "+literal")
		local lead = "literal"
		local choices = require("lazyvcs.commands")._complete(lead, "vertical LazyVCS patch " .. lead)
		assert(#choices == 1)
		require("lazyvcs.commands").setup()
		vim.cmd("LazyVCS patch " .. choices[1])
		wait(function()
			return not vim.api.nvim_buf_get_lines(0, 0, 1, false)[1]:find("Loading patch", 1, true)
		end)
		contains(h.buf_text(0), "+literal")
	end)
	case("git_quoted_filename_navigation_and_apply", function()
		h.skip_if(vim.fn.has("win32") == 1, "Control and backslash filenames are POSIX only")
		local f = fixture()
		local name = 'tab\tquote"slash\\123.txt'
		write(f.root .. "/" .. name, "quoted\n")
		local text = get(f.root)
		local parent = h.tempdir()
		h.exec({ "git", "clone", f.root, parent .. "/clone" }, parent)
		write(parent .. "/patch.diff", text)
		h.exec({ "git", "apply", "--check", parent .. "/patch.diff" }, parent .. "/clone")
		p.go_to(select(2, ui(f.root)), "+quoted")
		keys("gf")
		assert(vim.api.nvim_buf_get_name(0) == f.root .. "/" .. name)
	end)
	case("reload_preserves_file_and_hunk_position", function()
		local f = fixture()
		local buf, rows = ui(f.root)
		p.go_to(rows, "+changed")
		write(f.file, "one\nchanged again\nthree\n")
		keys("R")
		wait(function()
			return h.buf_text(buf):find("+changed again", 1, true) ~= nil
		end)
		local row = vim.api.nvim_win_get_cursor(0)[1]
		assert(vim.api.nvim_buf_get_lines(buf, row - 1, row, false)[1] == "+changed again")
	end)
	case("process_overflow_uses_only_patch_marker", function()
		local f = fixture()
		write(f.file, string.rep("large line\n", 3000))
		h.stub(patch, "_test_output_limit", 128)
		local text = get(f.root)
		contains(text, "# lazyvcs: output truncated at 16 MiB\n")
		lacks(text, "truncated at least", "... [truncated")
	end)
	case("svn_empty_unversioned_and_output_cap", function()
		local f = h.make_svn_fixture()
		write(f.root .. "/empty", "")
		write(f.root .. "/large", string.rep("large\n", 4000))
		contains(get(f.root), "diff --git a/empty b/empty\nnew file mode 100644")
		h.stub(patch, "_test_output_limit", 700)
		local text = get(f.root)
		contains(text, "# lazyvcs: output truncated at 16 MiB\n")
		assert(#text <= 700 + 1 + #"# lazyvcs: output truncated at 16 MiB\n")
	end)
	case("sidebar_repository_action_opens_patch", function()
		local f = fixture()
		-- Use the same real sidebar state and picker route as the '.' action.
		assert(show_patch(sidebar_on(f.root), f.root).path == f.root)
	end)
	return cases
end
