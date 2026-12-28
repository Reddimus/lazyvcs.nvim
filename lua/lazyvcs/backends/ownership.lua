-- Per-backend ownership observations for concurrent repository discovery.
-- Keeps overlapping observations lossless while lookups are active, evicts
-- contradicted cached entries when the last active lookup finishes, and frees
-- per-directory observation state once idle.
local util = require("lazyvcs.util")

local M = {}

local NAMES = { "git", "svn" }

local lookup_seq = 0
local dir_owner = {}
local active_lookups = {}

local function same_path(a, b)
	return type(a) == "string"
		and type(b) == "string"
		and util.relative_literal_path(a, b, vim.fn.has("win32") == 1) == "."
end

local function is_definitive(item)
	return (item.root ~= nil and not item.problem) or item.absent == true
end

local function is_complete(item)
	return item.root ~= nil or item.absent == true or item.failed == true
end

local function same_partial(a, b)
	return not is_complete(a) and not is_complete(b) and (a.marker == b.marker or same_path(a.marker, b.marker))
end

local function same_failure(a, b)
	if a.failed == true and b.failed == true then
		return a.problem == b.problem and (a.marker == b.marker or same_path(a.marker, b.marker))
	end
	return a.root ~= nil and a.problem == true and b.root == a.root and b.problem == true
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

-- A known outer root cannot win. Git wins ties. A true marker means
-- discovery could not rule out a deeper root.
local function check_owner(best, errors, missing, admin, svn_skip_env)
	local other = best.backend.name == "git" and "svn" or "git"
	local marker = admin[other]
	if marker == false then
		return
	end
	if type(marker) == "string" then
		local relative = util.relative_literal_path(marker, best.root, vim.fn.has("win32") == 1)
		if relative and (relative ~= "." or other == "svn") then
			return
		end
	end
	if #errors > 0 or missing[other] then
		best.problem = #errors > 0 and table.concat(errors, "; ") or other .. " executable not found"
		best.at, best.missing = vim.uv.now(), missing
		if other == "svn" and marker == nil and #errors == 0 and missing.svn and svn_skip_env then
			best.git_only = svn_skip_env
		end
	end
end

-- Apply the same tie-break, error handling and previous-owner fallback
-- regardless of how the probes ran or in which order they completed.
function M.choose_owner(key, previous, results, missing, admin, svn_skip_env)
	local best, errors = nil, {}
	for _, name in ipairs(NAMES) do
		local result = results[name]
		if result.root then
			if not best or #result.root > #best.root then
				best = { backend = require("lazyvcs.backends." .. name), root = result.root }
			end
		else
			M.add_probe_error(errors, result.err, key)
		end
	end
	if best then
		check_owner(best, errors, missing, admin, svn_skip_env)
		if results.git.problem then
			best.problem, best.at, best.missing, best.git_only = results.git.problem, vim.uv.now(), missing, nil
		end
	end
	if
		previous
		and previous.backend
		and (not best or (best.problem and not competes(best.backend.name, best.root, previous.root)))
	then
		local name = previous.backend.name
		local other = name == "git" and "svn" or "git"
		local result = results[name]
		local marker = admin[name]
		local other_result = results[other]
		local other_absent = other_result
			and not other_result.root
			and other_result.problem == nil
			and M.repository_failure(other_result.err, key, true)
			and not missing[other]
		local other_marker = not other_absent and admin[other] or nil
		if
			not result.root
			and marker ~= false
			and (type(marker) ~= "string" or same_path(previous.root, marker))
			and not (type(other_marker) == "string" and competes(other, other_marker, previous.root))
			and not M.repository_failure(result.err, key, true)
		then
			return {
				backend = previous.backend,
				root = previous.root,
				retained = previous.retained or not previous.problem,
				at = vim.uv.now(),
				missing = missing,
				problem = #errors > 0 and table.concat(errors, "; ") or name .. " executable not found",
			}
		end
	end
	return best, errors
end

