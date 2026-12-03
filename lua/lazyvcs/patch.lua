local api = vim.api
local util = require("lazyvcs.util")
local backends = require("lazyvcs.backends")
local Task = require("lazyvcs.backends.task")
local M = {}
local views = {}
local LIMIT = 16 * 1024 * 1024
local MARKER = "# lazyvcs: output truncated at 16 MiB\n"
local FIXED_PATCH_KEYS = { "q", "R", "Y", "<CR>", "gf" }

local function mapping_identity(key)
	return api.nvim_replace_termcodes(key, true, true, true)
end

local function patch_hunk_keys()
	local reserved = {}
	for _, key in ipairs(FIXED_PATCH_KEYS) do
		reserved[mapping_identity(key)] = true
	end
	local keymaps = require("lazyvcs.config").get().keymaps or {}
	local function resolve(value, fallback)
		local key = value == nil and fallback or value
		if type(key) ~= "string" or vim.trim(key) == "" then
			return nil
		end
		if reserved[mapping_identity(key)] then
			return nil
		end
		return key
	end
	return resolve(keymaps.next_hunk, "]v"), resolve(keymaps.prev_hunk, "[v")
end

local function patch_hunk_hint(view)
	local keys = view and view.hunk_keys
	local next_key, prev_key
	if keys then
		next_key, prev_key = keys.next_hunk, keys.prev_hunk
	else
		next_key, prev_key = patch_hunk_keys()
	end
	if next_key and prev_key then
		return "  " .. next_key .. "/" .. prev_key .. " hunk"
	end
	if next_key then
		return "  " .. next_key .. " next hunk"
	end
	if prev_key then
		return "  " .. prev_key .. " prev hunk"
	end
	return ""
end

local buffer_options = {
	"buftype",
	"bufhidden",
	"buflisted",
	"swapfile",
	"undolevels",
	"filetype",
	"fileformat",
	"fileencoding",
	"bomb",
	"endofline",
	"fixendofline",
	"readonly",
	"modified",
	"modifiable",
}

local function retire_buffer(view, owner)
	if view.buffer_owner ~= owner or owner.retired then
		return false
	end
	owner.retired = true
	owner.view, owner.write = nil, nil
	if views[view.path] == view then
		views[view.path] = nil
	end
	view.text, view.index = nil, nil
	local task = view.task
	-- on_lines runs under textlock. Settle cancellation after native callbacks return.
	vim.schedule(util.safe_callback(function()
		task:cancel()
	end))
	return false
end

local function current_buffer(view)
	local owner, buf = view.buffer_owner, view.buf
	if not owner or owner.retired or not api.nvim_buf_is_valid(buf) then
		return false
	end
	if api.nvim_buf_get_name(buf) ~= owner.name or api.nvim_buf_get_changedtick(buf) ~= owner.tick then
		return retire_buffer(view, owner)
	end
	for _, name in ipairs(buffer_options) do
		if vim.bo[buf][name] ~= owner.options[name] then
			return retire_buffer(view, owner)
		end
	end
	return true
end

local function own_buffer(view)
	local buf = view.buf
	local owner =
		{ view = view, name = api.nvim_buf_get_name(buf), tick = api.nvim_buf_get_changedtick(buf), options = {} }
	for _, name in ipairs(buffer_options) do
		owner.options[name] = vim.bo[buf][name]
	end
	view.buffer_owner = owner
	api.nvim_buf_attach(buf, false, {
		on_lines = function(_, _, tick)
			local current = owner.view
			if not current then
				return true
			end
			local write = owner.write
			if write and not write.tick then
				write.tick = tick
			else
				retire_buffer(current, owner)
				return true
			end
		end,
		on_changedtick = function()
			if owner.view then
				retire_buffer(owner.view, owner)
			end
			---@diagnostic disable-next-line: redundant-return-value
			return true
		end,
	})
end

local function set_buffer_option(view, name, value)
	if not current_buffer(view) then
		return false
	end
	view.buffer_owner.options[name] = value
	vim.bo[view.buf][name] = value
	return current_buffer(view)
end

