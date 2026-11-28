-- Compare panes borrow real buffers and windows. They must leave highlight
-- namespaces, folds, labels, buffer lists, and saved sessions as they found them.
return function(ctx)
	local h, api = ctx.helpers, vim.api
	local compare, util = require("lazyvcs.compare"), require("lazyvcs.util")
	local function ready(s)
		ctx.wait_for(function()
			return s.preview_result and not s.preview_job and not s.job
		end, "Compare did not load", 15000)
	end
	local function setup(opts)
		require("lazyvcs").setup(vim.tbl_deep_extend("force", {
			use_gitsigns = false,
			signs = { enabled = false },
			blame = { persist = false },
		}, opts or {}))
	end
	-- An untracked a.txt is the first file and gets a private Compare buffer.
	local function private_fixture(opts)
		setup(opts)
		local f = h.make_git_fixture()
		h.write_file(f.root .. "/a.txt", "first\n")
		h.write_file(f.root .. "/b.txt", "second\n")
		vim.cmd.edit(vim.fn.fnameescape(f.file))
		local origin = api.nvim_get_current_win()
		local s = assert(compare.open({ path = f.root, base = "HEAD" }))
		ready(s)
		assert(s.shown_item.relpath == "a.txt" and s.worktree, "a.txt is not an editable working buffer")
		assert(not vim.bo[s.right].buflisted, "a.txt is not private")
		return f, s, origin
	end
	local function navigate(s, direction, relpath)
		compare.navigate_file(direction, 1)
		ctx.wait_for(function()
			return s.shown_item and s.shown_item.relpath == relpath and not s.preview_job and s.preview_result
		end, "Compare did not show " .. relpath, 15000)
	end
	local cases = {}

	-- A global nvim_set_hl_ns() theme keeps working in panes and copies.
	for _, mode in ipairs({ "syntax", "editor" }) do
		cases[#cases + 1] = {
			"test_core_compare_panes_keep_global_highlight_namespace_" .. mode,
			function()
				local theme = api.nvim_create_namespace("lazyvcs-test-global-theme")
				api.nvim_set_hl(theme, "Normal", { fg = 0xd0d0d0, bg = 0x102030 })
				api.nvim_set_hl(theme, "DiffText", { fg = 0xffffff, bg = 0xaf0000 })
				api.nvim_set_hl(theme, "DiffChange", { bg = 0x5f0000 })
				api.nvim_set_hl_ns(theme)
				local ok, err = xpcall(function()
					-- A fresh window, without a namespace from earlier tests.
					vim.cmd("tabnew")
					vim.cmd("silent! tabonly!")
					local _, s, origin = private_fixture({ diff_highlighting = mode })
					local before = api.nvim_get_hl_ns({ winid = origin })
					assert(before == -1, "the editor window was already namespaced")
					local function effective(win, name)
						local ns = api.nvim_get_hl_ns({ winid = win })
						if ns == -1 then
							ns = api.nvim_get_hl_ns({})
						end
						return api.nvim_get_hl(ns, { name = name, link = false }).bg
					end
					for _, win in ipairs({ s.leftwin, s.rightwin }) do
						assert(effective(win, "DiffText") == 0xaf0000, mode .. " pane lost the theme's DiffText")
						assert(effective(win, "Normal") == 0x102030, mode .. " pane lost the theme's Normal")
					end
					-- A split of a pane ends with the namespace an editor window has.
					api.nvim_set_current_win(s.rightwin)
					vim.cmd("split")
					local copy = api.nvim_get_current_win()
					assert(api.nvim_get_hl_ns({ winid = copy }) == before, "the copy changed highlight namespace")
					assert(effective(copy, "Normal") == 0x102030, "the copy lost the theme")
					api.nvim_win_close(copy, true)
					compare.close(s)
					assert(api.nvim_get_hl_ns({ winid = origin }) == before, "Compare changed the editor's namespace")
				end, debug.traceback)
				api.nvim_set_hl_ns(0)
				assert(ok, err)
			end,
		}
	end

	-- Removing an untouched private buffer does not bring it back.
	for _, command in ipairs({ "bdelete", "bunload" }) do
		cases[#cases + 1] = {
			"test_core_compare_worktree_" .. command .. "_keeps_private_buffer_unlisted",
			function()
				local _, s = private_fixture()
				local buf = s.right
				api.nvim_set_current_win(s.rightwin)
				vim.cmd(command)
				ctx.wait_for(function()
					return not s.worktree and not s.preview_job and s.preview_result
				end, "Compare did not recover", 15000)
				assert(
					not api.nvim_buf_is_valid(buf) or not vim.bo[buf].buflisted,
					command .. " listed the removed private buffer again"
				)
				compare.close(s)
				assert(not api.nvim_buf_is_valid(buf) or not vim.bo[buf].buflisted, "the buffer was listed on close")
				local again = assert(compare.open({ path = s.root, base = "HEAD" }))
				ready(again)
				assert(again.right ~= buf, "Compare reused the removed buffer as a user buffer")
				compare.close(again)
			end,
		}
	end

	-- A reread from another tab uses an autocmd window, not a user window.
	cases[#cases + 1] = {
		"test_core_compare_worktree_background_reread_keeps_private_buffer_private",
		function()
			local f, s = private_fixture()
			local buf = s.right
			local autoread = vim.o.autoread
			vim.o.autoread = true
			vim.cmd("tabprevious")
			assert(api.nvim_get_current_tabpage() ~= s.tab)
			h.write_file(f.root .. "/a.txt", "first\nexternal change\n")
			vim.cmd("checktime")
			vim.o.autoread = autoread
			assert(api.nvim_buf_get_lines(buf, 1, 2, false)[1] == "external change", "checktime did not reread")
			vim.wait(50)
			api.nvim_set_current_tabpage(s.tab)
			navigate(s, "next", "b.txt")
			assert(not api.nvim_buf_is_valid(buf), "a background reread kept the private buffer")
			compare.close(s)
		end,
	}

	-- Writing a copy elsewhere does not adopt the buffer; an edit still does.
	for _, variant in ipairs({ "copy", "edited_copy" }) do
		cases[#cases + 1] = {
			"test_core_compare_worktree_write_" .. variant .. "_retention",
			function()
				local _, s = private_fixture()
				local buf = s.right
				api.nvim_set_current_win(s.rightwin)
				local copy = vim.fs.normalize(vim.fn.tempname()) .. "-a-copy.txt"
				if variant == "copy" then
					vim.cmd("write " .. vim.fn.fnameescape(copy))
				else
					vim.cmd("%s/first/copied/ | write " .. vim.fn.fnameescape(copy))
				end
				assert(vim.fn.filereadable(copy) == 1, "the copy was not written")
				vim.wait(50)
				local edited = variant == "edited_copy"
				assert(vim.bo[buf].buflisted == edited, "write to another file changed listing")
				navigate(s, "next", "b.txt")
				assert(api.nvim_buf_is_valid(buf), "file cycling removed a jump target")
				assert(vim.bo[buf].buflisted == edited, "file cycling changed listing")
				compare.close(s)
				assert(api.nvim_buf_is_valid(buf) == edited, "write to another file changed retention")
				vim.fn.delete(copy)
			end,
		}
	end

	-- A picker preview in the pane never receives the WORKTREE label.
	cases[#cases + 1] = {
		"test_core_compare_worktree_picker_preview_keeps_labels_off",
		function()
			local f, s, origin = private_fixture()
			h.write_file(f.root .. "/c.txt", "picked\n")
			local picked = vim.fn.bufadd(f.root .. "/c.txt")
			vim.fn.bufload(picked)
			vim.bo[picked].buflisted = true
			local buf = s.right
			-- The picker previews c.txt in the unfocused pane.
			api.nvim_set_current_win(s.sidewin)
			api.nvim_win_set_buf(s.rightwin, picked)
			-- Compare updates while the preview is open.
			api.nvim_buf_set_lines(buf, 0, -1, false, { "first", "added" })
			vim.wait(400)
			assert(
				not tostring(util.get_win_option(s.rightwin, "winbar")):find("WORKTREE", 1, true),
				"the preview received Compare's label"
			)
			-- The picker confirms c.txt; Compare routes it to the editor.
			api.nvim_set_current_win(s.rightwin)
			ctx.wait_for(function()
				return api.nvim_win_get_buf(s.rightwin) == buf and api.nvim_win_get_buf(origin) == picked
			end, "picker selection was not routed", 15000)
			assert(tostring(util.get_win_option(s.rightwin, "winbar")):find("WORKTREE", 1, true), "pane lost its label")
			for _, win in ipairs({ origin }) do
				assert(
					not tostring(util.get_win_option(win, "winbar")):find("WORKTREE", 1, true),
					"the editor shows Compare's label"
				)
			end
			api.nvim_set_current_win(origin)
			vim.cmd("vsplit")
			vim.cmd.buffer(picked)
			local split = api.nvim_get_current_win()
			assert(
				not tostring(util.get_win_option(split, "winbar")):find("WORKTREE", 1, true),
				"a split of the editor shows Compare's label"
			)
			api.nvim_win_close(split, true)
			compare.close(s)
		end,
	}

	-- A session saved during Compare leaves a user's later diff alone.
	cases[#cases + 1] = {
		"test_core_compare_worktree_restored_session_keeps_user_diff",
		function()
			local _, s = private_fixture()
			navigate(s, "next", "b.txt")
			navigate(s, "prev", "a.txt")
			local path = api.nvim_buf_get_name(s.right)
			api.nvim_set_current_win(s.rightwin)
			local sessionoptions = vim.o.sessionoptions
			local session = vim.fs.normalize(vim.fn.tempname()) .. ".vim"
			local ok, err = xpcall(function()
				-- Save only the Compare tab, with window-local options.
				vim.o.sessionoptions = "options,winsize"
				vim.cmd("mksession! " .. vim.fn.fnameescape(session))
				compare.close(s)
				-- A fresh window for the session to reuse.
				vim.cmd("tabnew")
				vim.cmd("silent! tabonly!")
				vim.cmd("source " .. vim.fn.fnameescape(session))
				local restored
				for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
					if
						util.canonical_path(api.nvim_buf_get_name(api.nvim_win_get_buf(win)))
						== util.canonical_path(path)
					then
						restored = win
					end
				end
				assert(restored, "the session did not restore the pane window")
				assert(not vim.w[restored].lazyvcs_compare)
				-- The user replaces the restored state with a diff of their own, then reloads.
				api.nvim_set_current_win(restored)
				vim.cmd("diffoff")
				vim.cmd("diffthis")
				vim.cmd.edit()
				assert(vim.wo[restored].diff, "reloading turned off the user's diff")
				vim.cmd("diffoff!")
			end, debug.traceback)
			vim.o.sessionoptions = sessionoptions
			vim.fn.delete(session)
			assert(ok, err)
		end,
	}
	-- Writing part of the buffer, or appending it, over its own file is editing it.
	for _, variant in ipairs({ "range", "append" }) do
		cases[#cases + 1] = {
			"test_core_compare_worktree_" .. variant .. "_write_to_own_file_retains_buffer",
			function()
				setup()
				local f = h.make_git_fixture()
				h.write_file(f.root .. "/a.txt", "keep 1\nkeep 2\nkeep 3\n")
				h.write_file(f.root .. "/b.txt", "second\n")
				vim.cmd.edit(vim.fn.fnameescape(f.file))
				local s = assert(compare.open({ path = f.root, base = "HEAD" }))
				ready(s)
				local buf = s.right
				assert(s.shown_item.relpath == "a.txt" and s.worktree, "a.txt is not an editable working buffer")
				assert(not vim.bo[buf].buflisted, "a.txt is not private")
				api.nvim_set_current_win(s.rightwin)
				vim.cmd(variant == "range" and "1,1write!" or "write >> %")
				ctx.wait_for(function()
					return vim.bo[buf].buflisted
				end, "writing to its own file left the buffer private")
				assert(vim.bo[buf].buflisted, "writing to its own file left the buffer private")
				navigate(s, "next", "b.txt")
				assert(api.nvim_buf_is_valid(buf), "Compare discarded the buffer the user wrote")
				compare.close(s)
			end,
		}
	end

	-- A picker previewing in the sidebar window gets none of the sidebar's labels.
	cases[#cases + 1] = {
		"test_core_compare_sidebar_preview_keeps_sidebar_labels_off",
		function()
			local f, s = private_fixture()
			h.write_file(f.root .. "/c.txt", "picked\n")
			local picked = vim.fn.bufadd(f.root .. "/c.txt")
			vim.fn.bufload(picked)
			vim.bo[picked].buflisted = true
			-- The picker's input keeps focus while it previews in the sidebar window.
			local input = api.nvim_open_win(
				api.nvim_create_buf(false, true),
				true,
				{ relative = "editor", row = 1, col = 1, width = 20, height = 1 }
			)
			api.nvim_win_set_buf(s.sidewin, picked)
			local function clean(win, context)
				local winbar = tostring(util.get_win_option(win, "winbar"))
				local statusline = tostring(util.get_win_option(win, "statusline"))
				assert(
					not winbar:find("LazyVcsComparePath", 1, true) and not statusline:find("? help", 1, true),
					context .. " shows the sidebar's labels: " .. vim.inspect({ winbar, statusline })
				)
			end
			-- A refresh finishes while the preview is open.
			compare.refresh(s)
			ctx.wait_for(function()
				return not s.job
			end, "the refresh did not finish", 15000)
			clean(s.sidewin, "the preview")
			-- The picker closes and puts the sidebar back itself.
			api.nvim_win_set_buf(s.sidewin, s.sidebar)
			api.nvim_win_close(input, true)
			ctx.wait_for(function()
				return tostring(util.get_win_option(s.sidewin, "statusline")):find("? help", 1, true) ~= nil
			end, "the sidebar lost its hints")
			assert(
				tostring(util.get_win_option(s.sidewin, "statusline")):find("? help", 1, true),
				"the sidebar lost its hints"
			)
			vim.cmd("tabnew")
			vim.cmd.buffer(picked)
			clean(api.nvim_get_current_win(), "a new window on the previewed file")
			vim.cmd("tabclose")
			compare.close(s)
		end,
	}

	-- A picker that cancels an unfocused preview gets the latest label back.
	cases[#cases + 1] = {
		"test_core_compare_unfocused_preview_cancel_restores_latest_label",
		function()
			local f, s = private_fixture()
			h.write_file(f.root .. "/c.txt", "picked\n")
			local picked = vim.fn.bufadd(f.root .. "/c.txt")
			vim.fn.bufload(picked)
			local buf = s.right
			api.nvim_set_current_win(s.sidewin)
			api.nvim_win_set_buf(s.rightwin, picked)
			-- The working buffer changes while the preview is open.
			api.nvim_buf_set_lines(buf, 0, -1, false, { "first", "added" })
			ctx.wait_for(function()
				return tostring(s.right_label):find("unsaved", 1, true) ~= nil
			end, "Compare did not see the change", 3000)
			-- The picker cancels and restores the pane's buffer itself.
			api.nvim_win_set_buf(s.rightwin, buf)
			ctx.wait_for(function()
				return tostring(util.get_win_option(s.rightwin, "winbar")):find("WORKTREE (unsaved)", 1, true) ~= nil
			end, "the pane shows a stale label")
			local winbar = tostring(util.get_win_option(s.rightwin, "winbar"))
			assert(winbar:find("WORKTREE (unsaved)", 1, true), "the pane shows a stale label: " .. winbar)
			vim.bo[buf].modified = false
			compare.close(s)
		end,
	}

	-- Sourcing a session from the Compare tab keeps the layout it restores there.
	for _, from in ipairs({ "side", "right" }) do
		cases[#cases + 1] = {
			"test_core_compare_session_sourced_from_" .. from .. "_keeps_restored_tab",
			function()
				setup()
				local f = h.make_git_fixture()
				h.write_file(f.root .. "/a.txt", "first\n")
				local other = h.tempdir() .. "/other.txt"
				h.write_file(other, "other\n")
				vim.cmd("tabnew")
				vim.cmd("silent! tabonly!")
				vim.cmd.edit(vim.fn.fnameescape(f.file))
				vim.cmd("vsplit " .. vim.fn.fnameescape(other))
				local sessionoptions = vim.o.sessionoptions
				local session = vim.fs.normalize(vim.fn.tempname()) .. ".vim"
				local ok, err = xpcall(function()
					vim.o.sessionoptions = "blank,buffers,curdir,folds,help,tabpages,winsize,terminal"
					vim.cmd("mksession! " .. vim.fn.fnameescape(session))
					local s = assert(compare.open({ path = f.root, base = "HEAD" }))
					ready(s)
					api.nvim_set_current_win(from == "side" and s.sidewin or s.rightwin)
					vim.cmd("source " .. vim.fn.fnameescape(session))
					ctx.wait_for(function()
						return s.closed and not vim.w[api.nvim_get_current_win()].lazyvcs_compare
					end, "Compare did not end")
					local names = {}
					for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
						names[#names + 1] = vim.fs.basename(api.nvim_buf_get_name(api.nvim_win_get_buf(win)))
						assert(not vim.w[win].lazyvcs_compare, "a restored window is still a Compare window")
					end
					table.sort(names)
					assert(
						#api.nvim_list_tabpages() == 1 and table.concat(names, ",") == "other.txt,sample.txt",
						"Compare closed the restored layout: " .. vim.inspect(names)
					)
					assert(s.closed, "Compare did not end")
				end, debug.traceback)
				vim.o.sessionoptions = sessionoptions
				vim.fn.delete(session)
				assert(ok, err)
			end,
		}
	end
	-- A session of the Compare tab sourced from its right pane leaves a window
	-- whose later diff belongs to the user.
	cases[#cases + 1] = {
		"test_core_compare_session_sourced_in_pane_keeps_later_user_diff",
		function()
			local _, s = private_fixture()
			local path = api.nvim_buf_get_name(s.right)
			local sessionoptions = vim.o.sessionoptions
			local session = vim.fs.normalize(vim.fn.tempname()) .. ".vim"
			local ok, err = xpcall(function()
				vim.o.sessionoptions = "options,winsize"
				api.nvim_set_current_win(s.rightwin)
				vim.cmd("mksession! " .. vim.fn.fnameescape(session))
				vim.cmd("source " .. vim.fn.fnameescape(session))
				local restored
				ctx.wait_for(function()
					restored = nil
					for _, win in ipairs(api.nvim_list_wins()) do
						if
							util.canonical_path(api.nvim_buf_get_name(api.nvim_win_get_buf(win)))
							== util.canonical_path(path)
						then
							restored = win
						end
					end
					return restored ~= nil
				end, "the session did not restore the pane's file")
				assert(restored, "the session did not restore the pane's file")
				api.nvim_set_current_win(restored)
				vim.cmd("diffoff")
				vim.cmd("diffthis")
				vim.cmd.edit()
				assert(vim.wo[restored].diff, "reloading turned off the user's diff")
				vim.cmd("diffoff!")
			end, debug.traceback)
			vim.o.sessionoptions = sessionoptions
			vim.fn.delete(session)
			pcall(compare.close, s)
			vim.cmd("silent! tabonly!")
			assert(ok, err)
		end,
	}
	return cases
end
