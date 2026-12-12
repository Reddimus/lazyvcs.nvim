local util = require("lazyvcs.util")
local api = vim.api
local M = {}

function M.navigate(action)
	local marker = [[\m^<\{7,}\%(\s\|$\)]]
	if action == "list" then
		local bufnr = vim.api.nvim_get_current_buf()
		local function location(match)
			return { bufnr = bufnr, lnum = match.lnum, col = 1, text = match.text }
		end
		local items = vim.tbl_map(location, vim.fn.matchbufline(bufnr, marker .. [[.\{0,80}]], 1, "$"))
		if #items == 0 then
			return util.notify("No conflict markers", vim.log.levels.INFO)
		end
		vim.fn.setloclist(0, {}, " ", { title = "Conflict markers", items = items })
		return vim.cmd.lopen()
	end

	local line = vim.fn.line(".")
	local found = vim.fn.search(marker, action == "prev" and "bW" or "W", 0, 0, function()
		return vim.fn.line(".") == line
	end)
	if found == 0 then
		return util.notify("No more conflict markers in this direction", vim.log.levels.INFO)
	end
	vim.cmd("normal! zv")
end

local max_lines, max_bytes = 1000, 1024 * 1024
local missing = "No complete conflict at cursor within 1,000 lines and 1 MiB"
local oversized = "Conflict preview is limited to 1,000 lines and 1 MiB"

local function marker(line)
	local kind = line:match("^[<|=>]")
	if not kind then
		return
	end
	local _, width = line:find("^" .. kind .. "+")
	if width < 7 or line:sub(width + 1, width + 1):find("%S") or (kind == "=" and line:find("%S", width + 1)) then
		return
	end
	return kind, width
end

local function boundaries(lines, cursor)
	local parts = {}
	for index, line in ipairs(lines) do
		local kind, width = marker(line)
		if kind == ">" and index < cursor then
			parts = {}
		elseif kind and (kind == "<" or #parts > 0) then
			parts[#parts + 1] = { kind = kind, width = width, index = index }
			if kind == ">" then
				break
			end
		end
	end
	local order = #parts == 4 and "<|=>" or "<=>"
	if #parts ~= #order or parts[1].index > cursor then
		return
	end
	for index, part in ipairs(parts) do
		if part.kind ~= order:sub(index, index) or part.width ~= parts[1].width then
			return
		end
	end
	return parts
end

local function enclosing(bufnr, row)
	local function bytes(first, last)
		return api.nvim_buf_get_offset(bufnr, last) - api.nvim_buf_get_offset(bufnr, first - 1)
	end
	if bytes(row, row) > max_bytes then
		return nil, oversized
	end
	local count = api.nvim_buf_line_count(bufnr)
	local first, last = math.max(1, row - max_lines + 1), math.min(count, row + max_lines - 1)
	while bytes(first, row) > max_bytes do
		first = first + 1
	end
	while bytes(row, last) > max_bytes do
		last = last - 1
	end
	local lines = api.nvim_buf_get_lines(bufnr, first - 1, last, false)
	local parts = boundaries(lines, row - first + 1)
	if not parts then
		return nil, missing
	end
	local start, finish = parts[1].index, parts[#parts].index
	if finish - start >= max_lines or bytes(first + start - 1, first + finish - 1) > max_bytes then
		return nil, oversized
	end
	local function heading(name, position)
		local label = lines[position]:sub(parts[1].width + 1):gsub("^%s+", "")
		return label == "" and name or name .. ": " .. label
	end
	local divider = parts[#parts - 1].index
	lines[start], lines[divider] = heading("Ours", start), heading("Theirs", finish)
	local headings = { 0, divider - start }
	if #parts == 4 then
		local base = parts[2].index
		lines[base] = heading("Base", base)
		headings[3] = base - start
	end
	return { lines = vim.list_slice(lines, start, finish - 1), headings = headings }
end

function M.preview()
	local content, err = enclosing(api.nvim_get_current_buf(), vim.fn.line("."))
	if not content then
		return util.notify(err, vim.log.levels.INFO)
	end
	local preview = require("lazyvcs.preview")("Conflict", content.lines)
	if preview then
		local namespace = api.nvim_create_namespace("lazyvcs_conflict")
		for _, row in ipairs(content.headings) do
			api.nvim_buf_set_extmark(preview, namespace, row, 0, { line_hl_group = "Title" })
		end
	end
end

return M