local function set_buffer_lines(view, material)
	if not current_buffer(view) then
		return false
	end
	local owner, write, task, generation = view.buffer_owner, {}, view.task, view.generation
	owner.write = write
	local ok, err = pcall(api.nvim_buf_set_lines, view.buf, 0, -1, false, material)
	if owner.write == write then
		owner.write = nil
	end
	if not ok then
		if view.buffer_owner == owner and view.task == task and view.generation == generation then
			retire_buffer(view, owner)
		end
		error(err, 0)
	end
	if view.buffer_owner ~= owner or view.task ~= task or view.generation ~= generation then
		return false
	end
	-- Adopt only the tick delivered for this write, never a callback's current text.
	if not owner.retired and write.tick and api.nvim_buf_is_valid(view.buf) then
		owner.tick = write.tick
	end
	return current_buffer(view)
end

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

local function visible(view)
	if not api.nvim_buf_is_valid(view.buf) then
		return nil
	end
	for _, win in ipairs(vim.fn.win_findbuf(view.buf)) do
		if api.nvim_win_is_valid(win) then
			return win
		end
	end
end

local function guard(view, generation, fn)
	return function(...)
		if view.generation ~= generation or view.task.cancelled or not current_buffer(view) then
			return
		end
		local ok, err = pcall(fn, ...)
		if not ok then
			util.notify(err, vim.log.levels.ERROR)
		end
	end
end

local function clear_departed_winbars(view)
	local titles = vim.tbl_extend("force", {}, view.winbars)
	local known = vim.tbl_extend("force", {}, view.titles or {})
	vim.schedule(util.safe_callback(function()
		for _, win in ipairs(api.nvim_list_wins()) do
			if api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) ~= view.buf then
				local current_winbar = util.get_win_option(win, "winbar")
				local tracked = titles[win]
				if (tracked and current_winbar == tracked) or known[current_winbar] then
					util.set_win_option(win, "winbar", "")
				end
				if tracked and view.winbars[win] == tracked then
					view.winbars[win] = nil
				end
			end
		end
		for win, title in pairs(titles) do
			if not api.nvim_win_is_valid(win) and view.winbars[win] == title then
				view.winbars[win] = nil
			end
		end
	end))
end

-- Native splits copy a published title without an entry in the per-window map.
-- Keep the last settled and in-progress publication only for this view's lifetime.
local function owned_winbar(view, win)
	if not api.nvim_win_is_valid(win) or api.nvim_win_get_buf(win) ~= view.buf then
		return false
	end
	local title = util.get_win_option(win, "winbar")
	return title == view.winbars[win] or title == view.published_title or title == view.publishing_title
end

local function format_winbar(view, suffix, custom_prefix)
	local safe_path = view.path:gsub("[%c]", function(char)
		return string.format("\\x%02x", char:byte())
	end)
	local body = (custom_prefix and (custom_prefix .. safe_path) or ("PATCH | " .. safe_path))
		.. (suffix and (" | " .. suffix) or "")
	return "%<" .. body:gsub("%%", "%%%%")
end

local function publish_cancelled_winbar(view, guard_fn)
	local title = format_winbar(view, "CANCELLED | R reload  q close")
	view.titles[title] = true
	for _, win in ipairs(vim.fn.win_findbuf(view.buf)) do
		if not guard_fn() then
			return false
		end
		if owned_winbar(view, win) then
			view.winbars[win] = title
			util.set_win_option(win, "winbar", title)
			if not guard_fn() then
				return false
			end
		end
	end
	if guard_fn() then
		view.published_title, view.publishing_title = title, nil
	end
	return true
end

