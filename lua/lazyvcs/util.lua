-- Helpers shared across lazyvcs: window options, text, literal paths and
-- buffers. Child-process helpers are re-exported from process_options.lua and
-- process_spawn.lua so callers keep using lazyvcs.util.
local runtime = require("lazyvcs.process_runtime")
local M = {}

---@param winid integer
---@param name string
---@return boolean|integer|string
function M.get_win_option(winid, name)
	return vim.api.nvim_get_option_value(name, { win = winid, scope = "local" })
end

---@param winid integer
---@param name string
---@param value boolean|integer|string
function M.set_win_option(winid, name, value)
	vim.api.nvim_set_option_value(name, value, { win = winid, scope = "local" })
end

---Write transient presentation without dispatching OptionSet listeners.
function M.set_win_option_noautocmd(winid, name, value)
	vim.api.nvim_win_call(winid, function()
		local literal = type(value) == "boolean" and (value and "1" or "0") or vim.fn.string(value)
		vim.api.nvim_cmd({ cmd = "let", args = { "&l:" .. name .. " = " .. literal }, mods = { noautocmd = true } }, {})
	end)
end

---@param winid integer
---@param values table<string, boolean|integer|string>
function M.set_win_options(winid, values)
	for name, value in pairs(values) do
		M.set_win_option(winid, name, value)
	end
end

---@param winid integer
---@param names string[]
---@return table<string, boolean|integer|string>
function M.capture_win_options(winid, names)
	local values = {}
	for _, name in ipairs(names) do
		values[name] = M.get_win_option(winid, name)
	end
	return values
end

-- A second :diffoff restores the last saved pre-diff values, so skip windows that are
-- not in diff mode; their current options may be newer than those values.
---@param winid integer
function M.diff_off(winid)
	if not M.get_win_option(winid, "diff") then
		return
	end
	vim.api.nvim_win_call(winid, function()
		vim.cmd("silent diffoff")
	end)
end

---@param winid integer
---@param bufnr integer
function M.show_win_buffer(winid, bufnr)
	if vim.api.nvim_win_get_buf(winid) == bufnr then
		return
	end
	vim.api.nvim_win_call(winid, function()
		if M.get_win_option(winid, "diff") then
			M.diff_off(winid)
		end
		vim.cmd("keepjumps buffer " .. bufnr)
	end)
end

---@param winid integer
function M.unbind_window(winid)
	M.diff_off(winid)
	M.set_win_options(winid, { scrollbind = false, cursorbind = false })
end

---@param winid integer
function M.editor_window(winid)
	M.unbind_window(winid)
	M.set_win_options(winid, { winbar = "", statusline = "", winfixwidth = false })
end

function M.svn_target(path, revision)
	return path .. "@" .. (revision and tostring(revision) or "")
end

---Target a working-copy path relative to the working copy root. SVN reads a
---leading `^` as a repository-root URL, even after `--`.
function M.svn_wc_target(relpath, revision)
	return M.svn_target(relpath:sub(1, 1) == "^" and ("./" .. relpath) or relpath, revision)
end

