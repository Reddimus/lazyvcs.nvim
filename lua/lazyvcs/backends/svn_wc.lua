-- Working-copy lookups shared by the SVN backend modules: root discovery,
-- errors that mean "not versioned", and entries that have no pristine BASE.
local util = require("lazyvcs.util")
local process = require("lazyvcs.backends.process")
local Task = require("lazyvcs.backends.task")
local svn_xml = require("lazyvcs.backends.xml")
local executable = require("lazyvcs.backends.executable")
local M = {}

local ASYNC_TIMEOUT_MS = executable.TIMEOUT_MS
local ROOT_INFO_LIMIT = 2 * 1024 * 1024
local ROOT_INFO_ARGS = { "svn", "info", "--xml", "--", "." }

function M.resolve_timeout(value)
	if value == 0 then
		return nil
	end
	return value or ASYNC_TIMEOUT_MS
end

function M.is_unversioned_error(err, raw)
	if raw and raw.code ~= 1 then
		return false
	end
	err = tostring(err or "")
	return err:match("not under version control") ~= nil
		or err:match("was not found") ~= nil
		or err:match("E200009") ~= nil
		or err:match("W155010") ~= nil
end

local function xml_root(bytes)
	if #bytes > ROOT_INFO_LIMIT then
		return nil, "SVN root XML exceeded the output limit"
	end
	local root, err = svn_xml.wcroot_abspath(bytes)
	if not root then
		return nil, err
	end
	if root:sub(1, 1) ~= "/" and not (vim.fn.has("win32") == 1 and root:match("^%a:/")) then
		return nil, "SVN returned a non-absolute working-copy root"
	end
	return util.canonical_path(root)
end

local function root_result(cwd)
	local buffers, lengths, seen, invalid = { {}, {} }, { 0, 0 }, {}, false
	local function capture(index)
		return function(err, bytes)
			invalid = invalid or err ~= nil
			if bytes then
				seen[index] = true
				local room = ROOT_INFO_LIMIT - lengths[index]
				invalid = invalid or #bytes > room
				if room > 0 then
					buffers[index][#buffers[index] + 1] = bytes:sub(1, room)
					lengths[index] = lengths[index] + math.min(#bytes, room)
				end
			end
		end
	end
	local result = util.system_result(ROOT_INFO_ARGS, {
		cwd = cwd,
		text = false,
		stdout = capture(1),
		stderr = capture(2),
	})
	result.stdout = seen[1] and table.concat(buffers[1]) or (result.stdout or "")
	result.stderr = seen[2] and table.concat(buffers[2]) or (result.stderr or "")
	if invalid or #result.stdout > ROOT_INFO_LIMIT or #result.stderr > ROOT_INFO_LIMIT then
		return nil, "SVN root XML was incomplete or exceeded the output limit", result
	end
	if result.code ~= 0 or (result.signal or 0) ~= 0 then
		return nil, util.system_error(result), result
	end
	return result
end

function M.get_root(path)
	if not executable.available("svn") then
		return nil, "svn executable not found"
	end
	local cwd, cwd_err = util.existing_directory(path)
	if not cwd then
		return nil, cwd_err
	end
	while cwd do
		local result, err, raw = root_result(cwd)
		if result then
			return xml_root(result.stdout)
		end
		local parent = vim.fs.dirname(cwd)
		if not M.is_unversioned_error(err, raw) or parent == cwd then
			return nil, err
		end
		cwd = parent
	end
end

function M.discover_root_async(path, opts, callback)
	local task = Task.new(callback)
	local timeout_ms = M.resolve_timeout(opts.timeout_ms)
	local deadline = timeout_ms and (vim.uv.now() + timeout_ms) or nil
	local function probe(dir, dir_err)
		if not task:is_active() then
			return
		end
		if not dir then
			return task:finish(nil, dir_err)
		end
		local remaining = deadline and (deadline - vim.uv.now()) or nil
		if remaining and remaining <= 0 then
			return task:finish(nil, "SVN root discovery timed out")
		end
		local function completed(root, err, raw)
			if root then
				return task:finish(root)
			end
			local parent = vim.fs.dirname(dir)
			if parent and parent ~= dir and M.is_unversioned_error(err, raw) then
				return probe(parent)
			end
			task:finish(nil, err, raw)
		end
		local command_opts = {
			cwd = dir,
			timeout = remaining or 0,
			probe = true,
			output_limit_bytes = 2 * ROOT_INFO_LIMIT,
		}
		if opts.root then
			command_opts.root = opts.root
			task:add(process.root(ROOT_INFO_ARGS, command_opts, completed))
		else
			task:add(process.bytes(ROOT_INFO_ARGS, command_opts, function(bytes, err, raw)
				if not bytes then
					return completed(nil, err, raw)
				end
				local root, decode_err = xml_root(bytes)
				completed(root, decode_err, raw)
			end))
		end
	end
	if opts.root then
		vim.schedule(util.safe_callback(function()
			probe(opts.root)
		end))
	else
		task:add(util.existing_directory_async(path, probe))
	end
	return task
end

function M.no_pristine(info)
	return info and (info.schedule == "replace" or info.schedule == "add") and not info.copy_from_url
end

function M.is_added_base_error(err)
	return type(err) == "string" and (err:match("no committed revision") or err:match("no pristine version"))
end

return M