local function fill(view, text, loading, content, is_error)
	local generation, task = view.generation, view.task
	local writable = false
	local function owned()
		return view.generation == generation
			and view.task == task
			and views[view.path] == view
			and api.nvim_buf_is_valid(view.buf)
	end
	local function unchanged()
		return owned() and current_buffer(view)
	end
	local function current()
		if not unchanged() then
			return false
		end
		if task:is_active() then
			return true
		end
		if writable then
			writable = false
			-- Retire metadata before setters can install a replacement render.
			view.text, view.index = nil, nil
			if not unchanged() then
				return false
			end
			if vim.bo[view.buf].modifiable then
				if not set_buffer_option(view, "modifiable", false) then
					return false
				end
			end
			publish_cancelled_winbar(view, unchanged)
		end
		return false
	end
	if not current() then
		return
	end
	writable = true
	if not set_buffer_option(view, "modifiable", true) or not current() then
		return
	end
	local material = content or lines(text)
	if not set_buffer_lines(view, material) or not current() then
		return
	end
	-- Raw patch bytes must survive both :write and yanks, even when the user's
	-- defaults request CRLF, a BOM, or an output encoding.
	for _, option in ipairs({
		{ "fileformat", "unix" },
		{ "fileencoding", "" },
		{ "bomb", false },
		{ "endofline", text ~= "" },
		{ "fixendofline", false },
		{ "modified", false },
		{ "modifiable", false },
	}) do
		if not set_buffer_option(view, option[1], option[2]) or not current() then
			return
		end
	end
	local title
	if is_error then
		title = format_winbar(view, "ERROR | q close  R reload")
	elseif loading then
		title = format_winbar(view, "LOADING | q close  R reload")
	elseif view.text == "" then
		title = format_winbar(
			view,
			"q close  R reload  Y copy  <CR> file" .. patch_hunk_hint(view),
			"PATCH | No changes under "
		)
	else
		local info = view.index or { files = {}, added = 0, deleted = 0 }
		title = format_winbar(
			view,
			string.format(
				"%d files +%d -%d | q close  R reload  Y copy  <CR> file%s",
				#info.files,
				info.added,
				info.deleted,
				patch_hunk_hint(view)
			)
		)
	end
	view.titles[title] = true
	view.publishing_title = title
	for _, win in ipairs(vim.fn.win_findbuf(view.buf)) do
		-- A title callback can retire this render or close another captured window.
		if not current() then
			return
		end
		if api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == view.buf then
			view.winbars[win] = title
			util.set_win_option(win, "winbar", title)
		end
	end
	if not current() then
		return false
	end
	view.published_title, view.publishing_title = title, nil
	return true
end

