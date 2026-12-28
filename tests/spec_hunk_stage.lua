-- :LazyVCS hunk stage and unstage: Git index patches, SVN refusal, gitsigns.
local h = require("helpers")
return function(ctx)
	local s = require("signs_helpers")(ctx)
	local case = h.case_with(s.guard)
	local api = s.api
	local original = table.concat({ "1", "2", "3", "4", "5", "6", "7", "8", "9", "10", "" }, "\n")

	-- The +/- lines of a diff, without file headers.
	local function changes(text)
		local out = {}
		for line in vim.gsplit(text, "\n", { plain = true }) do
			if line:match("^[-+]") and not line:match("^%-%-%- ") and not line:match("^%+%+%+ ") then
				out[#out + 1] = line
			end
		end
		return out
	end
	local function staged(root)
		return changes(h.exec({ "git", "diff", "--cached", "--no-color", "--no-ext-diff" }, root))
	end
	local function unstaged(root)
		return changes(h.exec({ "git", "diff", "--no-color", "--no-ext-diff" }, root))
	end
	-- Wait for a hunk command to release the current buffer's signs.
	local function settle(root)
		local buf = api.nvim_get_current_buf()
		local function ready()
			local state = s.signs.current_state(buf)
			if not state or state.command or (state.native_holds or 0) > 0 then
				return false
			end
			if root and state.unavailable_reason and not state.loading then
				error(state.unavailable_reason)
			end
			return state.loaded
		end
		if root then
			local timeout = require("lazyvcs.config").get().source_control.background.mutation_timeout_ms
			ctx.wait_for_vcs(root, ready, "hunk command did not settle", timeout + 5000)
		else
			s.wait(ready, "hunk command did not settle", 15000)
		end
	end
	local function wait_staged(root, expected, msg)
		settle(root)
		local actual = staged(root)
		assert(vim.deep_equal(actual, expected), (msg or "unexpected index patch") .. ": " .. vim.inspect(actual))
	end
	local function messages()
		local seen = {}
		h.stub(vim, "notify", function(msg)
			seen[#seen + 1] = tostring(msg)
		end)
		return seen
	end
	local function wait_message(seen, text)
		s.wait(function()
			for _, msg in ipairs(seen) do
				if msg:find(text, 1, true) then
					return true
				end
			end
		end, "missing message '" .. text .. "' in " .. vim.inspect(seen), 15000)
	end
	-- Wait for the confirmation popup and return its Confirm action.
	local function wait_confirm()
		s.wait(function()
			return vim.fn.maparg("1", "n", false, true).callback ~= nil
		end, "confirmation did not open", 15000)
		return vim.fn.maparg("1", "n", false, true).callback
	end
	local function gitsigns_stub(stage_hunk)
		package.loaded.gitsigns = { get_hunks = s.gitsigns_hunks, stage_hunk = stage_hunk }
	end
	-- A committed ten-line file whose buffer changes lines 2 and 9, unsaved.
	local function two_hunks(options)
		local f, buf = s.fixture(false, options)
		h.write_file(f.file, original)
		h.exec({ "git", "commit", "-qam", "ten lines" }, f.root)
		vim.cmd("edit!")
		s.edit(buf, { "1", "two", "3", "4", "5", "6", "7", "8", "nine", "10" })
		s.refresh(buf, true)
		return f, buf
	end

	return {
		case("test_signs_stage_hunk_under_cursor", function()
			local f, buf = s.fixture(false)
			api.nvim_win_set_cursor(0, { 2, 0 })
			vim.cmd("LazyVCS hunk stage")
			wait_staged(f.root, { "-two", "+changed" })
			assert(#unstaged(f.root) == 0, "staging left the hunk unstaged")
			s.wait(function()
				local state = s.signs.current_state(buf)
				return state and state.loaded and #state.hunks == 0
			end, "signs kept the staged hunk", 15000)
		end),

		case("test_signs_stage_hunk_rejects_changed_git_directory", function()
			local f, buf = s.fixture(false, { source_control = { confirm_mutations = true } })
			local other = h.make_git_fixture()
			-- Both indexes have the same blob. Only the selected Git directory changes.
			local backends = require("lazyvcs.backends")
			h.defer(backends.invalidate)
			h.stub(vim.env, "GIT_DIR", other.root .. "/.git")
			h.stub(vim.env, "GIT_WORK_TREE", f.root)
			backends.invalidate()
			s.refresh(buf, true)
			api.nvim_win_set_cursor(0, { 2, 0 })
			local util = require("lazyvcs.util")
			local start, during_read = util.system_start, false
			h.stub(util, "system_start", function(args, opts, cb)
				if during_read and args[2] == "ls-files" then
					during_read = false
					vim.env.GIT_WORK_TREE = other.root
				end
				return start(args, opts, cb)
			end)
			for _, late in ipairs({ false, true }) do
				local seen = messages()
				vim.cmd("LazyVCS hunk stage")
				local confirm = wait_confirm()
				if late then
					during_read = true
				else
					vim.env.GIT_WORK_TREE = other.root
				end
				confirm()
				settle()
				vim.env.GIT_DIR, vim.env.GIT_WORK_TREE = nil, nil
				assert(not during_read, "the selector never changed during the index read")
				assert(#staged(f.root) == 0 and #staged(other.root) == 0, "staged into a different Git index")
				wait_message(seen, late and "Git repository changed" or "Nothing was staged")
				vim.env.GIT_DIR, vim.env.GIT_WORK_TREE = other.root .. "/.git", f.root
			end
		end),

		case("test_signs_queued_stage_checks_the_worktree_but_keeps_the_confirmed_hunk", function()
			local f, buf = s.fixture(false, { source_control = { confirm_mutations = true } })
			local other = h.tempdir()
			local index = require("lazyvcs.backends.git_index")
			local start, redirect = index.start_hunk, true
			h.stub(index, "start_hunk", function(...)
				if redirect then
					h.exec({ "git", "config", "core.worktree", other }, f.root)
				else
					api.nvim_win_set_cursor(0, { 1, 0 })
				end
				return start(...)
			end)
			api.nvim_win_set_cursor(0, { 2, 0 })
			local seen = messages()
			vim.cmd("LazyVCS hunk stage")
			wait_confirm()()
			wait_message(seen, "worktree changed")
			h.exec({ "git", "config", "--file", f.root .. "/.git/config", "--unset", "core.worktree" }, f.root)
			assert(#staged(f.root) == 0, "staged a hunk after the worktree changed")

			redirect = false
			require("lazyvcs.backends").invalidate()
			s.refresh(buf, true)
			api.nvim_win_set_cursor(0, { 2, 0 })
			vim.cmd("LazyVCS hunk stage")
			wait_confirm()()
			settle()
			assert(api.nvim_win_get_cursor(0)[1] == 1 and vim.deep_equal(staged(f.root), { "-two", "+changed" }))
		end),

		case("test_signs_stage_hunk_keeps_other_hunks_and_the_worktree", function()
			local f, buf = two_hunks()
			api.nvim_win_set_cursor(0, { 9, 0 })
			vim.cmd("LazyVCS hunk stage")
			wait_staged(f.root, { "-9", "+nine" })
			assert(h.read_bytes(f.file) == original, "staging wrote the worktree file")
			s.wait(function()
				local state = s.signs.current_state(buf)
				return state and state.loaded and #state.hunks == 1 and state.hunks[1].current_start == 2
			end, "signs did not drop only the staged hunk", 15000)
			vim.cmd.write()
			assert(vim.deep_equal(unstaged(f.root), { "-2", "+two" }), vim.inspect(unstaged(f.root)))
		end),

		case("test_signs_stage_hunk_range_stages_touched_hunks", function()
			local f = two_hunks()
			vim.cmd("2,9LazyVCS hunk stage")
			wait_staged(f.root, { "-2", "+two", "-9", "+nine" })
		end),

		case("test_signs_stage_hunk_keeps_index_line_endings", function()
			for _, crlf_index in ipairs({ true, false }) do
				local f, buf = s.fixture(false)
				if not crlf_index then
					h.exec({ "git", "config", "core.autocrlf", "true" }, f.root)
				end
				h.write_bytes(f.file, "one\r\ntwo\r\nthree\r\nlast")
				h.exec({ "git", "add", "sample.txt" }, f.root)
				h.exec({ "git", "commit", "-qm", "crlf" }, f.root)
				vim.cmd("edit!")
				assert(vim.bo[buf].fileformat == "dos")
				s.edit(buf, { "one", "TWO", "three", "LAST" })
				vim.bo[buf].endofline = false
				vim.bo[buf].fixendofline = false
				s.refresh(buf, true)
				vim.cmd("1,4LazyVCS hunk stage")
				local function blob()
					return vim.system({ "git", "cat-file", "blob", ":sample.txt" }, { cwd = f.root }):wait().stdout
				end
				local expected = crlf_index and "one\r\nTWO\r\nthree\r\nLAST" or "one\nTWO\nthree\nLAST"
				s.wait(function()
					return blob() == expected
				end, "index line endings changed: " .. vim.inspect(blob()), 15000)
				settle()
				vim.cmd("bwipeout!")
			end
		end),

		case("test_signs_stage_hunk_keeps_encoding_bom_and_quoted_paths", function()
			local f = s.fixture(false)
			local function blob(name)
				return vim.system({ "git", "cat-file", "blob", ":" .. name }, { cwd = f.root }):wait().stdout
			end
			local cases = {
				{ name = "sp ace \195\169.txt", bytes = "a\nb\n", lines = { "a", "B" }, blob = "a\nB\n" },
				{
					name = "latin.txt",
					enc = "latin1",
					bytes = "caf\233\nx\n",
					lines = { "caf\195\169", "\195\169t\195\169" },
				},
				{ name = "bom.txt", bytes = "\239\187\191a\nb\n", lines = { "top", "a", "b" } },
			}
			cases[2].blob = "caf\233\n\233t\233\n"
			cases[3].blob = "\239\187\191top\na\nb\n"
			for _, item in ipairs(cases) do
				local path = f.root .. "/" .. item.name
				h.write_bytes(path, item.bytes)
				h.exec({ "git", "add", "--", item.name }, f.root)
				h.exec({ "git", "commit", "-qm", item.name }, f.root)
				-- An Ex string: Neovim 0.11 takes `++enc` inside vim.cmd.edit() as part of the name.
				vim.cmd("edit " .. (item.enc and "++enc=" .. item.enc .. " " or "") .. vim.fn.fnameescape(path))
				local buf = api.nvim_get_current_buf()
				s.edit(buf, item.lines)
				s.refresh(buf, true)
				vim.cmd("%LazyVCS hunk stage")
				s.wait(function()
					return blob(item.name) == item.blob
				end, item.name .. " staged " .. vim.inspect(blob(item.name)), 15000)
				settle()
				assert(h.read_bytes(path) == item.bytes, item.name .. " worktree changed")
			end
		end),

		case("test_signs_stage_hunk_new_file_stages_the_saved_file", function()
			local f = s.fixture(false)
			local seen = messages()
			local path = f.root .. "/new.txt"
			h.write_file(path, "fresh\n")
			vim.cmd.edit(vim.fn.fnameescape(path))
			local buf = api.nvim_get_current_buf()
			s.edit(buf, { "fresh", "unsaved" })
			s.refresh(buf, false)
			vim.cmd("LazyVCS hunk stage")
			wait_message(seen, "Write the buffer first")
			assert(h.exec({ "git", "diff", "--cached", "--name-only" }, f.root) == "")
			vim.cmd.write()
			s.refresh(buf, false)

			-- A save while the write is queued must not replace the confirmed file.
			local index = require("lazyvcs.backends.git_index")
			local start = index.start_hunk
			h.stub(index, "start_hunk", function(...)
				index.start_hunk = start
				s.edit(buf, { "later save" })
				vim.cmd.write()
				return start(...)
			end)
			vim.cmd("LazyVCS hunk stage")
			settle()
			assert(#staged(f.root) == 0, "staged a later save")
			wait_message(seen, "changed before the index write")

			s.refresh(buf, true)
			vim.cmd("LazyVCS hunk stage")
			s.wait(function()
				return h.exec({ "git", "diff", "--cached", "--name-status" }, f.root) == "A\tnew.txt\n"
			end, "new file was not staged", 15000)
			settle()
			assert(h.exec({ "git", "show", ":new.txt" }, f.root) == "later save\n")
		end),

		case("test_signs_unstage_hunk_under_cursor", function()
			local f, buf = two_hunks()
			local seen = messages()
			api.nvim_win_set_cursor(0, { 9, 0 })
			vim.cmd("LazyVCS hunk unstage")
			wait_message(seen, "No staged hunk at the cursor")
			vim.cmd.write()
			h.exec({ "git", "add", "sample.txt" }, f.root)
			s.refresh(buf, true)
			api.nvim_win_set_cursor(0, { 9, 0 })
			vim.cmd("LazyVCS hunk unstage")
			wait_staged(f.root, { "-2", "+two" }, "unstage did not restore only the cursor hunk")
			assert(vim.deep_equal(unstaged(f.root), { "-9", "+nine" }), vim.inspect(unstaged(f.root)))
			s.wait(function()
				local state = s.signs.current_state(buf)
				return state and state.loaded and #state.hunks == 1 and state.hunks[1].current_start == 9
			end, "signs did not show the unstaged hunk", 15000)
		end),

		case("test_svn_stage_hunk_refuses_without_changes", function()
			local f, buf = s.fixture(true)
			local seen = messages()
			local before = h.exec({ "svn", "status" }, f.root)
			api.nvim_win_set_cursor(0, { 2, 0 })
			vim.cmd("LazyVCS hunk stage")
			wait_message(seen, "SVN has no staging area; nothing was staged")
			vim.cmd("LazyVCS hunk unstage")
			wait_message(seen, "nothing was unstaged")
			assert(h.exec({ "svn", "status" }, f.root) == before, "SVN status changed")
			assert(api.nvim_buf_get_lines(buf, 1, 2, false)[1] == "changed")
		end),

		case("test_signs_stage_hunk_refuses_in_compare", function()
			local f = s.fixture(false)
			local seen = messages()
			local win = api.nvim_get_current_win()
			h.stub(package.loaded, "lazyvcs.compare", {
				current = function()
					return { rightwin = win }
				end,
			})
			api.nvim_win_set_cursor(0, { 2, 0 })
			vim.cmd("LazyVCS hunk stage")
			wait_message(seen, "Hunk staging is unavailable in Compare")
			assert(#staged(f.root) == 0, "Compare staged a hunk")
		end),

		case("test_signs_stage_hunk_delegates_to_gitsigns", function()
			local f, buf = s.fixture(false, { use_gitsigns = true })
			local calls = {}
			gitsigns_stub(function(range, _, callback)
				calls[#calls + 1] = range or "cursor"
				callback()
			end)
			s.signs.refresh(buf, false)
			api.nvim_win_set_cursor(0, { 2, 0 })
			vim.cmd("LazyVCS hunk stage")
			s.wait(function()
				return #calls == 1
			end, "gitsigns stage_hunk was not called")
			vim.cmd("2,3LazyVCS hunk stage")
			s.wait(function()
				return #calls == 2
			end, "gitsigns stage_hunk did not get the range")
			assert(vim.deep_equal(calls, { "cursor", { 2, 3 } }), vim.inspect(calls))
			assert(#staged(f.root) == 0, "delegated staging also patched the index")
		end),

		case("test_signs_stage_hunk_handles_long_lines", function()
			local f, buf = s.fixture(false)
			local long = string.rep("a", 128 * 1024)
			h.write_file(f.file, long .. "\nshort\n")
			h.exec({ "git", "commit", "-qam", "long line" }, f.root)
			vim.cmd("edit!")
			s.edit(buf, { long, "SHORT" })
			s.refresh(buf, true)
			api.nvim_win_set_cursor(0, { 2, 0 })
			-- Catch quadratic line splitting without charging Neovim for waiting on Git.
			local function cpu_seconds()
				local usage = (vim.uv.getrusage_thread and vim.uv.getrusage_thread()) or assert(vim.uv.getrusage())
				return usage.utime.sec + usage.stime.sec + (usage.utime.usec + usage.stime.usec) / 1e6
			end
			local started = cpu_seconds()
			vim.cmd("LazyVCS hunk stage")
			wait_staged(f.root, { "-short", "+SHORT" })
			local seconds = cpu_seconds() - started
			assert(seconds < 5, string.format("staging beside a 128 KiB line used %.1f CPU seconds", seconds))
		end),

		case("test_signs_stage_hunk_writes_the_index_as_a_mutation", function()
			local jobs = require("lazyvcs.source_control.jobs")
			local f = s.fixture(false)
			jobs.clear_history()
			api.nvim_win_set_cursor(0, { 2, 0 })
			vim.cmd("LazyVCS hunk stage")
			wait_staged(f.root, { "-two", "+changed" })
			local scopes = {}
			for _, item in ipairs(jobs.history()) do
				scopes[item.args[2]] = item.scope
			end
			-- Shutdown keeps mutation-scope jobs running and cancels the rest.
			assert(scopes.apply == "mutation" and scopes["cat-file"] ~= "mutation", vim.inspect(scopes))
		end),

		case("test_signs_stage_hunk_new_file_rechecks_the_index", function()
			local f = s.fixture(false, { source_control = { confirm_mutations = true } })
			local seen = messages()
			local path = f.root .. "/new.txt"
			h.write_file(path, "fresh\n")
			vim.cmd.edit(vim.fn.fnameescape(path))
			s.refresh(api.nvim_get_current_buf(), true)
			vim.cmd("LazyVCS hunk stage")
			local confirm = wait_confirm()
			-- Another client stages different content while the prompt is open.
			local oid = assert(
				vim.system({ "git", "hash-object", "-w", "--stdin" }, { cwd = f.root, stdin = "other\n" }):wait().stdout
			)
			h.exec({ "git", "update-index", "--add", "--cacheinfo", "100644," .. vim.trim(oid) .. ",new.txt" }, f.root)
			confirm()
			wait_message(seen, "Nothing was staged")
			settle()
			assert(h.exec({ "git", "show", ":new.txt" }, f.root) == "other\n", "git add replaced staged content")
		end),

		case("test_signs_unstage_hunk_maps_rows_without_diffopt_filters", function()
			local f, buf = s.fixture(false)
			h.write_file(f.file, original)
			h.exec({ "git", "commit", "-qam", "ten lines" }, f.root)
			h.write_file(f.file, "1\ntwo\n3\n4\nfive\n6\n7\n8\n9\n10\n")
			h.exec({ "git", "add", "sample.txt" }, f.root)
			vim.cmd("edit!")
			-- iblank hides the three added blank lines from the signs' hunks.
			h.stub(vim.o, "diffopt", vim.o.diffopt .. ",iblank")
			s.edit(buf, { "", "", "", "1", "two", "3", "4", "five", "6", "7", "8", "9", "10" })
			s.refresh(buf, true)
			api.nvim_win_set_cursor(0, { 5, 0 })
			vim.cmd("LazyVCS hunk unstage")
			wait_staged(f.root, { "-5", "+five" }, "unstage picked a hunk other than the one at the cursor")
		end),

		case("test_signs_unstage_hunk_rechecks_head_after_confirmation", function()
			local f, buf = two_hunks({ source_control = { confirm_mutations = true } })
			local seen = messages()
			vim.cmd.write()
			h.exec({ "git", "add", "sample.txt" }, f.root)
			s.refresh(buf, true)
			api.nvim_win_set_cursor(0, { 9, 0 })
			vim.cmd("LazyVCS hunk unstage")
			local confirm = wait_confirm()
			h.exec({ "git", "commit", "-qm", "commit during the prompt" }, f.root)
			confirm()
			wait_message(seen, "Nothing was unstaged")
			settle()
			assert(#staged(f.root) == 0, "unstage staged a revert: " .. vim.inspect(staged(f.root)))
		end),

		case("test_signs_stage_hunk_gitsigns_confirms_from_the_popup", function()
			local _, buf = s.fixture(false, { use_gitsigns = true, source_control = { confirm_mutations = true } })
			local calls = 0
			gitsigns_stub(function(_, _, callback)
				calls = calls + 1
				callback()
			end)
			s.signs.refresh(buf, false)
			api.nvim_win_set_cursor(0, { 2, 0 })
			local source = api.nvim_get_current_win()
			vim.cmd("LazyVCS hunk stage")
			wait_confirm()()
			s.wait(function()
				return calls == 1
			end, "Confirm cancelled the gitsigns stage")
			assert(api.nvim_get_current_win() == source)
		end),

		case("test_signs_stage_hunk_gitsigns_brackets_the_live_base", function()
			local _, buf = s.fixture(false, { use_gitsigns = true })
			messages()
			local actions = require("lazyvcs.actions")
			local events, mode = {}, nil
			h.stub(actions, "begin_base_change", function(root, paths)
				events[#events + 1] = { "begin", root, paths[1] }
				return "change"
			end)
			h.stub(actions, "finish_base_change", function(change)
				events[#events + 1] = { "finish", change }
			end)
			gitsigns_stub(function(_, _, callback)
				events[#events + 1] = { "stage" }
				if mode == "later" then
					vim.defer_fn(callback, 50)
				elseif mode == "error" then
					error("stage failed")
				end
			end)
			s.signs.refresh(buf, false)
			api.nvim_win_set_cursor(0, { 2, 0 })
			local path = require("lazyvcs.util").buf_path(buf)
			-- "never" covers gitsigns releases that ignore the completion callback.
			for _, name in ipairs({ "later", "error", "never" }) do
				mode, events = name, {}
				vim.cmd("LazyVCS hunk stage")
				s.wait(function()
					return events[#events] and events[#events][1] == "finish"
				end, name .. ": the live base change never finished: " .. vim.inspect(events), 15000)
				assert(
					#events == 3 and events[1][1] == "begin" and events[1][2] and events[1][3] == path,
					name .. ": " .. vim.inspect(events)
				)
				assert(events[2][1] == "stage" and events[3][2] == "change", name .. ": " .. vim.inspect(events))
			end
		end),

		case("test_signs_stage_hunk_keys_map_in_live_diff", function()
			local f = s.fixture(false)
			local actions = require("lazyvcs.actions")
			actions.open()
			local session
			s.wait(function()
				session = require("lazyvcs.state").get(api.nvim_get_current_buf())
				return session and session.phase == "active"
			end, "live diff did not open", 15000)
			api.nvim_set_current_win(session.editable_win)
			local map = vim.fn.maparg("<leader>va", "n", false, true)
			assert(map.desc == "lazyvcs stage current hunk", vim.inspect(map))
			assert(vim.fn.maparg("<leader>vu", "n", false, true).desc == "lazyvcs unstage current hunk")
			api.nvim_win_set_cursor(0, { 2, 0 })
			map.callback()
			wait_staged(f.root, { "-two", "+changed" })
			actions.close(session)
		end),

		case("test_signs_stage_hunk_topdelete_stages_top_line_deletion", function()
			local f, buf = s.fixture(false)
			s.edit(buf, { "two", "three" })
			s.refresh(buf, true)
			api.nvim_win_set_cursor(0, { 1, 0 })
			vim.cmd("LazyVCS hunk stage")
			wait_staged(f.root, { "-one" })
			assert(
				vim.system({ "git", "cat-file", "blob", ":sample.txt" }, { cwd = f.root }):wait().stdout
					== "two\nthree\n"
			)
			s.wait(function()
				local state = s.signs.current_state(buf)
				return state and state.loaded and #state.hunks == 0
			end, "signs kept the staged topdelete hunk", 15000)
		end),

		case("test_signs_stage_hunk_noeol_trailing_blank_and_surviving_base_lines", function()
			local function blob(root)
				return vim.system({ "git", "cat-file", "blob", ":sample.txt" }, { cwd = root }):wait().stdout
			end
			local f, buf = s.fixture(false)
			h.write_bytes(f.file, "one\nold\n")
			h.exec({ "git", "commit", "-qam", "two lines" }, f.root)
			vim.cmd("edit!")
			s.edit(buf, { "one", "two", "" })
			vim.bo[buf].endofline = false
			vim.bo[buf].fixendofline = false
			s.refresh(buf, true)
			api.nvim_win_set_cursor(0, { 2, 0 })
			vim.cmd("LazyVCS hunk stage")
			s.wait(function()
				return blob(f.root) == "one\ntwo\n"
			end, "noeol trailing empty line lost its newline: " .. vim.inspect(blob(f.root)), 15000)
			settle()

			local f2, buf2 = s.fixture(false)
			h.write_bytes(f2.file, "one\ntwo\n")
			h.exec({ "git", "commit", "-qam", "surviving base line" }, f2.root)
			vim.cmd("edit!")
			h.stub(vim.o, "diffopt", "internal,filler,closeoff,linematch:40")
			s.edit(buf2, { "one_x" })
			vim.bo[buf2].endofline = false
			vim.bo[buf2].fixendofline = false
			s.refresh(buf2, true)
			api.nvim_win_set_cursor(0, { 1, 0 })
			vim.cmd("LazyVCS hunk stage")
			s.wait(function()
				return blob(f2.root) == "one_x\ntwo\n"
			end, "terminal noeol hunk merged surviving base line: " .. vim.inspect(blob(f2.root)), 15000)
			settle()

			-- Range staging both the changed line and the trailing deletion must not
			-- leave a trailing newline on the resulting noeol index blob.
			h.exec({ "git", "reset", "-q", "HEAD", "--", "sample.txt" }, f2.root)
			s.refresh(buf2, true)
			vim.cmd("%LazyVCS hunk stage")
			s.wait(function()
				return blob(f2.root) == "one_x"
			end, "range staging with trailing deletion added a newline: " .. vim.inspect(blob(f2.root)), 15000)
			settle()
		end),

		case("test_signs_stage_hunk_refuses_filtered_files_and_stages_empty_base", function()
			local f, buf = s.fixture(false)
			local seen = messages()
			h.write_file(f.root .. "/.gitattributes", "sample.txt filter=redact\nnew.txt filter=redact\n")
			h.exec({ "git", "add", ".gitattributes" }, f.root)
			h.exec({ "git", "commit", "-qm", "filter attr" }, f.root)
			local git = require("lazyvcs.backends.git")
			local sync_payload = assert(git.load_base(f.file))
			local async_payload = assert(h.await(function(done)
				git.load_base_async(f.file, done)
			end, "filtered async base load failed", 15000))
			assert(sync_payload.base_identity.filter == "redact", vim.inspect(sync_payload.base_identity))
			assert(vim.deep_equal(sync_payload.base_identity, async_payload.base_identity))

			s.refresh(buf, true)
			api.nvim_win_set_cursor(0, { 2, 0 })
			vim.cmd("LazyVCS hunk stage")
			wait_message(seen, "Git filters this file; stage or unstage it from the sidebar")
			settle()
			assert(#staged(f.root) == 0, "filtered file was staged by hunk patch")

			vim.cmd.write()
			h.exec({ "git", "add", "sample.txt" }, f.root)
			s.refresh(buf, true)
			seen = messages()
			api.nvim_win_set_cursor(0, { 2, 0 })
			vim.cmd("LazyVCS hunk unstage")
			wait_message(seen, "Git filters this file; stage or unstage it from the sidebar")
			settle()
			assert(vim.deep_equal(staged(f.root), { "-two", "+changed" }), "filtered file was unstaged by hunk patch")

			local new_path = f.root .. "/new.txt"
			h.write_file(new_path, "fresh\n")
			vim.cmd.edit(vim.fn.fnameescape(new_path))
			s.refresh(api.nvim_get_current_buf(), true)
			vim.cmd("LazyVCS hunk stage")
			s.wait(function()
				return h.exec({ "git", "diff", "--cached", "--name-status", "--", "new.txt" }, f.root) == "A\tnew.txt\n"
			end, "empty-base git add for filtered file did not stage", 15000)
			settle()
		end),

		case("test_signs_stage_hunk_rejects_concurrent_run_during_async_base_load", function()
			local f, buf = s.fixture(false)
			local seen = messages()
			s.refresh(buf, true)
			local backends = require("lazyvcs.backends")
			local original_load = backends.load_base_async
			local pending = {}
			h.stub(backends, "load_base_async", function(path, cb, opts)
				if #pending < 2 then
					pending[#pending + 1] = { path = path, cb = cb, opts = opts }
					return { kill = function() end }
				end
				return original_load(path, cb, opts)
			end)
			s.signs.current_state(buf).loaded = false
			api.nvim_win_set_cursor(0, { 2, 0 })
			vim.cmd("LazyVCS hunk stage")
			s.wait(function()
				return #pending == 1
			end, "first stage call did not reach async base load", 15000)
			vim.cmd("LazyVCS hunk stage")
			s.wait(function()
				return #pending == 2
			end, "concurrent stage call did not trigger async base load", 15000)
			local latest = pending[#pending]
			original_load(latest.path, latest.cb, latest.opts)
			wait_message(seen, "Hunk staging is already running for this buffer")
			wait_staged(f.root, { "-two", "+changed" })
		end),

		case("test_signs_unstage_hunk_aborts_if_window_changes_before_prompt", function()
			local f, buf = two_hunks({ source_control = { confirm_mutations = true } })
			local seen = messages()
			vim.cmd.write()
			h.exec({ "git", "add", "sample.txt" }, f.root)
			s.refresh(buf, true)
			local backends = require("lazyvcs.backends")
			local original_validate = backends.validate_editable_base_async
			local held
			h.stub(backends, "validate_editable_base_async", function(path, identity, cb, opts)
				held = function()
					return original_validate(path, identity, cb, opts)
				end
				return { kill = function() end }
			end)
			api.nvim_win_set_cursor(0, { 9, 0 })
			vim.cmd("LazyVCS hunk unstage")
			s.wait(function()
				return held ~= nil
			end, "unstage did not start index validation", 15000)
			vim.cmd("vnew")
			held()
			wait_message(seen, "The buffer or its index base changed; nothing was unstaged")
			assert(vim.fn.maparg("1", "n", false, true).callback == nil, "confirmation opened after window change")
			s.wait(function()
				local state = s.signs.current_state(buf)
				return state and (state.native_holds or 0) == 0
			end, "aborted unstage leaked native hold", 15000)
			assert(vim.deep_equal(staged(f.root), { "-2", "+two", "-9", "+nine" }), vim.inspect(staged(f.root)))
		end),

		case("test_signs_stage_hunk_aborts_apply_if_state_changes_after_confirm", function()
			local backends = require("lazyvcs.backends")
			local original_validate = backends.validate_editable_base_async

			-- 1. Non-empty stage: base_generation changes during post-confirm read_index.
			local f, buf = s.fixture(false, { source_control = { confirm_mutations = true } })
			local seen = messages()
			local held
			h.stub(backends, "validate_editable_base_async", function(_, _, cb)
				held = cb
				return { kill = function() end }
			end)
			api.nvim_win_set_cursor(0, { 2, 0 })
			vim.cmd("LazyVCS hunk stage")
			wait_confirm()()
			s.wait(function()
				return held ~= nil
			end, "stage did not reach post-confirm validation", 15000)
			s.signs.current_state(buf).base_generation = s.signs.current_state(buf).base_generation + 1
			assert(held)(true)
			wait_message(seen, "The buffer or its index base changed; nothing was staged")
			settle()
			assert(#staged(f.root) == 0, "stale stage applied after base_generation changed")

			-- 2. Empty-base stage: buffer changes during post-confirm validation.
			local new_path = f.root .. "/new.txt"
			h.write_file(new_path, "fresh\n")
			vim.cmd.edit(vim.fn.fnameescape(new_path))
			local new_buf = api.nvim_get_current_buf()
			s.refresh(new_buf, true)
			seen, held = messages(), nil
			vim.cmd("LazyVCS hunk stage")
			wait_confirm()()
			s.wait(function()
				return held ~= nil
			end, "empty-base stage did not reach post-confirm validation", 15000)
			s.edit(new_buf, { "fresh", "edited" })
			assert(held)(true)
			wait_message(seen, "The buffer or its index base changed; nothing was staged")
			settle()
			assert(h.exec({ "git", "diff", "--cached", "--name-only" }, f.root) == "", "stale git add ran")

			-- 3. Unstage: base_generation changes during post-confirm recheck.
			local f3, buf3 = two_hunks({ source_control = { confirm_mutations = true } })
			vim.cmd.write()
			h.exec({ "git", "add", "sample.txt" }, f3.root)
			s.refresh(buf3, true)
			seen, held = messages(), nil
			local calls = 0
			h.stub(backends, "validate_editable_base_async", function(path, identity, cb, opts)
				calls = calls + 1
				if calls == 1 then
					return original_validate(path, identity, cb, opts)
				end
				held = cb
				return { kill = function() end }
			end)
			api.nvim_win_set_cursor(0, { 9, 0 })
			vim.cmd("LazyVCS hunk unstage")
			wait_confirm()()
			s.wait(function()
				return held ~= nil
			end, "unstage did not reach post-confirm validation", 15000)
			s.signs.current_state(buf3).base_generation = s.signs.current_state(buf3).base_generation + 1
			assert(held)(true)
			wait_message(seen, "The buffer or its index base changed; nothing was unstaged")
			settle()
			assert(vim.deep_equal(staged(f3.root), { "-2", "+two", "-9", "+nine" }), vim.inspect(staged(f3.root)))
		end),
	}
end
