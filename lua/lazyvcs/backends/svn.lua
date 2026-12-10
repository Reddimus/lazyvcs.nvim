local util = require("lazyvcs.util")
local process = require("lazyvcs.backends.process")
local entry = require("lazyvcs.backends.entry")
local Task = require("lazyvcs.backends.task")
local svn_xml = require("lazyvcs.backends.xml")
local executable = require("lazyvcs.backends.executable")
local wc = require("lazyvcs.backends.svn_wc")
local diff = require("lazyvcs.backends.svn_diff")

local M = {
	name = "svn",
}

local ASYNC_TIMEOUT_MS = executable.TIMEOUT_MS

local literal_target = util.svn_target

local function is_versioned(path, root)
	if not executable.available("svn") then
		return false
	end
	root = root or util.existing_directory(path)
	if not root then
		return false
	end
	local relpath = util.relpath(root, path)
	if not relpath then
		return false
	end
	local _, err = util.system({ "svn", "info", "--", util.svn_wc_target(relpath) }, { cwd = root })
	return err == nil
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

local function load_base_bytes(path, root, relpath)
	relpath = relpath or util.relpath(root, path)
	if not relpath then
		return nil, nil, "Cannot place path in repository"
	end
	local valid, eligibility_err = entry.editable(entry.classify(path))
	if not valid then
		return nil, nil, eligibility_err
	end
	local target = util.svn_wc_target(relpath)
	local raw_info, info_err = util.system({ "svn", "info", "--xml", "--", target }, { cwd = root })
	if not raw_info then
		return nil, nil, info_err
	end
	if wc.no_pristine(svn_xml.parse_info(raw_info.stdout)) then
		return "", "EMPTY"
	end

	local props, props_err = util.system({ "svn", "proplist", "--xml", "-r", "BASE", "--", target }, { cwd = root })
	if not props then
		if wc.is_added_base_error(props_err) then
			return "", "EMPTY"
		end
		return nil, nil, props_err
	end
	if props.stdout:match('name="svn:special"') then
		return nil, nil, "Editable hunks do not support SVN special entries"
	end
	local loaded, load_err = util.system({ "svn", "cat", "-r", "BASE", "--", target }, { cwd = root, text = false })
	if not loaded then
		if wc.is_added_base_error(load_err) then
			return "", "EMPTY"
		end
		return nil, nil, load_err
	end
	return loaded.stdout, "BASE"
end

local function status_label(code)
	return ({
		M = "modified",
		A = "added",
		D = "deleted",
		R = "replaced",
		C = "conflicted",
		["?"] = "untracked",
		["!"] = "missing",
	})[code] or "changed"
end

function M.probe(path)
	local root, err = wc.get_root(path)
	if not root then
		return nil, err
	end
	return { root = root }
end

function M.probe_async(path, on_done, opts)
	opts = opts or {}
	local task = Task.new(on_done)
	if executable.missing(task, "svn") then
		return task
	end
	task:add(wc.discover_root_async(path, opts, function(result, err, extra)
		if not result then
			return task:finish(nil, err, extra)
		end
		local root = result
		if root == "" then
			return task:finish(nil, "Subversion returned an empty working-copy root")
		end
		task:finish({ root = root })
	end))
	return task
end

function M.load(path)
	local root, err = wc.get_root(path)
	if not root then
		return nil, err or "Not an SVN working copy"
	end

	local relpath, path_err = util.relpath(root, path)
	if not relpath then
		return nil, path_err
	end

	local tracked = is_versioned(path, root)
	if not tracked then
		return nil, "File is not tracked by SVN"
	end
	local base_bytes = ""
	local base_label = "EMPTY"

	local loaded_lines, loaded_label, load_err = load_base_bytes(path, root, relpath)
	if not loaded_lines then
		return nil, load_err or err
	end
	base_bytes = loaded_lines
	base_label = loaded_label or "EMPTY"

	return {
		name = M.name,
		root = root,
		relpath = relpath,
		tracked = tracked,
		base_label = base_label,
		base_bytes = base_bytes,
		base_identity = { root = root, relpath = relpath, content = vim.fn.sha256(vim.base64.encode(base_bytes)) },
	}
end

function M.root(path)
	return wc.get_root(path)
end

