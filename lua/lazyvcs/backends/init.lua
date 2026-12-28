-- Dispatch Git/SVN operations here so callers support both backends.
local util = require("lazyvcs.util")
local Task = require("lazyvcs.backends.task")
local executable = require("lazyvcs.backends.executable")
local selectors = require("lazyvcs.process_options")
local admin_scan = require("lazyvcs.backends.admin")
local ownership = require("lazyvcs.backends.ownership")
local repository_failure = ownership.repository_failure
local add_probe_error = ownership.add_probe_error
local absence_error = ownership.absence_error
local selectors_match = admin_scan.selectors_match

local M = {}

-- Probe order; it also breaks ties between equally deep roots.
local names = { "git", "svn" }

local function backend_module(name)
	return require("lazyvcs.backends." .. name)
end

-- A missing command cannot disprove a cached SVN owner, but removal of the
-- administrative directory can. Otherwise skip the walk on a known miss.
local function needs_svn_scan(name, hit, require_complete)
	return name == "svn"
		and (
			require_complete
			or (hit and hit.backend and hit.backend.name == name)
			or (hit and hit.problem and not hit.git_only)
			or executable.cached(name) ~= false
		)
end

local function probe_backend(name, missing)
	if not executable.available(name) then
		missing[name] = true
		return nil
	end
	return backend_module(name)
end

-- Resolving a backend costs one process per backend (`git rev-parse`, `svn info`).
-- That used to run on every call, including per-keystroke sign refreshes. Cache
-- the answer per absolute directory; revalidation detects changed ownership.
local probe_cache = {}
local probe_order, probe_slot, probe_cursor = {}, {}, 0
local in_flight = {}
local checked_at = {}
local global_epoch, dir_epoch = 0, {}

local function has_cache(key)
	return probe_cache[key] ~= nil
end

local function key_epoch(key)
	return global_epoch + (dir_epoch[key] or 0)
end

local function cache_key(path)
	return util.dir_of(util.absolute_literal_path(path) or path)
end

local function cache_evict(key)
	probe_cache[key], checked_at[key] = nil, nil
	ownership.evict(key)
	local slot = probe_slot[key]
	if slot then
		probe_order[slot] = false
		probe_slot[key] = nil
	end
end

local function cache_put(key, value, env, seq_for, observed)
	value.git_selectors = env or selectors.git_selectors()
	if seq_for then
		value.seq_for = { git = seq_for.git, svn = seq_for.svn }
		value.observed = observed and { git = observed.git or false, svn = observed.svn or false } or {}
	end
	if not probe_cache[key] then
		probe_cursor = probe_cursor % 512 + 1
		local previous = probe_order[probe_cursor]
		if previous then
			probe_cache[previous], checked_at[previous] = nil, nil
			ownership.evict(previous)
			if probe_slot[previous] == probe_cursor then
				probe_slot[previous] = nil
			end
		end
		probe_order[probe_cursor] = key
		probe_slot[key] = probe_cursor
	end
	probe_cache[key] = value
end

local function cached_previous(key, env)
	local hit = probe_cache[key]
	return hit and vim.deep_equal(hit.git_selectors, env) and hit or nil
end

-- Bound both negative results and provisional results for readers.
local NEGATIVE_TTL_MS = 5000

local function git_only_display(hit, opts)
	return opts
		and opts.display_only
		and executable.same_env(hit.git_only)
		and executable.cached("git") ~= false
		and executable.cached("svn", true) ~= true
end

local function cached_contradicted(key, hit, env)
	return hit ~= nil
		and hit.seq_for ~= nil
		and ownership.contradicted(key, hit.seq_for, hit.backend and hit or nil, env, hit.observed)
end

