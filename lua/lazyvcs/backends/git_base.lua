-- Index snapshots that Git hunks are edited against: the exact stage-0 entry,
-- its checkout encoding, and the OURS stage of a merge conflict.
local util = require("lazyvcs.util")
local process = require("lazyvcs.backends.process")
local entry = require("lazyvcs.backends.entry")
local Task = require("lazyvcs.backends.task")
local executable = require("lazyvcs.backends.executable")
local M = {}

local ASYNC_TIMEOUT_MS = executable.TIMEOUT_MS

-- A nested Git directory can select the same worktree as its parent.
-- Keep every read for a confirmed hunk on the index that will be written.
function M.read_options(root, opts)
	return { cwd = root, timeout = opts.timeout_ms or ASYNC_TIMEOUT_MS, git_selection = opts.git_selection }
end

function M.index_entry(bytes, relpath)
	local found
	for record in (bytes or ""):gmatch("([^%z]+)%z") do
		local mode, oid, stage, path = record:match("^(%d+) (%x+) (%d+)\t(.*)$")
		if not mode or path ~= relpath or stage ~= "0" or found then
			return nil, "Unmerged index; open this file from the sidebar's Merge Changes section"
		end
		if mode ~= "100644" and mode ~= "100755" then
			return nil, "Editable hunks require a regular index entry; symlink bases are unsupported"
		end
		found = { mode = mode, oid = oid }
	end
	return found
end

function M.editable_sync(root, relpath, path)
	local valid, err = entry.editable(entry.classify(path))
	if not valid then
		return nil, err
	end
	local result, load_err = util.system(
		{ "git", "ls-files", "--stage", "-z", "--", relpath },
		{ cwd = root, text = false }
	)
	if not result then
		return nil, load_err
	end
	local item, parse_err = M.index_entry(result.stdout, relpath)
	if not item and not parse_err then
		local ignored = util.system_result({ "git", "check-ignore", "-q", "--", "./" .. relpath }, { cwd = root })
		if ignored.code == 0 then
			return nil, "File is ignored by Git"
		end
		if ignored.code ~= 1 then
			return nil, util.system_error(ignored)
		end
	end
	return item or (not parse_err and { untracked = true } or nil), parse_err
end

-- Only built-in ident expansion is safe for background checkout-form reads.
local function index_encoding(records)
	local attributes = require("lazyvcs.backends.git_attributes")
	local attrs = attributes.parse(records) or {}
	local attribute = attributes.encoding(attrs)
	local filter = attrs.filter
	local active_filter = filter and filter ~= "unspecified" and filter ~= "unset" and filter or nil
	local checkout = attrs.ident == "set" and (filter == "unspecified" or filter == "unset")
	return {
		encoding = not checkout and attribute and "utf-8" or nil,
		attribute = attribute,
		checkout = checkout,
		filter = active_filter,
	}
end

function M.index_command(relpath, oid, encoding)
	if encoding.checkout then
		return { "git", "cat-file", "--filters", "--path=" .. relpath, oid }
	end
	return { "git", "show", oid }
end

local function attribute_args(relpath)
	return { "git", "check-attr", "-z", "working-tree-encoding", "ident", "filter", "--", relpath }
end

function M.encoding_sync(root, relpath)
	local result, err = util.system(attribute_args(relpath), { cwd = root, text = false })
	if not result then
		return nil, err
	end
	return index_encoding(result.stdout)
end

-- check-attr needs only the path, so it can run beside the index read. The
-- returned function hands the encoding, or nil and an error, to the callback
-- that waits for it.
function M.attributes_async(task, root, relpath, opts)
	local result, waiting
	task:add(process.bytes(attribute_args(relpath), M.read_options(root, opts), function(records, err)
		-- Parse now, usually while the index read still streams.
		result = { encoding = records and index_encoding(records), err = err }
		if waiting then
			waiting(result.encoding, result.err)
		end
	end))
	return function(callback)
		if result then
			return callback(result.encoding, result.err)
		end
		waiting = callback
	end
end