function M.is_versioned_async(path, on_done, opts)
	opts = opts or {}
	local task = Task.new(on_done)
	task:add(M.probe_async(path, function(info, err, extra)
		if not task:is_active() then
			return
		end
		if not info then
			return task:finish(false, err, extra)
		end
		local relpath, path_err = util.relpath(info.root, path)
		if not relpath then
			return task:finish(false, path_err)
		end
		task:add(process.start({ "svn", "info", "--", util.svn_wc_target(relpath) }, {
			cwd = info.root,
			timeout = opts.timeout_ms or ASYNC_TIMEOUT_MS,
		}, function(result, tracked_err, raw)
			if result then
				return task:finish(true)
			end
			if wc.is_unversioned_error(tracked_err, raw) then
				return task:finish(false)
			end
			task:finish(false, tracked_err)
		end))
	end, opts))
	return task
end

function M.load_base(path)
	local root, err = wc.get_root(path)
	if not root then
		return nil, err or "Not an SVN working copy"
	end

	local relpath, path_err = util.relpath(root, path)
	if not relpath then
		return nil, path_err
	end

	if not is_versioned(path, root) then
		return nil, "File is not tracked by SVN"
	end

	local lines, base_label, load_err = load_base_bytes(path, root, relpath)
	if not lines then
		return nil, load_err
	end
	return {
		root = root,
		relpath = relpath,
		base_label = base_label,
		base_bytes = lines,
		base_identity = { root = root, relpath = relpath, content = vim.fn.sha256(vim.base64.encode(lines)) },
	}
end

local function load_payload_async(path, on_done, opts, base_only)
	opts = opts or {}
	local task = Task.new(on_done)
	if executable.missing(task, "svn") then
		return task
	end

	local function payload(root, relpath, tracked, base_label, base_bytes, presence)
		local value = {
			root = root,
			relpath = relpath,
			tracked = tracked,
			base_label = base_label,
			presence = presence,
			base_bytes = base_bytes,
			base_identity = { root = root, relpath = relpath, content = vim.fn.sha256(vim.base64.encode(base_bytes)) },
		}
		if not base_only then
			value.name = M.name
		end
		return value
	end

	task:add(wc.discover_root_async(path, opts, function(result, err, extra)
		if not task:is_active() then
			return
		end
		if err then
			return task:finish(nil, err, extra)
		end
		local root = result
		local relpath, path_err = util.relpath(root, path)
		if not relpath then
			return task:finish(nil, path_err)
		end
		local target = util.svn_wc_target(relpath)
		task:add(entry.classify_async(path, function(kind, kind_err)
			local valid, eligibility_err, rejection = entry.editable(kind, kind_err)
			if not valid then
				return task:finish(nil, eligibility_err, rejection)
			end
			task:add(process.start({ "svn", "info", "--xml", "--", target }, {
				cwd = root,
				timeout = opts.timeout_ms or ASYNC_TIMEOUT_MS,
			}, function(info, tracked_err, tracked_raw)
				if not task:is_active() then
					return
				end
				if tracked_err then
					if wc.is_unversioned_error(tracked_err, tracked_raw) then
						return task:finish(nil, "File is not tracked by SVN", { code = "untracked" })
					end
					return task:finish(nil, tracked_err)
				end
				if wc.no_pristine(svn_xml.parse_info(info.stdout)) then
					return task:finish(
						payload(root, relpath, true, "EMPTY", "", { left = "absent", right = "present" })
					)
				end

				task:add(
					process.start(
						{ "svn", "proplist", "--xml", "-r", "BASE", "--", target },
						{ cwd = root, timeout = opts.timeout_ms or ASYNC_TIMEOUT_MS },
						function(props, props_err)
							if not props then
								if wc.is_added_base_error(props_err) then
									return task:finish(
										payload(
											root,
											relpath,
											true,
											"EMPTY",
											"",
											{ left = "absent", right = "present" }
										)
									)
								end
								return task:finish(nil, props_err)
							end
							if props.stdout:match('name="svn:special"') then
								return task:finish(
									nil,
									"Editable hunks do not support SVN special entries",
									{ code = "unsupported_entry", kind = "symlink" }
								)
							end
							task:add(
								process.bytes(
									{ "svn", "cat", "-r", "BASE", "--", target },
									{ cwd = root, timeout = opts.timeout_ms or ASYNC_TIMEOUT_MS },
									function(lines, cat_err)
										if not lines then
											if wc.is_added_base_error(cat_err) then
												return task:finish(
													payload(
														root,
														relpath,
														true,
														"EMPTY",
														"",
														{ left = "absent", right = "present" }
													)
												)
											end
											return task:finish(nil, cat_err)
										end
										task:finish(
											payload(
												root,
												relpath,
												true,
												"BASE",
												lines,
												{ left = "present", right = "present" }
											)
										)
									end
								)
							)
						end
					)
				)
			end))
		end))
	end))
	return task