local function cache_get(key, opts)
	local hit = probe_cache[key]
	if opts and opts.require_complete and (in_flight[key] or (hit and hit.problem)) then
		return nil
	end
	local env = selectors.git_selectors()
	if not hit or not vim.deep_equal(hit.git_selectors, env) then
		return nil
	end
	if cached_contradicted(key, hit, env) then
		return nil
	end
	if hit.backend and (not hit.problem or git_only_display(hit, opts)) then
		return hit
	end
	if not hit.at then
		return nil
	end
	-- Another directory may have found the command missing several seconds
	-- earlier. Never extend that miss by starting a fresh directory timeout.
	local expired = vim.uv.now() - hit.at >= NEGATIVE_TTL_MS
		or (hit.git_only ~= nil and (not executable.same_env(hit.git_only) or executable.cached("git") == false))
	for name in pairs(hit.missing or {}) do
		if executable.cached(name, true) ~= false then
			expired = true
		end
	end
	if not expired then
		return hit
	end
	-- Retain the previous owner as a fallback for inconclusive revalidation.
	if hit.backend then
		hit.at, checked_at[key] = nil, nil
	else
		cache_evict(key)
	end
end

local function reset_hints()
	util.invalidate_git_entries()
	executable.invalidate()
end

local invalidate_lookup