local function relative_normalized_path(root, path, ignorecase)
	local base, target = root, path
	if ignorecase then
		base, target = base:lower(), target:lower()
	end
	if base == target then
		return "."
	end
	local prefix = base:sub(-1) == "/" and base or (base .. "/")
	if target:sub(1, #prefix) == prefix then
		return path:sub(#prefix + 1)
	end
	return nil
end

function M.show_text(title, lines)
	vim.cmd("botright split")
	local win = vim.api.nvim_get_current_win()
	M.show_win_buffer(win, vim.api.nvim_create_buf(false, true))
	M.unbind_window(win)
	M.set_win_options(win, { foldenable = false, foldcolumn = "0" })
	local buf = vim.api.nvim_get_current_buf()
	vim.bo[buf].buftype, vim.bo[buf].bufhidden, vim.bo[buf].swapfile = "nofile", "wipe", false
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	vim.bo[buf].modifiable, vim.bo[buf].readonly = false, true
	M.set_win_option(win, "winbar", title:gsub("%%", "%%%%"))
	local compat = require("lazyvcs.compat")
	for _, key in ipairs({ "q", "<Esc>" }) do
		compat.keymap_set("n", key, "<Cmd>close<CR>", { buffer = buf, silent = true, nowait = true })
	end
	return buf
end

---Stop and close a libuv timer unless it is missing or already closing.
function M.close_timer(timer)
	if not timer then
		return
	end
	local ok, closing = pcall(timer.is_closing, timer)
	if ok and not closing then
		pcall(timer.stop, timer)
		pcall(timer.close, timer)
	end
end

function M.notify(msg, level)
	vim.notify(tostring(msg):gsub("%s*\n%s*", " "), level or vim.log.levels.INFO, { title = "lazyvcs.nvim" })
end

runtime.setup(M.notify)

function M.safe_callback(fn)
	return function(...)
		local ok, result = pcall(fn, ...)
		if not ok then
			if vim.in_fast_event() then
				vim.schedule(function()
					M.notify(result, vim.log.levels.ERROR)
				end)
			else
				M.notify(result, vim.log.levels.ERROR)
			end
			return nil
		end
		return result
	end
end

-- Parentheses keep gsub's substitution count out of the return values.
function M.trim(text)
	return ((text or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

function M.split_lines(text)
	if not text or text == "" then
		return {}
	end

	local lines = vim.split(text, "\n", { plain = true })
	if lines[#lines] == "" then
		table.remove(lines, #lines)
	end
	return lines
end

-- Normalize display text only; file bytes must reach compare_text unchanged.
function M.split_text_lines(text)
	return M.split_lines(((text or ""):gsub("\r\n", "\n")))
end

function M.join_lines(lines)
	if #lines == 0 then
		return ""
	end
	return table.concat(lines, "\n") .. "\n"
end

-- Upper bound for any synchronous VCS call. `proc:wait()` with no timeout blocks
-- the UI thread indefinitely, so a hung `svn` against an unreachable server would
-- freeze Neovim outright. Callers may override via `opts.timeout`.
M.SYNC_TIMEOUT_MS = 30000

-- Child-process helpers load on first use, which keeps this module cheap for
-- the many callers that never start a command.
local function spawn()
	return require("lazyvcs.process_spawn")
end

function M.invalidate_git_entries()
	return require("lazyvcs.process_options").invalidate_git_entries()
end

function M.spawn_error(args, err)
	return spawn().spawn_error(args, err)
end

function M.system_result(args, opts)
	return spawn().system_result(args, opts)
end

function M.system_error(result)
	return spawn().system_error(result)
end

function M.system(args, opts)
	return spawn().system(args, opts)
end

function M.system_start(args, opts, on_exit)
	return spawn().system_start(args, opts, on_exit)
end

function M.system_lines(args, opts)
	return spawn().system_lines(args, opts)
end

function M.system_lines_start(args, opts, on_exit)
	return spawn().system_lines_start(args, opts, on_exit)
end

--- Directory to run a VCS command in for `path`.
---
--- `path` is usually a file, but callers also pass directories (for example
--- `buffer_ops` falls back to the cwd when the current buffer is not a real
--- file). Blindly taking `vim.fs.dirname` would then probe the PARENT of a
--- working copy, so a repo root resolves to "no working copy found".
---@return string
function M.dir_of(path)
	local stat = path and vim.uv.fs_stat(path)
	if stat and stat.type == "directory" then
		return M.normalize_literal_path(path)
	end
	return vim.fs.dirname(path)
end

---Find a command directory for an entry whose parent directories may be deleted.
function M.existing_directory(path)
	local cwd = M.dir_of(path)
	while cwd do
		local stat, err, code = vim.uv.fs_stat(cwd)
		if stat then
			if stat.type ~= "directory" then
				return nil, "Not a directory: " .. cwd
			end
			return M.normalize_literal_path(cwd)
		end
		-- Only absent entries permit ascent. A dangling link still owns its path.
		if code ~= "ENOENT" then
			return nil, err
		end
		local entry, entry_err, entry_code = vim.uv.fs_lstat(cwd)
		if entry or entry_code ~= "ENOENT" then
			return nil, entry_err or err
		end
		local parent = vim.fs.dirname(cwd)
		if parent == cwd then
			break
		end
		cwd = parent
	end
	return nil, "No existing directory for " .. path
end

---Run a filesystem walk without blocking input. The walk calls read(method, path)
---for each request. Cancellation stops both the outstanding request and the walk.
function M.walk_async(task, visit, done)
	local walk = coroutine.create(function()
		return visit(coroutine.yield)
	end)
	local pending, schedule_step
	local function cancel()
		if pending then
			pcall(vim.uv.cancel, pending)
			pending = nil
		end
	end
	task:on_cancel(cancel)
	local received = M.safe_callback(function(err, result)
		pending = nil
		schedule_step(result, err)
	end)
	local function advance(result, read_err)
		local ok, method, path = coroutine.resume(walk, result, read_err)
		if not ok then
			return task:finish(nil, method)
		end
		if coroutine.status(walk) == "dead" then
			return done(method)
		end
		local started, request, err = pcall(method, path, received)
		if not started or err then
			return task:finish(nil, err or request)
		end
		pending = request
		if not task:is_active() then
			cancel()
		end
	end
	schedule_step = vim.schedule_wrap(M.safe_callback(task:guard(advance)))
	schedule_step()
end

---Discover ancestors without blocking navigation; cancellation stops the walk.
function M.existing_directory_async(path, callback)
	local task = require("lazyvcs.backends.task").new(callback)
	local pending
	task:on_cancel(function()
		if pending then
			pcall(vim.uv.cancel, pending)
		end
	end)
	local function stat_async(method, candidate, done)
		pending = vim.uv[method](candidate, function(err, stat)
			vim.schedule(M.safe_callback(function()
				pending = nil
				if task:is_active() then
					done(err, stat)
				end
			end))
		end)
	end
	local visit
	visit = function(cwd)
		if not cwd then
			return task:finish(nil, "No existing directory for " .. path)
		end
		stat_async("fs_stat", cwd, function(err, stat)
			if stat then
				if stat.type ~= "directory" then
					return task:finish(nil, "Not a directory: " .. cwd)
				end
				return task:finish(M.normalize_literal_path(cwd))
			end
			if not err or not err:match("^ENOENT:") then
				return task:finish(nil, err)
			end
			-- Distinguish a missing ancestor from a dangling symlink before ascent.
			stat_async("fs_lstat", cwd, function(entry_err, entry)
				if entry or not entry_err or not entry_err:match("^ENOENT:") then
					return task:finish(nil, entry_err or err)
				end
				local parent = vim.fs.dirname(cwd)
				visit(parent ~= cwd and parent or nil)
			end)
		end)
	end
	stat_async("fs_stat", path, function(_, stat)
		if stat and stat.type == "directory" then
			return task:finish(M.normalize_literal_path(path))
		end
		visit(vim.fs.dirname(path))
	end)
	return task
end

---Normalize filesystem data literally. Join repository entries to their root first.
---Unlike user-input expansion, this also preserves a leading tilde in a filename.
---@param path string
---@return string
function M.normalize_literal_path(path)
	return vim.fs.normalize(path:sub(1, 1) == "~" and ("./" .. path) or path, { expand_env = false })
end

---Lexical membership only: no environment expansion, realpath, or per-file I/O.
---Default to Neovim's filename case convention; callers may capture a policy.
---@param root string
---@param path string
---@param ignorecase? boolean
---@return string? relative
function M.relative_literal_path(root, path, ignorecase)
	if root == "" or path == "" then
		return nil
	end
	if ignorecase == nil then
		ignorecase = vim.o.fileignorecase
	end
	return relative_normalized_path(M.normalize_literal_path(root), M.normalize_literal_path(path), ignorecase)
end

---@param path string
---@return string? absolute, string? err
local function absolute_literal_path(path)
	local windows_paths = vim.fn.has("win32") == 1
	if windows_paths then
		path = path:gsub("\\", "/")
	end
	if path:sub(1, 1) == "/" or (windows_paths and path:match("^%a:/")) then
		return path
	end
	local ok, absolute = pcall(vim.fs.abspath, path:sub(1, 1) == "~" and ("./" .. path) or path)
	if not ok then
		return nil, "Cannot make repository path absolute: " .. tostring(absolute):gsub("[%c]", " ")
	end
	return absolute
end

M.absolute_literal_path = absolute_literal_path

---Expand command-input paths without collapsing symlink traversal.
---@param path string
---@return string expanded
function M.expand_user_path(path)
	return require("lazyvcs.command_path").expand(path)
end

-- Canonicalize root identities by resolving symlinks. Missing paths retain their
-- normalized spelling; verified membership uses relpath instead.
---@param path string|nil
---@return string
function M.canonical_path(path)
	if not path or path == "" then
		return path or ""
	end
	local absolute = absolute_literal_path(path)
	local normalized = M.normalize_literal_path(absolute or path)
	local resolved = absolute and vim.uv.fs_realpath(absolute)
	return resolved and M.normalize_literal_path(resolved) or normalized
end

---Resolve existing ancestors, retaining missing suffixes and the final symlink entry.
---Strict callers reject inaccessible, dangling, or non-directory parents.
---@param path string?
---@param strict? boolean
---@return string? entry, string? err
function M.canonical_entry_path(path, strict)
	if not path or path == "" then
		if strict then
			return nil, "Cannot resolve an empty repository entry path"
		end
		return path or ""
	end
	local absolute, absolute_err = absolute_literal_path(path)
	if not absolute then
		if strict then
			return nil, absolute_err
		end
		return M.normalize_literal_path(path), absolute_err
	end
	local normalized = M.normalize_literal_path(absolute)
	local parent = vim.fs.dirname(absolute)
	local base_name = vim.fs.basename(absolute)
	local suffix = (parent == absolute or base_name == "") and {} or { base_name }
	-- A final dot component denotes a directory, not an entry to preserve.
	-- Resolve it as a whole: Windows collapses .. before following junctions.
	if suffix[1] == "." or suffix[1] == ".." then
		parent, suffix = absolute, {}
	end
	while parent do
		local resolved, err, code = vim.uv.fs_realpath(parent)
		if resolved then
			local stat = vim.uv.fs_stat(resolved)
			if stat and stat.type == "directory" then
				local root_part = M.normalize_literal_path(resolved)
				if #suffix == 0 then
					return root_part
				end
				local parts = { root_part == "/" and "" or root_part:gsub("/$", "") }
				for i = #suffix, 1, -1 do
					parts[#parts + 1] = suffix[i]
				end
				return M.normalize_literal_path(table.concat(parts, "/"))
			end
			break
		end
		-- ENOENT can mean a missing directory or a dangling symlink. Only the
		-- former has a knowable entry identity beneath an existing ancestor.
		local component = vim.fs.basename(parent)
		if code ~= "ENOENT" or vim.uv.fs_lstat(parent) or component == "." or component == ".." then
			if strict then
				return nil, "Cannot resolve repository entry parent: " .. tostring(err):gsub("[%c]", " ")
			end
			return normalized
		end
		suffix[#suffix + 1] = vim.fs.basename(parent)
		local next_parent = vim.fs.dirname(parent)
		if next_parent == parent then
			break
		end
		parent = next_parent
	end
	if strict then
		return nil, "Cannot resolve repository entry parent"
	end
	return normalized
end

---Asynchronous counterpart to `canonical_entry_path` for UI paths.
---@param task table
---@param path string?
---@param strict? boolean
---@param done fun(entry: string?, err: string?)
function M.canonical_entry_path_async(task, path, strict, done)
	if not path or path == "" then
		if strict then
			return done(nil, "Cannot resolve an empty repository entry path")
		end
		return done(path or "")
	end
	local absolute, absolute_err = absolute_literal_path(path)
	if not absolute then
		if strict then
			return done(nil, absolute_err)
		end
		return done(M.normalize_literal_path(path), absolute_err)
	end
	local normalized = M.normalize_literal_path(absolute)
	local parent = vim.fs.dirname(absolute)
	local base_name = vim.fs.basename(absolute)
	local suffix = (parent == absolute or base_name == "") and {} or { base_name }
	if suffix[1] == "." or suffix[1] == ".." then
		parent, suffix = absolute, {}
	end
	M.walk_async(task, function(read)
		while parent do
			local resolved, err = read(vim.uv.fs_realpath, parent)
			if resolved then
				local stat = read(vim.uv.fs_stat, resolved)
				if stat and stat.type == "directory" then
					local root_part = M.normalize_literal_path(resolved)
					if #suffix == 0 then
						return root_part
					end
					local parts = { root_part == "/" and "" or root_part:gsub("/$", "") }
					for i = #suffix, 1, -1 do
						parts[#parts + 1] = suffix[i]
					end
					return M.normalize_literal_path(table.concat(parts, "/"))
				end
				break
			end
			local component = vim.fs.basename(parent)
			local is_enoent = err and err:match("^ENOENT") ~= nil
			local lstat = is_enoent and read(vim.uv.fs_lstat, parent) or nil
			if not is_enoent or lstat or component == "." or component == ".." then
				if strict then
					return { err = "Cannot resolve repository entry parent: " .. tostring(err):gsub("[%c]", " ") }
				end
				return normalized
			end
			suffix[#suffix + 1] = component
			local next_parent = vim.fs.dirname(parent)
			if next_parent == parent then
				break
			end
			parent = next_parent
		end
		if strict then
			return { err = "Cannot resolve repository entry parent" }
		end
		return normalized
	end, function(result)
		if type(result) == "table" then
			return done(nil, result.err)
		end
		done(result)
	end)
end

---Verified repository entry, never a guessed basename. Resolve roots and ancestors
---again at mutation start; retain the final component even when it is a symlink.
---@param root string?
---@param path string?
---@return string? relative, string? err
function M.relpath(root, path)
	local err = "Cannot place path in repository"
	if not root or root == "" or not path or path == "" then
		return nil, err .. ": missing root or entry"
	end
	local absolute = absolute_literal_path(root)
	local real_root = absolute and vim.uv.fs_realpath(absolute)
	local stat = real_root and vim.uv.fs_stat(real_root)
	if not real_root or not stat or stat.type ~= "directory" then
		return nil, err .. ": unresolved root"
	end
	local entry, entry_err = M.canonical_entry_path(path, true)
	if not entry then
		return nil, entry_err
	end
	-- realpath supplies filesystem casing for existing ancestors. A user-set
	-- 'fileignorecase' must never authorize a different case-sensitive checkout.
	local relative = relative_normalized_path(M.normalize_literal_path(real_root), entry, false)
	if not relative then
		return nil, err .. ": entry is outside root"
	end
	return relative
end

function M.slice(lines, start_line, count)
	if count <= 0 then
		return {}
	end

	local start_idx = math.max(start_line, 1)
	local stop_idx = math.min(start_idx + count - 1, #lines)
	local out = {}
	for idx = start_idx, stop_idx do
		out[#out + 1] = lines[idx]
	end
	return out
end

function M.get_buf_lines(bufnr)
	return vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
end

function M.is_real_file_buffer(bufnr)
	if not vim.api.nvim_buf_is_valid(bufnr) then
		return false
	end

	local name = vim.api.nvim_buf_get_name(bufnr)
	if
		name == ""
		or name:match("^%a[%a-]*://")
		or name:match("^%a[%a-]*:\\\\")
		or vim.b[bufnr].tarfile
		or vim.b[bufnr].zipfile
	then
		return false
	end

	return vim.bo[bufnr].buftype == ""
end

function M.buf_path(bufnr)
	local name = vim.api.nvim_buf_get_name(bufnr)
	if name == "" then
		return nil
	end
	return M.normalize_literal_path(name)
end

function M.buffer_size(bufnr)
	return vim.api.nvim_buf_get_offset(bufnr, vim.api.nvim_buf_line_count(bufnr))
end

function M.file_size(path)
	local stat = path and vim.uv.fs_stat(path)
	return stat and stat.size or 0
end

function M.win_is_valid(winid)
	return winid and winid ~= 0 and vim.api.nvim_win_is_valid(winid)
end

function M.buf_is_valid(bufnr)
	return bufnr and bufnr ~= 0 and vim.api.nvim_buf_is_valid(bufnr)
end

function M.buffer_text_options(bufnr)
	local values = {}
	for _, name in ipairs({ "fileencoding", "fileformat", "bomb", "binary", "endofline", "fixendofline" }) do
		values[name] = vim.bo[bufnr][name]
	end
	return values
end

function M.capture_buffer_context(winid)
	winid = winid or vim.api.nvim_get_current_win()
	if not M.win_is_valid(winid) then
		return nil
	end
	local bufnr = vim.api.nvim_win_get_buf(winid)
	if not M.buf_is_valid(bufnr) then
		return nil
	end
	return {
		winid = winid,
		bufnr = bufnr,
		path = M.buf_path(bufnr),
		changedtick = vim.api.nvim_buf_get_changedtick(bufnr),
		cursor = vim.api.nvim_win_get_cursor(winid),
		text_identity = require("lazyvcs.compare_text").identity(bufnr),
	}
end

function M.buffer_content_is_unchanged(context)
	return context
		and M.buf_is_valid(context.bufnr)
		and vim.api.nvim_buf_is_loaded(context.bufnr)
		and M.buf_path(context.bufnr) == context.path
		and vim.api.nvim_buf_get_changedtick(context.bufnr) == context.changedtick
		and vim.deep_equal(require("lazyvcs.compare_text").identity(context.bufnr), context.text_identity)
end

function M.buffer_context_is_unchanged(context, opts)
	if
		not context
		or not M.win_is_valid(context.winid)
		or vim.api.nvim_win_get_buf(context.winid) ~= context.bufnr
		or not M.buffer_content_is_unchanged(context)
	then
		return false
	end
	local cursor = vim.api.nvim_win_get_cursor(context.winid)
	return (opts and opts.ignore_cursor) or (cursor[1] == context.cursor[1] and cursor[2] == context.cursor[2])
end

---Truncate to a byte budget without ever splitting a UTF-8 sequence.
---
---Use this for payload and message budgets -- an API context cap, an error
---string -- where the limit is about size, not screen space. `text:sub` alone
---could cut mid-codepoint and hand Neovim invalid UTF-8, which renders as
---replacement characters and can be rejected outright by the extmark API.
---For anything that has to fit a column budget use `M.truncate_display`.
function M.truncate(text, max_len)
	if not text or #text <= max_len then
		return text or ""
	end
	local function clip(budget)
		if budget <= 0 then
			return ""
		end
		if budget >= #text then
			return text
		end
		-- Back up while the byte just past the cut is a UTF-8 continuation
		-- byte (10xxxxxx, i.e. 0x80..0xBF), which means the cut landed inside
		-- a multi-byte sequence.
		local cut = budget
		while cut > 0 do
			local following = text:byte(cut + 1)
			if not following or following < 0x80 or following >= 0xC0 then
				break
			end
			cut = cut - 1
		end
		return text:sub(1, cut)
	end
	if max_len <= 3 then
		return clip(max_len)
	end
	return clip(max_len - 3) .. "..."
end

---Truncate to a terminal-cell budget, appending an ellipsis when it does not fit.
---
---Unlike M.truncate's byte budget, this measures screen cells.
function M.truncate_display(text, max_width)
	text = text or ""
	max_width = max_width or 0
	if max_width <= 0 then
		return ""
	end
	if vim.api.nvim_strwidth(text) <= max_width then
		return text
	end
	local function fit(budget)
		local low, high = 0, vim.fn.strchars(text)
		while low < high do
			local middle = math.floor((low + high + 1) / 2)
			if vim.api.nvim_strwidth(vim.fn.strcharpart(text, 0, middle)) <= budget then
				low = middle
			else
				high = middle - 1
			end
		end
		return vim.fn.strcharpart(text, 0, low)
	end
	-- Too narrow for content plus an ellipsis: spend the whole budget on
	-- content rather than emitting a bare "..." that says nothing.
	if max_width <= 3 then
		return fit(max_width)
	end
	return fit(max_width - 3) .. "..."
end

---Build a PowerShell command that inspects whether a Windows link is a symlink.
---@param path string
---@return string[] argv, table<string, string> env
function M.windows_link_command(path)
	return {
		"powershell.exe",
		"-NoProfile",
		"-NonInteractive",
		"-Command",
		"$item = Get-Item -Force -ErrorAction Stop -LiteralPath $env:LAZYVCS_LINK; "
			.. "'{0}|{1}' -f $item.LinkType, $item.PSIsContainer",
	}, { LAZYVCS_LINK = path }
end

---Parse stdout from `M.windows_link_command`.
---@param result table|nil
---@return boolean is_symlink, boolean? is_directory
function M.parse_windows_symlink(result)
	if not result or result.stdout_truncated or result.stderr_truncated then
		return false, nil
	end
	local directory = M.trim(result.stdout):match("^SymbolicLink|(%a+)$")
	if directory ~= "True" and directory ~= "False" then
		return false, nil
	end
	return true, directory == "True"
end

return M
