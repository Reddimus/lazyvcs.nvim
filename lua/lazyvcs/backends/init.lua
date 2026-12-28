-- Dispatch Git/SVN operations here so callers support both backends.
local util = require("lazyvcs.util")
local Task = require("lazyvcs.backends.task")
local executable = require("lazyvcs.backends.executable")
local selectors = require("lazyvcs.process_options")

local M = {}

-- Probe order; it also breaks ties between equally deep roots.
local names = { "git", "svn" }

local function backend_module(name)
	return require("lazyvcs.backends." .. name)
end

-- Look for SVN before launching `svn info` on Git files. If Git itself
-- is unavailable, check for .git directories and worktree pointer files
-- before allowing an enclosing SVN working copy to handle a write.
local markers = { git = { ".git" }, svn = { ".svn", "_svn" } }

local function ancestors(path, visit)
	while path do
		local found = visit(path)
		if found then
			return found
		end
		local parent = vim.fs.dirname(path)
		path = parent ~= path and parent or nil
	end
	return false
end

-- Let the command decide if a read fails. Only a missing path or a
-- non-directory rules out a marker at that location.
local function inconclusive(err)
	local code = err and err:match("^[^: ]+")
	return code and code ~= "ENOENT" and code ~= "ENOTDIR"
end

-- With no SVN command, an empty leftover directory must not block Git.
-- Keep both modern and pre-1.7 working copies, including unreadable ones.
local function svn_metadata(dir, read, task)
	if task then
		local available = read(function(_, cb)
			executable.check_async(task, "svn", function(present)
				cb(nil, present)
			end)
		end, "svn")
		if available then
			return true
		end
	elseif executable.available("svn") then
		return true
	end
	for _, file in ipairs({ "wc.db", "entries", "format" }) do
		local stat, err = read(vim.uv.fs_stat, dir .. "/" .. file)
		if stat or inconclusive(err) then
			return true
		end
	end
	return false
end

local function find_admin(path, name, read, task)
	return ancestors(path, function(current)
		for _, admin in ipairs(markers[name]) do
			local entry = current .. "/" .. admin
			local stat, err = read(vim.uv.fs_stat, entry)
			if inconclusive(err) then
				return true
			elseif stat and (name == "git" or (stat.type == "directory" and svn_metadata(entry, read, task))) then
				return current
			end
		end
	end)
end

-- A parent .git may redirect into the SVN checkout via core.worktree.
-- Only use its directory as the root when we can exclude that case.
local function implicit_git_root(real, admin, read, task)
	if not real or type(admin) ~= "string" or executable.cached("git") ~= false then
		return admin ~= false
	end
	local svn = find_admin(real, "svn", read, task)
	if
		type(svn) ~= "string"
		or svn == admin
		or not util.relative_literal_path(admin, svn, vim.fn.has("win32") == 1)
	then
		return true
	end
	local parent = vim.fs.dirname(admin)
	if parent and parent ~= admin and find_admin(parent, "git", read, task) then
		return true
	end
	return require("lazyvcs.backends.git_index").default_worktree(admin, read, task) and admin or true
end

local function selectors_match(shared)
	if not shared or vim.deep_equal(shared.git_selectors, selectors.git_selectors()) then
		return true
	end
	shared.drifted = true
	return false
end

local function git_work_tree(real, admin, read, task, shared)
	if not selectors_match(shared) then
		return true
	end
	local env = shared and shared.git_selectors or vim.env
	local git_dir, tree = env.GIT_DIR, env.GIT_WORK_TREE
	if admin == true or not git_dir or git_dir == "" or not tree or tree == "" then
		return implicit_git_root(real, admin, read, task)
	end
	local absolute = util.absolute_literal_path(tree)
	if not absolute or not real then
		return true
	end
	local root, err = read(vim.uv.fs_realpath, absolute)
	if inconclusive(err) or not selectors_match(shared) then
		return true
	end
	root = root or absolute
	local windows = vim.fn.has("win32") == 1
	-- Child processes drop the selectors outside the tree and inside
	-- nested repositories. A .git at or above the tree does not override it.
	if not util.relative_literal_path(root, real, windows) then
		return implicit_git_root(real, admin, read, task)
	end
	if admin and not util.relative_literal_path(admin, root, windows) then
		return true
	end
	return root
end