function M.invalidate(path)
	reset_hints()
	if path then
		local key = cache_key(path)
		dir_epoch[key] = (dir_epoch[key] or 0) + 1
		ownership.clear(key)
		cache_evict(key)
		invalidate_lookup(key)
		return
	end
	global_epoch = global_epoch + 1
	probe_cache = {}
	checked_at = {}
	ownership.clear()
	probe_order, probe_slot, probe_cursor = {}, {}, 0
	for key in pairs(in_flight) do
		invalidate_lookup(key)
	end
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
local function choose_owner(key, previous, results, missing, admin, svn_skip_env)
	local best, errors = nil, {}
	for _, name in ipairs(names) do
		local result = results[name]
		if result.root then
			if not best or #result.root > #best.root then
				best = { backend = backend_module(name), root = result.root }
			end
		else
			add_probe_error(errors, result.err, key)
		end
	end
	if best then
		check_owner(best, errors, missing, admin, svn_skip_env)
		if results.git.problem then
			best.problem, best.at, best.missing, best.git_only = results.git.problem, vim.uv.now(), missing, nil
		end
	end
	if previous and previous.backend and (not best or (best.problem and #best.root <= #previous.root)) then
		local name = previous.backend.name
		local result = results[name]
		local marker = admin[name]
		if
			not result.root
			and marker ~= false
			and (type(marker) ~= "string" or util.relative_literal_path(previous.root, marker, vim.fn.has("win32") == 1) == ".")
			and not repository_failure(result.err, key, true)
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
local function resolution(best, failure, require_complete, stale)
	if require_complete and stale then
		return nil, nil, "Repository discovery changed; retry the operation"
	end
	if best and require_complete and best.problem then
		return nil, nil, "Could not verify repository ownership: " .. best.problem
	end
	return best and best.backend, best and best.root, failure
end

--- Resolve the backend owning `path`.
--- The deepest root wins, so a Git checkout nested inside an SVN working copy
--- (or vice versa) resolves to the inner one.
---@return lazyvcs.Backend|nil backend, string|nil root, string|nil err
function M.resolve(path, opts)
	opts = opts or {}
	if opts.force_resolve then
		M.invalidate(path)
	end
	-- dir_of, not dirname: callers also pass directories (buffer_ops falls back to
	-- the cwd for non-file buffers), and dirname would probe the PARENT of a
	-- working copy, so a repo root resolved to "no working copy found".
	local key = cache_key(path)
	local env = selectors.git_selectors()
	if opts.require_complete and not opts.force_resolve then
		-- A synchronous revert must make its own fresh decision. An older
		-- asynchronous read can finish, but cannot replace that decision.
		dir_epoch[key] = (dir_epoch[key] or 0) + 1
		reset_hints()
		invalidate_lookup(key)
	end
	local hit = cache_get(key, opts)
	if hit and not opts.require_complete then
		return hit.backend, hit.root, hit.err
	end
	local previous = cached_previous(key, env)
	-- Retry the missing tool without repeating a successful blocking Git
	-- probe every five seconds on a Git-only system.
	if
		not opts.require_complete
		and previous
		and previous.backend
		and previous.backend.name == "git"
		and not cached_contradicted(key, previous, env)
		and executable.same_env(previous.git_only)
		and previous.missing
		and previous.missing.svn
		and executable.cached("git")
		and not executable.available("svn", true)
	then
		-- Checking PATH says nothing about the Git root. Leave it expired
		-- so the next asynchronous read can discover a new nested index.
		return previous.backend, previous.root
	end

	local release = ownership.acquire(key, has_cache)
	local ok, r1, r2, r3 = pcall(function()
		local epoch = key_epoch(key)
		local seq = ownership.next_seq()
		local seq_for = { git = seq, svn = seq }
		local results, missing, admin, observed, svn_skip_env = {}, {}, {}, {}, nil
		local function record_sync(name)
			if epoch == key_epoch(key) and vim.deep_equal(selectors.git_selectors(), env) then
				local done = ownership.record(key, name, seq_for[name], env, results, missing, admin)
				if done then
					observed[name] = done
				end
			end
		end
		for _, name in ipairs(names) do
			local backend, info, probe_err, extra
			if
				name == "svn"
				and results.git.root
				and not opts.require_complete
				and not (previous and previous.backend and previous.backend.name == name)
				and not (previous and previous.problem and not previous.git_only)
				and not executable.available(name, true)
			then
				missing.svn = true
				svn_skip_env = executable.env_key()
			elseif needs_svn_scan(name, previous, opts.require_complete) then
				admin.svn = admin_scan.inside_admin_sync(key, name)
				if admin.svn then
					record_sync(name)
					backend = probe_backend(name, missing)
				end
			else
				backend = probe_backend(name, missing)
			end
			if backend then
				info, probe_err, extra = backend.probe(key)
			end
			results[name] = {
				root = info and info.root,
				err = probe_err,
				problem = (info and info.problem) or (extra and extra.problem),
			}
			if
				name == "svn"
				or results.git.root
				or results.git.problem ~= nil
				or (repository_failure(results.git.err, key, true) and not missing.git)
			then
				record_sync(name)
			end
		end
		local had_git = previous and previous.backend and previous.backend.name == "git"
		if
			(results.svn.root or had_git)
			and not results.git.root
			and not repository_failure(results.git.err, key, true)
		then
			admin.git = admin_scan.inside_admin_sync(key, "git")
		end
		if not observed.git then
			record_sync("git")
		end
		local best, errors = choose_owner(key, previous, results, missing, admin, svn_skip_env)
		local stale = epoch ~= key_epoch(key) or not vim.deep_equal(selectors.git_selectors(), env)
		if not stale and ownership.contradicted(key, seq_for, best, env, observed) then
			stale = true
		end
		if not best then
			local err = absence_error(path, errors)
			if not stale then
				cache_put(key, { err = err, at = vim.uv.now(), missing = missing }, env, seq_for, observed)
			end
			return resolution(nil, err, opts.require_complete, stale)
		end
		if not stale then
			cache_put(key, best, env, seq_for, observed)
		end
		return resolution(best, nil, opts.require_complete, stale)
	end)
	release()
	if not ok then
		error(r1, 0)
	end
	return r1, r2, r3
end

---Return only a still-valid cached resolution. This never spawns a process.
function M.resolve_cached(path, opts)
	local hit = cache_get(cache_key(path), opts)
	if hit and hit.problem and not hit.retained and not (opts and opts.display_only) then
		return nil, nil, hit.problem
	end
	if hit then
		return hit.backend, hit.root, hit.err
	end
	return nil
end

local timeout_error = "Repository discovery timed out"

-- Each confirmation needs a lookup started after its prompt. Move pending
-- writers to that lookup, keeping their original deadlines and cancellation
-- handles. Readers can still use the earlier result.
local function start_lookup(key, previous, isolated)
	local release = ownership.acquire(key, has_cache)
	local owner = Task.new()
	owner:on_cancel(release)
	local seq = ownership.next_seq()
	local shared = {
		listeners = {},
		owner = owner,
		release = release,
		git_selectors = selectors.git_selectors(),
		isolated = isolated == true,
		epoch = key_epoch(key),
		seq_for = { git = seq, svn = seq },
	}
	if isolated then
		return shared
	end
	in_flight[key] = shared
	if previous then
		for listener, task in pairs(previous.listeners) do
			if listener.recheck and vim.deep_equal(previous.git_selectors, shared.git_selectors) then
				previous.listeners[listener] = nil
				listener.shared = shared
				shared.listeners[listener] = task
				shared.has_writers = true
			end
		end
		if next(previous.listeners) == nil then
			previous.owner:kill()
		end
	end
	return shared
end

local probe_directory

-- A refresh makes an old result unsuitable for writes. Move those callers
-- immediately and let a following lookup start their new check. If no one
-- follows, run it on the next tick with the writers' own deadlines.
invalidate_lookup = function(key)
	local previous = in_flight[key]
	if not previous then
		return
	end
	for listener in pairs(previous.listeners) do
		if listener.recheck and selectors_match(previous) then
			local shared = start_lookup(key, previous)
			vim.schedule(util.safe_callback(function()
				if not shared.owner:is_active() or shared.started then
					return
				end
				if in_flight[key] == shared and selectors_match(shared) then
					probe_directory(key, key, shared, {})
					return
				end
				if in_flight[key] == shared then
					in_flight[key] = nil
				end
				shared.owner:finish()
				shared.release()
				local listeners = shared.listeners
				shared.listeners = {}
				for subscription, waiting in pairs(listeners) do
					local ok, callback_err =
						pcall(waiting.finish, waiting, resolution(nil, nil, subscription.write, true))
					if not ok then
						util.notify(
							"Repository resolution callback failed: " .. tostring(callback_err),
							vim.log.levels.ERROR
						)
					end
				end
			end))
			return
		end
	end
	in_flight[key] = nil
end

---Asynchronously resolve the backend owning `path`.
---The callback receives `(backend, root, err)`.
function M.resolve_async(path, on_done, opts)
	opts = opts or {}
	local key = cache_key(path)
	if opts.force_resolve then
		-- Git refreshes its selectors asynchronously. Other commands can
		-- use the last snapshot while the new one is pending.
		executable.invalidate()
		if not opts.require_complete then
			cache_evict(key)
		end
	end
	local partial, timeout_reason
	local task = Task.new(on_done and function(backend, root, err)
		if partial then
			return on_done(partial.backend, partial.root)
		end
		-- Task deadlines pass their error as the second argument.
		if backend then
			return on_done(backend, root, err)
		end
		return on_done(nil, nil, timeout_reason or err or root)
	end)
	local hit = cache_get(key, opts)
	-- A new working copy can appear between a read, a Discard prompt
	-- and its confirmation. Always verify before authorizing a write.
	if hit and not opts.revalidate and not opts.require_complete then
		return task:finish_later(hit.backend, hit.root, hit.err)
	end

	-- A late joiner may have a longer deadline or none at all. Time each
	-- listener once, even when a refresh moves it to another lookup.
	local timeout = opts.timeout_ms or executable.TIMEOUT_MS
	if timeout > 0 then
		task:set_deadline(math.min(math.ceil(timeout), 2147483646), timeout_error)
		if not task:is_active() then
			return task
		end
	end
	local shared = not opts.require_original_lookup and in_flight[key] or nil
	if not shared or opts.force_resolve or shared.drifted or not selectors_match(shared) then
		shared = start_lookup(key, shared, opts.require_original_lookup == true)
	end
	local listener = {
		write = opts.require_complete == true,
		recheck = opts.require_complete and not opts.require_original_lookup,
		shared = shared,
	}
	shared.listeners[listener] = task
	task:on_cancel(function(_, signal, reason)
		local current = listener.shared
		current.listeners[listener] = nil
		if task.done and reason == "deadline" and current.partial then
			partial, timeout_reason = current.partial()
			if listener.write then
				partial = nil
			end
		end
		if next(current.listeners) == nil then
			if in_flight[key] == current then
				in_flight[key] = nil
			end
			current.owner:kill(signal, reason)
		end
	end)
	if shared.started then
		if opts.require_complete and shared.check_svn then
			shared.check_svn()
		end
		return task
	end
	probe_directory(key, path, shared, opts)
	return task
end

probe_directory = function(key, path, shared, opts)
	shared.started = true
	local seq = ownership.next_seq()
	shared.seq_for = { git = seq, svn = seq }
	local pending = #names
	local results, missing, admin, observed, svn_skip_env = {}, {}, {}, {}, nil
	local function record_backend(name)
		if not shared.drifted and selectors_match(shared) and shared.epoch == key_epoch(key) then
			local done =
				ownership.record(key, name, shared.seq_for[name], shared.git_selectors, results, missing, admin)
			if done then
				observed[name] = done
			end
		end
	end
	-- A reader may expire before the shared probes. Use the usual ownership
	-- rules and let its follow-up reads reuse the provisional result.
	shared.partial = function()
		local valid_env = not shared.drifted and selectors_match(shared)
		local current = in_flight[key] == shared and valid_env
		local snapshot = {
			git = results.git or { err = "Git root discovery timed out" },
			svn = results.svn or { err = "SVN root discovery timed out" },
		}
		local misses = vim.deepcopy(missing)
		local best, errors =
			choose_owner(key, current and cached_previous(key, shared.git_selectors), snapshot, misses, admin)
		local failure = not best and absence_error(path, errors) or nil
		local superseded = valid_env
			and shared.epoch == key_epoch(key)
			and ownership.contradicted(key, shared.seq_for, best, shared.git_selectors, observed)
		if current and not superseded then
			if best then
				best.git_only = nil
				cache_put(key, best, shared.git_selectors, shared.seq_for, observed)
			elseif not next(shared.listeners) then
				-- Never cache a timed-out lookup as absence; only clear any
				-- stale entry that choose_owner already definitively rejected.
				cache_evict(key)
			end
		end
		return best, best and best.problem or failure
	end
	local function completed(name, info, err, extra)
		if not shared.owner:is_active() then
			return
		end
		if not info and type(err) == "string" and err:match("executable not found$") then
			missing[name] = true
		end
		results[name] = {
			root = info and info.root,
			err = err,
			problem = (info and info.problem) or (extra and extra.problem),
		}
		record_backend(name)
		pending = pending - 1
		if pending > 0 then
			return
		end
		local current = shared.isolated and shared.epoch == key_epoch(key) or in_flight[key] == shared
		local valid_env = not shared.drifted and selectors_match(shared)
		local stale = not current or not valid_env
		local best, errors = choose_owner(
			key,
			not stale and cached_previous(key, shared.git_selectors),
			results,
			missing,
			admin,
			svn_skip_env
		)
		if
			valid_env
			and shared.epoch == key_epoch(key)
			and ownership.contradicted(key, shared.seq_for, best, shared.git_selectors, observed)
		then
			stale = true
		end
		local failure = not best and absence_error(path, errors) or nil
		if not shared.isolated and current then
			in_flight[key] = nil
		end
		if not stale and not shared.isolated then
			checked_at[key] = vim.uv.now()
			cache_put(
				key,
				best or { err = failure, at = vim.uv.now(), missing = missing },
				shared.git_selectors,
				shared.seq_for,
				observed
			)
		elseif not stale and shared.isolated then
			local cached = cached_previous(key, shared.git_selectors)
			if cached and (cached.backend ~= (best and best.backend) or cached.root ~= (best and best.root)) then
				cache_evict(key)
			end
		end
		shared.owner:finish()
		shared.release()
		local listeners = shared.listeners
		shared.listeners = {}
		for subscription, waiting in pairs(listeners) do
			-- The previous callback may have invalidated or replaced this result.
			if subscription.write and best and not shared.isolated and (in_flight[key] or probe_cache[key] ~= best) then
				stale = true
			end
			local ok, callback_err =
				pcall(waiting.finish, waiting, resolution(best, failure, subscription.write, stale))
			if not ok then
				util.notify("Repository resolution callback failed: " .. tostring(callback_err), vim.log.levels.ERROR)
			end
		end
	end
	local probe_opts = vim.tbl_extend("force", opts, { git_selectors = shared.git_selectors })
	probe_opts.root = nil
	-- The last listener to leave stops both probes, including their commands.
	probe_opts.timeout_ms = 0
	local function start_backend(name, require_complete)
		local probe = shared.owner:add(Task.new(function(info, err, extra)
			completed(name, info, err, extra)
		end))
		local function probed(info, err, extra)
			if not selectors_match(shared) or err == "Git environment changed during repository discovery" then
				shared.drifted = true
			end
			if name == "git" and not info and not repository_failure(err, key, true) and probe:is_active() then
				if shared.drifted then
					admin.git = true
				else
					return admin_scan.inside_admin_async(key, name, probe, function(found)
						admin.git = found or not selectors_match(shared) or shared.drifted == true
						probe:finish(nil, err, extra)
					end, shared)
				end
			end
			probe:finish(info, err, extra)
		end
		local function start_probe()
			local ok, err = pcall(
				executable.check_async,
				probe,
				name,
				probe:guard(function(present, check_err)
					if not present then
						if present == false then
							missing[name] = true
						end
						return probed(nil, check_err or (name .. " executable not found"))
					end
					local started, call_err = pcall(function()
						probe:add(backend_module(name).probe_async(key, probed, probe_opts))
					end)
					if not started then
						probe:finish_later(nil, call_err)
					end
				end)
			)
			if not ok then
				probe:finish_later(nil, err)
			end
		end
		if needs_svn_scan(name, cached_previous(key, shared.git_selectors), require_complete) then
			admin_scan.inside_admin_async(key, name, probe, function(found)
				admin.svn = found
				if not found then
					return probe:finish(nil, "not a working copy")
				end
				record_backend(name)
				start_probe()
			end)
		elseif probe:is_active() then
			-- A reader can skip the scan on a known command miss. A writer
			-- joining that reader needs the metadata, but can share Git.
			if name == "svn" then
				svn_skip_env = executable.env_key()
				shared.check_svn = function()
					shared.check_svn, missing.svn, results.svn, observed.svn, svn_skip_env = nil, nil, nil, nil, nil
					shared.seq_for.svn = ownership.next_seq()
					if probe:is_active() then
						shared.owner:remove(probe)
						probe:kill()
					else
						pending = pending + 1
					end
					start_backend(name, true)
				end
			end
			start_probe()
		end
	end
	for _, name in ipairs(names) do
		start_backend(name, opts.require_complete or shared.has_writers)
	end
end

local function resolve_for_write(path, on_done, opts)
	return M.resolve_async(path, on_done, vim.tbl_extend("force", opts or {}, { require_complete = true }))
end

local function read_async(method, path, on_done, opts, arguments)
	opts = opts or {}
	local task = Task.new(on_done)
	local resolve = method == "is_versioned_async" and resolve_for_write or M.resolve_async
	local function attempt(retry)
		local resolve_opts = vim.tbl_extend("force", opts, { force_resolve = retry or opts.force_resolve })
		resolve_opts.root = nil
		task:add(resolve(path, function(backend, root, err)
			if not backend then
				return task:finish(nil, err, { code = "repository_unavailable" })
			end
			local args = { path }
			vim.list_extend(args, arguments or {})
			args[#args + 1] = function(result, load_err, extra)
				if not result and ((extra and extra.code == "stale_root") or repository_failure(load_err, path)) then
					M.invalidate(path)
					if not retry then
						return attempt(true)
					end
				end
				if result and (method == "changed_files_async" or method == "is_versioned_async") then
					extra = {
						root = root,
						vcs = backend.name,
						git_dir = extra and extra.git_dir,
						git_metadata = extra and extra.git_metadata,
						git_explicit = extra and extra.git_explicit,
						git_entry = extra and extra.git_entry,
						relpath = extra and extra.relpath,
					}
				end
				task:finish(result, load_err, extra)
			end
			args[#args + 1] = vim.tbl_extend("force", opts, { root = root })
			task:add(backend[method](unpack(args)))
		end, resolve_opts))
	end
	attempt(false)
	return task
end

local function dispatch_async(method)
	return function(path, on_done, opts)
		return read_async(method, path, on_done, opts)
	end
end

M.load_async = dispatch_async("load_async")

-- Thin dispatchers. Each mirrors the identically named backend function.
local function dispatch(fn_name)
	return function(path, ...)
		local backend, _, err = M.resolve(path, { require_complete = fn_name == "revert_file" })
		if not backend then
			return nil, err
		end
		local fn = backend[fn_name]
		if not fn then
			return nil, string.format("%s does not support %s", backend.name, fn_name)
		end
		local result, load_err, extra = fn(path, ...)
		if fn_name ~= "revert_file" and not result and repository_failure(load_err, path) then
			M.invalidate(path)
			local fresh, _, resolve_err = M.resolve(path)
			if not fresh then
				return nil, resolve_err
			end
			return fresh[fn_name](path, ...)
		end
		return result, load_err, extra
	end
end

M.load_base = dispatch("load_base")
M.blame_lines = dispatch("blame_lines")
M.revert_file = dispatch("revert_file")
M.line_revision = dispatch("line_revision")
M.revision_log = dispatch("revision_log")

--- Async variants report failure through `on_done(nil, err)` rather than returning.
M.load_base_async = dispatch_async("load_base_async")
M.blame_lines_async = dispatch_async("blame_lines_async")
M.changed_files_async = dispatch_async("changed_files_async")
M.is_versioned_async = dispatch_async("is_versioned_async")

---@param path string
---@param base_identity table?
---@param callback fun(valid: boolean, err: string?)
---@param opts? table
---@return table task
function M.validate_editable_base_async(path, base_identity, callback, opts)
	local task = Task.new(callback)
	if not base_identity then
		return task:finish_later(true)
	end
	task:add(resolve_for_write(path, function(backend, root, err)
		if not backend then
			return task:finish(false, err)
		end
		-- An untracked file can be unversioned in both repositories.
		-- Only the owner of the original base can validate the edit.
		if base_identity.root ~= root or (base_identity.vcs and base_identity.vcs ~= backend.name) then
			return task:finish(false, "Hunk base changed; retry the action")
		end
		if not backend.validate_editable_base_async then
			return task:finish(false, "Backend cannot validate editable hunks")
		end
		task:add(backend.validate_editable_base_async(path, base_identity, function(valid, why)
			task:finish(valid, why)
		end, vim.tbl_extend("force", opts or {}, { root = root })))
	end, vim.tbl_extend("force", opts or {}, { force_resolve = true })))
	return task
end

function M.line_revision_async(path, line_number, on_done, opts)
	return read_async("line_revision_async", path, on_done, opts, { line_number })
end

function M.revision_log_async(path, revision, on_done, opts)
	return read_async("revision_log_async", path, on_done, opts, { revision })
end

function M.revert_file_async(path, on_done, opts)
	opts = opts or {}
	local confirmed = opts.confirmed_repo
	local git_environment = selectors.git_selectors()
	local lookup = vim.tbl_extend("force", opts, { force_resolve = true, require_original_lookup = not confirmed })
	local task = Task.new(on_done)
	task:add(resolve_for_write(path, function(backend, root, err)
		if not task:is_active() then
			return
		end
		if not backend then
			return task:finish(nil, err)
		end
		if confirmed and (confirmed.vcs ~= backend.name or confirmed.root ~= root) then
			return task:finish(nil, "Repository changed since confirmation; nothing was restored")
		end
		if not vim.deep_equal(git_environment, selectors.git_selectors()) then
			return task:finish(nil, "Git environment changed during Discard; nothing was restored")
		end
		task:add(backend.revert_file_async(path, function(result, revert_err)
			task:finish(result, revert_err)
		end, vim.tbl_extend("force", opts, { root = root, git_environment = git_environment })))
	end, lookup))
	return task
end

local function normalize_target(target)
	if target and target.extra then
		return vim.tbl_extend("keep", vim.deepcopy(target.extra), { path = target.path, name = target.name })
	end
	return vim.deepcopy(target or {})
end

---Resolve a source-control file item into a typed, backend-specific comparison.
function M.resolve_diff_target(target)
	target = normalize_target(target)
	local backend = (target.vcs == "git" or target.vcs == "svn") and backend_module(target.vcs)
		or (target.path and M.resolve(target.path))
	if not backend then
		return nil, "Diff target requires a Git or SVN backend"
	end
	return backend.resolve_diff_target(target)
end

---Load all immutable sides of a typed comparison. Worktree sides remain paths so
---the caller can attach the user's live buffer.
function M.load_diff_target_async(target, on_done, opts)
	opts = opts or {}
	target = normalize_target(target)
	local task = Task.new(on_done)
	local function load(backend)
		local comparison, err
		if target.left and target.right then
			comparison = target
		else
			comparison, err = backend.resolve_diff_target(target)
		end
		if not comparison then
			return task:finish(nil, err)
		end
		task:add(backend.load_diff_target_async(comparison, function(result, load_err)
			task:finish(result, load_err)
		end, opts))
	end
	if target.vcs == "git" or target.vcs == "svn" then
		load(backend_module(target.vcs))
	elseif target.path then
		task:add(M.resolve_async(target.path, function(backend, root, err)
			if not task:is_active() then
				return
			end
			if not backend then
				return task:finish(nil, err)
			end
			target.root, target.repo_root, target.vcs = target.root or root, target.repo_root or root, backend.name
			load(backend)
		end, opts))
	else
		task:finish_later(nil, "Diff target requires vcs or path")
	end
	return task
end

---Collect raw diff sections through the shared cancellable process layer.
function M.patch_repository_async(repo, path, opts, on_done)
	return require("lazyvcs.backends.patch").collect(repo, path, opts, on_done)
end

vim.api.nvim_create_augroup("lazyvcs_backends", { clear = true })

vim.api.nvim_create_autocmd({ "BufEnter", "BufWritePost" }, {
	group = "lazyvcs_backends",
	callback = util.safe_callback(function(args)
		local path = util.is_real_file_buffer(args.buf) and util.buf_path(args.buf)
		if not path then
			return
		end
		local key = cache_key(path)
		local now = vim.uv.now()
		local hit = cache_get(key)
		local active_flight = in_flight[key] and vim.deep_equal(in_flight[key].git_selectors, selectors.git_selectors())
		if (hit or active_flight) and checked_at[key] and now - checked_at[key] < 5000 then
			return
		end
		if hit or active_flight then
			checked_at[key] = now
		end
		M.resolve_async(path, function() end, { revalidate = true })
	end),
})

return M
