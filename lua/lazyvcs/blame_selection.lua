local loader = require("lazyvcs.backends.blame_selection")
local util = require("lazyvcs.util")
local config = require("lazyvcs.config")
local context = require("lazyvcs.blame_context")
local compat = require("lazyvcs.compat")
local M = {}
local requests = {}
local ns = vim.api.nvim_create_namespace("lazyvcs_blame_selection")
local sequence = 0

local function owns_report(request)
	return requests[request.source] == request
		and not request.closed
		and util.buf_is_valid(request.buf)
		and util.win_is_valid(request.win)
		and vim.api.nvim_win_get_buf(request.win) == request.buf
end

local function retire_request(request, close_owned_window)
	if request.closed then
		return
	end
	request.closed = true
	if requests[request.source] == request then
		requests[request.source] = nil
	end
	if request.group then
		pcall(vim.api.nvim_del_augroup_by_id, request.group)
		request.group = nil
	end
	if request.handle then
		local handle = request.handle
		request.handle = nil
		pcall(handle.kill, handle)
	end
	local win = request.win
	request.win = nil
	if close_owned_window and util.win_is_valid(win) and vim.api.nvim_win_get_buf(win) == request.buf then
		pcall(vim.api.nvim_win_close, win, true)
	end
	if util.buf_is_valid(request.buf) and #vim.fn.win_findbuf(request.buf) == 0 then
		pcall(vim.api.nvim_buf_delete, request.buf, { force = true })
	end
end

local function protect(request, callback)
	return function(...)
		local ok, err = pcall(callback, ...)
		if not ok then
			retire_request(request, true)
			util.notify("Selection blame failed: " .. tostring(err):gsub("[\r\n]+", " "), vim.log.levels.ERROR)
		end
	end
end

local function close(request)
	retire_request(request, true)
end

local function update(request, lines)
	local ok, err = pcall(function()
		vim.bo[request.buf].modifiable, vim.bo[request.buf].readonly = true, false
		vim.api.nvim_buf_set_lines(request.buf, 0, -1, false, lines)
	end)
	if vim.api.nvim_buf_is_valid(request.buf) then
		pcall(function()
			vim.bo[request.buf].modifiable, vim.bo[request.buf].readonly = false, true
		end)
	end
	return ok, err
end

local function write(request, lines)
	if request.closed or not vim.api.nvim_buf_is_valid(request.buf) then
		return false
	end
	local ok, err = update(request, lines)
	if ok then
		return true
	end
	if not update(request, { "Could not update selection blame report. Select the lines again." }) then
		retire_request(request, true)
		util.notify("Selection blame failed: " .. tostring(err):gsub("[\r\n]+", " "), vim.log.levels.ERROR)
	end
	return false
end

local function display(text)
	return (
		tostring(text or ""):gsub("[%z\1-\31\127]", function(char)
			return string.format("\\x%02x", char:byte())
		end)
	)
end

