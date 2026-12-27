return function(ctx)
	local helpers, api = ctx.helpers, vim.api
	local function observe()
		helpers.setup()
		local events = {}
		helpers.stub(require("lazyvcs.picker"), "select", function(items, options, choose)
			events[#events + 1] = { items = items, options = options, choose = choose }
		end)
		helpers.stub(require("lazyvcs.util"), "notify", function(message, level)
			events[#events + 1] = { message = message, level = level }
		end)
		return events
	end

	local function browse(events, action)
		local next_event = #events + 1
		vim.cmd("LazyVCS " .. (action or "conflicts"))
		ctx.wait_for(function()
			return events[next_event]
		end, "conflict picker did not respond", ctx.async_timeout_ms)
		return events[next_event]
	end

	local function in_directory(path)
		local cwd = vim.fn.getcwd()
		helpers.defer(function()
			vim.fn.chdir(cwd)
		end)
		vim.fn.chdir(path)
	end

	local function scratch_tab()
		vim.cmd.tabnew()
		helpers.defer(function()
			vim.cmd("tabclose!")
		end)
	end

	local function find(picker, path)
		for _, item in ipairs(assert(picker.items, picker.message)) do
			if item.path == path then
				return item
			end
		end
		error("Missing conflict: " .. path)
	end

	local function unmerged(root, stages)
		local blob = helpers.git(root, "rev-parse", "HEAD:sample.txt")
		local records = {}
		for path, mask in pairs(stages) do
			for stage in mask:gmatch("%d") do
				records[#records + 1] = ("100644 %s %s\t%s\0"):format(blob, stage, path)
			end
		end
		local result = vim.system({ "git", "update-index", "-z", "--index-info" }, {
			cwd = root,
			stdin = table.concat(records),
		}):wait()
		assert(result.code == 0, result.stderr)
	end

	return {
		helpers.case("test_conflicts_choose_unsaved_sides_as_one_undoable_edit", function()
			local events, fixture = observe(), helpers.make_git_fixture()
			scratch_tab()
			unmerged(fixture.root, { ["sample.txt"] = "123" })
			vim.cmd.edit(vim.fn.fnameescape(fixture.file))
			local buf, index = api.nvim_get_current_buf(), fixture.root .. "/.git/index"
			local saved, stages = helpers.read_bytes(fixture.file), helpers.read_bytes(index)
			local function check(block, row, key, expected)
				local text = "before\n" .. block .. "\nafter"
				api.nvim_buf_set_lines(buf, 0, -1, true, vim.split(text, "\n"))
				api.nvim_win_set_cursor(0, { row, 0 })
				vim.cmd("LazyVCS conflicts choose")
				local preview = api.nvim_get_current_buf()
				assert(preview ~= buf and vim.bo.readonly and not vim.bo.modifiable, "missing choice preview")
				helpers.eq(helpers.buf_text(buf), text)
				helpers.feed(key)
				assert(not api.nvim_buf_is_valid(preview) and api.nvim_get_current_buf() == buf)
				if expected then
					helpers.eq(helpers.buf_text(buf), "before\n" .. expected .. "after")
					helpers.feed("u")
				end
				helpers.eq(helpers.buf_text(buf), text)
			end
			local block = "<<<<< HEAD\n  ours\n\n||||| base\nold\n=====\r\ntheirs\r\n>>>>> other"
			check(block, 3, "q")
			check(block, 4, "<Esc>")
			check(block, 5, "o", "  ours\n\n")
			check(block, 9, "t", "theirs\r\n")
			check(block, 2, "b", "  ours\n\ntheirs\r\n")
			check("<<<<<<<\n=======\nother\n>>>>>>>", 2, "o", "")
			check("<<<<<<<<\n=======\n========\n>>>>>>>>", 3, "b", "=======\n")
			-- Comparisons and table rows can resemble width-one markers.
			local comparison = "< 5 ms\n<<<<<<< HEAD\n| current |\n=======\n"
			check(comparison .. "incoming\n>>>>>>> branch", 4, "t", "< 5 ms\nincoming\n")
			local pad = ("padding\n"):rep(1000)
			check(comparison .. "| incoming |\n>>>>>>> branch\n" .. pad, 4, "o", "< 5 ms\n| current |\n" .. pad .. "\n")
			local table_row = "<<<<<<< HEAD\n| a | b |\n=======\nincoming\n>>>>>>> branch\n"
			check(pad .. table_row .. pad, 1003, "t", pad .. "incoming\n" .. pad .. "\n")
			local first = "<<<<<<<\nleft\n=======\nright\n>>>>>>>\n"
			check(first .. "<<<<<<<\n> quote\n=======\nother\n>>>>>>>", 8, "o", first .. "> quote\n")
			local quote = "< 5 ms\n<<<<<<<\n> quote\n=======\nother\n>>>>>>>\n"
			local later = "< local\none\n=\ntwo\n> remote"
			check(quote .. later, 4, "t", "< 5 ms\nother\n" .. later .. "\n")
			assert(#events == 0 and helpers.read_bytes(fixture.file) == saved and helpers.read_bytes(index) == stages)
		end),
		helpers.case("test_conflicts_choose_refuses_unsafe_or_stale_edits", function()
			local events = observe()
			scratch_tab()
			local win, buf = api.nvim_get_current_win(), api.nvim_get_current_buf()
			local function refuse(change, args)
				local before, notified = helpers.buf_text(buf), #events
				vim.cmd("LazyVCS conflicts choose" .. (args or ""))
				if change then
					assert(api.nvim_get_current_buf() ~= buf)
					change()
					helpers.feed("t")
				end
				assert(api.nvim_get_current_win() == win and #events > notified, "expected choice refusal")
				helpers.eq(helpers.buf_text(buf), before)
			end
			local nested = { "<<<<<<<", "<<<<<<<<", "========", ">>>>>>>>", "=======", ">>>>>>>" }
			api.nvim_buf_set_lines(buf, 0, -1, true, nested)
			refuse()
			local crossing =
				{ "<<<<<<< A", "a", "=======", "<<<<<<<< B", "b", ">>>>>>> A", "========", "c", ">>>>>>>> B" }
			api.nvim_buf_set_lines(buf, 0, -1, true, crossing)
			for row = 1, #crossing do
				api.nvim_win_set_cursor(win, { row, 0 })
				refuse()
			end
			api.nvim_buf_set_lines(buf, 3, 3, true, vim.fn["repeat"]({ "padding" }, 992))
			api.nvim_win_set_cursor(win, { 1001, 0 })
			refuse()
			local overlap = "Markers may overlap another conflict; edit this block manually"
			local pad = vim.fn["repeat"]({ "padding" }, 998)
			-- Both ends of A lie outside the scan. Choosing theirs in B would
			-- remove A's divider.
			local inner = { "<<<<<<<< B", "ours", "=======", "========", "theirs", ">>>>>>>> B" }
			local clipped = vim.list_extend({ "<<<<<<< A" }, pad)
			vim.list_extend(clipped, inner)
			vim.list_extend(clipped, pad)
			table.insert(clipped, ">>>>>>> A")
			-- Oversized labels push both ends outside the 1 MiB preview.
			local label = ("x"):rep(1024 * 1024)
			local long = vim.list_extend({ "<<<<<<<\t" .. label }, inner)
			table.insert(long, ">>>>>>> " .. label)
			local duplicate = vim.deepcopy(clipped)
			table.insert(duplicate, 1006, "=======")
			local repeated = vim.list_extend({ "<<<<<<< A", "=======", "<<<<<<< literal" }, pad)
			vim.list_extend(repeated, { "<<<<<<<< B", "ours", ">>>>>>> A", "========", "theirs", ">>>>>>>> B" })
			local embedded = vim.list_extend({ "<<<<<<< A", "<<<<<<< literal", "=======", ">>>>>>> literal" }, pad)
			vim.list_extend(embedded, inner)
			table.insert(embedded, ">>>>>>>")
			-- Git can put an apparent complete conflict after B while the
			-- divider inside B and the final closer both belong to A.
			local ambiguous = vim.list_extend({ "<<<<<<< A" }, inner)
			vim.list_extend(ambiguous, { "<<<<<<< literal", "=======", ">>>>>>> A" })
			vim.bo[buf].fixendofline, vim.bo[buf].endofline = false, false
			for _, case in ipairs({
				{ row = 1002, lines = clipped },
				{ row = 3, lines = long },
				{ row = 1002, lines = duplicate },
				{ row = 1005, lines = repeated },
				{ row = 1004, lines = embedded },
				{ row = 3, lines = ambiguous },
				{
					row = 3,
					lines = vim.list_extend(
						{ "<<<<<<< A", "<<<<<<<< B", "ours", "=======", "========", "theirs", ">>>>>>>> B" },
						vim.list_extend(vim.deepcopy(pad), { ">>>>>>> A" })
					),
				},
				{
					row = 3,
					lines = vim.list_extend({
						"<<<<<<< A",
						"<<<<<<<< B",
						"ours",
						"||||||| base",
						"========",
						"theirs",
						">>>>>>>> B",
						"=======",
					}, vim.list_extend(vim.deepcopy(pad), { ">>>>>>> A" })),
				},
				{
					row = 1002,
					lines = vim.list_extend(
						vim.list_extend({ "<<<<<<< A" }, vim.fn["repeat"]({ "padding" }, 997)),
						{ "<<<<<<<< B", "ours", "=======", "========", "theirs", ">>>>>>>> B", ">>>>>>> A" }
					),
				},
				{
					row = 1002,
					lines = vim.list_extend(vim.list_extend({ "<<<<<<< A" }, vim.fn["repeat"]({ "padding" }, 997)), {
						"=======", -- literal underline before A's real base
						"<<<<<<<< B",
						"ours",
						"||||||| base",
						"========",
						"theirs",
						">>>>>>>> B",
						">>>>>>> quoted text",
						"=======",
						">>>>>>> A",
					}),
				},
			}) do
				api.nvim_buf_set_lines(buf, 0, -1, true, case.lines)
				api.nvim_win_set_cursor(win, { case.row, 0 })
				refuse()
				helpers.eq(events[#events].message, overlap)
			end
			-- Literal RST underline of a different width past the 1,000-line boundary
			-- with no matching closing marker after the block (or followed by a
			-- separate complete conflict of that width) remains selectable.
			for _, extra in ipairs({
				{},
				vim.list_extend(vim.fn["repeat"]({ "padding" }, 995), { "" }), -- one empty line beyond the scan
				{ "<<<<<<< C", "c-ours", "=======", "c-theirs", ">>>>>>> C" },
			}) do
				local rst = vim.list_extend(
					vim.fn["repeat"]({ "padding" }, 1000),
					{ "<<<<<<<< B", "Title", "=======", "========", "body", ">>>>>>>> B" }
				)
				vim.list_extend(rst, extra)
				api.nvim_buf_set_lines(buf, 0, -1, true, rst)
				api.nvim_win_set_cursor(win, { 1002, 0 })
				local before_rst = #events
				vim.cmd("LazyVCS conflicts choose")
				assert(api.nvim_get_current_buf() ~= buf and #events == before_rst)
				helpers.feed("o")
				local expected = vim.list_extend({ "Title", "=======" }, extra)
				helpers.eq(api.nvim_buf_get_lines(buf, 1000, -1, true), expected)
			end
			api.nvim_buf_set_lines(buf, 0, -1, true, { "<<<<<<<", "local", "=======", "other", ">>>>>>>" })
			refuse(nil, " theirs")
			vim.bo.readonly = true
			refuse()
			vim.bo.readonly = false
			vim.bo.undolevels = -1
			refuse()
			vim.cmd("setlocal undolevels<")
			refuse(function()
				api.nvim_buf_set_lines(buf, 1, 2, true, { "local" })
			end)
			refuse(function()
				vim.bo.readonly, vim.bo.modifiable = false, true
				api.nvim_buf_set_lines(0, -2, -1, true, { "replacement" })
			end)
			refuse(function()
				local hook = api.nvim_create_autocmd("WinEnter", {
					once = true,
					callback = function()
						vim.bo[buf].modifiable = false
					end,
				})
				helpers.defer(function()
					pcall(api.nvim_del_autocmd, hook)
				end)
			end)
		end),
		helpers.case("test_conflicts_preview_unsaved_sides_without_resolving", function()
			local events, fixture = observe(), helpers.make_git_fixture()
			scratch_tab()
			unmerged(fixture.root, { ["sample.txt"] = "123" })
			vim.cmd.edit(vim.fn.fnameescape(fixture.file))
			local win, buf = api.nvim_get_current_win(), api.nvim_get_current_buf()
			local index = fixture.root .. "/.git/index"
			local saved, stages = helpers.read_bytes(fixture.file), helpers.read_bytes(index)
			local pattern = vim.fn.getreg("/")
			vim.wo.winfixbuf = true
			local simple = "<<<<<<<\n=======\nother\n>>>>>>>\nbetween\n"
			local diff3 = "<<<<<<<< HEAD\n  edited\n\n|||||||| base\nold\n========\ntheirs\n>>>>>>>> topic %s"
			local wide = "\n<<<<<<<< ours\nTitle\n=======\n>>>>>>> literal\n========\nbody\n>>>>>>>> theirs"
			local short = "\n<<<<< local\nleft\n=====\nright\n>>>>> remote"
			api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(simple .. diff3 .. wide .. short, "\n"))
			local tick = api.nvim_buf_get_changedtick(buf)
			local function check(row, expected, key)
				api.nvim_win_set_cursor(win, { row, 2 })
				vim.cmd("LazyVCS conflicts preview")
				local preview = api.nvim_get_current_buf()
				assert(preview ~= buf and vim.bo.readonly and not vim.bo.modifiable and vim.bo.buftype == "nofile")
				helpers.eq(api.nvim_buf_get_lines(preview, 0, -1, false), expected)
				helpers.feed(key)
				assert(not api.nvim_buf_is_valid(preview) and api.nvim_get_current_win() == win and vim.wo.winfixbuf)
				helpers.eq(api.nvim_win_get_cursor(win), { row, 2 })
			end
			check(1, { "Ours", "Theirs", "other" }, "q")
			local expected = { "Ours: HEAD", "  edited", "", "Base: base", "old", "Theirs: topic %s", "theirs" }
			check(10, expected, "<Esc>")
			check(13, expected, "q")
			local literal = { "Ours: ours", "Title", "=======", ">>>>>>> literal", "Theirs: theirs", "body" }
			check(15, literal, "q")
			check(19, literal, "q")
			check(23, { "Ours: local", "left", "Theirs: remote", "right" }, "q")
			assert(#events == 0 and vim.fn.getreg("/") == pattern and api.nvim_buf_get_changedtick(buf) == tick)
			assert(
				vim.bo.modified and helpers.read_bytes(fixture.file) == saved and helpers.read_bytes(index) == stages
			)
		end),
		helpers.case("test_conflicts_preview_closes_only_the_invoking_copy", function()
			observe()
			scratch_tab()
			local source = api.nvim_get_current_buf()
			api.nvim_buf_set_lines(source, 0, -1, false, { "<<<<<<<", "=======", ">>>>>>>" })
			vim.cmd("LazyVCS conflicts preview")
			local original, preview = api.nvim_get_current_win(), api.nvim_get_current_buf()
			local copy =
				api.nvim_open_win(preview, true, { relative = "editor", width = 20, height = 2, row = 1, col = 1 })
			api.nvim_win_set_buf(original, source)
			helpers.feed("q")
			assert(not api.nvim_win_is_valid(copy) and not api.nvim_buf_is_valid(preview))
			assert(api.nvim_win_get_buf(original) == source)
		end),
		helpers.case("test_conflicts_preview_refuses_incomplete_or_ambiguous_blocks", function()
			local events = observe()
			scratch_tab()
			local buf = api.nvim_get_current_buf()
			local nested = "<<<<<<<\n<<<<<<<<\n========\n>>>>>>>>\n=======\n>>>>>>>"
			for index, text in ipairs({
				"ordinary",
				("<"):rep(1000000),
				"<<<<<<<\n=======",
				"<<<<<<<\n========\n>>>>>>>",
				"<<<<<<<\n======= extra\n>>>>>>>",
				"<<<<<<<\n=======\n|||||||\n>>>>>>>",
				"<<<<<<<\n<<<<<<<\n=======\n>>>>>>>\n=======\n>>>>>>>",
				nested,
				"before\n<<<<<<<\n=======\n>>>>>>>",
			}) do
				api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(text, "\n"))
				api.nvim_win_set_cursor(0, { text == nested and 2 or 1, 0 })
				vim.cmd("LazyVCS conflicts preview")
				assert(api.nvim_get_current_buf() == buf and events[index].message:match("^No complete conflict"))
			end
			for _, body in ipairs({ ("x"):rep(1024 * 1024), ("line\n"):rep(998) }) do
				api.nvim_buf_set_lines(buf, 0, -1, false, vim.split("<<<<<<<\n" .. body .. "\n=======\n>>>>>>>", "\n"))
				vim.cmd("LazyVCS conflicts preview")
				assert(api.nvim_get_current_buf() == buf and events[#events].message:find("1 MiB", 1, true))
			end
		end),
		helpers.case("test_conflicts_navigate_unsaved_markers_and_keep_list_history", function()
			local events, fixture = observe(), helpers.make_git_fixture()
			scratch_tab()
			vim.cmd.edit(vim.fn.fnameescape(fixture.file))
			local source, saved = api.nvim_get_current_buf(), helpers.read_bytes(fixture.file)
			local quickfix, pattern = vim.fn.getqflist({ all = 1 }), vim.fn.getreg("/")
			vim.fn.setloclist(0, {}, " ", { title = "Earlier", items = { { bufnr = source, lnum = 1 } } })
			vim.cmd("LazyVCS conflicts list")
			assert(
				events[1].message == "No conflict markers" and vim.fn.getloclist(0, { title = 1 }).title == "Earlier"
			)
			local lines = {
				"<<<<<< short",
				"<<<<<<< HEAD",
				"ours",
				"=======",
				"theirs",
				">>>>>>> other",
				"<<<<<<<not a marker",
				"<<<<<<<< .mine",
			}
			api.nvim_buf_set_lines(source, 0, -1, false, lines)
			api.nvim_win_set_cursor(0, { 1, 0 })
			for _, step in ipairs({ { "next", 2 }, { "next", 8 }, { "next", 8 }, { "prev", 2 }, { "prev", 2 } }) do
				vim.cmd("LazyVCS conflicts " .. step[1])
				helpers.eq(api.nvim_win_get_cursor(0)[1], step[2])
				api.nvim_win_set_cursor(0, { step[2], 3 })
			end
			vim.cmd("LazyVCS conflicts list")
			assert(vim.bo.buftype == "quickfix")
			vim.cmd.lclose()
			local items = vim.fn.getloclist(0)
			assert(#items == 2 and items[1].bufnr == source and items[1].lnum == 2 and items[2].lnum == 8)
			vim.cmd("silent lolder")
			assert(vim.fn.getloclist(0, { title = 1 }).title == "Earlier")
			helpers.eq(vim.fn.getqflist({ all = 1 }), quickfix)
			helpers.eq(api.nvim_buf_get_lines(source, 0, -1, false), lines)
			assert(
				vim.fn.getreg("/") == pattern and vim.bo[source].modified and helpers.read_bytes(fixture.file) == saved
			)
		end),
		helpers.case("test_conflicts_navigate_finds_labelless_crlf_marker_in_unix_buffer", function()
			local events = observe()
			scratch_tab()
			local buf = api.nvim_get_current_buf()
			vim.bo[buf].fileformat = "unix"
			local lines = {
				"top",
				"<<<<<<<\r",
				"ours\r",
				"=======\r",
				"theirs\r",
				">>>>>>>\r",
				"<<<<<<<not\r",
				"<<<<<<<<\r",
				"a\r",
				"========\r",
				"b\r",
				">>>>>>>>\r",
				"bottom",
			}
			api.nvim_buf_set_lines(buf, 0, -1, false, lines)
			api.nvim_win_set_cursor(0, { 1, 0 })
			vim.cmd("LazyVCS conflicts next")
			helpers.eq(api.nvim_win_get_cursor(0)[1], 2)
			vim.cmd("LazyVCS conflicts next")
			helpers.eq(api.nvim_win_get_cursor(0)[1], 8)
			api.nvim_win_set_cursor(0, { #lines, 0 })
			vim.cmd("LazyVCS conflicts prev")
			helpers.eq(api.nvim_win_get_cursor(0)[1], 8)
			vim.cmd("LazyVCS conflicts prev")
			helpers.eq(api.nvim_win_get_cursor(0)[1], 2)
			vim.cmd("LazyVCS conflicts list")
			assert(vim.bo.buftype == "quickfix")
			vim.cmd.lclose()
			local rows = vim.tbl_map(function(item)
				return item.lnum
			end, vim.fn.getloclist(0))
			helpers.eq(rows, { 2, 8 })
			assert(#events == 0)
		end),
		helpers.case("test_conflicts_complete_navigation_matches_preview_across_widths", function()
			local events = observe()
			scratch_tab()
			local buf = api.nvim_get_current_buf()
			local lines = { "< 2", "> 1", "<<<<<<< incomplete", "======= text", ">>>>>>>", "<<<bad", "===", ">>>" }
			local openings = {}
			for _, width in ipairs({ 1, 5, 7, 8 }) do
				openings[#openings + 1] = #lines + 1
				vim.list_extend(
					lines,
					{ ("<"):rep(width) .. " ours", ("|"):rep(width), ("="):rep(width) .. "\r", (">"):rep(width) }
				)
			end
			api.nvim_buf_set_lines(buf, 0, -1, false, lines)
			local tick = api.nvim_buf_get_changedtick(buf)
			api.nvim_win_set_cursor(0, { 1, 0 })
			for _, row in ipairs(openings) do
				vim.cmd("LazyVCS conflicts next complete")
				helpers.eq(api.nvim_win_get_cursor(0), { row, 0 })
				vim.cmd("LazyVCS conflicts preview")
				helpers.eq(api.nvim_get_current_line(), "Ours: ours")
				helpers.feed("q")
			end
			vim.cmd("LazyVCS conflicts prev complete")
			helpers.eq(api.nvim_win_get_cursor(0), { openings[3], 0 })
			vim.cmd("LazyVCS conflicts list complete")
			vim.cmd.lclose()
			local rows = vim.tbl_map(function(item)
				return item.lnum
			end, vim.fn.getloclist(0))
			helpers.eq(rows, openings)
			assert(#events == 0 and api.nvim_buf_get_changedtick(buf) == tick)
		end),
		helpers.case("test_conflicts_git_picker_opens_literal_worktree_file_without_stage_zero", function()
			local events = observe()
			local fixture, other = helpers.make_git_fixture(), helpers.make_git_fixture()
			local root = fixture.root
			local literal = "$HOME [#] 10%" .. (vim.fn.has("win32") == 1 and "" or "|\t\n") .. ".txt"
			local path = root .. "/" .. literal
			helpers.write_bytes(path, "conflicted text\n")
			helpers.write_file(root .. "/untracked", "not a conflict\n")
			unmerged(root, { DD = "1", AU = "2", UA = "3", UD = "12", DU = "13", AA = "23", [literal] = "123" })
			unmerged(other.root, { elsewhere = "123" })
			in_directory(other.root)
			helpers.stub(vim.o, "hidden", true)
			vim.cmd.edit(vim.fn.fnameescape(fixture.file))
			local source = api.nvim_get_current_buf()
			api.nvim_buf_set_lines(source, 0, -1, false, { "unsaved source" })
			local index = helpers.read_bytes(root .. "/.git/index")
			local quickfix = vim.fn.getqflist({ all = 1 })
			local backends = require("lazyvcs.backends")
			local list = backends.changed_files_async
			helpers.stub(backends, "changed_files_async", function(path, done, opts)
				return list(path, function(...)
					backends.invalidate(path)
					done(...)
				end, opts)
			end)
			local picker = browse(events)
			assert(picker.items, picker.message)
			assert(picker.options.prompt == "GIT conflicts")
			assert(#picker.items == 7)
			for _, name in ipairs({ "DD", "AU", "UA", "UD", "DU", "AA", literal }) do
				local item = find(picker, name)
				assert(item.status == "U" and item.absolute_path == root .. "/" .. name)
			end
			local selected = find(picker, literal)
			assert(not picker.options.format_item(selected):find("%c"))
			picker.choose(selected)
			assert(api.nvim_buf_get_name(0) == path and vim.bo.modifiable and vim.bo.buftype == "")
			helpers.eq(api.nvim_buf_get_lines(0, 0, -1, false), { "conflicted text" })
			local edited = api.nvim_get_current_buf()
			api.nvim_buf_set_lines(0, 0, -1, false, { "unsaved resolution" })
			vim.cmd.buffer(source)
			local again = browse(events)
			again.choose(find(again, literal))
			assert(#events == 2 and api.nvim_get_current_buf() == edited, "lost the hidden conflict buffer")
			helpers.eq(api.nvim_buf_get_lines(0, 0, -1, false), { "unsaved resolution" })
			assert(vim.bo.modified and vim.bo[source].modified)
			helpers.eq(api.nvim_buf_get_lines(source, 0, -1, false), { "unsaved source" })
			assert(helpers.read_bytes(path) == "conflicted text\n")
			assert(helpers.read_bytes(root .. "/.git/index") == index)
			helpers.eq(vim.fn.getqflist({ all = 1 }), quickfix)
			helpers.git(root, "add", "-A")
			local empty = browse(events)
			assert(empty.message == "No conflicts" and empty.level == vim.log.levels.INFO)
		end),
		helpers.case("test_conflicts_cancel_missing_and_nohidden_keep_unsaved_edits", function()
			local events = observe()
			local fixture = helpers.make_git_fixture()
			unmerged(fixture.root, { missing = "1", present = "23" })
			helpers.write_file(fixture.root .. "/present", "both added\n")
			vim.cmd.edit(vim.fn.fnameescape(fixture.file))
			local source = api.nvim_get_current_buf()
			local saved = helpers.read_bytes(fixture.file)
			helpers.stub(vim.o, "hidden", false)
			helpers.stub(vim.o, "autowriteall", true)
			api.nvim_buf_set_lines(source, 0, -1, false, { "not saved" })
			local request = require("lazyvcs.buffer_ops").conflicts()
			assert(request:cancel())
			local cancelled = browse(events)
			cancelled.choose(nil)
			cancelled.choose(find(cancelled, "present"))
			assert(api.nvim_get_current_buf() == source and #events == 1)
			local missing = browse(events)
			missing.choose(find(missing, "missing"))
			assert(api.nvim_get_current_buf() == source and events[3].level == vim.log.levels.WARN)
			assert(not vim.uv.fs_stat(fixture.root .. "/missing"))
			local present = browse(events)
			present.choose(find(present, "present"))
			assert(api.nvim_buf_get_name(0) == fixture.root .. "/present")
			assert(helpers.read_bytes(fixture.file) == saved and vim.bo[source].modified)
			helpers.eq(api.nvim_buf_get_lines(source, 0, -1, false), { "not saved" })
			vim.cmd.tabclose()
			helpers.stub(vim.o, "autowriteall", false)
			helpers.stub(vim.o, "autowrite", true)
			local files = browse(events, "files")
			files.choose(find(files, "present"))
			assert(helpers.read_bytes(fixture.file) == saved and vim.bo[source].modified, "files saved the source")
			vim.cmd.tabclose()
		end),
		helpers.case("test_conflicts_refreshes_current_file_unless_modified", function()
			local events, fixture = observe(), helpers.make_git_fixture()
			scratch_tab()
			local path = fixture.root .. "/present"
			helpers.write_file(path, "before merge")
			vim.cmd.edit(vim.fn.fnameescape(path))
			vim.bo.autoread = false
			unmerged(fixture.root, { present = "23" })
			local origin = api.nvim_get_current_win()
			local function select_current(expected)
				local picker = browse(events)
				picker.choose(find(picker, "present"))
				local actual = api.nvim_get_current_line()
				if vim.wo[origin].winfixbuf then
					assert(api.nvim_get_current_win() ~= origin, "fixed window was reused")
					vim.cmd.tabclose()
				end
				helpers.eq(actual, expected)
			end
			helpers.write_file(path, "after merge")
			select_current("after merge")
			vim.wo.winfixbuf = true
			helpers.write_file(path, "second merge")
			select_current("second merge")
			vim.cmd.vnew()
			local editor = api.nvim_get_current_win()
			api.nvim_set_current_win(origin)
			helpers.write_file(path, "third merge")
			local picker = browse(events)
			picker.choose(find(picker, "present"))
			helpers.eq(api.nvim_get_current_win(), editor)
			helpers.eq(api.nvim_get_current_line(), "third merge")
			vim.cmd.close()
			helpers.stub(vim.o, "switchbuf", "useopen")
			api.nvim_set_current_line("unsaved")
			select_current("unsaved")
		end),
		helpers.case("test_conflicts_sidebar_repaint_keeps_fallback_picker", function()
			local events, fixture = observe(), helpers.make_git_fixture()
			scratch_tab()
			in_directory(fixture.root)
			vim.bo.buftype, vim.bo.filetype = "nofile", "lazyvcs-source-control"
			local sidebar = api.nvim_get_current_tabpage()
			unmerged(fixture.root, { present = "23" })
			helpers.write_file(fixture.root .. "/present", "unresolved")
			local picker = browse(events)
			api.nvim_set_current_line("refreshed")
			picker.choose(find(picker, "present"))
			assert(api.nvim_get_current_tabpage() ~= sidebar, "repaint discarded the selection")
			helpers.eq(api.nvim_get_current_line(), "unresolved")
			vim.cmd.tabclose()
			helpers.eq(api.nvim_get_current_line(), "refreshed")
		end),
		helpers.case("test_files_preserves_native_diff_on_return", function()
			local events, fixture = observe(), helpers.make_git_fixture()
			scratch_tab()
			helpers.write_file(fixture.root .. "/other", "changed\n")
			vim.cmd.edit(vim.fn.fnameescape(fixture.file))
			local source = api.nvim_get_current_buf()
			vim.cmd("vnew | diffthis | wincmd p | diffthis")
			local picker = browse(events, "files")
			picker.choose(find(picker, "other"))
			helpers.eq(api.nvim_buf_get_name(0), fixture.root .. "/other")
			vim.cmd.buffer(source)
			assert(vim.wo.diff, "returning to the original buffer lost diff mode")
		end),
		helpers.case("test_conflicts_stale_status_choice_and_failure_preserve_focus", function()
			local events = observe()
			local fixture = helpers.make_git_fixture()
			unmerged(fixture.root, { conflict = "123" })
			helpers.write_file(fixture.root .. "/conflict", "both modified\n")
			vim.cmd.edit(vim.fn.fnameescape(fixture.file))
			local origin, source = api.nvim_get_current_win(), api.nvim_get_current_buf()
			local picker = browse(events)
			local pending
			helpers.stub(require("lazyvcs.backends"), "changed_files_async", function(_, done)
				pending = done
			end)
			vim.cmd.split()
			local other = api.nvim_get_current_win()
			picker.choose(find(picker, "conflict"))
			assert(api.nvim_get_current_win() == other and api.nvim_win_get_buf(origin) == source)
			vim.cmd("LazyVCS conflicts")
			vim.cmd.close()
			local count = #events
			pending(picker.items)
			assert(api.nvim_get_current_win() == origin and #events == count)
			vim.cmd("LazyVCS conflicts")
			local stale = pending
			vim.cmd("LazyVCS conflicts")
			pending(nil, "status failed")
			stale(picker.items)
			assert(#events == count + 1 and events[#events].message == "status failed")
			assert(events[#events].level == vim.log.levels.WARN and api.nvim_get_current_buf() == source)
		end),
		helpers.case("test_conflicts_svn_uses_cwd_without_descending_into_externals", function()
			local events = observe()
			local fixture, external = helpers.make_svn_fixture(), helpers.make_svn_fixture()
			local root, peer = fixture.root, helpers.tempdir()
			helpers.exec({ "svn", "propset", "svn:externals", helpers.file_url(external.repo) .. " ext", "." }, root)
			helpers.exec({ "svn", "update" }, root)
			helpers.write_file(root .. "/ext/sample.txt", "one\nlocal\nthree\n")
			helpers.exec({ "svn", "commit", "-m", "external" }, external.root)
			helpers.exec({ "svn", "checkout", helpers.file_url(fixture.repo), peer }, root)
			helpers.write_file(peer .. "/sample.txt", "one\nremote\nthree\n")
			helpers.exec({ "svn", "commit", "-m", "remote" }, peer)
			helpers.exec({ "svn", "update", "--accept", "postpone" }, root)
			assert(helpers.exec({ "svn", "status", "sample.txt" }, root .. "/ext"):match("^C"))
			vim.cmd.enew()
			in_directory(root)
			local picker = browse(events)
			local item = find(picker, "sample.txt")
			assert(#picker.items == 1 and picker.options.prompt == "SVN conflicts" and item.status == "C")
			local saved = helpers.read_bytes(fixture.file)
			picker.choose(item)
			assert(api.nvim_buf_get_name(0) == fixture.file and vim.bo.modifiable)
			vim.cmd("LazyVCS conflicts next complete")
			vim.cmd("LazyVCS conflicts choose")
			helpers.feed("t")
			helpers.eq(helpers.buf_text(0), "one\nremote\nthree")
			assert(helpers.exec({ "svn", "status", "sample.txt" }, root):match("^C"))
			assert(helpers.read_bytes(fixture.file) == saved)
			helpers.feed("u")
			helpers.exec({ "svn", "resolve", "--accept", "working", "sample.txt" }, root)
			assert(browse(events).message == "No conflicts")
		end),
	}
end