-- A refresh can supersede a shared lookup while its listeners wait.
function M.resolution(best, failure, require_complete, stale)
	if require_complete and stale then
		return nil, nil, "Repository discovery changed; retry the operation"
	end
	if best and require_complete and best.problem then
		return nil, nil, "Could not verify repository ownership: " .. best.problem
	end
	return best and best.backend, best and best.root, failure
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

local function is_contradicted(state, seq_for, best, observed, ignore_start)
	if not state then
		return false
	end
	observed = observed or {}
	if not best then
		for _, name in ipairs(NAMES) do
			local start_seq = seq_for[name]
			local obs = observed[name]
			local recorded = obs ~= nil and obs ~= false
			local definitive = type(obs) == "number"
			for _, item in ipairs(state[name] or {}) do
				local ignored = ignore_start
					and item.start == ignore_start[name]
					and not is_definitive(item)
					and item.root == nil
				if
					not ignored
					and (item.start ~= start_seq or (not recorded and is_complete(item)))
					and (not definitive or item.done > start_seq)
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
	local owner_obs = observed[owner]
	local owner_recorded = owner_obs ~= nil and owner_obs ~= false
	local owner_definitive = type(owner_obs) == "number"
	for _, item in ipairs(state[owner] or {}) do
		local ignored = ignore_start
			and item.start == ignore_start[owner]
			and not is_definitive(item)
			and item.root == nil
		local same_start_contradicts = not owner_recorded
			and (is_complete(item) or (type(item.marker) == "string" and not same_path(root, item.marker)))
		if not ignored and (item.start ~= owner_start or same_start_contradicts) then
			if not owner_definitive or item.start > owner_start or item.done > owner_obs then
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
	local other_obs = observed[other]
	local other_recorded = other_obs ~= nil and other_obs ~= false
	local other_definitive = type(other_obs) == "number"
	for _, item in ipairs(state[other] or {}) do
		local same_ignore = ignore_start and item.start == ignore_start[other]
		local ignored = same_ignore and not is_definitive(item) and item.root == nil
		local same_start_contradicts = not other_recorded
			and (is_complete(item) or (type(item.marker) == "string" and competes(other, item.marker, root)))
		if
			not ignored
			and (item.start ~= other_start or same_start_contradicts)
			and (not other_definitive or item.done > other_start)
		then
			if contradicts_other(item, other, root, needs_clean_owner and not same_ignore) then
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
	local entry = { git_selectors = env }
	bucket[#bucket + 1] = entry
	dir_owner[key] = bucket
	return entry
end

function M.next_seq()
	lookup_seq = lookup_seq + 1
	return lookup_seq
end

function M.acquire(key, on_idle)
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
			if on_idle then
				on_idle(key)
			end
			dir_owner[key] = nil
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
---a definitive observation supersedes them.
---@return integer|boolean|nil recorded
function M.record(key, name, start_seq, env, results, missing, admin)
	local obs = extract_obs(name, key, results, missing, admin)
	if not obs then
		return nil
	end
	obs.start = start_seq
	obs.done = M.next_seq()
	local entry = find_entry(key, env) or create_entry(key, env)
	local definitive = is_definitive(obs)
	local complete = is_complete(obs)
	local next_list = {}
	for _, item in ipairs(entry[name] or {}) do
		local superseded = definitive and obs.start > item.done
		local duplicate_partial = not complete and obs.start > item.done and same_partial(item, obs)
		local duplicate_failure = not definitive and complete and obs.start > item.done and same_failure(item, obs)
		if item.start ~= obs.start and not superseded and not duplicate_partial and not duplicate_failure then
			next_list[#next_list + 1] = item
		end
	end
	next_list[#next_list + 1] = obs
	entry[name] = next_list
	if definitive then
		return obs.done
	end
	return complete and true or nil
end

---Check whether recorded observations contradict a lookup's chosen owner.
---@return boolean superseded
function M.contradicted(key, seq_for, best, env, observed, ignore_start)
	return is_contradicted(find_entry(key, env), seq_for, best, observed, ignore_start)
end

return M