local function inside_admin(dir, name, read, task, shared)
	local admin = find_admin(dir, name, read, task)
	if admin == true then
		return true
	end
	-- A new directory has no real path yet; resolve its nearest existing parent.
	local real, existing, err
	ancestors(dir, function(current)
		existing = current
		real, err = read(vim.uv.fs_realpath, current)
		return real ~= nil or inconclusive(err)
	end)
	real = real and util.normalize_literal_path(real)
	if inconclusive(err) then
		return true
	end
	-- The visible and physical ancestors of a symlink can belong to
	-- different working copies. Only the latter can prove containment.
	if real and real ~= existing then
		admin = find_admin(real, name, read, task)
	end
	if name == "git" then
		return git_work_tree(real, admin, read, task, shared)
	end
	return admin
end

local function read_sync(method, path)
	return method(path)
end

local function inside_admin_async(dir, name, task, done, shared)
	util.walk_async(task, function(read)
		return inside_admin(dir, name, read, task, shared)
	end, done)
end

-- A missing command cannot disprove a cached SVN owner, but removal of the
-- administrative directory can. Otherwise skip the walk on a known miss.
local function needs_svn_scan(name, hit, require_complete)
	return name == "svn"
		and (require_complete or (hit and hit.backend and hit.backend.name == name) or executable.cached(name) ~= false)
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

local function cache_key(path)
	return util.dir_of(util.absolute_literal_path(path) or path)
end

local function cache_evict(key)
	probe_cache[key], checked_at[key] = nil, nil
	local slot = probe_slot[key]
	if slot then
		probe_order[slot] = false
		probe_slot[key] = nil
	end
end

local function cache_put(key, value)
	if not probe_cache[key] then
		probe_cursor = probe_cursor % 512 + 1
		local previous = probe_order[probe_cursor]
		if previous then
			probe_cache[previous], checked_at[previous] = nil, nil
			if probe_slot[previous] == probe_cursor then
				probe_slot[previous] = nil
			end
		end
		probe_order[probe_cursor] = key
		probe_slot[key] = probe_cursor
	end
	probe_cache[key] = value
end

-- Bound both negative results and provisional results for readers.
local NEGATIVE_TTL_MS = 5000

local function cache_get(key, opts)
	local hit = probe_cache[key]
	if opts and opts.require_complete and (in_flight[key] or (hit and hit.problem)) then
		return nil
	end
	if not hit or (hit.backend and not hit.problem) then
		return hit
	end
	if hit.backend and opts and opts.display_only then
		return hit
	end
	if not hit.at then
		return nil
	end
	-- Another directory may have found the command missing several seconds
	-- earlier. Never extend that miss by starting a fresh directory timeout.
	local expired = vim.uv.now() - hit.at >= NEGATIVE_TTL_MS
	for name in pairs(hit.missing) do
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
		cache_evict(key)
		invalidate_lookup(key)
		return
	end
	probe_cache = {}
	checked_at = {}
	probe_order, probe_slot, probe_cursor = {}, {}, 0
	for key in pairs(in_flight) do
		invalidate_lookup(key)
	end
end

