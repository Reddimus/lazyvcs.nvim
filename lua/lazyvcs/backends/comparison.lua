local Task = require("lazyvcs.backends.task")
local jobs = require("lazyvcs.source_control.jobs")
local util = require("lazyvcs.util")
local M = { max_file_bytes = 1024 * 1024 }

function M.relative(path)
	if type(path) ~= "string" or path == "" or path:find("\0", 1, true) then
		return false
	end
	local windows = vim.fn.has("win32") == 1
	local value = windows and path:gsub("\\", "/") or path
	return not value:match("^/")
		and not (windows and value:match("^%a:"))
		and value ~= ".."
		and not value:match("^%.%./")
		and not value:find("/../", 1, true)
		and not value:match("/%.%.$")
end

function M.task(callback)
	return Task.new(callback, {
		cancel_id = function(id, reason)
			jobs.cancel(function(job)
				return job.id == id
			end, reason)
		end,
	})
end

function M.command(task, repo, args, callback, opts)
	if not task:is_active() then
		return
	end
	opts = vim.tbl_extend("force", {
		owner = task,
		timeout_ms = 30000,
		output_limit_bytes = 4 * 1024 * 1024,
		start = function(argv, scheduled, on_exit)
			return util.system_start(argv, vim.tbl_extend("force", scheduled, { text = false }), on_exit)
		end,
	}, opts or {})
	local handle
	local settled = false
	handle = jobs.command(repo, "comparison", args, opts, function(result, err, raw)
		settled = true
		task:remove(handle)
		if not task:is_active() then
			return
		end
		if result and (result.stdout_truncated or result.stderr_truncated) then
			return callback(nil, "Comparison output was truncated; narrow the comparison", raw)
		end
		local stdout = result and result.stdout
		if stdout and args[1] == "svn" and vim.tbl_contains(args, "--xml") and vim.fn.has("win32") == 1 then
			-- Only XML uses text-mode stdout on Windows, including LFs in values.
			-- Undo that translation. Diff and cat write binary value/content bytes.
			stdout = stdout:gsub("\r\n", "\n")
		end
		callback(stdout, err, raw)
	end)
	if not settled then
		task:add(handle)
	end
end

-- A command runner that puts a backend's executable and fixed options first.
function M.runner(prefix)
	return function(task, repo, args, callback, opts)
		M.command(task, repo, vim.list_extend(vim.list_extend({}, prefix), args), callback, opts)
	end
end

-- Run `callback` on the main loop while `task` is active; an error cancels it.
local function schedule_read(task, callback)
	vim.schedule(util.safe_callback(task:guard(function()
		local ok, err = pcall(callback)
		if not ok then
			task:kill()
			util.notify("Comparison read: " .. tostring(err):gsub("%s+", " "), vim.log.levels.ERROR)
		end
	end)))
end

M.schedule_read = schedule_read