end

function M.load_async(path, on_done, opts)
	return load_payload_async(path, on_done, opts, false)
end

function M.load_base_async(path, on_done, opts)
	return load_payload_async(path, on_done, opts, true)
end

function M.validate_editable_base_async(path, identity, callback, opts)
	if identity.untracked then
		local task = Task.new(callback)
		task:add(entry.classify_async(path, function(kind, err)
			local valid, why = entry.editable(kind, err)
			if not valid then
				return task:finish(false, why)
			end
			if util.relpath(identity.root, path) ~= identity.relpath then
				return task:finish(false, "Repository entry changed")
			end
			task:add(M.is_versioned_async(path, function(versioned, version_err)
				task:finish(
					not versioned and not version_err,
					version_err or (versioned and "Repository entry is now tracked" or nil)
				)
			end, opts))
		end))
		return task
	end
	return M.load_base_async(path, function(result, err)
		local valid = result ~= nil and vim.deep_equal(result.base_identity, identity)
		callback(valid, err or (not valid and "Hunk base changed; retry the action" or nil))
	end, opts)
end

function M.revert_file(path)
	local root, err = wc.get_root(path)
	if not root then
		return nil, err
	end
	local relpath, path_err = util.relpath(root, path)
	if not relpath then
		return nil, path_err
	end
	return util.system({ "svn", "revert", "--", util.svn_wc_target(relpath) }, { cwd = root })
end

function M.revert_file_async(path, on_done, opts)
	opts = opts or {}
	local task = Task.new(on_done)
	task:add(M.probe_async(path, function(info, err)
		if not task:is_active() then
			return
		end
		if not info then
			return task:finish(nil, err or "Not an SVN working copy")
		end
		local relpath, path_err = util.relpath(info.root, path)
		if not relpath then
			return task:finish(nil, path_err)
		end
		task:add(process.start({ "svn", "info", "--", util.svn_wc_target(relpath) }, {
			cwd = info.root,
			timeout = opts.timeout_ms or ASYNC_TIMEOUT_MS,
		}, function(_, tracked_err, raw)
			if not task:is_active() then
				return
			end
			if tracked_err then
				if wc.is_unversioned_error(tracked_err, raw) then
					return task:finish(nil, "File is untracked; nothing to revert")
				end
				return task:finish(nil, tracked_err)
			end
			local current, current_err = util.relpath(info.root, path)
			if current ~= relpath or util.canonical_path(info.root) ~= info.root then
				return task:finish(nil, current_err or "Repository entry changed before discard; retry the action")
			end
			local start = opts.start or util.system_start
			task:add(start({ "svn", "revert", "--", util.svn_wc_target(relpath) }, {
				cwd = info.root,
				timeout = opts.timeout_ms or ASYNC_TIMEOUT_MS,
				preserve_on_shutdown = true,
				scope = "mutation",
			}, function(result, revert_err)
				if not result then
					return task:finish(nil, revert_err)
				end
				task:finish(result)
			end))
		end))
	end, opts))
	return task
end

function M.parse_status(raw, root)
	local items = {}
	local codes = {
		modified = "M",
		added = "A",
		deleted = "D",
		replaced = "R",
		conflicted = "C",
		unversioned = "?",
		missing = "!",
		obstructed = "~",
		incomplete = "!",
	}
	for _, item in ipairs(svn_xml.parse_status(raw)) do
		local code = codes[item.wc_item]
		if item.wc_item ~= "external" and item.wc_item ~= "ignored" then
			if item.tree_conflicted or item.wc_props == "conflicted" then
				code = "C"
			elseif not code and item.wc_props == "modified" then
				code = "M"
			end
			if code then
				local path = item.path
				items[#items + 1] = {
					status = code,
					label = status_label(code),
					path = path,
					absolute_path = root and util.normalize_literal_path(root .. "/" .. path) or path,
				}
			end
		end
	end
	return items
end

function M.changed_files(root)
	if not executable.available("svn") then
		return nil, "svn executable not found"
	end

	local lines, err = util.system({ "svn", "status", "--xml" }, { cwd = root })
	if not lines then
		return nil, err
	end
	return M.parse_status(lines.stdout, root)
end