local function repository_failure(err, path, missing_only)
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
local function add_probe_error(errors, err, key)
	err = err and tostring(err) or ""
	if err ~= "" and not repository_failure(err, key, true) and not err:match("executable not found$") then
		if not vim.tbl_contains(errors, err) then
			errors[#errors + 1] = err
		end
	end
end

local function absence_error(path, errors)
	local generic = "No Git or SVN working copy found for " .. path
	return #errors == 0 and generic or generic .. ": " .. table.concat(errors, "; ")
end

-- A known outer root cannot win. Git wins ties. A true marker means
-- discovery could not rule out a deeper root.
local function check_owner(best, errors, missing, admin)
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
	end
end

-- Apply the same tie-break, error handling and previous-owner fallback
-- regardless of how the probes ran or in which order they completed.
local function choose_owner(key, previous, results, missing, admin)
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
		check_owner(best, errors, missing, admin)
		if results.git.problem then
			best.problem, best.at, best.missing = results.git.problem, vim.uv.now(), missing
		end
	end
	if previous and previous.backend and (not best or (best.problem and #best.root <= #previous.root)) then
		local name = previous.backend.name
		local result = results[name]
		if not result.root and admin[name] ~= false and not repository_failure(result.err, key, true) then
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
	if opts.require_complete and not opts.force_resolve then
		-- A synchronous revert must make its own fresh decision. An older
		-- asynchronous read can finish, but cannot replace that decision.
		reset_hints()
		invalidate_lookup(key)
	end
	local hit = cache_get(key, opts)
	if hit and not opts.require_complete then
		return hit.backend, hit.root, hit.err
	end
	local previous = probe_cache[key]
	-- Retry the missing tool without repeating a successful blocking Git
	-- probe every five seconds on a Git-only system.
	if
		not opts.require_complete
		and previous
		and previous.backend
		and previous.backend.name == "git"
		and previous.missing
		and previous.missing.svn
		and executable.cached("git")
		and not executable.available("svn", true)
	then
		-- Checking PATH says nothing about the Git root. Leave it expired
		-- so the next asynchronous read can discover a new nested index.
		return previous.backend, previous.root
	end

	local results, missing, admin = {}, {}, {}
	for _, name in ipairs(names) do
		local backend, info, probe_err, extra
		if
			name == "svn"
			and results.git.root
			and not opts.require_complete
			and not (previous and previous.backend and previous.backend.name == name)
			and not executable.available(name, true)
		then
			missing.svn = true
		elseif needs_svn_scan(name, previous, opts.require_complete) then
			admin.svn = inside_admin(key, name, read_sync)
			if admin.svn then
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
	end
	local had_git = previous and previous.backend and previous.backend.name == "git"
	if
		(results.svn.root or had_git)
		and not results.git.root
		and not repository_failure(results.git.err, key, true)
	then
		admin.git = inside_admin(key, "git", read_sync)
	end
	local best, errors = choose_owner(key, previous, results, missing, admin)
	if not best then
		local err = absence_error(path, errors)
		cache_put(key, { err = err, at = vim.uv.now(), missing = missing })
		return nil, nil, err
	end
	cache_put(key, best)
	return resolution(best, nil, opts.require_complete)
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
local function start_lookup(key, previous)
	local shared = { listeners = {}, owner = Task.new(), git_selectors = selectors.git_selectors() }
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
				if in_flight[key] == shared and not shared.started then
					probe_directory(key, key, shared, {})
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
	local shared = in_flight[key]
	if not shared or opts.force_resolve or shared.drifted or not selectors_match(shared) then
		shared = start_lookup(key, shared)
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
	local pending = #names
	local results, missing, admin = {}, {}, {}
	-- A reader may expire before the shared probes. Use the usual ownership
	-- rules and let its follow-up reads reuse the provisional result.
	shared.partial = function()
		local current = in_flight[key] == shared and not shared.drifted and selectors_match(shared)
		local snapshot = {
			git = results.git or { err = "Git root discovery timed out" },
			svn = results.svn or { err = "SVN root discovery timed out" },
		}
		local misses = vim.deepcopy(missing)
		local best, errors = choose_owner(key, current and probe_cache[key], snapshot, misses, admin)
		local failure = not best and absence_error(path, errors) or nil
		if current then
			if best then
				cache_put(key, best)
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
		pending = pending - 1
		if pending > 0 then
			return
		end
		local current = in_flight[key] == shared
		local stale = not current or shared.drifted or not selectors_match(shared)
		local best, errors = choose_owner(key, not stale and probe_cache[key], results, missing, admin)
		local failure = not best and absence_error(path, errors) or nil
		if current then
			in_flight[key] = nil
		end
		if not stale then
			checked_at[key] = vim.uv.now()
			cache_put(key, best or { err = failure, at = vim.uv.now(), missing = missing })
		end
		shared.owner:finish()
		for subscription, waiting in pairs(shared.listeners) do
			-- The previous callback may have invalidated or replaced this result.
			if subscription.write and best and (in_flight[key] or probe_cache[key] ~= best) then
				stale = true
			end
			local ok, callback_err =
				pcall(waiting.finish, waiting, resolution(best, failure, subscription.write, stale))
			if not ok then
				util.notify("Repository resolution callback failed: " .. tostring(callback_err), vim.log.levels.ERROR)
			end
		end
		shared.listeners = {}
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
					return inside_admin_async(key, name, probe, function(found)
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
		if needs_svn_scan(name, probe_cache[key], require_complete) then
			inside_admin_async(key, name, probe, function(found)
				admin.svn = found
				if not found then
					return probe:finish(nil, "not a working copy")
				end
				start_probe()
			end)
		elseif probe:is_active() then
			-- A reader can skip the scan on a known command miss. A writer
			-- joining that reader needs the metadata, but can share Git.
			if name == "svn" then
				shared.check_svn = function()
					shared.check_svn, missing.svn, results.svn = nil, nil, nil
					pending = pending + 1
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
		if checked_at[key] and now - checked_at[key] < 5000 then
			return
		end
		if hit or in_flight[key] then
			checked_at[key] = now
		end
		M.resolve_async(path, function() end, { revalidate = true })
	end),
})

return M
