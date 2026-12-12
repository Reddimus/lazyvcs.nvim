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
	if line:sub(width + 1, width + 1):find("%S") or (kind == "=" and line:find("%S", width + 1)) then
		return
	end
	return kind, width
end

local function boundaries(lines, cursor)
	local pending, found = {}, nil
	for index, line in ipairs(lines) do
		local kind, width = marker(line)
		if width then
			local block = pending[width]
			if not block then
				if kind == "<" and index <= cursor then
					pending[width] = { start = index, width = width }
				end
			elseif kind == ">" then
				pending[width] = nil
				if index >= cursor and block.divider and not block.invalid then
					if found then
						return
					end
					block.finish = index
					found = block
				end
			elseif kind == "|" and not block.base and not block.divider then
				block.base = index
			elseif kind == "=" and not block.divider then
				block.divider = index
			else
				block.invalid = true
			end
		end
		if index >= cursor and not next(pending) then
			break
		end
	end
	return found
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
	local block = boundaries(lines, row - first + 1)
	if not block then
		return nil, missing
	end
	local start, finish = block.start, block.finish
	if finish - start >= max_lines or bytes(first + start - 1, first + finish - 1) > max_bytes then
		return nil, oversized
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