local function collect(path, opts, done)
	local task = Task.new(util.safe_callback(done))
	-- Inject raw output through the real completion/index/fill path in specs.
	if M._test_text then
		vim.schedule(function()
			task:finish(M._test_text, nil, { { root = path, vcs = "git" } })
		end)
		return task
	end
	local parts, size, truncated, roots = {}, 0, false, {}
	local cap = M._test_output_limit or LIMIT
	local function finish(err)
		local text = table.concat(parts)
		if text ~= "" and text:sub(-1) ~= "\n" then
			text = text .. "\n"
		end
		if truncated then
			text = text .. MARKER
		end
		if err then
			task:finish(nil, err, roots)
		else
			task:finish(text, nil, roots)
		end
	end
	local function checked(fn)
		return function(...)
			if not task:is_active() then
				return
			end
			local ok, result = pcall(fn, ...)
			if not ok then
				finish(tostring(result))
				return false
			end
			return result
		end
	end
	local function append(text, overflow)
		local remaining = cap - size
		if #text > remaining or overflow then
			-- Retain the complete byte prefix. The final marker is outside the
			-- content budget and always starts on its own line.
			parts[#parts + 1] = text:sub(1, remaining)
			size, truncated = cap, true
			return false
		end
		parts[#parts + 1], size = text, size + #text
		return true
	end
	local function repositories(repos, multiple)
		table.sort(repos, function(a, b)
			return a.root < b.root
		end)
		if #repos == 0 then
			return finish("No Git or SVN working copy under " .. path)
		end
		roots = repos
		local number = 0
		local next_repo
		next_repo = checked(function()
			number = number + 1
			local repo = repos[number]
			if not repo or truncated then
				return finish()
			end
			local header_root = repo.root
			if multiple and header_root:find("%c") then
				header_root = vim.json.encode(header_root)
			end
			---@type string?
			local pending_header = multiple and ("# Repository: " .. header_root .. "\n") or nil
			task:add(backends.patch_repository_async(
				repo,
				multiple and repo.root or path,
				{
					include_untracked = opts.include_untracked,
					remaining = function()
						return math.max(0, cap - size)
					end,
					append = checked(function(text, overflow)
						-- Clean repositories do not turn an empty patch into nonempty output.
						if text ~= "" and pending_header then
							local header = pending_header
							pending_header = nil
							if not append(header) then
								return false
							end
						end
						return append(text, overflow)
					end),
				},
				checked(function(ok, err)
					if not ok then
						return finish(err)
					end
					next_repo()
				end)
			))
		end)
		next_repo()
	end
	task:add(backends.resolve_async(
		path,
		checked(function(backend, root)
			if backend then
				return repositories({ { root = root, vcs = backend.name } }, false)
			end
			task:add(
				require("lazyvcs.source_control.model").discover_async(
					path,
					require("lazyvcs.config").get().source_control.scan_depth,
					checked(function(repos, err, problems)
						if not repos then
							return finish(err)
						end
						if problems and problems.incomplete and #problems.incomplete > 0 then
							return finish(
								"Repository discovery incomplete: "
									.. problems.incomplete[1]
									.. "; resolve the error or narrow the patch path"
							)
						end
						repositories(repos, true)
					end)
				)
			)
		end),
		{ revalidate = true }
	))
	return task
end

local function position(view)
	local win = api.nvim_get_current_win()
	if api.nvim_win_get_buf(win) ~= view.buf then
		return
	end
	local row = row_position(view, api.nvim_win_get_cursor(win)[1])
	return row
			and row.file
			and { win = win, root = row.file.root, path = row.file.path, line = row.line, kind = row.kind }
		or nil
end

local function cancel_loading(view, task, generation, name, tick)
	local buf = view.buf
	local function owned()
		return views[view.path] == view
			and view.task == task
			and view.generation == generation
			and task.cancelled
			and api.nvim_buf_is_valid(buf)
	end
	local function current()
		if not owned() or not current_buffer(view) then
			return false
		end
		if api.nvim_buf_get_name(buf) ~= name or api.nvim_buf_get_changedtick(buf) ~= tick then
			views[view.path] = nil
			view.text, view.index = nil, nil
			return false
		end
		return true
	end
	if not current() then
		return
	end
	view.text, view.index = nil, nil
	if not set_buffer_option(view, "modifiable", true) or not current() then
		return
	end
	local body = { "Patch request cancelled.", "Press R to reload." }
	if not set_buffer_lines(view, body) then
		return
	end
	tick = view.buffer_owner.tick
	if not current() then
		return
	end
	for _, option in ipairs({ "modified", "modifiable" }) do
		if not set_buffer_option(view, option, false) or not current() then
			return
		end
	end
	publish_cancelled_winbar(view, current)
end

local function rerun(view)
	local previous, previous_generation, buf = view.task, view.generation, view.buf
	local function current()
		return views[view.path] == view
			and view.task == previous
			and view.generation == previous_generation
			and view.buf == buf
			and current_buffer(view)
	end
	local function cancelled()
		local task = Task.new()
		task:cancel()
		return task
	end
	if not current() then
		return cancelled()
	end
	local name, tick = api.nvim_buf_get_name(buf), api.nvim_buf_get_changedtick(buf)
	if previous then
		previous:cancel()
	end
	-- Cancellation can synchronously install a newer request or retain user data.
	if not current() then
		return cancelled()
	end
	if api.nvim_buf_get_name(buf) ~= name or api.nvim_buf_get_changedtick(buf) ~= tick then
		views[view.path] = nil
		view.text, view.index = nil, nil
		return cancelled()
	end
	view.generation = view.generation + 1
	local generation, saved = view.generation, position(view)
	view.text, view.index = nil, nil
	local task = Task.new()
	view.task = task
	-- OptionSet callbacks may close the view or start a replacement request.
	fill(view, "Loading patch for " .. view.path .. "...\n", true)
	if
		not task:is_active()
		or view.task ~= task
		or view.generation ~= generation
		or views[view.path] ~= view
		or not visible(view)
	then
		task:cancel()
		return task
	end
	local loading, loading_name, loading_tick = true, api.nvim_buf_get_name(buf), api.nvim_buf_get_changedtick(buf)
	task:on_cancel(function()
		-- R cancels synchronously before installing its new generation. Defer UI
		-- writes so that the old cancellation cannot look like retained user data.
		vim.schedule(util.safe_callback(function()
			if loading then
				cancel_loading(view, task, generation, loading_name, loading_tick)
			end
		end))
	end)
	task:add(collect(
		view.path,
		view.opts,
		guard(view, generation, function(text, err, repos)
			index_text(text or "", repos[1] and repos[1].root, saved, function(step)
				-- Nested vim.schedule callbacks can drain in the same loop turn.
				-- A timer yields to input and rendering between indexing batches.
				vim.defer_fn(guard(view, generation, step), 1)
			end, function(index, content, closest)
				-- fill owns cancellation inside its observable write boundaries.
				loading = false
				view.text, view.index = text, index
				if not fill(view, err or text, false, not err and content or nil, err ~= nil) then
					return
				end
				if err then
					util.notify(err, vim.log.levels.ERROR)
				end
				local win = saved and saved.win
				if
					closest
					and win
					and view.task == task
					and view.generation == generation
					and views[view.path] == view
					and task:is_active()
					and api.nvim_win_is_valid(win)
					and api.nvim_win_get_buf(win) == view.buf
				then
					api.nvim_win_set_cursor(win, { closest, 0 })
				end
				task:finish()
			end)
		end)
	))
	return task
end

local function open_file(view)
	local item = row_position(view, api.nvim_win_get_cursor(0)[1])
	local file = item and item.file
	if not item or not file or not file.root or not file.path then
		return
	end
	local rel = file.path == "/dev/null" and file.old or file.path
	local path = rel and util.normalize_literal_path(file.root .. "/" .. rel)
	if not path or not util.relative_literal_path(file.root, path) then
		return
	end
	if not vim.uv.fs_stat(path) then
		return util.notify("Patch file no longer exists: " .. path, vim.log.levels.WARN)
	end
	local editor = require("lazyvcs.editor_target")
	local win = view.editor
	local can_split_editor = api.nvim_win_is_valid(win) and editor.eligible(win, api.nvim_win_get_tabpage(win))
	local cur_buf = can_split_editor and api.nvim_win_get_buf(win)
	local can_hide = cur_buf
		and (vim.bo[cur_buf].bufhidden == "hide" or (vim.bo[cur_buf].bufhidden == "" and vim.o.hidden))
	if not can_split_editor or (vim.bo[cur_buf].modified and not can_hide) then
		if can_split_editor then
			vim.api.nvim_win_call(win, function()
				vim.cmd("belowright split")
				win = api.nvim_get_current_win()
			end)
		else
			vim.cmd("belowright split")
			win = api.nvim_get_current_win()
		end
		util.editor_window(win)
	end
	local target_buf = vim.fn.bufadd(path)
	vim.bo[target_buf].buflisted = true
	api.nvim_set_current_win(win)
	util.show_win_buffer(win, target_buf)
	vim.fn.bufload(api.nvim_win_get_buf(win))
	api.nvim_win_set_cursor(win, { math.min(item.line, api.nvim_buf_line_count(api.nvim_win_get_buf(win))), 0 })
end

local function mappings(view)
	local function map(key, fn, desc)
		require("lazyvcs.compat").keymap_set(
			"n",
			key,
			util.safe_callback(fn),
			{ buffer = view.buf, silent = true, desc = desc }
		)
	end
	map("q", function()
		vim.cmd.close()
	end, "Close patch")
	map("R", function()
		rerun(view)
	end, "Reload patch")
	map("Y", function()
		if view.text == nil then
			return
		end
		local register = vim.v.register
		local content = view.text == "" and {} or lines(view.text)
		local line_count = #content
		for i, line in ipairs(content) do
			content[i] = line:gsub("%z", "\n")
		end
		vim.fn.setreg(register, content, "V")
		util.notify("Patch copied (" .. line_count .. " lines)")
	end, "Copy whole patch")
	for _, key in ipairs({ "<CR>", "gf" }) do
		map(key, function()
			open_file(view)
		end, "Open patch file")
	end
	local next_hunk, prev_hunk = patch_hunk_keys()
	view.hunk_keys = { next_hunk = next_hunk, prev_hunk = prev_hunk }
	for _, spec in ipairs({
		{ key = next_hunk, direction = 1, desc = "Next patch hunk" },
		{ key = prev_hunk, direction = -1, desc = "Previous patch hunk" },
	}) do
		if spec.key then
			map(spec.key, function()
				if not view.index or #view.index.hunks == 0 then
					return
				end
				local row, count, hunks = api.nvim_win_get_cursor(0)[1], vim.v.count1, view.index.hunks
				local target
				if spec.direction == 1 then
					local idx = preceding(hunks, row) + 1
					if idx <= #hunks then
						target = hunks[math.min(#hunks, idx + count - 1)]
					end
				else
					local idx = preceding(hunks, row - 1)
					if idx >= 1 then
						target = hunks[math.max(1, idx - count + 1)]
					end
				end
				if target then
					vim.cmd("normal! m'")
					api.nvim_win_set_cursor(0, { target, 0 })
				end
			end, spec.desc)
		end
	end
end

function M.open(opts)
	opts = vim.tbl_extend("force", {}, opts or {})
	local path = assert(util.canonical_entry_path(opts.path or vim.fn.getcwd()))
	-- Directories select a working context; file links remain repository entries.
	local target = vim.uv.fs_stat(path)
	if target and target.type == "directory" then
		path = util.canonical_path(path)
	end
	if opts.include_untracked == nil then
		opts.include_untracked = require("lazyvcs.config").get().patch.include_untracked
	end
	if opts.on_done then
		return collect(path, opts, opts.on_done)
	end
	local view = views[path]
	local win = view and visible(view)
	if win then
		local generation, task = view.generation, view.task
		api.nvim_set_current_win(win)
		if
			views[path] ~= view
			or view.generation ~= generation
			or view.task ~= task
			or not api.nvim_buf_is_valid(view.buf)
			or not api.nvim_win_is_valid(win)
			or api.nvim_win_get_buf(win) ~= view.buf
		then
			local cancelled = Task.new()
			cancelled:cancel()
			return cancelled
		end
		view.opts = opts
		return rerun(view)
	end
	local reserved_name = "lazyvcs://patch/" .. path
	for _, existing in ipairs(api.nvim_list_bufs()) do
		if
			api.nvim_buf_is_valid(existing)
			and api.nvim_buf_is_loaded(existing)
			and api.nvim_buf_get_name(existing) == reserved_name
		then
			local cancelled = Task.new()
			cancelled:cancel()
			util.notify(
				"Patch buffer unavailable; retry after the current event, or close/rename that buffer",
				vim.log.levels.WARN
			)
			return cancelled
		end
	end
	local anchor = opts.anchor_winid or api.nvim_get_current_win()
	local destination = require("lazyvcs.editor_target").capture(opts.editor_winid or anchor, anchor)
	local initial_view, initial_task, initial_generation = view, view and view.task, view and view.generation
	-- :new avoids briefly duplicating a wipe-on-hide patch buffer when opening
	-- another view. Use the structured modifiers received from :LazyVCS.
	local mods = vim.tbl_extend("force", {}, opts.smods or {})
	if
		(mods.split == nil or mods.split == "")
		and not mods.vertical
		and not mods.horizontal
		and (mods.tab or -1) < 0
	then
		if destination.fallback then
			mods.tab = api.nvim_tabpage_get_number(api.nvim_get_current_tabpage())
		else
			api.nvim_set_current_win(destination.winid)
			mods.split = "aboveleft"
		end
	end
	local task = Task.new()
	local function unchanged_owner()
		return views[path] == initial_view
			and (
				not initial_view
				or initial_view.task == initial_task and initial_view.generation == initial_generation
			)
	end
	if not unchanged_owner() then
		task:cancel()
		return task
	end
	local prior_windows, prior_buffers = {}, {}
	for _, existing in ipairs(api.nvim_list_wins()) do
		prior_windows[existing] = true
	end
	for _, existing in ipairs(api.nvim_list_bufs()) do
		prior_buffers[existing] = true
	end
	api.nvim_cmd({ cmd = "new", mods = mods }, {})
	win = api.nvim_get_current_win()
	local buf = api.nvim_get_current_buf()
	local created, ambiguous
	for _, candidate in ipairs(api.nvim_list_wins()) do
		if not prior_windows[candidate] and api.nvim_win_get_config(candidate).relative == "" then
			ambiguous, created = created ~= nil, candidate
			if ambiguous then
				break
			end
		end
	end
	-- Native :new dispatches user hooks before returning. Claim only its sole
	-- fresh normal window and a pristine new buffer; redirected or initialized
	-- user buffers and nested Patch requests retain their own intent and data.
	if
		not unchanged_owner()
		or ambiguous
		or created ~= win
		or prior_buffers[buf]
		or api.nvim_buf_get_name(buf) ~= ""
		or vim.bo[buf].buftype ~= ""
		or vim.bo[buf].modified
		or api.nvim_buf_line_count(buf) ~= 1
		or api.nvim_buf_get_lines(buf, 0, 1, false)[1] ~= ""
	then
		task:cancel()
		return task
	end
	view = {
		path = path,
		buf = buf,
		editor = destination.winid,
		opts = opts,
		generation = 0,
		winbars = {},
		titles = {},
		task = task,
	}
	views[path] = view
	own_buffer(view)
	local generation, expected_name = view.generation, api.nvim_buf_get_name(buf)
	local disposing = false
	local function dispose_pristine()
		if
			disposing
			or view.task ~= task
			or views[path] ~= nil
			or not api.nvim_buf_is_valid(buf)
			or #vim.fn.win_findbuf(buf) > 0
			or api.nvim_buf_get_name(buf) ~= expected_name
			or vim.bo[buf].modified
		then
			return
		end
		local content = api.nvim_buf_get_lines(buf, 0, -1, false)
		if #content == 1 and content[1] == "" then
			disposing = true
			pcall(api.nvim_buf_delete, buf, { force = false })
			disposing = false
		end
	end
	local function current()
		return views[path] == view
			and view.task == task
			and view.generation == generation
			and task:is_active()
			and api.nvim_buf_is_valid(buf)
			and api.nvim_win_is_valid(win)
			and api.nvim_win_get_buf(win) == buf
			and api.nvim_buf_get_name(buf) == expected_name
			and current_buffer(view)
	end
	local function stop()
		task:cancel()
		if views[path] == view and view.task == task and view.generation == generation then
			view.generation = view.generation + 1
			views[path] = nil
		end
		dispose_pristine()
		return task
	end
	local function setup(fn)
		if not current() then
			return false
		end
		fn()
		return current()
	end
	-- Establish lifetime cleanup before naming/options can dispatch user hooks.
	api.nvim_create_autocmd({ "BufWinLeave", "BufWipeout", "BufHidden" }, {
		buffer = buf,
		callback = util.safe_callback(function(event)
			clear_departed_winbars(view)
			if event.event == "BufWinLeave" then
				return
			end
			view.generation = view.generation + 1
			if view.task then
				view.task:cancel()
			end
			if views[path] == view then
				views[path] = nil
			end
			dispose_pristine()
		end),
	})
	-- File hooks such as EditorConfig must see a scratch buffer when the URI is named.
	if not setup(function()
		set_buffer_option(view, "buftype", "nofile")
	end) then
		return stop()
	end
	-- A hook can claim the URI after the scan above; renaming then fails with E95.
	local rename_failed = false
	local named = setup(function()
		local previous = expected_name
		expected_name = reserved_name
		view.buffer_owner.name = expected_name
		if not pcall(api.nvim_buf_set_name, buf, reserved_name) then
			rename_failed = true
			expected_name = previous
			view.buffer_owner.name = previous
		end
	end)
	if not named or rename_failed then
		if rename_failed then
			-- Close only a window Patch still owns; a hook may have adopted the buffer.
			if
				named
				and not vim.bo[buf].modified
				and api.nvim_buf_line_count(buf) == 1
				and api.nvim_buf_get_lines(buf, 0, 1, false)[1] == ""
				and #api.nvim_list_wins() > 1
			then
				pcall(api.nvim_win_close, win, true)
			end
			util.notify(
				"Patch buffer unavailable; retry after the current event, or close/rename that buffer",
				vim.log.levels.WARN
			)
		end
		return stop()
	end
	if not setup(function()
		util.diff_off(win)
	end) then
		return stop()
	end
	for _, option in ipairs({
		{ "scrollbind", false },
		{ "cursorbind", false },
		{ "winbar", "" },
		{ "statusline", "" },
		{ "winfixwidth", false },
	}) do
		if not setup(function()
			util.set_win_option(win, option[1], option[2])
		end) then
			return stop()
		end
	end
	for _, option in ipairs({
		{ "bufhidden", "wipe" },
		{ "swapfile", false },
		{ "buflisted", false },
		{ "undolevels", -1 },
	}) do
		if not setup(function()
			set_buffer_option(view, option[1], option[2])
		end) then
			return stop()
		end
	end
	if
		not setup(function()
			mappings(view)
		end) or not setup(function()
			set_buffer_option(view, "filetype", "diff")
		end)
	then
		return stop()
	end
	return rerun(view)
end

return M