---@param payload table
---@param blob boolean? base_bytes are exactly the blob whose oid the identity holds
---@return table
function M.finalize_payload(payload, blob)
	payload.presence = payload.presence
		or {
			left = payload.base_identity.untracked and "absent" or "present",
			right = "present",
		}
	-- The oid already names a blob's bytes; hash only bytes Git filtered on checkout.
	if not blob then
		payload.base_identity.content = vim.fn.sha256(vim.base64.encode(payload.base_bytes))
	end
	payload.base_identity.base_encoding = payload.base_encoding
	return payload
end

-- `attributes` comes from M.attributes_async when the caller started it early.
function M.finish_index_payload(task, root, relpath, payload, opts, oid, attributes)
	attributes = attributes or M.attributes_async(task, root, relpath, opts)
	local function finish()
		attributes(function(encoding, err)
			if not task:is_active() then
				return
			end
			if not encoding then
				return task:finish(nil, err)
			end
			payload.base_encoding = encoding.encoding
			payload.base_identity.working_tree_encoding = encoding.attribute
			payload.base_identity.filter = encoding.filter
			if not encoding.checkout then
				return task:finish(M.finalize_payload(payload, true))
			end
			task:add(
				process.bytes(
					M.index_command(relpath, oid or payload.base_identity.oid, encoding),
					M.read_options(root, opts),
					function(bytes, filter_err)
						if bytes == nil then
							return task:finish(nil, filter_err)
						end
						payload.base_bytes = bytes
						task:finish(M.finalize_payload(payload))
					end
				)
			)
		end)
	end
	if payload.base_bytes ~= "" then
		return finish()
	end
	-- Status can hide ITA entries. Inspect the index without trusting worktree flags.
	task:add(require("lazyvcs.backends.git_index").intent_to_add_async(root, relpath, process.start, function(intent)
		if not task:is_active() then
			return
		end
		payload.presence = {
			left = intent == nil and "unknown" or intent and "absent" or "present",
			right = "present",
			intent_to_add = intent == true or nil,
		}
		finish()
	end, opts))
end

function M.conflict_base_async(path, root, relpath, callback, opts)
	opts = opts or {}
	local task = Task.new(callback)
	task:add(entry.classify_async(path, function(kind, err)
		local valid, why = entry.editable(kind, err)
		if not valid then
			return task:finish(nil, why)
		end
		if util.relpath(root, path) ~= relpath then
			return task:finish(nil, "Repository entry changed")
		end
		task:add(
			process.bytes(
				{ "git", "ls-files", "--stage", "-z", "--", relpath },
				M.read_options(root, opts),
				function(records, load_err)
					if not records then
						return task:finish(nil, load_err)
					end
					local ours, has_conflict, has_stage0
					for record in records:gmatch("([^%z]+)%z") do
						local mode, oid, stage, name = record:match("^(%d+) (%x+) (%d+)\t(.*)$")
						if name ~= relpath or (mode ~= "100644" and mode ~= "100755") then
							return task:finish(nil, "Unsupported conflict index entry")
						end
						has_stage0 = has_stage0 or stage == "0"
						has_conflict = has_conflict or stage == "1" or stage == "2" or stage == "3"
						if stage == "2" then
							ours = oid
						end
					end
					if has_stage0 or not has_conflict then
						return task:finish(nil, "Conflict is resolved; reopen this file from Changes")
					end
					local identity = { root = root, relpath = relpath, index_stages = records }
					if not ours then
						return task:finish(M.finalize_payload({
							base_bytes = "",
							base_identity = identity,
							presence = { left = "absent", right = "present" },
						}))
					end
					local attributes
					task:add(
						process.bytes({ "git", "show", ours }, M.read_options(root, opts), function(bytes, show_err)
							if bytes == nil then
								return task:finish(nil, show_err)
							end
							M.finish_index_payload(
								task,
								root,
								relpath,
								{ base_bytes = bytes, base_identity = identity },
								opts,
								ours,
								attributes
							)
						end)
					)
					attributes = M.attributes_async(task, root, relpath, opts)
				end
			)
		)
	end))
	return task
end

return M
