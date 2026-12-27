local util = require("lazyvcs.util")
local api = vim.api
local M = {}

local max_lines, max_bytes = 1000, 1024 * 1024
local missing = "No complete conflict at cursor within 1,000 lines and 1 MiB"
local oversized = "Conflict preview is limited to 1,000 lines and 1 MiB"

local function marker(line)
	local kind = line:match("^[<|=>]")
	if not kind then
		return
	end
	local _, width = line:find("^" .. kind .. "+")
	if line:sub(width + 1, width + 1):find("%S") or (kind == "=" and line:find("%S", width + 1)) then
		return
	end
	return kind, width
end

local function advance(pending, index, line, cursor)
	local kind, width = marker(line)
	if not width then
		return
	end
	local block = pending[width]
	if not block then
		if kind == "<" and (not cursor or index <= cursor) then
			pending[width] = { start = index, width = width, text = line }
		end
	elseif kind == ">" then
		pending[width] = nil
		if block.divider and not block.invalid then
			block.finish = index
			return block
		end
	elseif kind == "|" and not block.base and not block.divider then
		block.base = index
	elseif kind == "=" and not block.divider then
		block.divider = index
	else
		block.invalid = true
	end
end

local function complete_markers(bufnr, action, line)
	local pending, matches, found = {}, {}, 0
	local pattern = [[\%#=1\m^\%([<|>]\+.\{0,81}\|=.*\)]]
	local count = api.nvim_buf_line_count(bufnr)
	for first = 1, count, 8192 do
		for _, hit in ipairs(vim.fn.matchbufline(bufnr, pattern, first, math.min(first + 8191, count))) do
			local block = advance(pending, hit.lnum, hit.text, action == "prev" and line - 1 or nil)
			if block then
				local row = block.start
				if action == "list" then
					matches[#matches + 1] = { lnum = row, text = block.text }
				elseif action == "prev" then
					found = math.max(found, row)
				elseif row > line and (found == 0 or row < found) then
					found = row
				end
			end
		end
		if not next(pending) and ((action == "next" and found > 0) or (action == "prev" and first + 8192 >= line)) then
			break
		end
	end
	table.sort(matches, function(left, right)
		return left.lnum < right.lnum
	end)
	return matches, found
end

function M.navigate(action, complete)
	local bufnr, line = api.nvim_get_current_buf(), vim.fn.line(".")
	local opening = [[\m^<\{7,}\%(\s\|\r\|\%x0b\|\%x0c\|$\)]]
	local matches, found
	if complete then
		matches, found = complete_markers(bufnr, action, line)
		if found ~= 0 then
			api.nvim_win_set_cursor(0, { found, 0 })
		end
	elseif action == "list" then
		matches = vim.fn.matchbufline(bufnr, opening .. [[.\{0,80}]], 1, "$")
	else
		found = vim.fn.search(opening, action == "prev" and "bW" or "W", 0, 0, function()
			return vim.fn.line(".") == line
		end)
	end
	if action == "list" then
		local function location(match)
			return { bufnr = bufnr, lnum = match.lnum, col = 1, text = match.text }
		end
		local items = vim.tbl_map(location, matches)
		if #items == 0 then
			return util.notify("No conflict markers", vim.log.levels.INFO)
		end
		vim.fn.setloclist(0, {}, " ", { title = "Conflict markers", items = items })
		return vim.cmd.lopen()
	end

	if found == 0 then
		return util.notify("No more conflict markers in this direction", vim.log.levels.INFO)
	end
	vim.cmd("normal! zv")
end

local function boundaries(lines, cursor, choosing)
	local pending, found, previous_end = {}, nil, 0
	for index, line in ipairs(lines) do
		local block = advance(pending, index, line, cursor)
		if block and index < cursor then
			previous_end = index
		elseif block then
			if found or (choosing and block.start <= previous_end) then
				return
			end
			found = block
		end
		if index >= cursor and not next(pending) then
			break
		end
	end
	return found
end

-- Charge the scan for CPU work, excluding time the editor was descheduled.
local function cpu_ms()
	local usage = vim.uv.getrusage_thread and vim.uv.getrusage_thread()
	if not usage then
		return os.clock() * 1000
	end
	return (usage.utime.sec + usage.stime.sec) * 1000 + (usage.utime.usec + usage.stime.usec) / 1000
end

local overlap = "Markers may overlap another conflict; edit this block manually"
local timeout = "Conflict marker check timed out; edit this block manually"

local function bytes(bufnr, first, last)
	if first > last then
		first, last = last, first
	end
	return api.nvim_buf_get_offset(bufnr, last) - api.nvim_buf_get_offset(bufnr, first - 1)
end

-- Find the farthest row within the byte budget in either direction.
-- The scan handles a single oversized row separately.
local function scan_limit(bufnr, row, edge)
	if bytes(bufnr, row, edge) <= max_bytes then
		return edge
	end
	local fit = row
	while math.abs(edge - fit) > 1 do
		local mid = math.floor((edge + fit) / 2)
		if bytes(bufnr, row, mid) > max_bytes then
			edge = mid
		else
			fit = mid
		end
	end
	return fit
end

-- Only dividers require checking the rest of the line. Read from the end
-- in chunks so a long run of spaces cannot stall the editor in one regex.
local function divider_tail(bufnr, row, width, deadline)
	local size = bytes(bufnr, row, row)
	for last = size, width + 1, -max_bytes do
		local col = math.max(width, last - max_bytes)
		local stop = last == size and -1 or last
		if cpu_ms() > deadline or api.nvim_buf_get_text(bufnr, row - 1, col, row - 1, stop, {})[1]:find("%S") then
			return false
		end
	end
	return true
end

-- matchbufline measures entire lines. On a line larger than the preview,
-- match only the possible marker and its first whitespace byte in place.
local function long_marker(bufnr, row, widest)
	for _, kind in ipairs({ "<", "=", ">" }) do
		local prefix = vim.regex([[\%#=1\m^]] .. kind .. [[\+\ze\%(\s\|\r\|\%x0b\|\%x0c\)]])
		local _, width = prefix:match_line(bufnr, row - 1, 0, widest + 1)
		if width then
			return kind, width
		end
	end
end

local function check_overlap(bufnr, lines, block, first, count)
	local start, finish = first + block.start - 1, first + block.finish - 1
	local candidates, shortest, widest = {}, max_bytes, 0
	local has_closer = false
	for index = block.start + 1, block.finish - 1 do
		local kind, width = marker(lines[index])
		if kind == "<" then
			return overlap
		elseif width and width ~= block.width then
			shortest, widest = math.min(shortest, width), math.max(widest, width)
			candidates[width] = candidates[width] or {}
			if kind == ">" then
				candidates[width].closer = true
				has_closer = true
			else
				-- A base or divider can belong to a conflict that ends later.
				candidates[width].middle = true
			end
		end
	end
	if widest == 0 or start == 1 then
		return
	end
	-- Near EOF, rule out a closer before searching a large prefix.
	local batch, deadline = 4096, cpu_ms() + 50
	if not has_closer and count - finish < math.min(batch, start) then
		if finish == count then
			return
		end
		local small = bytes(bufnr, finish + 1, count) <= max_bytes
		if small and #vim.fn.matchbufline(bufnr, "^>", finish + 1, count) == 0 then
			return
		end
	end

	-- Look for an opener, divider and closer in order. Even a complete
	-- marker sequence can be literal text inside a real Git conflict.
	local pattern = ([[\%%#=1\m^[<=>]\{%d,%d}.\?]]):format(shortest, widest)
	local from, last = 1, start - 1
	local function crossing(row, kind, width)
		local other = width and candidates[width]
		if not other then
			return
		end
		if kind == "<" and row < start then
			other.open = true
			if other.middle then
				last = count
			end
		elseif other.open and kind == "=" and not other.divider then
			-- An earlier divider needs a closer in the selection.
			-- A later one needs a base or divider in the selection.
			local needed = (row < start and other.closer) or (row > start and other.middle)
			if needed and divider_tail(bufnr, row, width, deadline) then
				if row < start then
					return true
				end
				other.divider = true
			end
		elseif kind == ">" and other.divider then
			return true
		end
	end
	while from <= last do
		-- Even an anchored search can measure every line. Limit input
		-- bytes as well as rows, processing an oversized line on its own.
		local to = scan_limit(bufnr, from, math.min(from + batch - 1, last))
		if cpu_ms() > deadline then
			return timeout
		end
		if from == to and bytes(bufnr, from, to) > max_bytes then
			if crossing(from, long_marker(bufnr, from, widest)) then
				return overlap
			end
		else
			for _, hit in ipairs(vim.fn.matchbufline(bufnr, pattern, from, to)) do
				if crossing(hit.lnum, marker(hit.text)) then
					return overlap
				end
			end
		end
		if cpu_ms() > deadline then
			return timeout
		end
		from = to + 1
	end
end

local function enclosing(bufnr, row, choosing)
	if bytes(bufnr, row, row) > max_bytes then
		return nil, oversized
	end
	local count = api.nvim_buf_line_count(bufnr)
	local first = scan_limit(bufnr, row, math.max(1, row - max_lines + 1))
	local last = scan_limit(bufnr, row, math.min(count, row + max_lines - 1))
	local lines = api.nvim_buf_get_lines(bufnr, first - 1, last, false)
	local block = boundaries(lines, row - first + 1, choosing)
	if not block then
		return nil, missing
	end
	local start, finish = block.start, block.finish
	if finish - start >= max_lines or bytes(bufnr, first + start - 1, first + finish - 1) > max_bytes then
		return nil, oversized
	end
	if choosing then
		local reason = check_overlap(bufnr, lines, block, first, count)
		if reason then
			return nil, reason
		end
	end
	local function heading(name, position)
		local label = lines[position]:sub(block.width + 1):gsub("^%s+", "")
		return label == "" and name or name .. ": " .. label
	end
	local divider = block.divider
	lines[start], lines[divider] = heading("Ours", start), heading("Theirs", finish)
	local headings = { 0, divider - start }
	if block.base then
		local base = block.base
		lines[base] = heading("Base", base)
		headings[3] = base - start
	end
	return {
		lines = vim.list_slice(lines, start, finish - 1),
		headings = headings,
		first = first + start - 2,
		last = first + finish - 1,
	}
end

local function editable()
	return vim.bo.buftype == "" and vim.bo.modifiable and not vim.bo.readonly and vim.o.undolevels >= 0
end

local function side_lines(content, key)
	local divider, base = content.headings[2], content.headings[3]
	local result = key == "t" and {} or vim.list_slice(content.lines, 2, base or divider)
	if key ~= "o" then
		vim.list_extend(result, vim.list_slice(content.lines, divider + 2))
	end
	return result
end

function M.preview(choosing)
	if choosing and not editable() then
		return util.notify("Choosing sides requires an editable file buffer with undo enabled", vim.log.levels.WARN)
	end
	local source, origin = api.nvim_get_current_buf(), api.nvim_get_current_win()
	local tick, row = api.nvim_buf_get_changedtick(source), vim.fn.line(".")
	local content, err = enclosing(source, row, choosing)
	if not content then
		return util.notify(err, vim.log.levels.INFO)
	end
	local footer = choosing and " o ours · t theirs · b both · q / Esc cancel " or nil
	local preview, win = require("lazyvcs.preview")("Conflict", content.lines, nil, footer)
	if not preview or not win then
		return
	end
	local namespace = api.nvim_create_namespace("lazyvcs_conflict")
	for _, heading in ipairs(content.headings) do
		api.nvim_buf_set_extmark(preview, namespace, heading, 0, { line_hl_group = "Title" })
	end
	if not choosing then
		return
	end
	local function choose(key)
		if api.nvim_get_current_win() ~= win or api.nvim_get_current_buf() ~= preview then
			return util.notify("Choose a side in the original preview", vim.log.levels.WARN)
		end
		local unchanged = vim.deep_equal(api.nvim_buf_get_lines(preview, 0, -1, true), content.lines)
		api.nvim_win_close(win, false)
		if
			not unchanged
			or api.nvim_get_current_win() ~= origin
			or api.nvim_get_current_buf() ~= source
			or api.nvim_buf_get_changedtick(source) ~= tick
			or vim.fn.line(".") ~= row
			or not editable()
		then
			return util.notify("Conflict or window changed; reopen the preview", vim.log.levels.WARN)
		end
		api.nvim_buf_set_lines(source, content.first, content.last, true, side_lines(content, key))
	end
	for _, key in ipairs({ "o", "t", "b" }) do
		local callback = util.safe_callback(function()
			choose(key)
		end)
		require("lazyvcs.compat").keymap_set("n", key, callback, { buffer = preview, silent = true, nowait = true })
	end
end

return M
