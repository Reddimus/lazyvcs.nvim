-- Per-backend ownership observations for concurrent repository discovery.
-- Keeps older lookups from overwriting or authorizing writes against a newer
-- discovery result without conflating skipped or timed-out backends with real
-- repository changes.
local util = require("lazyvcs.util")

local M = {}

local NAMES = { "git", "svn" }
local MAX_SELECTORS = 16

local lookup_seq = 0
local dir_owner = {}
local active_lookups = {}

local function same_path(a, b)
	return type(a) == "string"
		and type(b) == "string"
		and util.relative_literal_path(a, b, vim.fn.has("win32") == 1) == "."
end

local function is_complete(item)
	return item.root ~= nil or item.absent == true or item.failed == true
end

local function same_partial(a, b)
	return not is_complete(a) and not is_complete(b) and (a.marker == b.marker or same_path(a.marker, b.marker))
end

local function compact_list(list)
	if not list or #list <= 1 then
		return list
	end
	local kept = {}
	for i = #list, 1, -1 do
		local item = list[i]
		local duplicate = false
		if not is_complete(item) then
			for _, newer in ipairs(kept) do
				if same_partial(item, newer) then
					duplicate = true
					break
				end
			end
		end
		if not duplicate then
			kept[#kept + 1] = item
		end
	end
	if #kept == #list then
		return list
	end
	local ordered = {}
	for i = #kept, 1, -1 do
		ordered[#ordered + 1] = kept[i]
	end
	return ordered
end

local function trim_bucket(key)
	local bucket = dir_owner[key]
	if not bucket then
		return
	end
	for _, entry in ipairs(bucket) do
		for _, name in ipairs(NAMES) do
			entry[name] = compact_list(entry[name])
		end
	end
	if #bucket <= MAX_SELECTORS then
		return
	end
	table.sort(bucket, function(a, b)
		return a.seq < b.seq
	end)
	while #bucket > MAX_SELECTORS do
		table.remove(bucket, 1)
	end
end

local function competes(other, marker_or_root, root)
	if marker_or_root == true then
		return true
	end
	if type(marker_or_root) ~= "string" then
		return false
	end
	local relative = util.relative_literal_path(marker_or_root, root, vim.fn.has("win32") == 1)
	return not (relative and (relative ~= "." or other == "svn"))
end

function M.repository_failure(err, path, missing_only)
	-- Error messages quote repository paths; words within those paths are not
	-- cancellation, timeout or output-limit diagnostics.
	err = tostring(err or "")
	if path then
		err = err:gsub(vim.pesc(path), "")
	end
	err = err:gsub("(['\"]).-%1", ""):lower()
	if
		err:find("cancel")
		or err:find("timed out")
		or err:find("timeout")
		or err:find("truncat")
		or err:find("output limit")
	then
		return false
	end
	-- A broken worktree pointer names a specific Git directory. Discovery
	-- failed there, so an enclosing SVN checkout cannot authorize a write.
	if missing_only and err:find("not a git repository:", 1, true) then
		return false
	end
	return err:find("not a git repository", 1, true)
		or err:find("not a working copy", 1, true)
		or err:find("e155007", 1, true)
		or (not missing_only and err:find("cannot change to", 1, true))
end

-- Absence is the normal answer outside a working copy. Keep only errors that explain
-- why a probe failed, such as Git's dubious-ownership refusal.
function M.add_probe_error(errors, err, key)
	err = err and tostring(err) or ""
	if err ~= "" and not M.repository_failure(err, key, true) and not err:match("executable not found$") then
		if not vim.tbl_contains(errors, err) then
			errors[#errors + 1] = err
		end
	end
end

function M.absence_error(path, errors)
	local generic = "No Git or SVN working copy found for " .. path
	return #errors == 0 and generic or generic .. ": " .. table.concat(errors, "; ")
end

local function extract_obs(name, key, results, missing, admin)
	local res = results and results[name] or nil
	local marker = admin and admin[name]
	local miss = missing and missing[name] == true
	if res and res.root then
		return { root = res.root, problem = res.problem ~= nil }
	end
	if res ~= nil then
		if res.problem ~= nil then
			return { failed = true, problem = true, marker = marker ~= nil and marker or true }
		end
		if M.repository_failure(res.err, key, true) and not miss then
			return { absent = true }
		end
		if marker == false then
			return { absent = true }
		end
		if marker == nil and miss then
			return nil
		end
		return { failed = true, marker = marker ~= nil and marker or true }
	end
	if marker == false then
		return { absent = true }
	end
	if marker ~= nil then
		return { marker = marker }
	end
	return nil
end

local function contradicts_owner(item, root, needs_clean_owner, strict_only)
	if strict_only then
		if (item.problem and needs_clean_owner) or item.marker == true then
			return true
		end
		local path = item.root or (type(item.marker) == "string" and item.marker or nil)
		if path then
			local rel = util.relative_literal_path(root, path, vim.fn.has("win32") == 1)
			if rel and rel ~= "." then
				return true
			end
		end
		return false
	end
	if item.absent then
		return true
	end
	if item.root then
		return item.root ~= root or (item.problem and needs_clean_owner)
	end
	if item.failed and needs_clean_owner then
		return true
	end
	if item.marker == true then
		return true
	end
	return type(item.marker) == "string" and not same_path(root, item.marker)
end

local function contradicts_other(item, other, root, needs_clean_owner)
	if item.problem and needs_clean_owner then
		return true
	end
	if item.root and competes(other, item.root, root) then
		return true
	end
	return item.marker ~= nil and competes(other, item.marker, root)
end

local function is_contradicted(state, seq_for, best, observed)
	if not state then
		return false
	end
	observed = observed or {}
	if not best then
		for _, name in ipairs(NAMES) do
			local start_seq = seq_for[name]
			local was_observed = type(observed[name]) == "number"
			for _, item in ipairs(state[name] or {}) do
				if
					(item.start ~= start_seq or (not was_observed and is_complete(item)))
					and (not was_observed or item.done > start_seq)
					and (item.root or item.marker or item.problem)
				then
					return true
				end
			end
		end
		return false
	end
	local owner = best.backend.name
	local other = owner == "git" and "svn" or "git"
	local root = best.root
	local needs_clean_owner = not best.problem or best.git_only ~= nil
	local owner_start = seq_for[owner]
	local owner_done = observed[owner]
	local owner_observed = type(owner_done) == "number"
	for _, item in ipairs(state[owner] or {}) do
		if item.start ~= owner_start or (not owner_observed and is_complete(item)) then
			if not owner_observed or item.start > owner_start or item.done > owner_done then
				if contradicts_owner(item, root, needs_clean_owner, false) then
					return true
				end
			elseif item.done > owner_start then
				if contradicts_owner(item, root, needs_clean_owner, true) then
					return true
				end
			end
		end
	end
	local other_start = seq_for[other]
	local other_observed = type(observed[other]) == "number"
	for _, item in ipairs(state[other] or {}) do
		if
			(item.start ~= other_start or (not other_observed and is_complete(item)))
			and (not other_observed or item.done > other_start)
		then
			if contradicts_other(item, other, root, needs_clean_owner) then
				return true
			end
		end
	end
	return false
end

local function find_entry(key, env)
	local bucket = dir_owner[key]
	if not bucket then
		return nil
	end
	for _, entry in ipairs(bucket) do
		if vim.deep_equal(entry.git_selectors, env) then
			return entry
		end
	end
	return nil
end

local function create_entry(key, env)
	local bucket = dir_owner[key] or {}
	local entry = { seq = 0, git_selectors = env }
	bucket[#bucket + 1] = entry
	dir_owner[key] = bucket
	if not active_lookups[key] then
		trim_bucket(key)
	end
	return entry
end

function M.next_seq()
	lookup_seq = lookup_seq + 1
	return lookup_seq
end

function M.acquire(key, has_cache)
	active_lookups[key] = (active_lookups[key] or 0) + 1
	local released = false
	return function()
		if released then
			return
		end
		released = true
		local count = (active_lookups[key] or 0) - 1
		active_lookups[key] = count > 0 and count or nil
		if not active_lookups[key] then
			if has_cache(key) then
				trim_bucket(key)
			else
				dir_owner[key] = nil
			end
		end
	end
end

function M.evict(key)
	if not active_lookups[key] then
		dir_owner[key] = nil
	end
end

function M.clear(key)
	if key ~= nil then
		dir_owner[key] = nil
	else
		dir_owner = {}
	end
end

---Record an observation for a single backend as soon as it becomes available.
---Keeps overlapping observations lossless so completion order cannot erase a
---concurrent root, marker, or failure, and prunes strictly older entries once
---a complete observation supersedes them.
---@return integer|nil done
function M.record(key, name, start_seq, env, results, missing, admin)
	local obs = extract_obs(name, key, results, missing, admin)
	if not obs then
		return nil
	end
	obs.start = start_seq
	obs.done = M.next_seq()
	local entry = find_entry(key, env) or create_entry(key, env)
	local complete = is_complete(obs)
	local next_list = {}
	for _, item in ipairs(entry[name] or {}) do
		local superseded = complete and obs.start > item.done
		local duplicate_partial = not complete and obs.start > item.done and same_partial(item, obs)
		if item.start ~= obs.start and not superseded and not duplicate_partial then
			next_list[#next_list + 1] = item
		end
	end
	next_list[#next_list + 1] = obs
	entry[name] = next_list
	if obs.done > entry.seq then
		entry.seq = obs.done
	end
	return complete and obs.done or nil
end

---Check whether recorded observations contradict a lookup's chosen owner.
---@return boolean superseded
function M.contradicted(key, seq_for, best, env, observed)
	return is_contradicted(find_entry(key, env), seq_for, best, observed)
end

return M