local function parse_tab_stops(vartabstop)
	local stops = {}
	for width in tostring(vartabstop or ""):gmatch("%d+") do
		stops[#stops + 1] = tonumber(width)
	end
	return stops
end

local function next_tab_stop(column, tabstop, stops)
	if #stops == 0 then
		return column + tabstop - column % tabstop
	end
	local next_stop = 0
	for _, width in ipairs(stops) do
		next_stop = next_stop + width
		if next_stop > column then
			return next_stop
		end
	end
	local width = stops[#stops]
	return next_stop + (math.floor((column - next_stop) / width) + 1) * width
end

local function source_text(line, tabstop, stops)
	if not line:find("\t", 1, true) then
		return display(line)
	end
	local column, pos, len, out = 0, 1, #line, {}
	while pos <= len do
		local tab = line:find("\t", pos, true)
		local segment = line:sub(pos, tab and tab - 1 or len)
		if segment ~= "" then
			local rendered = display(segment)
			out[#out + 1] = rendered
			if tab then
				column = column + vim.fn.strdisplaywidth(rendered)
			end
		end
		if not tab then
			break
		end
		local next_stop = next_tab_stop(column, tabstop, stops)
		out[#out + 1] = string.rep(" ", next_stop - column)
		column = next_stop
		pos = tab + 1
	end
	return table.concat(out)
end

function M.open(first, last)
	local source, source_win = vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win()
	local mode = vim.fn.mode()
	if first == nil and (mode == "v" or mode == "V" or mode == "\22") then
		first, last = vim.fn.line("v"), vim.fn.line(".")
		vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "nx", false)
	end
	first, last = first or vim.fn.line("."), last or first or vim.fn.line(".")
	if type(first) ~= "number" or type(last) ~= "number" or first % 1 ~= 0 or last % 1 ~= 0 then
		return util.notify("Blame selection requires integer line numbers", vim.log.levels.ERROR)
	end
	if first > last then
		first, last = last, first
	end
	if first < 1 or last > vim.api.nvim_buf_line_count(source) then
		return util.notify("Blame selection is outside the buffer", vim.log.levels.ERROR)
	end
	local compare = package.loaded["lazyvcs.compare"]
	local target, target_err
	if compare then
		target, target_err = compare.blame_target(source)
	end
	if not target then
		if target_err or not util.is_real_file_buffer(source) then
			return util.notify(target_err or "Selection blame requires a file buffer", vim.log.levels.INFO)
		end
		local path, err = context.path(util.buf_path(source))
		if not path then
			return util.notify(err, vim.log.levels.INFO)
		end
		target = { path = path }
	end
	target.first, target.last = first, last
	local path = target.path
	local tabstop, vartabstop = vim.bo[source].tabstop, vim.bo[source].vartabstop
	local bytes = target.snapshot and util.buffer_size(source)
		or math.max(util.file_size(path), util.buffer_size(source))
	local limit_bytes = math.min(config.get().signs.max_file_bytes, 1024 * 1024)
	if bytes > limit_bytes then
		local limit_label = limit_bytes == 1024 * 1024 and "1 MiB"
			or limit_bytes >= 1024 and string.format("%d KiB", math.floor(limit_bytes / 1024))
			or string.format("%d B", limit_bytes)
		return util.notify("Selection blame is limited to files of " .. limit_label, vim.log.levels.INFO)
	end
	local captured, capture, contents
	if not target.snapshot then
		captured = context.capture(source, source_win)
		if not captured then
			return util.notify("Blame source changed", vim.log.levels.INFO)
		end
		local err
		contents, err, capture = context.contents(captured, limit_bytes)
		if not contents then
			return util.notify(err, vim.log.levels.INFO)
		end
	end
	if requests[source] then
		close(requests[source])
	end
	local lines = util.get_buf_lines(source)
	sequence = sequence + 1
	local request = { source = source, tick = vim.api.nvim_buf_get_changedtick(source), first = first, last = last }
	requests[source] = request
	local setup_ok, setup_err = xpcall(function()
		request.buf = vim.api.nvim_create_buf(false, true)
		vim.api.nvim_buf_set_name(request.buf, string.format("lazyvcs://blame-selection/%d/%d", source, sequence))
		vim.bo[request.buf].bufhidden, vim.bo[request.buf].swapfile = "wipe", false
		vim.bo[request.buf].filetype = "lazyvcs-blame-selection"
		write(request, { "Loading blame for lines " .. first .. "-" .. last .. "..." })
		if request.closed then
			return
		end
		vim.bo[request.buf].readonly = true
		request.win = vim.api.nvim_open_win(request.buf, true, {
			relative = "editor",
			style = "minimal",
			border = "rounded",
			row = 1,
			col = 1,
			width = math.max(1, math.min(120, vim.o.columns - 4)),
			height = math.max(1, math.min(last - first + 4, vim.o.lines - 5)),
		})
		util.unbind_window(request.win)
		util.set_win_options(request.win, { wrap = false, cursorline = true, foldenable = false })
		util.set_win_option(
			request.win,
			"winbar",
			"Blame " .. display(path):gsub("%%", "%%%%") .. " | " .. first .. "-" .. last
		)
		for _, key in ipairs({ "q", "<Esc>" }) do
			compat.keymap_set("n", key, function()
				close(request)
			end, { buffer = request.buf, silent = true, nowait = true, desc = "Close selection blame" })
		end
		request.group = vim.api.nvim_create_augroup("lazyvcs_blame_selection_" .. source, { clear = true })
		vim.api.nvim_create_autocmd("BufWipeout", {
			group = request.group,
			buffer = source,
			callback = protect(request, function()
				close(request)
			end),
		})
		vim.api.nvim_create_autocmd("WinClosed", {
			group = request.group,
			pattern = tostring(request.win),
			callback = protect(request, function()
				close(request)
			end),
		})
		vim.api.nvim_create_autocmd({ "BufUnload", "BufWipeout" }, {
			group = request.group,
			buffer = request.buf,
			callback = protect(request, function()
				retire_request(request, false)
			end),
		})
		if captured then
			local changed = protect(request, function()
				if request.handle and not context.valid(captured) then
					local handle = request.handle
					request.handle = nil
					pcall(handle.kill, handle)
					write(request, { "Source changed while loading. Select the lines again." })
				end
			end)
			vim.api.nvim_create_autocmd(
				"OptionSet",
				{ group = request.group, pattern = context.options, callback = changed }
			)
			vim.api.nvim_create_autocmd(
				{ "TextChanged", "TextChangedI" },
				{ group = request.group, buffer = source, callback = changed }
			)
			compat.on_modified({ group = request.group, buffer = source, callback = changed })
		end
		local check = protect(request, function()
			if not request.closed and not owns_report(request) then
				retire_request(request, false)
			end
		end)
		vim.api.nvim_create_autocmd({ "BufEnter", "BufWinEnter" }, {
			group = request.group,
			callback = check,
		})
		vim.api.nvim_create_autocmd("BufWinLeave", {
			group = request.group,
			buffer = request.buf,
			callback = protect(request, function()
				vim.schedule(check)
			end),
		})
	end, debug.traceback)
	if not setup_ok then
		retire_request(request, true)
		util.notify("Selection blame failed: " .. tostring(setup_err):gsub("[\r\n]+", " "), vim.log.levels.ERROR)
		return nil
	end
	if request.closed then
		return nil
	end
	protect(request, function()
		request.handle = loader.load(
			target,
			contents or target.bytes or util.join_lines(lines),
			protect(request, function(entries, blame_err)
				if not owns_report(request) then
					retire_request(request, false)
					return
				end
				request.handle = nil
				if
					not vim.api.nvim_buf_is_valid(source)
					or vim.api.nvim_buf_get_changedtick(source) ~= request.tick
					or (captured and not context.valid(captured))
					or (target.valid and not target.valid())
					or (not target.snapshot and context.path(util.buf_path(source)) ~= path)
				then
					write(request, { "Source changed while loading. Select the lines again." })
					return
				end
				if not entries then
					local diagnostics = vim.split(
						(blame_err or "No blame information is available for this path."):gsub("\r\n", "\n"),
						"\n",
						{ plain = true }
					)
					write(request, vim.tbl_map(display, diagnostics))
					return
				end
				local label = target.snapshot
						and (target.side == "base" and "Base @ " .. target.snapshot.revision or "Saved worktree")
					or "Buffer at request time"
				local out = { label .. "  |  q close", "" }
				request.entries = {}
				local num_width = #tostring(last)
				local formatted, rev_width, author_width = {}, 0, 0
				for number = first, last do
					local entry = entries[number]
					request.entries[number] = entry
					local item = { number = number }
					if not entry then
						item.plain = "No attribution"
					elseif entry.uncommitted then
						item.plain = config.get().blame.uncommitted_text
					else
						local rev = display(entry.revision)
						if entry.backend == "svn" then
							rev = "r" .. rev
						elseif entry.backend == "git" then
							rev = rev:sub(1, 8)
						end
						item.rev = rev
						item.author = display(entry.author)
						item.date = display(entry.date)
						rev_width = math.max(rev_width, vim.fn.strdisplaywidth(item.rev))
						author_width = math.max(author_width, vim.fn.strdisplaywidth(item.author))
					end
					formatted[#formatted + 1] = item
				end
				local meta_width = 0
				for _, item in ipairs(formatted) do
					if item.plain then
						item.meta = item.plain
					else
						local rev_pad = string.rep(" ", math.max(0, rev_width - vim.fn.strdisplaywidth(item.rev)))
						local author_pad =
							string.rep(" ", math.max(0, author_width - vim.fn.strdisplaywidth(item.author)))
						item.meta = item.rev .. rev_pad .. "  " .. item.author .. author_pad .. "  " .. item.date
					end
					meta_width = math.max(meta_width, vim.fn.strdisplaywidth(item.meta))
				end
				local tab_stops = parse_tab_stops(vartabstop)
				local prefix_bytes = {}
				for _, item in ipairs(formatted) do
					local meta_pad = string.rep(" ", math.max(0, meta_width - vim.fn.strdisplaywidth(item.meta)))
					local prefix = string.format("%" .. num_width .. "d  %s%s", item.number, item.meta, meta_pad)
					prefix_bytes[#prefix_bytes + 1] = #prefix
					out[#out + 1] = prefix .. " | " .. source_text(lines[item.number], tabstop, tab_stops)
				end
				if not write(request, out) then
					return
				end
				for i = 3, #out do
					vim.api.nvim_buf_set_extmark(
						request.buf,
						ns,
						i - 1,
						0,
						{ end_col = prefix_bytes[i - 2], hl_group = "Comment" }
					)
				end
			end),
			capture
		)
	end)()
	request.origin_win = source_win
	return request
end
function M._test_requests()
	return requests
end
return M