function M.read_file(task, path, callback)
	vim.uv.fs_lstat(path, function(err, stat)
		schedule_read(task, function()
			if err then
				return callback(nil, err)
			end
			if stat.type == "link" then
				vim.uv.fs_readlink(path, function(link_err, target)
					schedule_read(task, function()
						callback(target, link_err, "link")
					end)
				end)
				return
			end
			if stat.type ~= "file" then
				return callback(nil, "Directory or submodule; open it to inspect its contents")
			end
			if stat.size > M.max_file_bytes then
				return callback(nil, "File exceeds the 1 MiB preview limit")
			end
			vim.uv.fs_open(
				path,
				"r",
				0,
				util.safe_callback(function(open_err, fd)
					if not fd then
						return schedule_read(task, function()
							callback(nil, open_err)
						end)
					end
					local chunks, total = {}, 0
					local function finish(data, read_err, kind)
						pcall(vim.uv.fs_close, fd)
						schedule_read(task, function()
							callback(data, read_err, kind)
						end)
					end
					local function read_next(offset)
						if not task:is_active() then
							pcall(vim.uv.fs_close, fd)
							return
						end
						local remaining = M.max_file_bytes + 1 - total
						local ok, request, start_err = pcall(
							vim.uv.fs_read,
							fd,
							remaining,
							offset,
							util.safe_callback(function(read_err, data)
								local handled, handler_err = pcall(function()
									if read_err then
										return finish(nil, read_err)
									end
									if not data or data == "" then
										return finish(table.concat(chunks), nil, "file")
									end
									chunks[#chunks + 1] = data
									total = total + #data
									if total > M.max_file_bytes then
										return finish(nil, "File exceeds the 1 MiB preview limit")
									end
									read_next(offset + #data)
								end)
								if not handled then
									pcall(vim.uv.fs_close, fd)
									schedule_read(task, function()
										error(handler_err, 0)
									end)
								end
							end)
						)
						if not ok or not request then
							finish(nil, ok and start_err or request)
						end
					end
					read_next(0)
				end)
			)
		end)
	end)
end

local function basename_key(path, ignorecase)
	if vim.fn.has("win32") == 1 then
		path = path:gsub("\\", "/")
	end
	local name = path:match("([^/]+)$") or path
	return ignorecase and name:lower() or name
end

function M.decode_options(path)
	local text = require("lazyvcs.compare_text")
	local resolved = util.canonical_entry_path(path)
	local entry = vim.uv.fs_lstat(path)
	if entry and entry.type == "link" then
		return { fileencodings = vim.o.fileencodings }
	end
	local ignorecase = vim.o.fileignorecase
	local target_name = resolved and resolved ~= "" and basename_key(resolved, ignorecase) or nil
	local hint
	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		if vim.api.nvim_buf_is_loaded(buf) and util.is_real_file_buffer(buf) then
			local buf_name = vim.api.nvim_buf_get_name(buf)
			local candidate = basename_key(buf_name, ignorecase)
			if
				(not target_name or candidate == "." or candidate == ".." or candidate == target_name)
				and util.canonical_entry_path(buf_name) == resolved
			then
				local profile = text.profile(buf)
				if profile then
					hint = { fileencoding = profile.fileencoding }
					break
				end
			end
		end
	end
	return { hint = hint, fileencodings = vim.o.fileencodings }
end

function M.decode_side(result, side, bytes, opts)
	local document, err = require("lazyvcs.compare_text").decode_preview(bytes, opts, M.max_file_bytes)
	if not document then
		return nil, (side == "left" and "Base preview: " or "Saved preview: ") .. err
	end
	result[side], result[side .. "_document"], result[side .. "_bytes"] = document.lines, document, bytes
	result.profile_key = table.concat({
		result.left_document and result.left_document.profile_key or "",
		result.right_document and result.right_document.profile_key or "",
	}, "\0")
	return true
end

-- Immutable snapshots decode legacy encodings while keeping CR and BOM
-- characters visible to hunk comparison. Always retain the original bytes.
function M.snapshot_document(bytes, path, key, opts)
	local text = require("lazyvcs.compare_text")
	local detected =
		text.decode_preview(bytes, vim.tbl_extend("force", M.decode_options(path), opts or {}), M.max_file_bytes)
	local document
	if detected then
		document = text.decode(bytes, {
			fileencoding = detected.encoding,
			fileformat = "unix",
			bomb = false,
			binary = false,
			key = key .. ":" .. detected.encoding,
		}, M.max_file_bytes)
		if document and document.bom then
			-- Snapshot panes compare serialized text. Represent the source BOM as
			-- a character so adding/removing one remains a navigable hunk, even
			-- when the decoded document otherwise contains no text.
			document.lines[1] = "\239\187\191" .. (document.lines[1] or "")
			document.empty = false
		end
	end
	document = document
		or { lines = util.split_lines(bytes), encoding = "utf-8", eol = bytes:sub(-1) == "\n", empty = bytes == "" }
	document.bom = false
	document.profile_key = key .. ":" .. document.encoding
	return document
end

-- A preview before either side is read. Metadata mode reads no text.
function M.preview_result(item, left_label, opts)
	return {
		presence = require("lazyvcs.diff_labels").snapshot(item),
		left_label = left_label,
		right_label = "SAVED WORKTREE",
		loaded = { text = not (opts and opts.mode == "metadata"), metadata = true },
	}
end

-- Read the base side within the preview limit and decode it, then call `done`.
-- `opts` may be a function that returns the decode options once the bytes
-- arrive, for options that follow the editor's settings at that time.
function M.read_base(task, command, repo, args, result, opts, done)
	command(task, repo, args, function(data, err, raw)
		if raw and raw.stdout_truncated then
			return task:finish(nil, "Base preview: File exceeds the 1 MiB preview limit")
		end
		if not data then
			return task:finish(nil, err)
		end
		local decoded, decode_err = M.decode_side(result, "left", data, type(opts) == "function" and opts() or opts)
		if not decoded then
			return task:finish(nil, decode_err)
		end
		done()
	end, { output_limit_bytes = 2 * M.max_file_bytes })
end

function M.provider(vcs)
	assert(vcs == "git" or vcs == "svn", "Unsupported comparison backend")
	return require("lazyvcs.backends.compare_" .. vcs)
end

return M
