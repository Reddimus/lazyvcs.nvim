-- Blame split windows and line-log popups. lazyvcs.blame owns inline blame,
-- history changes and setup, and re-exports blame_split and line_log.
local backends = require("lazyvcs.backends")
local context = require("lazyvcs.blame_context")
local compat = require("lazyvcs.compat")
local config = require("lazyvcs.config")
local util = require("lazyvcs.util")
local source_options = require("lazyvcs.blame_source_options")
local M = {}

-- Shared helpers from lazyvcs.blame (see M.bind).
local notify, protect, supported_blame_buffer, stop_timer, history_changing

local blame_views = {}
local line_log_views = {}
local apply_win_options = util.set_win_options

local function close_blame(source_bufnr, expected, deferred)
	local view = blame_views[source_bufnr]
	if not view or (expected and view ~= expected) then
		return false
	end
	blame_views[source_bufnr] = nil
	view.closed = true
	if view.augroup then
		pcall(vim.api.nvim_del_augroup_by_id, view.augroup)
	end
	if view.timer then
		stop_timer(view.timer)
		view.timer = nil
	end
	if view.handle then
		local handle = view.handle
		view.handle = nil
		pcall(handle.kill, handle, 15)
	end
	source_options.release(view.source_lease)
	local function dispose()
		if util.win_is_valid(view.winid) and vim.api.nvim_win_get_buf(view.winid) == view.bufnr then
			pcall(vim.api.nvim_win_close, view.winid, true)
		end
		if util.buf_is_valid(view.bufnr) then
			pcall(vim.api.nvim_buf_delete, view.bufnr, { force = true })
		end
	end
	if deferred then
		vim.schedule(protect(dispose))
	else
		dispose()
	end
	return true
end

local function close_line_log(source_bufnr, expected, deferred)
	local view = line_log_views[source_bufnr]
	if not view or (expected and view ~= expected) then
		return false
	end
	line_log_views[source_bufnr] = nil
	view.closing = true
	if view.augroup then
		pcall(vim.api.nvim_del_augroup_by_id, view.augroup)
	end
	if view.handle then
		local handle = view.handle
		view.handle = nil
		pcall(handle.kill, handle, 15)
	end
	local function dispose()
		if util.win_is_valid(view.winid) and vim.api.nvim_win_get_buf(view.winid) == view.bufnr then
			pcall(vim.api.nvim_win_close, view.winid, true)
		end
		if util.buf_is_valid(view.bufnr) and #vim.fn.win_findbuf(view.bufnr) == 0 then
			pcall(vim.api.nvim_buf_delete, view.bufnr, { force = true })
		end
	end
	if deferred then
		vim.schedule(protect(dispose))
	else
		dispose()
	end
	return true
end

-- Reuse one namespace across blame splits. Extmarks are buffer-local; namespaces cannot
-- be deleted.
local split_ns_id = vim.api.nvim_create_namespace("lazyvcs_blame_split")

local function bounded_span(bufnr, row, first, last, line, group)
	if first and last and first >= 0 and first < last and last <= #line then
		vim.api.nvim_buf_set_extmark(bufnr, split_ns_id, row, first, { end_col = last, hl_group = group })
	end
end

local function highlight_blame(bufnr, lines, spans)
	for idx, line in ipairs(lines) do
		local row_spans = spans and spans[idx]
		if row_spans then
			for _, span in ipairs(row_spans) do
				bounded_span(bufnr, idx - 1, span[1], span[2], line, span[3])
			end
		end
	end
end

local function source_present(bufnr, winid)
	return util.buf_is_valid(bufnr)
		and vim.api.nvim_buf_is_loaded(bufnr)
		and util.win_is_valid(winid)
		and vim.api.nvim_win_get_buf(winid) == bufnr
end

local padding_ns_id = vim.api.nvim_create_namespace("lazyvcs_blame_padding")