function M.changed_files_async(path, on_done, opts)
	opts = opts or {}
	local task = require("lazyvcs.backends.comparison").task(on_done)
	task:add(M.probe_async(path, function(info, err, extra)
		if not task:is_active() then
			return
		end
		if not info then
			return task:finish(nil, err or "Not an SVN working copy", extra)
		end
		task:add(process.bytes({ "svn", "status", "--xml" }, {
			cwd = info.root,
			timeout = opts.timeout_ms or ASYNC_TIMEOUT_MS,
		}, function(lines, status_err)
			if not lines then
				return task:finish(nil, status_err)
			end
			require("lazyvcs.backends.svn_untracked").expand(
				task,
				{ root = info.root, vcs = "svn" },
				svn_xml.parse_status(lines),
				function(paths, expand_err)
					if not paths then
						return task:finish(nil, expand_err)
					end
					local items = vim.tbl_filter(function(item)
						return item.status ~= "?"
					end, M.parse_status(lines, info.root))
					for _, relpath in ipairs(paths) do
						items[#items + 1] = {
							status = "?",
							label = status_label("?"),
							path = relpath,
							absolute_path = util.normalize_literal_path(info.root .. "/" .. relpath),
						}
					end
					task:finish(items)
				end
			)
		end))
	end, opts))
	return task
end

M.resolve_diff_target = diff.resolve_diff_target
M.load_diff_target_async = diff.load_diff_target_async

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
	local root, err = wc.get_root(path)
	if not root then
		return nil, err or "Not an SVN working copy"
	end
	local relpath, path_err = util.relpath(root, path)
	if not relpath then
		return nil, path_err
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
	if executable.missing(task, "svn") then
		return task
	end
	local stat, stat_err, stat_code = vim.uv.fs_stat(path)
	if not stat then
		vim.schedule(util.safe_callback(function()
			task:finish(nil, (stat_code ~= "ENOENT" and stat_code ~= "ENOTDIR") and stat_err or nil)
		end))
		return task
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
				task:add(M.blame_lines_async(path, function(...)
					task:finish(...)
				end, captured))
			end,
			{ label = "Blame" }
		)
		return task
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
											local bytes = opts.contents or current and util.join_lines(current.lines)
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
	return task
end

function M.parse_blame_entries(lines)
	local out = {}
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
			backend = M.name,
			uncommitted = uncommitted or nil,
		}
	end
	return out
end

function M.parse_blame_metadata(lines, uncommitted_text)
	local out = {}
	for _, entry in ipairs(M.parse_blame_entries(lines)) do
		if entry.uncommitted then
			out[#out + 1] = uncommitted_text or "Uncommitted line"
		else
			out[#out + 1] = string.format("%6s %15s %s", entry.revision, entry.author, entry.date)
		end
	end
	return out
end

function M.line_revision(path, line_number)
	local lines, err = M.blame_lines(path)
	if not lines then
		return nil, err
	end
	local line = lines[line_number]
	if not line then
		return nil, "No blame information for this line"
	end
	local entry = M.parse_blame_entries({ line })[1]
	if not entry or entry.uncommitted then
		return nil, "No committed SVN revision for this line"
	end
	return entry.revision
end

function M.line_revision_async(path, line_number, on_done, opts)
	opts = opts or {}
	local task = Task.new(on_done)
	task:add(M.blame_lines_async(path, function(lines, err, extra)
		if not lines then
			return task:finish(nil, err, extra)
		end
		local entry = M.parse_blame_entries({ lines[line_number] })[1]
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

function M.revision_log(path, revision)
	local root, err = wc.get_root(path)
	if not root then
		return nil, err or "Not an SVN working copy"
	end
	local relpath, path_err = util.relpath(root, path)
	if not relpath then
		return nil, path_err
	end
	local lines, log_err = util.system_lines(
		{ "svn", "log", "-r", tostring(revision), "--", util.svn_wc_target(relpath) },
		{ cwd = root }
	)
	if not lines then
		return nil, log_err
	end
	return lines
end

function M.revision_log_async(path, revision, on_done, opts)
	opts = opts or {}
	local task = Task.new(on_done)
	task:add(M.probe_async(path, function(info, err, extra)
		if not task:is_active() then
			return
		end
		if not info then
			return task:finish(nil, err or "Not an SVN working copy", extra)
		end
		local relpath, path_err = util.relpath(info.root, path)
		if not relpath then
			return task:finish(nil, path_err)
		end
		task:add(process.lines({ "svn", "log", "-r", tostring(revision), "--", util.svn_wc_target(relpath) }, {
			cwd = info.root,
			timeout = opts.timeout_ms or ASYNC_TIMEOUT_MS,
		}, function(lines, log_err)
			if not lines then
				return task:finish(nil, log_err)
			end
			task:finish(lines)
		end))
	end, opts))
	return task
end

return M
