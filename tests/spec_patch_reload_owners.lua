return function(ctx)
	local h, api, p = ctx.helpers, vim.api, require("patch_helpers")
	local cases = {}
	local write = h.write_bytes
	local keys = h.feed
	local function wait(fn)
		ctx.wait_for(fn, "patch reload owner did not settle", 15000)
	end
	local text = h.buf_text
	local function reload(root, win, buf)
		local tick = api.nvim_buf_get_changedtick(buf)
		keys("R")
		local title
		ctx.wait_for_vcs(root, function()
			title = api.nvim_get_option_value("winbar", { win = win })
			return not title:find("LOADING", 1, true)
		end, "patch reload did not finish")
		assert(api.nvim_buf_get_changedtick(buf) ~= tick, "R left the old patch in place")
		assert(title:match("%d+ files %+%d+ %-%d+"), title .. "\n" .. text(buf))
	end
	local track, hooks
	local function open(opts)
		return assert(track)(opts)
	end
	local function ui(path)
		local task = open({ path = path })
		local win, buf = api.nvim_get_current_win(), api.nvim_get_current_buf()
		p.wait_for_task(ctx, path, task)
		return win, buf
	end
	local function anchor(buf)
		for row, line in ipairs(api.nvim_buf_get_lines(buf, 0, -1, false)) do
			if line == "+changed" then
				return row
			end
		end
		error("missing native hunk anchor")
	end
	local function title_hook(fn)
		hooks[#hooks + 1] = api.nvim_create_autocmd("OptionSet", { pattern = "winbar", nested = true, callback = fn })
	end
	local function case(name, fn)
		cases[#cases + 1] = p.case("test_patch_reload_owners_" .. name, function()
			local cwd = vim.fn.getcwd()
			h.defer(function()
				h.wipe_patch_buffers()
				vim.cmd.cd(cwd)
			end)
			track = p.tracked()
			h.keep(vim, "notify")
			hooks = {}
			h.defer(function()
				for _, id in ipairs(hooks) do
					pcall(api.nvim_del_autocmd, id)
				end
			end)
			fn()
		end)
	end
	case("native_R_revalidates_original_path_owner", function()
		local f = h.make_git_fixture()
		local child = f.root .. "/nested"
		vim.fn.mkdir(child)
		write(child .. "/loose.txt", "NESTED STAGED OWN BYTES\n")
		local win, buf = ui(child)
		assert(text(buf):find("+NESTED STAGED OWN BYTES", 1, true))
		h.exec({ "git", "init", child }, f.root)
		h.exec({ "git", "add", "loose.txt" }, child)
		assert(
			require("lazyvcs.util").canonical_path(
				h.exec({ "git", "rev-parse", "--show-toplevel" }, child):gsub("\r?\n$", "")
			) == child
		)
		assert(h.exec({ "git", "diff", "--cached" }, child):find("+NESTED STAGED OWN BYTES", 1, true))
		-- Reload remains scoped to its original path even when the window cwd changes.
		api.nvim_set_current_win(win)
		vim.cmd.lcd(h.tempdir())
		reload(child, win, buf)
		assert(text(buf):find("+NESTED STAGED OWN BYTES", 1, true), "R retained the cached outer repository owner")
		assert(not text(buf):find("+changed", 1, true), "R changed its captured scope to the cwd")
	end)
	case("negative_cache_then_new_repository", function()
		local root = h.tempdir()
		local first = {}
		open({
			path = root,
			on_done = function(value, err)
				first.text, first.err, first.done = value, err, true
			end,
		})
		wait(function()
			return first.done
		end)
		assert(not first.text and first.err)
		h.exec({ "git", "init", root }, root)
		write(root .. "/added", "new repository bytes\n")
		h.exec({ "git", "add", "added" }, root)
		local second = {}
		open({
			path = root,
			on_done = function(value, err)
				second.text, second.err, second.done = value, err, true
			end,
		})
		wait(function()
			return second.done
		end)
		assert(second.text and second.text:find("+new repository bytes", 1, true), second.err)
	end)
	for _, invoking in ipairs({ 1, 2 }) do
		case("native_R_cursor_split_" .. invoking, function()
			local f = h.make_git_fixture()
			local _, buf = ui(f.root)
			vim.cmd.vsplit()
			local wins, row = vim.fn.win_findbuf(buf), anchor(buf)
			assert(#wins == 2)
			for _, win in ipairs(wins) do
				api.nvim_win_set_cursor(win, { 2, 0 })
			end
			api.nvim_set_current_win(wins[invoking])
			api.nvim_win_set_cursor(wins[invoking], { row, 0 })
			reload(f.root, wins[invoking], buf)
			assert(api.nvim_win_get_cursor(wins[invoking])[1] == row, "R restored the anchor into another patch copy")
		end)
	end
	for _, mode in ipairs({ "close", "retarget" }) do
		case("departed_invoker_" .. mode, function()
			local f = h.make_git_fixture()
			local _, buf = ui(f.root)
			vim.cmd.vsplit()
			local wins, row = vim.fn.win_findbuf(buf), anchor(buf)
			local other, invoking = wins[1], wins[2]
			api.nvim_set_current_win(invoking)
			api.nvim_win_set_cursor(invoking, { row, 0 })
			local fired, replacement = false, nil
			title_hook(function()
				if not fired and tostring(vim.v.option_new):find("LOADING", 1, true) then
					fired = true
					if mode == "close" then
						api.nvim_win_close(invoking, true)
					else
						replacement = api.nvim_create_buf(false, true)
						api.nvim_buf_set_lines(replacement, 0, -1, false, { "unrelated", "retained cursor" })
						api.nvim_win_set_buf(invoking, replacement)
						api.nvim_win_set_cursor(invoking, { 2, 0 })
					end
				end
			end)
			reload(f.root, other, buf)
			assert(fired and api.nvim_win_get_buf(other) == buf)
			assert(api.nvim_win_get_cursor(other)[1] ~= row, "departed invoker's anchor was stolen into another copy")
			if replacement then
				assert(api.nvim_win_get_buf(invoking) == replacement and api.nvim_win_get_cursor(invoking)[1] == 2)
			end
		end)
	end
	case("latest_request_after_final_title_wins", function()
		local f = h.make_git_fixture()
		write(f.root .. "/loose", "superseded untracked content\n")
		local win, buf = ui(f.root)
		api.nvim_win_set_cursor(win, { anchor(buf), 0 })
		local errors, requested = {}, false
		---@type table?
		local replacement
		vim.notify = function(message, level)
			if level == vim.log.levels.ERROR then
				errors[#errors + 1] = tostring(message)
			end
		end
		title_hook(function()
			local value = tostring(vim.v.option_new)
			if not requested and value:find("PATCH | ", 1, true) and not value:find("LOADING", 1, true) then
				requested = true
				replacement = open({ path = f.root, include_untracked = false })
			end
		end)
		keys("R")
		wait(function()
			return type(replacement) == "table" and replacement.done
		end)
		assert(replacement and not replacement.cancelled and text(buf):find("+changed", 1, true))
		assert(not text(buf):find("superseded untracked content", 1, true))
		assert(#errors == 0, "old final-title callback restored a stale cursor: " .. table.concat(errors, ";"))
	end)
	for _, when in ipairs({ "loading", "complete" }) do
		case("other_editor_focus_" .. when, function()
			local f = h.make_git_fixture()
			vim.cmd.edit(vim.fn.fnameescape(f.file))
			local editor = api.nvim_get_current_win()
			api.nvim_win_set_cursor(editor, { 2, 0 })
			local win, buf = ui(f.root)
			local row, fired = anchor(buf), false
			api.nvim_win_set_cursor(win, { row, 0 })
			title_hook(function()
				local value = tostring(vim.v.option_new)
				local loading = value:find("LOADING", 1, true) ~= nil
				if not fired and value:find("PATCH | ", 1, true) and loading == (when == "loading") then
					fired = true
					api.nvim_set_current_win(editor)
				end
			end)
			reload(f.root, win, buf)
			assert(fired and api.nvim_win_get_cursor(editor)[1] == 2)
			assert(api.nvim_win_get_cursor(win)[1] == row, "callback focus moved the patch anchor into another editor")
		end)
	end
	return cases
end