local function virtual_rows(source_bufnr, source_win)
	local rows = {}
	for _, mark in
		ipairs(vim.api.nvim_buf_get_extmarks(source_bufnr, -1, 0, -1, { details = true, type = "virt_lines" }))
	do
		local details = mark[4]
		if details and not details.invalid and details.virt_lines and #details.virt_lines > 0 then
			rows[#rows + 1] = { row = mark[2], count = #details.virt_lines, above = details.virt_lines_above or false }
		end
	end
	if vim.wo[source_win].diff then
		vim.api.nvim_win_call(source_win, function()
			local count = vim.api.nvim_buf_line_count(source_bufnr)
			for line = vim.fn.line("w0"), math.min(count + 1, vim.fn.line("w$") + 1) do
				local filler = vim.fn.diff_filler(line)
				if filler > 0 then
					rows[#rows + 1] = { row = math.min(line, count) - 1, count = filler, above = line <= count }
				end
			end
		end)
	end
	return rows
end

local function pad_split(view, rows)
	if vim.deep_equal(view.virtual_rows, rows) then
		return
	end
	view.virtual_rows = rows
	vim.api.nvim_buf_clear_namespace(view.bufnr, padding_ns_id, 0, -1)
	local count = vim.api.nvim_buf_line_count(view.bufnr)
	for _, item in ipairs(rows) do
		if item.row < count then
			local padding = {}
			for _ = 1, item.count do
				padding[#padding + 1] = { { "", "Normal" } }
			end
			vim.api.nvim_buf_set_extmark(view.bufnr, padding_ns_id, item.row, 0, {
				virt_lines = padding,
				virt_lines_above = item.above,
			})
		end
	end
end

local function winbar_rows(win)
	local info = vim.fn.getwininfo(win)[1]
	return info and info.winbar or 0
end

local function match_winbar(view)
	local value = winbar_rows(view.source_winid) > 0 and " " or ""
	if util.get_win_option(view.winid, "winbar") ~= value then
		util.set_win_option(view.winid, "winbar", value)
	end
end

local function align_split_view(view)
	local source, blame = view.source_winid, view.winid
	match_winbar(view)
	pad_split(view, virtual_rows(vim.api.nvim_win_get_buf(source), source))
	source_options.apply(view.source_lease, { scrollbind = false, cursorbind = false })
	apply_win_options(blame, { scrollbind = false, cursorbind = false })
	local saved = vim.api.nvim_win_call(source, vim.fn.winsaveview)
	local count = vim.api.nvim_buf_line_count(view.bufnr)
	vim.api.nvim_win_call(blame, function()
		vim.fn.winrestview({
			lnum = math.min(saved.lnum, count),
			col = 0,
			topline = math.min(saved.topline, count),
			topfill = saved.topfill,
			leftcol = 0,
			skipcol = 0,
		})
	end)
	source_options.apply(view.source_lease, { scrollbind = true, cursorbind = true })
	apply_win_options(blame, { scrollbind = true, cursorbind = true })
end

local function schedule_split_alignment(source_bufnr, view)
	if view.padding_pending then
		return
	end
	view.padding_pending = true
	vim.schedule(protect(function()
		view.padding_pending = nil
		if
			blame_views[source_bufnr] == view
			and source_present(source_bufnr, view.source_winid)
			and vim.api.nvim_win_get_tabpage(view.source_winid) == vim.api.nvim_get_current_tabpage()
			and util.win_is_valid(view.winid)
			and vim.api.nvim_win_get_buf(view.winid) == view.bufnr
		then
			align_split_view(view)
		end
	end, function()
		close_blame(source_bufnr, view)
	end))
end

local function observe_source(view, bufnr, close, changed)
	vim.api.nvim_create_autocmd({ "BufUnload", "BufDelete", "BufWipeout" }, {
		group = view.augroup,
		buffer = bufnr,
		callback = protect(function()
			close(true)
		end),
	})
	vim.api.nvim_create_autocmd("WinClosed", {
		group = view.augroup,
		pattern = tostring(view.source_winid),
		callback = protect(function()
			close(true)
		end),
	})
	local check = protect(function()
		if not source_present(bufnr, view.source_winid) then
			close()
		end
	end, close)
	vim.api.nvim_create_autocmd({ "BufWinLeave", "BufWinEnter", "BufEnter" }, {
		group = view.augroup,
		callback = protect(function()
			vim.schedule(check)
		end, close),
	})
	vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI", "BufWritePost", "BufReadPost", "BufFilePost" }, {
		group = view.augroup,
		buffer = bufnr,
		callback = protect(changed, close),
	})
	compat.on_modified({ group = view.augroup, buffer = bufnr, callback = protect(changed, close) })
	vim.api.nvim_create_autocmd("OptionSet", {
		group = view.augroup,
		pattern = context.options,
		callback = protect(function()
			if vim.api.nvim_get_current_buf() == bufnr then
				changed()
			end
		end, close),
	})
end

function M.blame_split()
	local current = vim.api.nvim_get_current_buf()
	for owner, existing in pairs(blame_views) do
		if existing.bufnr == current then
			if util.win_is_valid(existing.source_winid) then
				vim.api.nvim_set_current_win(existing.source_winid)
			end
			return close_blame(owner, existing)
		end
	end
	local source_bufnr, source_win = vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win()
	if close_blame(source_bufnr) then
		return true
	end
	local path, _, reason = supported_blame_buffer(source_bufnr)
	if not path then
		notify(reason or "Current buffer is not a Git or SVN file", vim.log.levels.WARN)
		return false
	end
	local view = { source_winid = source_win, generation = 0, loading = true }
	blame_views[source_bufnr] = view
	local function close(deferred)
		close_blame(source_bufnr, view, deferred)
	end
	local safe = function(fn)
		return protect(fn, close)
	end
	view.augroup = vim.api.nvim_create_augroup("lazyvcs_blame_" .. source_bufnr, { clear = true })
	local reload
	local function debounce()
		if blame_views[source_bufnr] ~= view then
			return
		end
		view.generation = view.generation + 1
		if view.handle then
			local handle = view.handle
			view.handle = nil
			pcall(handle.kill, handle, 15)
		end
		if view.timer then
			stop_timer(view.timer)
			view.timer = nil
		end
		if history_changing(path) then
			return
		end
		view.timer = vim.defer_fn(
			safe(function()
				view.timer = nil
				reload()
			end),
			config.get().blame.delay_ms
		)
	end
	observe_source(view, source_bufnr, close, debounce)
	local syncing = false
	local sync_cursor = safe(function(from, to)
		if
			syncing
			or blame_views[source_bufnr] ~= view
			or not source_present(source_bufnr, source_win)
			or not util.win_is_valid(view.winid)
			or vim.api.nvim_win_get_buf(view.winid) ~= view.bufnr
		then
			return
		end
		syncing = true
		local line = vim.api.nvim_win_get_cursor(from)[1]
		local max_line = vim.api.nvim_buf_line_count(vim.api.nvim_win_get_buf(to))
		pcall(vim.api.nvim_win_set_cursor, to, { math.min(line, max_line), 0 })
		syncing = false
	end)
	local function render(lines, entries)
		view.raw_lines, view.entries = vim.deepcopy(lines), entries
		local blame_opts, width = config.get().blame, 0
		for _, line in ipairs(lines) do
			width = math.max(width, vim.fn.strdisplaywidth(line))
		end
		local max_width = math.min(blame_opts.split_max_width, math.max(blame_opts.split_min_width, vim.o.columns - 10))
		width = view.winid and vim.api.nvim_win_get_width(view.winid)
			or math.min(math.max(width + 2, blame_opts.split_min_width), max_width)
		view.formatted_width = width
		local spans = {}
		for i, entry in ipairs(entries) do
			if entry.uncommitted then
				local row_spans = {}
				if lines[i] ~= "" then
					row_spans[#row_spans + 1] = { 0, #lines[i], "LazyVcsBlame" }
				end
				spans[i] = row_spans
			else
				local revision, date =
					entry.backend == "svn" and string.format("%6s", entry.revision) or entry.revision, entry.date
				local budget = width - vim.fn.strdisplaywidth(revision .. "  " .. date)
				local row_spans = {}
				if budget >= 0 then
					local author = util.truncate_display(entry.author, budget)
					local padding = math.max(0, math.min(15, budget) - vim.fn.strdisplaywidth(author))
					lines[i] = revision .. " " .. string.rep(" ", padding) .. author .. " " .. date
					local rev_first, rev_last = revision:find("%S+")
					if rev_first then
						row_spans[#row_spans + 1] = { rev_first - 1, rev_last, "LazyVcsBlameRevision" }
					end
					if author ~= "" then
						local author_start = #revision + 1 + padding
						row_spans[#row_spans + 1] = { author_start, author_start + #author, "LazyVcsBlameAuthor" }
					end
				else
					revision = util.truncate_display(revision, width - vim.fn.strdisplaywidth(" " .. date))
					lines[i] = (revision ~= "" and revision .. " " or "") .. util.truncate_display(date, width)
					local rev_first, rev_last = revision:find("%S+")
					if rev_first then
						row_spans[#row_spans + 1] = { rev_first - 1, rev_last, "LazyVcsBlameRevision" }
					end
				end
				spans[i] = row_spans
			end
		end
		if view.winid then
			if
				not util.win_is_valid(view.winid)
				or not util.buf_is_valid(view.bufnr)
				or vim.api.nvim_win_get_buf(view.winid) ~= view.bufnr
			then
				return close()
			end
			vim.bo[view.bufnr].modifiable = true
			vim.api.nvim_buf_set_lines(view.bufnr, 0, -1, false, lines)
			vim.bo[view.bufnr].modifiable = false
			vim.api.nvim_buf_clear_namespace(view.bufnr, split_ns_id, 0, -1)
			view.virtual_rows = nil
			highlight_blame(view.bufnr, lines, spans)
			align_split_view(view)
			return
		end
		view.bufnr = vim.api.nvim_create_buf(false, true)
		vim.api.nvim_buf_set_name(view.bufnr, "lazyvcs://blame/" .. source_bufnr)
		vim.api.nvim_buf_set_lines(view.bufnr, 0, -1, false, lines)
		vim.bo[view.bufnr].buftype = "nofile"
		vim.bo[view.bufnr].bufhidden = "wipe"
		vim.bo[view.bufnr].swapfile = false
		vim.bo[view.bufnr].modifiable = false
		highlight_blame(view.bufnr, lines, spans)
		local callback_win = vim.api.nvim_get_current_win()
		vim.api.nvim_win_call(source_win, function()
			vim.cmd("leftabove " .. width .. "vsplit")
			view.winid = vim.api.nvim_get_current_win()
		end)
		util.show_win_buffer(view.winid, view.bufnr)
		match_winbar(view)
		util.unbind_window(view.winid)
		util.set_win_option(view.winid, "number", false)
		util.set_win_option(view.winid, "relativenumber", false)
		util.set_win_option(view.winid, "signcolumn", "no")
		util.set_win_option(view.winid, "foldcolumn", "0")
		util.set_win_option(view.winid, "foldenable", false)
		util.set_win_option(view.winid, "wrap", false)
		util.set_win_option(view.winid, "linebreak", false)
		util.set_win_option(view.winid, "list", false)
		util.set_win_option(view.winid, "spell", false)
		util.set_win_option(view.winid, "cursorline", false)
		apply_win_options(view.winid, {
			statuscolumn = "",
			scrollbind = true,
			cursorbind = true,
		})
		util.set_win_option(view.winid, "winfixwidth", true)
		util.set_win_option(
			view.winid,
			"winhighlight",
			"Normal:LazyVcsBlame,NormalNC:LazyVcsBlame,EndOfBuffer:LazyVcsBlame"
		)
		pcall(compat.win_set_width, view.winid, width)
		view.source_lease = source_options.acquire(source_bufnr, source_win)
		source_options.apply(view.source_lease, {
			scrollbind = false,
			cursorbind = false,
			wrap = false,
			foldenable = false,
			conceallevel = math.min(vim.wo[source_win].conceallevel, 1),
		})

		if util.win_is_valid(callback_win) then
			vim.api.nvim_set_current_win(callback_win)
		end
		vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI" }, {
			group = view.augroup,
			buffer = source_bufnr,
			callback = safe(function()
				sync_cursor(source_win, view.winid)
			end),
		})
		vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI" }, {
			group = view.augroup,
			buffer = view.bufnr,
			callback = safe(function()
				sync_cursor(view.winid, source_win)
			end),
		})
		local on_geometry_change = safe(function()
			if
				blame_views[source_bufnr] ~= view
				or not source_present(source_bufnr, source_win)
				or not util.win_is_valid(view.winid)
				or vim.api.nvim_win_get_buf(view.winid) ~= view.bufnr
			then
				return
			end
			if view.formatted_width ~= vim.api.nvim_win_get_width(view.winid) then
				render(vim.deepcopy(view.raw_lines), view.entries)
			end
			schedule_split_alignment(source_bufnr, view)
		end)
		vim.api.nvim_create_autocmd("WinScrolled", {
			group = view.augroup,
			pattern = { tostring(source_win), tostring(view.winid) },
			callback = on_geometry_change,
		})
		vim.api.nvim_create_autocmd({ "WinResized", "VimResized" }, {
			group = view.augroup,
			callback = safe(function(event)
				if event.event == "WinResized" then
					local resized = (vim.v.event or {}).windows
					if
						type(resized) == "table"
						and not vim.tbl_contains(resized, source_win)
						and not vim.tbl_contains(resized, view.winid)
					then
						return
					end
				end
				on_geometry_change()
			end),
		})
		vim.api.nvim_create_autocmd("OptionSet", {
			group = view.augroup,
			pattern = "winbar",
			callback = safe(function()
				schedule_split_alignment(source_bufnr, view)
			end),
		})
		vim.api.nvim_create_autocmd("WinClosed", {
			group = view.augroup,
			pattern = tostring(view.winid),
			callback = safe(function()
				close(true)
			end),
		})
		vim.api.nvim_create_autocmd("BufWipeout", {
			group = view.augroup,
			buffer = view.bufnr,
			callback = safe(function()
				close(true)
			end),
		})
		for _, key in ipairs({ "q", "<Esc>" }) do
			compat.keymap_set(
				"n",
				key,
				safe(function()
					close()
				end),
				{ buffer = view.bufnr, silent = true, nowait = true, desc = "Close VCS blame" }
			)
		end
		if vim.api.nvim_win_get_width(view.winid) ~= width then
			return render(lines, entries)
		end
		align_split_view(view)
	end
	reload = safe(function()
		if blame_views[source_bufnr] ~= view or history_changing(path) then
			return
		end
		if view.timer then
			stop_timer(view.timer)
			view.timer = nil
		end
		if view.handle then
			local handle = view.handle
			view.handle = nil
			pcall(handle.kill, handle, 15)
		end
		local captured = context.capture(source_bufnr, source_win)
		if not captured or not util.is_real_file_buffer(source_bufnr) or captured.name == "" then
			return close()
		end
		local target_path, target_err = context.path(captured.name)
		if not target_path then
			close()
			notify(target_err, vim.log.levels.WARN)
			return
		end
		local contents, capture_err, capture = context.contents(captured, config.get().signs.max_file_bytes)
		if not contents or not capture then
			close()
			notify(capture_err, vim.log.levels.WARN)
			return
		end
		view.generation = view.generation + 1
		local generation = view.generation
		local function valid()
			if blame_views[source_bufnr] ~= view or generation ~= view.generation then
				return false
			end
			if
				not source_present(source_bufnr, source_win)
				or (
					view.winid
					and (
						not util.win_is_valid(view.winid)
						or not util.buf_is_valid(view.bufnr)
						or vim.api.nvim_win_get_buf(view.winid) ~= view.bufnr
					)
				)
			then
				close()
				return false
			end
			return context.valid(captured, true) and context.path(captured.name) == target_path
		end
		local function resolved(backend, root, err)
			if not valid() then
				return
			end
			view.handle = nil
			if not backend or not backend.blame_lines_async then
				close()
				notify(err or "Blame is not supported for this buffer", vim.log.levels.WARN)
				return
			end
			view.handle = backend.blame_lines_async(
				target_path,
				safe(function(raw, blame_err)
					if not valid() then
						return
					end
					view.handle = nil
					view.loading = false
					if not raw then
						close()
						notify(blame_err or "No blame information available", vim.log.levels.WARN)
						return
					end
					local entries = backend.parse_blame_entries(raw)
					if #entries == 0 then
						close()
						notify("No blame information available", vim.log.levels.WARN)
						return
					end
					local uncommitted_text = config.get().blame.uncommitted_text or "Uncommitted line"
					local lines = {}
					for i, entry in ipairs(entries) do
						if entry.uncommitted then
							lines[i] = uncommitted_text
						elseif entry.backend == "svn" then
							lines[i] = string.format("%6s %15s %s", entry.revision, entry.author, entry.date)
						else
							lines[i] = string.format("%8s %15s %s", entry.revision, entry.author, entry.date)
						end
					end
					render(lines, entries)
					if not valid() then
						debounce()
					end
				end),
				{ contents = contents, text = capture.text, profile = capture.profile, root = root }
			)
		end
		local backend, root = backends.resolve_cached(target_path)
		if backend then
			resolved(backend, root)
		else
			view.handle = backends.resolve_async(target_path, safe(resolved))
		end
	end)
	view.reload = reload
	reload()
	return true
end

function M.line_log()
	local source_bufnr, source_win = vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win()
	close_line_log(source_bufnr)
	local path, cached_backend, path_err = supported_blame_buffer(source_bufnr)
	local captured = context.capture(source_bufnr, source_win)
	if not path or not captured then
		notify(path_err or "Current buffer is not a Git or SVN file", vim.log.levels.WARN)
		return false
	end
	local contents, capture_err, capture = context.contents(captured, config.get().signs.max_file_bytes)
	if not contents or not capture then
		notify(capture_err, vim.log.levels.WARN)
		return false
	end
	local cursor = vim.api.nvim_win_get_cursor(source_win)
	local line_number = cursor[1]
	local view = { source_winid = source_win, loading = true }
	line_log_views[source_bufnr] = view
	local function close(deferred)
		close_line_log(source_bufnr, view, deferred)
	end
	local function safe(fn)
		return protect(fn, close)
	end
	view.augroup = vim.api.nvim_create_augroup("lazyvcs_line_log_" .. source_bufnr, { clear = true })
	observe_source(view, source_bufnr, close, function(args)
		-- Neovim 0.13 reports 'modified' on a later tick, even for an edit made before this capture.
		if args and args.event == "OptionSet" and args.match == "modified" and context.valid(captured, true) then
			return
		end
		close()
	end)
	local function valid()
		if line_log_views[source_bufnr] ~= view then
			return false
		end
		if not context.valid(captured, true) or not vim.deep_equal(vim.api.nvim_win_get_cursor(source_win), cursor) then
			close()
			return false
		end
		return true
	end
	vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI" }, {
		group = view.augroup,
		buffer = source_bufnr,
		callback = safe(function()
			if vim.api.nvim_get_current_win() == source_win then
				close()
			end
		end),
	})
	local function fail(message)
		if not valid() then
			return
		end
		close()
		notify(message, vim.log.levels.WARN)
	end
	local function open_popup(backend, revision, lines)
		if not valid() then
			return
		end
		local width = 0
		for _, line in ipairs(lines) do
			width = math.max(width, vim.fn.strdisplaywidth(line))
		end
		width = math.max(1, math.min(math.max(width + 2, 40), vim.o.columns - 4))
		local height = math.min(math.max(#lines, 1), math.max(vim.o.lines - 6, 1))
		local buf = vim.api.nvim_create_buf(false, true)
		view.bufnr = buf
		vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
		vim.bo[buf].buftype = "nofile"
		vim.bo[buf].bufhidden = "wipe"
		vim.bo[buf].swapfile = false
		vim.bo[buf].filetype = backend.name == "git" and "git" or "svn"
		vim.bo[buf].modifiable = false
		vim.bo[buf].readonly = true

		local win
		vim.api.nvim_win_call(source_win, function()
			win = vim.api.nvim_open_win(buf, false, {
				relative = "cursor",
				row = 1,
				col = 0,
				width = width,
				height = height,
				style = "minimal",
				border = "rounded",
				title = " " .. backend.name:upper() .. " " .. revision .. " ",
			})
		end)
		view.winid = win
		util.unbind_window(win)
		util.set_win_option(win, "foldenable", false)
		view.loading = false
		view.handle = nil

		vim.api.nvim_create_autocmd("WinClosed", {
			group = view.augroup,
			pattern = tostring(win),
			callback = safe(function()
				close(true)
			end),
		})
		vim.api.nvim_create_autocmd("BufWipeout", {
			group = view.augroup,
			buffer = buf,
			callback = safe(function()
				close(true)
			end),
		})
		for _, key in ipairs({ "q", "<Esc>" }) do
			compat.keymap_set(
				"n",
				key,
				safe(function()
					close()
				end),
				{ buffer = buf, silent = true, nowait = true, desc = "Close VCS log" }
			)
		end
	end
	local resolved = safe(function(backend, root, resolve_err)
		if not valid() then
			return
		end
		view.handle = nil
		if not backend or not backend.line_revision_async or not backend.revision_log_async then
			return fail(resolve_err or "Line history is not supported for this buffer")
		end
		view.handle = backend.line_revision_async(
			path,
			line_number,
			safe(function(revision, blame_err)
				if not valid() then
					return
				end
				view.handle = nil
				if not revision then
					return fail(blame_err or "No blame information for this line")
				end
				view.handle = backend.revision_log_async(
					path,
					revision,
					safe(function(lines, log_err)
						if not valid() then
							return
						end
						view.handle = nil
						if not lines then
							return fail(log_err or ("No log information for revision " .. revision))
						end
						open_popup(backend, revision, lines)
					end),
					{ root = root }
				)
			end),
			{ contents = contents, text = capture.text, profile = capture.profile, root = root }
		)
	end)
	safe(function()
		if cached_backend then
			resolved(cached_backend, select(2, backends.resolve_cached(path)))
		else
			view.handle = backends.resolve_async(path, resolved)
		end
	end)()
	return true
end

M.blame_views, M.line_log_views = blame_views, line_log_views
M.close_blame, M.close_line_log = close_blame, close_line_log

-- lazyvcs.blame calls this once while loading.
function M.bind(blame)
	notify, protect, stop_timer = blame.notify, blame.protect, blame.stop_timer
	supported_blame_buffer, history_changing = blame.supported_blame_buffer, blame.history_changing
	-- Rendered extmarks reflect diagnostic configuration and cursor-dependent rows.
	-- Observe redraws rather than only DiagnosticChanged, which misses both cases.
	vim.api.nvim_set_decoration_provider(padding_ns_id, {
		on_start = protect(function()
			for source_bufnr, view in pairs(blame_views) do
				if
					source_present(source_bufnr, view.source_winid)
					and vim.api.nvim_win_get_tabpage(view.source_winid) == vim.api.nvim_get_current_tabpage()
					and util.win_is_valid(view.winid)
					and vim.api.nvim_win_get_buf(view.winid) == view.bufnr
				then
					if
						winbar_rows(view.source_winid) ~= winbar_rows(view.winid)
						or not vim.deep_equal(view.virtual_rows, virtual_rows(source_bufnr, view.source_winid))
					then
						schedule_split_alignment(source_bufnr, view)
					end
				end
			end
		end),
	})
	return M
end

return M
