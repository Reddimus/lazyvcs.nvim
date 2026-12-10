-- Patch text indexing: finds each file and hunk in raw patch output and maps
-- a buffer row back to its file and new-side line.
local api = vim.api
local M = {}

local function lines(text)
	local result = vim.split(text, "\n", { plain = true })
	if text:sub(-1) == "\n" then
		table.remove(result)
	end
	return result
end

-- Git quotes control bytes even with core.quotepath=false. Decode only for
-- navigation; the displayed and delivered patch bytes are never transformed.
local function git_path(path)
	if path:sub(1, 1) == '"' then
		local escapes =
			{ a = "\a", b = "\b", t = "\t", n = "\n", v = "\v", f = "\f", r = "\r", ['"'] = '"', ["\\"] = "\\" }
		local decoded, cursor = {}, 2
		while cursor <= #path do
			local char = path:sub(cursor, cursor)
			if char == '"' then
				break
			end
			if char == "\\" then
				local octal = path:sub(cursor + 1, cursor + 3)
				if octal:match("^[0-7][0-7][0-7]$") then
					char, cursor = string.char(tonumber(octal, 8)), cursor + 3
				else
					cursor = cursor + 1
					char = escapes[path:sub(cursor, cursor)] or path:sub(cursor, cursor)
				end
			end
			decoded[#decoded + 1], cursor = char, cursor + 1
		end
		path = table.concat(decoded)
	else
		path = path:gsub("\t.*$", "")
	end
	return path == "/dev/null" and path or path:sub(3)
end

local function git_header_path(header)
	if header == "./- ./-" then
		return "-"
	end
	if header:sub(1, 1) == '"' then
		return git_path(header)
	end
	-- Unquoted Git headers may contain spaces. Mode-only changes have the
	-- same path on both sides; find the separator by comparing those paths.
	local cursor = 1
	while true do
		local separator = header:find(" b/", cursor, true)
		if not separator then
			break
		end
		local old, new = header:sub(3, separator - 1), header:sub(separator + 3)
		if old == new then
			return old
		end
		cursor = separator + 1
	end
	return header:match("^a/(.-) b/")
end

-- Header arrays own navigation metadata. Sparse numeric checkpoints bound a
-- position lookup to 255 buffer rows even inside a million-line hunk.
local STRIDE = 256
local function preceding(items, row, field)
	local lo, hi = 1, #items
	while lo <= hi do
		local mid = math.floor((lo + hi) / 2)
		local value = field and items[mid][field] or items[mid]
		if value <= row then
			lo = mid + 1
		else
			hi = mid - 1
		end
	end
	return hi
end

local function index_text(text, default_root, saved, schedule, done)
	local index = { hunks = {}, files = {}, added = 0, deleted = 0 }
	local content, cursor, number = {}, 1, 0
	local root, file, hunk = default_root, nil, nil
	local closest, distance
	local function close_file()
		if file then
			file.last = number - 1
		end
	end
	local step
	step = function()
		for _ = 1, 8192 do
			if cursor > #text then
				if file then
					file.last = number
				end
				return done(index, content, closest)
			end
			local last = text:find("\n", cursor, true)
			local raw_line = text:sub(cursor, last and last - 1 or #text)
			cursor, number = last and last + 1 or #text + 1, number + 1
			content[number] = raw_line
			local line = raw_line:gsub("\r$", "")
			local prefix = line:sub(1, 1)
			if prefix == "+" then
				index.added = index.added + 1
			elseif prefix == "-" then
				index.deleted = index.deleted + 1
			end
			if line:match("^# Repository: ") then
				close_file()
				local header = line:sub(15)
				if header:sub(1, 1) == '"' then
					local ok, decoded = pcall(vim.json.decode, header)
					header = ok and type(decoded) == "string" and decoded or nil
				end
				root, file, hunk = header, nil, nil
			elseif line:match("^diff %-%-git ") or line:match("^Index: ") then
				close_file()
				file = {
					root = root,
					svn = line:match("^Index: ") ~= nil,
					path = line:match("^Index: (.*)$") or git_header_path(line:sub(12)),
					start = number,
					hunks = {},
				}
				index.files[#index.files + 1], hunk = file, nil
			elseif file and not hunk and (line:match("^rename to ") or line:match("^copy to ")) then
				local name = line:match("^rename to (.*)$") or line:match("^copy to (.*)$")
				file.path = name:sub(1, 1) == '"' and git_path(name:gsub('^"', '"b/')) or name
			elseif file and not hunk and not file.properties and line:match("^%-%-%- ") then
				file.old = file.svn and file.path or git_path(line:sub(5))
				index.deleted = index.deleted - 1
			elseif file and not hunk and not file.properties and line:match("^%+%+%+ ") then
				file.path = file.svn and file.path or git_path(line:sub(5))
				index.added = index.added - 1
			elseif file and file.svn and line:match("^Property changes on: ") then
				file.properties, hunk = number, nil
			elseif file and line:match("^@@ ") then
				local new = line:match("^@@ %-%d+[^ ]* %+(%d+)")
				if new then
					hunk =
						{ row = number, line = tonumber(new), next_line = tonumber(new), checks = {}, positions = {} }
					file.hunks[#file.hunks + 1], index.hunks[#index.hunks + 1] = hunk, number
				end
			end
			if file and file.properties then
				index.added = index.added - (prefix == "+" and 1 or 0)
				index.deleted = index.deleted - (prefix == "-" and 1 or 0)
			end
			local new_line = hunk and math.max(1, hunk.next_line) or 1
			if saved and file and file.root == saved.root and file.path == saved.path then
				local delta = math.abs(new_line - saved.line) * 2 + (prefix == saved.kind and 0 or 1)
				if not distance or delta < distance then
					closest, distance = number, delta
				end
			end
			if hunk and number ~= hunk.row then
				if (number - hunk.row - 1) % STRIDE == 0 then
					hunk.checks[#hunk.checks + 1], hunk.positions[#hunk.positions + 1] = number, hunk.next_line
				end
				if prefix == "+" or prefix == " " or line == "" then
					hunk.next_line = hunk.next_line + 1
				end
			end
		end
		schedule(step)
	end
	schedule(step)
end

local function row_position(view, row)
	local index = view.index
	if not index then
		return
	end
	local file = index.files[preceding(index.files, row, "start")]
	if not file or row > file.last then
		return
	end
	local hunk = (not file.properties or row < file.properties) and file.hunks[preceding(file.hunks, row, "row")]
	local line = hunk and hunk.line or 1
	if hunk and row > hunk.row then
		local check = preceding(hunk.checks, row)
		local start = hunk.checks[check]
		line = hunk.positions[check]
		for _, context in ipairs(api.nvim_buf_get_lines(view.buf, start - 1, row - 1, false)) do
			local prefix = context:sub(1, 1)
			if prefix == "+" or prefix == " " or context == "" or context == "\r" then
				line = line + 1
			end
		end
	end
	return {
		file = file,
		line = math.max(1, line),
		kind = api.nvim_buf_get_lines(view.buf, row - 1, row, false)[1]:sub(1, 1),
	}
end

M.lines, M.preceding, M.index_text, M.row_position = lines, preceding, index_text, row_position
return M
