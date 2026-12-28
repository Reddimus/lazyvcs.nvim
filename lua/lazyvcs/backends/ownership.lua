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

local function extract_obs(name, key, results, missing, admin, seq, repo_failure)
	local res = results and results[name] or nil
	local marker = admin and admin[name]
	local miss = missing and missing[name] == true
	if res and res.root then
		return { seq = seq, root = res.root, problem = res.problem ~= nil }
	end
	if res ~= nil then
		if repo_failure(res.err, key, true) and not miss then
			return { seq = seq, absent = true }
		end
		if marker == false then
			return { seq = seq, absent = true }
		end
		if marker == nil and name == "svn" and miss then
			return nil
		end
		return { seq = seq, failed = true, marker = marker ~= nil and marker or (not miss and true or nil) }
	end
	if marker == false then
		return { seq = seq, absent = true }
	end
	if marker ~= nil then
		return { seq = seq, marker = marker }
	end
	return nil
end

local function is_contradicted(state, seq_for, best, obs)
	if not state then
		return false
	end
	if not best then
		for _, name in ipairs(NAMES) do
			local latest = state[name]
			if latest and (obs[name] == nil or latest.seq > seq_for[name]) and (latest.root or latest.marker) then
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
	if latest_owner and (obs[owner] == nil or latest_owner.seq > seq_for[owner]) then
		if latest_owner.absent then
			return true
		end
		if latest_owner.root then
			if latest_owner.root ~= root or (latest_owner.problem and needs_clean_owner) then
				return true
			end
		elseif latest_owner.failed then
			if needs_clean_owner then
				return true
			end
		elseif latest_owner.marker == true then
			return true
		elseif type(latest_owner.marker) == "string" then
			local rel = util.relative_literal_path(root, latest_owner.marker, vim.fn.has("win32") == 1)
			if rel and rel ~= "." then
				return true
			end
		end
	end
	local latest_other = state[other]
	if latest_other and (obs[other] == nil or latest_other.seq > seq_for[other]) then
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

---Compare a lookup's result against newer per-backend facts for `(key, env)`
---and record any facts newly observed by this lookup.
---@return boolean superseded
function M.reconcile(key, seq_for, best, env, results, missing, admin, repo_failure)
	local obs = {
		git = extract_obs("git", key, results, missing, admin, seq_for.git, repo_failure),
		svn = extract_obs("svn", key, results, missing, admin, seq_for.svn, repo_failure),
	}
	local existing = find_entry(key, env)
	local contradicted = is_contradicted(existing, seq_for, best, obs)
	if obs.git or obs.svn then
		local entry = existing or create_entry(key, env)
		for _, name in ipairs(NAMES) do
			local current = obs[name]
			if current and (not entry[name] or current.seq >= entry[name].seq) then
				entry[name] = current
				if current.seq > entry.seq then
					entry.seq = current.seq
				end
			end
		end
	end
	return contradicted
end

return M
