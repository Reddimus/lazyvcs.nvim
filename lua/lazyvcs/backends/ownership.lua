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

local function trim_bucket(key)
	local bucket = dir_owner[key]
	if not bucket or #bucket <= MAX_SELECTORS then
		return
	end
	table.sort(bucket, function(a, b)
		return a.seq < b.seq
	end)
	while #bucket > MAX_SELECTORS do
		table.remove(bucket, 1)
	end
end

local function same_path(a, b)
	return type(a) == "string"
		and type(b) == "string"
		and util.relative_literal_path(a, b, vim.fn.has("win32") == 1) == "."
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

local function is_stricter(cur, prev)
	if prev.absent then
		return cur.root ~= nil or cur.marker ~= nil or cur.problem == true
	end
	if cur.problem and not prev.problem then
		return true
	end
	if cur.marker == true and prev.marker ~= true then
		return true
	end
	local cur_path = cur.root or (type(cur.marker) == "string" and cur.marker or nil)
	local prev_path = prev.root or (type(prev.marker) == "string" and prev.marker or nil)
	if cur_path and prev_path then
		local rel = util.relative_literal_path(prev_path, cur_path, vim.fn.has("win32") == 1)
		if rel and rel ~= "." then
			return true
		end
	end
	if cur.failed and not prev.failed and not prev.problem then
		return true
	end
	return false
end

local function merge_obs(prev, cur)
	if not prev or cur.start > prev.done or cur.start == prev.start then
		return cur
	end
	if cur.root and not cur.problem and not prev.root and not prev.failed and same_path(cur.root, prev.marker) then
		return { start = math.max(prev.start, cur.start), done = cur.done, root = cur.root, problem = false }
	end
	if prev.root and not prev.problem and not cur.root and not cur.failed and same_path(prev.root, cur.marker) then
		return { start = math.max(prev.start, cur.start), done = prev.done, root = prev.root, problem = false }
	end
	if is_stricter(cur, prev) then
		return cur
	end
	if is_stricter(prev, cur) then
		return prev
	end
	return cur.start > prev.start and cur or prev
end

local function is_newer(latest, was_observed, start_seq)
	if not latest then
		return false
	end
	if not was_observed then
		return true
	end
	return latest.start ~= start_seq and latest.done > start_seq
end

local function is_contradicted(state, seq_for, best, observed)
	if not state then
		return false
	end
	observed = observed or {}
	if not best then
		for _, name in ipairs(NAMES) do
			local latest = state[name]
			if is_newer(latest, observed[name], seq_for[name]) and (latest.root or latest.marker or latest.problem) then
				return true
			end
		end
		return false
	end
	local owner = best.backend.name
	local other = owner == "git" and "svn" or "git"
	local root = best.root
	local needs_clean_owner = not best.problem or best.git_only ~= nil
	local latest_owner = state[owner]
	if is_newer(latest_owner, observed[owner], seq_for[owner]) then
		if latest_owner.absent then
			return true
		end
		if latest_owner.root then
			if latest_owner.root ~= root or (latest_owner.problem and needs_clean_owner) then
				return true
			end
		else
			if latest_owner.failed and needs_clean_owner then
				return true
			end
			if latest_owner.marker == true then
				return true
			end
			if type(latest_owner.marker) == "string" and not same_path(root, latest_owner.marker) then
				return true
			end
		end
	end
	local latest_other = state[other]
	if is_newer(latest_other, observed[other], seq_for[other]) then
		if latest_other.problem and needs_clean_owner then
			return true
		end
		if latest_other.root and competes(other, latest_other.root, root) then
			return true
		end
		if latest_other.marker and competes(other, latest_other.marker, root) then
			return true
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
---@return boolean recorded
function M.record(key, name, start_seq, env, results, missing, admin)
	local obs = extract_obs(name, key, results, missing, admin)
	if not obs then
		return false
	end
	obs.start = start_seq
	obs.done = M.next_seq()
	local entry = find_entry(key, env) or create_entry(key, env)
	local merged = merge_obs(entry[name], obs)
	entry[name] = merged
	if merged.done > entry.seq then
		entry.seq = merged.done
	end
	return true
end

---Check whether recorded observations contradict a lookup's chosen owner.
---@return boolean superseded
function M.contradicted(key, seq_for, best, env, observed)
	return is_contradicted(find_entry(key, env), seq_for, best, observed)
end

return M
