-- SVN blame: attribution for BASE mapped onto the current text, with a small
-- cache of immutable blame output and pristine bytes per file.
local util = require("lazyvcs.util")
local process = require("lazyvcs.backends.process")
local Task = require("lazyvcs.backends.task")
local svn_xml = require("lazyvcs.backends.xml")
local executable = require("lazyvcs.backends.executable")
local wc = require("lazyvcs.backends.svn_wc")
local M = {}

local ASYNC_TIMEOUT_MS = executable.TIMEOUT_MS

local literal_target = util.svn_target

-- lazyvcs.backends.svn re-exports these functions. Call backend functions
-- through it so a wrapper installed on the backend table still applies.
local function svn()
	return require("lazyvcs.backends.svn")
end

local function uncommitted_blame_lines(path, contents, text)
	local raw_lines = text and text.lines
		or (type(contents) == "table" and contents or contents and util.split_lines(contents))
	local ok, lines = true, raw_lines
	if not lines then
		ok, lines = pcall(vim.fn.readfile, path)
	end
	if not ok then
		return nil, tostring(lines)
	end
	local out = {}
	for _, line in ipairs(lines) do
		out[#out + 1] = "     - - - " .. line
	end
	return out
end

-- Cache immutable attribution and pristine bytes, never decoded editor text.
local blame_cache, blame_order, blame_bytes = {}, {}, 0
local function cache_blame(path, identity, lines, base)
	local size = #base
	for _, line in ipairs(lines) do
		size = size + #line
	end
	if size > 8 * 1024 * 1024 then
		return
	end
	local previous = blame_cache[path]
	if previous then
		blame_bytes = blame_bytes - previous.size
	else
		blame_order[#blame_order + 1] = path
	end
	blame_cache[path] = { identity = identity, lines = lines, base = base, size = size }
	blame_bytes = blame_bytes + size
	while #blame_order > 32 or blame_bytes > 16 * 1024 * 1024 do
		local oldest = table.remove(blame_order, 1)
		local old = blame_cache[oldest]
		if old then
			blame_bytes = blame_bytes - old.size
			blame_cache[oldest] = nil
		end
	end
end
local blame_augroup = vim.api.nvim_create_augroup("lazyvcs_svn_blame", { clear = true })
vim.api.nvim_create_autocmd("BufWipeout", {
	group = blame_augroup,
	callback = util.safe_callback(function(event)
		local path = util.normalize_literal_path(vim.api.nvim_buf_get_name(event.buf))
		local old = blame_cache[path]
		if old then
			blame_bytes = blame_bytes - old.size
			blame_cache[path] = nil
			for i, name in ipairs(blame_order) do
				if name == path then
					table.remove(blame_order, i)
					break
				end
			end
		end
	end),
})

local function working_blame_document(path)
	local format = require("lazyvcs.backends.blame_format")
	local limit = format.decode_limit()
	local flags = vim.fn.has("win32") == 1 and "r" or bit.bor(vim.uv.constants.O_RDONLY, vim.uv.constants.O_NONBLOCK)
	local fd, open_err = vim.uv.fs_open(path, flags, 0)
	if not fd then
		return nil, open_err
	end
	local stat, stat_err = vim.uv.fs_fstat(fd)
	local bytes, read_err
	if not stat or stat.type ~= "file" then
		read_err = stat_err or "SVN blame requires a regular file"
	elseif stat.size > limit then
		read_err = "File exceeds the SVN blame decode limit"
	else
		bytes, read_err = require("lazyvcs.fs").read_exact(fd, stat.size)
	end
	local closed, close_err = vim.uv.fs_close(fd)
	if not bytes or not closed then
		return nil, read_err or close_err
	end
	local document, decode_err = require("lazyvcs.compare_text").decode_preview(
		bytes,
		require("lazyvcs.backends.comparison").decode_options(path),
		limit
	)
	if not document then
		return nil, decode_err
	end
	if format.full_file({ profile = { fileencoding = document.encoding, fileformat = "dos" }, text = document }) then
		return nil, "Unsupported blame line format: SVN and the editor use different lines"
	end
	return document
end

local function validate_working_blame(document, lines)
	for _, line in ipairs(lines) do
		if line:find("\0", 1, true) then
			return nil, "Binary file; SVN blame line attribution unavailable"
		end
	end
	local valid, format_err = require("lazyvcs.backends.blame_format").svn_document(document, lines, "dos")
	if not valid then
		return nil, format_err
	end
	return lines
end

function M.blame_lines(path)
	local root, relpath = process.locate(wc.get_root, path, "Not an SVN working copy")
	if not root then
		return nil, relpath
	end
	local target = util.svn_wc_target(relpath)
	local info, info_err = util.system({ "svn", "info", "--xml", "--", target }, { cwd = root })
	if not info then
		return nil, info_err
	end
	local document, document_err = working_blame_document(path)
	if not document then
		return nil, document_err
	end
	if wc.no_pristine(svn_xml.parse_info(info.stdout)) then
		local rows, read_err = uncommitted_blame_lines(path, nil, document)
		if not rows then
			return nil, read_err
		end
		return validate_working_blame(document, rows)
	end
	local lines, blame_err = util.system_lines(
		{ "svn", "blame", "--force", "-v", "--", target },
		{ cwd = root, output_limit_bytes = 32 * 1024 * 1024 }
	)
	if not lines and wc.is_added_base_error(blame_err) then
		local rows, read_err = uncommitted_blame_lines(path, nil, document)
		if not rows then
			return nil, read_err
		end
		return validate_working_blame(document, rows)
	end
	if not lines then
		return nil, blame_err
	end
	return validate_working_blame(document, lines)
end

function M.blame_lines_async(path, on_done, opts)
	opts = opts or {}
	local task = Task.new(on_done)
	local timeout = opts.timeout_ms or ASYNC_TIMEOUT_MS
	executable.with_available(task, "svn", function(remaining)
		if remaining ~= timeout then
			opts = vim.tbl_extend("force", opts, { timeout_ms = remaining })
		end
		local stat, stat_err, stat_code = vim.uv.fs_stat(path)
		if not stat then
			task:finish_later(nil, (stat_code ~= "ENOENT" and stat_code ~= "ENOTDIR") and stat_err or nil)
			return
		end
		if opts.contents == nil and opts.text == nil then
			local timeout_ms = wc.resolve_timeout(opts.timeout_ms)
			if timeout_ms then
				task:set_deadline(timeout_ms, "SVN blame timed out")
			end
			require("lazyvcs.fs").read_file_async(
				task,
				path,
				require("lazyvcs.backends.blame_format").decode_limit(),
				function(bytes, read_err)
					if not bytes or read_err then
						return task:finish(nil, read_err)
					end
					local captured = vim.tbl_extend("force", opts, { contents = bytes })
					task:add(svn().blame_lines_async(path, function(...)
						task:finish(...)
					end, captured))
				end,
				{ label = "Blame" }
			)
			return
		end
		task:add(wc.discover_root_async(path, opts, function(root, err, extra)
			if not root then
				return task:finish(nil, err, extra)
			end
			local relpath, path_err = util.relpath(root, path)
			if not relpath then
				return task:finish(nil, path_err)
			end
			local target = util.svn_wc_target(relpath)
			local command_opts =
				{ cwd = root, timeout = opts.timeout_ms or ASYNC_TIMEOUT_MS, output_limit_bytes = 32 * 1024 * 1024 }
			task:add(
				process.bytes(
					{ "svn", "status", "--xml", "--verbose", "--no-ignore", "--depth", "empty", "--", target },
					command_opts,
					function(status, status_err)
						if not status then
							return task:finish(nil, status_err)
						end
						local copied = false
						for _, item in ipairs(svn_xml.parse_status(status)) do
							copied = copied or item.copied
							if
								item.wc_item == "ignored"
								or item.wc_item == "unversioned"
								or item.wc_item == "missing"
								or item.wc_item == "deleted"
								or item.wc_item == "obstructed"
							then
								return task:finish(nil, nil, root)
							end
						end
						task:add(
							process.bytes(
								{ "svn", "info", "--xml", "--", target },
								command_opts,
								function(metadata, metadata_err)
									if not metadata then
										return task:finish(nil, metadata_err)
									end
									local info = svn_xml.parse_info(metadata)
									if not info then
										return task:finish(nil, "SVN returned no BASE metadata for blame")
									end
									if wc.no_pristine(info) then
										local rows, read_err = uncommitted_blame_lines(path, opts.contents, opts.text)
										return task:finish(rows, read_err, root)
									end
									local function with_origin(origin, origin_err)
										if not origin then
											return task:finish(nil, origin_err)
										end
										local revision, url = origin.revision, origin.url
										if not url or not revision or not revision:match("^%d+$") then
											return task:finish(nil, "SVN returned no BASE revision for blame")
										end
										local identity = table.concat({ url, revision, info.checksum or "" }, "\0")
										local function mapped(lines, base)
											local format = require("lazyvcs.backends.blame_format")
											local common = require("lazyvcs.backends.comparison")
											local function decode(bytes)
												if opts.profile then
													return require("lazyvcs.compare_text").decode(
														bytes,
														opts.profile,
														format.decode_limit()
													)
												end
												local options = common.decode_options(path)
												options.hint = nil
												return require("lazyvcs.compare_text").decode_preview(
													bytes,
													options,
													format.decode_limit()
												)
											end
											local document, decode_err = decode(base)
											if not document then
												return task:finish(
													nil,
													opts.preview and "SVN BASE for blame: " .. tostring(decode_err)
														or decode_err
												)
											end
											local valid, format_err = format.svn_document(
												document,
												lines,
												opts.profile and opts.profile.fileformat or "dos"
											)
											if not valid then
												return task:finish(nil, format_err)
											end
											local current = opts.text
											if not current or current.eol == nil then
												local bytes = opts.contents
													or current and util.join_lines(current.lines)
												if bytes == nil then
													return task:finish(nil, "Blame text is unavailable")
												elseif type(bytes) == "table" then
													bytes = util.join_lines(bytes)
												end
												current, decode_err = decode(bytes)
												if not current then
													return task:finish(nil, decode_err)
												end
											end
											task:finish(
												require("lazyvcs.backends.blame_mapping").map(
													lines,
													document,
													current,
													"     - - -"
												),
												nil,
												root
											)
										end
										local key = util.normalize_literal_path(path)
										local cached = blame_cache[key]
										if cached and cached.identity == identity then
											return mapped(cached.lines, cached.base)
										end
										local target = literal_target(url, revision)
										task:add(
											process.lines(
												{ "svn", "blame", "--force", "-v", "-r", revision, target },
												command_opts,
												function(lines, blame_err)
													if not lines then
														return task:finish(nil, blame_err)
													end
													task:add(
														process.bytes(
															{ "svn", "cat", "-r", revision, target },
															command_opts,
															function(base, base_err)
																if not base then
																	return task:finish(nil, base_err)
																end
																cache_blame(key, identity, lines, base)
																mapped(lines, base)
															end
														)
													)
												end
											)
										)
									end
									if copied and not info.copy_from_url then
										task:add(
											require("lazyvcs.backends.svn_origin").copy_async(
												root,
												path,
												info,
												process.bytes,
												with_origin,
												command_opts
											)
										)
									else
										with_origin({
											url = info.copy_from_url or info.url,
											revision = info.copy_from_revision or info.revision,
										})
									end
								end
							)
						)
					end
				)
			)
		end))
	end, timeout)
	return task
end

function M.parse_blame_entries(lines)
	local out = {}
	local name = svn().name
	for _, line in ipairs(lines or {}) do
		local uncommitted = line:match("^%s*%-%s+%-%s+%-") ~= nil
		local revision, author, date
		if not uncommitted then
			revision, author, date =
				line:match("^%s*(%d+)%s+(.-)%s+(%d%d%d%d%-%d%d%-%d%d)%s+%d%d:%d%d:%d%d%s+[+-]%d%d%d%d%s+%b()%s")
			author = author and util.trim(author)
		end
		out[#out + 1] = {
			revision = revision or "-",
			full_revision = revision or "-",
			author = author or "-",
			date = date or "-",
			backend = name,
			uncommitted = uncommitted or nil,
		}
	end
	return out
end

function M.parse_blame_metadata(lines, uncommitted_text)
	local out = {}
	for _, entry in ipairs(svn().parse_blame_entries(lines)) do
		if entry.uncommitted then
			out[#out + 1] = uncommitted_text or "Uncommitted line"
		else
			out[#out + 1] = string.format("%6s %15s %s", entry.revision, entry.author, entry.date)
		end
	end
	return out
end

function M.line_revision(path, line_number)
	local lines, err = svn().blame_lines(path)
	if not lines then
		return nil, err
	end
	local line = lines[line_number]
	if not line then
		return nil, "No blame information for this line"
	end
	local entry = svn().parse_blame_entries({ line })[1]
	if not entry or entry.uncommitted then
		return nil, "No committed SVN revision for this line"
	end
	return entry.revision
end

function M.line_revision_async(path, line_number, on_done, opts)
	opts = opts or {}
	local task = Task.new(on_done)
	task:add(svn().blame_lines_async(path, function(lines, err, extra)
		if not lines then
			return task:finish(nil, err, extra)
		end
		local entry = svn().parse_blame_entries({ lines[line_number] })[1]
		if not entry then
			return task:finish(nil, "No blame information for this line")
		end
		if entry.uncommitted then
			return task:finish(nil, "No committed SVN revision for this line")
		end
		task:finish(entry.revision)
	end, opts))
	return task
end

return M
