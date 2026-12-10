local config = require("lazyvcs.config")
local util = require("lazyvcs.util")
local runtime = require("lazyvcs.process_runtime")

local M = {}

local DEFAULT_OUTPUT_LIMIT_BYTES = 1024 * 1024
local DEFAULT_KILL_GRACE_MS = 1000
local MAX_HISTORY_ARG_COUNT = 64
local MAX_HISTORY_ARG_BYTES = 512
local MAX_HISTORY_ERROR_BYTES = 4096
local MAX_GENERATION_KEYS = 4096

-- One queue per worker pool: repository commands and buffer reads, per VCS.
local queues = { git = {}, svn = {}, git_buffer = {}, svn_buffer = {} }
local active = { git = 0, svn = 0, git_buffer = 0, svn_buffer = 0 }
local pumping = { git = false, svn = false, git_buffer = false, svn_buffer = false }
-- Depth counter rather than a boolean: `M.cancel` can re-enter through a
-- cancelled job's own `on_done` callback.
local cancelling = 0
local deferred_pumps = {}
local running = {}
local history = {}
local object_generations = setmetatable({}, { __mode = "k" })
local scalar_generations = {}
local scalar_generation_order = {}
local next_id = 0
local next_seq = 0
local pump

local function before(a, b)
	return a.priority > b.priority or (a.priority == b.priority and a.seq < b.seq)
end

local function sift_down(queue, index)
	while index * 2 <= #queue do
		local child = index * 2
		if child < #queue and before(queue[child + 1], queue[child]) then
			child = child + 1
		end
		if not before(queue[child], queue[index]) then
			break
		end
		queue[index], queue[child] = queue[child], queue[index]
		index = child
	end
end

local function pop_job(queue)
	local first = queue[1]
	local last = table.remove(queue)
	if #queue > 0 then
		queue[1] = last
		sift_down(queue, 1)
	end
	return first
end

local function background_config()
	return config.get().source_control.background or {}
end

local function worker_limit(vcs)
	if vcs == "git_buffer" then
		return 2
	end
	if vcs == "svn_buffer" then
		return 1
	end
	local bg = background_config()
	if vcs == "svn" then
		return math.max(1, bg.svn_workers or 1)
	end
	return math.max(1, bg.git_workers or 4)
end

local function history_limit()
	return math.min(10000, math.max(1, background_config().history_limit or 100))
end

local function history_text(value, limit)
	value = type(value) == "string" and value or ""
	if #value <= limit then
		return value
	end
	local suffix = string.format("\n... [truncated %d bytes]", #value - limit)
	local keep = math.max(0, limit - #suffix)
	return value:sub(1, keep) .. suffix
end

local function bounded_args(args)
	local result = {}
	for index = 1, math.min(#(args or {}), MAX_HISTORY_ARG_COUNT) do
		result[index] = history_text(tostring(args[index]), MAX_HISTORY_ARG_BYTES)
	end
	if #(args or {}) > MAX_HISTORY_ARG_COUNT then
		result[#result + 1] = string.format("... [%d arguments omitted]", #args - MAX_HISTORY_ARG_COUNT)
	end
	return result
end

local function record(job, status, err)
	local ended_at = vim.uv.hrtime()
	local item = {
		id = job.id,
		root = job.root,
		owner = history_text(
			(type(job.owner) == "string" and job.owner)
				or string.format("<%s:%s>", type(job.owner), tostring(job.owner)),
			256
		),
		scope = job.scope,
		generation = job.generation,
		priority = job.priority,
		vcs = job.vcs,
		kind = job.kind,
		args = bounded_args(job.args),
		status = status,
		error = err and history_text(tostring(err), MAX_HISTORY_ERROR_BYTES) or nil,
		started_at = job.started_at,
		ended_at = ended_at,
		duration_ms = job.started_at and math.floor((ended_at - job.started_at) / 1e6) or 0,
	}
	history[#history + 1] = item
	while #history > history_limit() do
		table.remove(history, 1)
	end
end

local function notify_callback_error(err)
	vim.schedule(function()
		if not runtime.is_shutting_down() then
			util.notify("Source-control job callback failed: " .. tostring(err), vim.log.levels.ERROR)
		end
	end)
end

local function invoke_done(job, result, err, raw)
	if runtime.is_shutting_down() or type(job.on_done) ~= "function" then
		return
	end
	local ok, callback_err = pcall(job.on_done, result, err, raw)
	if not ok then
		notify_callback_error(callback_err)
	end
end

local function release_worker(job)
	if not job.started or job.worker_released then
		return
	end
	job.worker_released = true
	running[job.id] = nil
	active[job.queue] = math.max(0, active[job.queue] - 1)
end

local function finish(job, status, result, err, raw)
	if job.finalized then
		return false
	end
	job.finalized = true
	job.queued = false
	if not job.started or job.process_exited then
		release_worker(job)
	end

	record(job, status, err)
	invoke_done(job, result, err, raw or result)
	pump(job.queue)
	return true
end

local function on_process_exit(job, result, err, raw)
	job.process_exited = true
	if job.finalized then
		release_worker(job)
		pump(job.queue)
		return
	end

	raw = raw or result
	if raw and raw.timed_out then
		return finish(job, "timeout", nil, err or util.system_error(raw), raw)
	end
	if raw and raw.cancelled then
		return finish(job, "cancelled", nil, err or util.system_error(raw), raw)
	end
	if err and util.trim(tostring(err)) == "" then
		err = nil
	end
	if not err and raw and ((raw.code and raw.code ~= 0) or (raw.signal or 0) ~= 0) then
		err = util.system_error(raw)
	end
	if err then
		return finish(job, "error", nil, tostring(err), raw)
	end
	return finish(job, "ok", result, nil, raw)
end

local function on_process_terminate(job, result, err, raw)
	if job.finalized then
		return
	end
	local status = raw and raw.timed_out and "timeout" or "cancelled"
	finish(job, status, result, err, raw)
end

local function cancel_handle(handle, reason)
	if not handle then
		return false
	end
	local ok, cancel, kill = pcall(function()
		return handle.cancel, handle.kill
	end)
	if not ok then
		return false
	end
	if type(cancel) == "function" then
		return pcall(cancel, handle, reason)
	end
	if type(kill) == "function" then
		return pcall(kill, handle, 15)
	end
	return false
end

local function start_job(job)
	job.queued = false
	job.started = true
	job.started_at = vim.uv.hrtime()
	running[job.id] = job
	active[job.queue] = active[job.queue] + 1

	local starter = job.start or util.system_start
	local ok, handle = pcall(starter, job.args, {
		cwd = job.cwd,
		scope = job.scope,
		timeout = job.timeout_ms > 0 and job.timeout_ms or nil,
		output_limit = job.output_limit_bytes,
		kill_grace_ms = job.kill_grace_ms,
		on_exit_during_shutdown = true,
		preserve_on_shutdown = job.scope == "mutation",
		on_terminate = function(result, err, raw)
			on_process_terminate(job, result, err, raw)
		end,
	}, function(result, err, raw)
		on_process_exit(job, result, err, raw)
	end)
	if not ok then
		job.process_exited = true
		return finish(job, "error", nil, tostring(handle), {
			code = 127,
			stdout = "",
			stderr = tostring(handle),
		})
	end
	job.handle = handle
	if job.termination_requested and not job.process_exited then
		cancel_handle(handle, job.termination_reason)
	end
end

pump = function(vcs)
	if runtime.is_shutting_down() then
		return
	end
	-- Defer pumps during cancellation. Synchronous callbacks can enqueue jobs that would
	-- otherwise escape the sweep.
	if cancelling > 0 then
		deferred_pumps[vcs] = true
		return
	end
	if pumping[vcs] then
		return
	end
	pumping[vcs] = true
	while active[vcs] < worker_limit(vcs) and #queues[vcs] > 0 do
		local job = pop_job(queues[vcs])
		if not job.finalized then
			start_job(job)
		end
	end
	pumping[vcs] = false
end

local function object_owner(owner)
	local owner_type = type(owner)
	return owner_type == "table" or owner_type == "function" or owner_type == "thread" or owner_type == "userdata"
end

local function scalar_generation_key(owner, scope)
	return type(owner) .. "\0" .. tostring(owner) .. "\0" .. tostring(scope or "")
end

local function latest_generation(owner, scope)
	if object_owner(owner) then
		local generations = object_generations[owner]
		return generations and generations[scope or ""] or nil
	end
	return scalar_generations[scalar_generation_key(owner, scope)]
end

local function set_latest_generation(owner, scope, generation)
	if object_owner(owner) then
		local generations = object_generations[owner]
		if not generations then
			generations = {}
			object_generations[owner] = generations
		end
		generations[scope or ""] = generation
		return
	end

	local key = scalar_generation_key(owner, scope)
	if scalar_generations[key] == nil then
		scalar_generation_order[#scalar_generation_order + 1] = key
	end
	scalar_generations[key] = generation
	while #scalar_generation_order > MAX_GENERATION_KEYS do
		local expired = table.remove(scalar_generation_order, 1)
		scalar_generations[expired] = nil
	end
end

local function insert_job(queue, job)
	queue[#queue + 1] = job
	local index = #queue
	while index > 1 do
		local parent = math.floor(index / 2)
		if not before(queue[index], queue[parent]) then
			break
		end
		queue[index], queue[parent] = queue[parent], queue[index]
		index = parent
	end
end

-- Scheduler owner keys are derived from this, so it must agree with the
-- identity the sidebar and backends use. See `util.canonical_path`.
local function normalize_root(root)
	if not root or root == "" then
		return root
	end
	return util.canonical_path(root)
end

local function finite_option(name, value, default)
	value = value == nil and default or value
	if type(value) ~= "number" or value ~= value or value == math.huge or value == -math.huge then
		error("lazyvcs source-control job " .. name .. " must be a finite number")
	end
	return value
end

function M.command(repo, kind, args, opts, on_done)
	if runtime.is_shutting_down() then
		next_id = next_id + 1
		return next_id
	end
	opts = opts or {}
	if type(repo) ~= "table" or type(repo.root) ~= "string" or repo.root == "" then
		error("lazyvcs source-control jobs require a repository root")
	end
	if type(args) ~= "table" or #args == 0 then
		error("lazyvcs source-control jobs require a non-empty argument list")
	end
	if on_done ~= nil and type(on_done) ~= "function" then
		error("lazyvcs source-control job callback must be a function")
	end
	next_id = next_id + 1
	next_seq = next_seq + 1
	local vcs = repo.vcs == "svn" and "svn" or "git"
	local queue = kind == "buffer" and (vcs .. "_buffer") or vcs
	local root = normalize_root(repo.root)
	local owner = opts.owner or root
	local scope = opts.scope or kind or "command"
	local timeout_ms = math.max(0, math.floor(finite_option("timeout_ms", opts.timeout_ms, 0)))
	local kill_grace_ms =
		math.max(0, math.floor(finite_option("kill_grace_ms", opts.kill_grace_ms, DEFAULT_KILL_GRACE_MS)))
	local output_limit_bytes = math.max(
		256,
		math.floor(finite_option("output_limit_bytes", opts.output_limit_bytes, DEFAULT_OUTPUT_LIMIT_BYTES))
	)
	local priority = finite_option("priority", opts.priority, 0)
	if opts.generation ~= nil then
		finite_option("generation", opts.generation)
	end
	local job = {
		id = next_id,
		seq = next_seq,
		root = root,
		owner = owner,
		vcs = vcs,
		queue = queue,
		kind = kind or "command",
		args = vim.deepcopy(args),
		cwd = opts.cwd or root,
		timeout_ms = timeout_ms,
		kill_grace_ms = kill_grace_ms,
		output_limit_bytes = output_limit_bytes,
		priority = priority,
		scope = scope,
		on_done = on_done,
		generation = opts.generation,
		start = opts.start,
		queued = true,
	}

	local function reject_stale()
		local latest = latest_generation(owner, scope)
		if job.generation == nil or latest == nil or job.generation >= latest then
			return false
		end
		local reason = string.format("Cancelled stale generation %s (latest is %s)", job.generation, latest)
		finish(job, "cancelled", nil, reason, {
			code = 130,
			stdout = "",
			stderr = reason,
			cancelled = true,
			reason = "stale",
		})
		return true
	end
	if job.generation ~= nil then
		if reject_stale() then
			return job.id
		end
		local latest = latest_generation(owner, scope)
		if latest == nil or job.generation > latest then
			set_latest_generation(owner, scope, job.generation)
			M.cancel(function(candidate)
				return candidate.owner == owner
					and candidate.scope == scope
					and candidate.generation ~= nil
					and candidate.generation < job.generation
			end, "superseded")
			-- Cancellation callbacks can synchronously enqueue a newer generation.
			if reject_stale() then
				return job.id
			end
		end
	end

	if #queues[queue] >= 4096 then
		vim.schedule(util.safe_callback(function()
			finish(job, "error", nil, "VCS job queue is full; retry after pending work finishes")
		end))
		return job.id
	end
	insert_job(queues[queue], job)
	pump(queue)
	return job.id
end

function M.cancel(filter, reason)
	if runtime.is_shutting_down() then
		return 0
	end
	filter = filter or function()
		return true
	end
	reason = reason or "cancelled"

	local function collect()
		local selected = {}
		for vcs, queue in pairs(queues) do
			local kept = {}
			for _, job in ipairs(queue) do
				local ok, matches = pcall(filter, job)
				if ok and matches and not job.finalized then
					selected[#selected + 1] = job
				else
					kept[#kept + 1] = job
				end
			end
			queues[vcs] = kept
			for index = math.floor(#kept / 2), 1, -1 do
				sift_down(kept, index)
			end
		end
		for _, job in pairs(running) do
			local ok, matches = pcall(filter, job)
			if ok and matches and not job.finalized and not job.cancel_pending then
				selected[#selected + 1] = job
			end
		end
		return selected
	end

	-- Sweep until no matching jobs remain; synchronous completion callbacks can enqueue more
	-- work.
	cancelling = cancelling + 1
	local cancelled = 0
	local ok, err = pcall(function()
		-- Bound convergence so a callback that repeatedly enqueues matching jobs cannot freeze
		-- Neovim.
		local MAX_PASSES = 32
		for pass = 1, MAX_PASSES do
			local selected = collect()
			if #selected == 0 then
				break
			end
			if pass == MAX_PASSES then
				util.notify(
					("lazyvcs: cancellation did not converge after %d passes; %d job(s) left running"):format(
						MAX_PASSES,
						#selected
					),
					vim.log.levels.WARN
				)
			end
			cancelled = cancelled + #selected
			for _, job in ipairs(selected) do
				if type(job.generation) == "number" then
					local latest = latest_generation(job.owner, job.scope)
					set_latest_generation(job.owner, job.scope, math.max(latest or job.generation, job.generation + 1))
				end
				job.termination_requested = true
				job.termination_reason = reason
				if job.started then
					local handled, state = cancel_handle(job.handle, reason)
					-- Native unlink keeps its result authoritative until its callback.
					job.cancel_pending = handled and state == "pending"
				end
				local message = reason == "cancelled" and "Cancelled" or ("Cancelled: " .. reason)
				if not job.finalized and not job.cancel_pending then
					finish(job, "cancelled", nil, message, {
						code = 130,
						stdout = "",
						stderr = message,
						cancelled = true,
						reason = reason,
					})
				end
			end
		end
	end)
	cancelling = cancelling - 1

	-- Only the outermost sweep releases the queues; a nested `M.cancel` reached
	-- through a callback must not start work its caller is still cancelling.
	if cancelling == 0 then
		-- Clear each pump after it returns. Replacing the table first would strand remaining
		-- queues if a pump raises.
		local vcs = next(deferred_pumps)
		while vcs do
			deferred_pumps[vcs] = nil
			pump(vcs)
			vcs = next(deferred_pumps)
		end
	end

	if not ok then
		error(err, 0)
	end
	return cancelled
end

function M.cancel_repo(root, opts)
	opts = opts or {}
	root = normalize_root(root)
	return M.cancel(function(job)
		if root and job.root ~= root then
			return false
		end
		if opts.scope and job.scope ~= opts.scope then
			return false
		end
		return true
	end, opts.reason)
end

function M.cancel_owner(owner, opts)
	opts = opts or {}
	return M.cancel(function(job)
		if job.owner ~= owner then
			return false
		end
		if opts.scope and job.scope ~= opts.scope then
			return false
		end
		return true
	end, opts.reason)
end

function M.has_active_repo(root)
	root = normalize_root(root)
	for _, job in pairs(running) do
		if job.root == root then
			return true
		end
	end
	for _, queue in pairs(queues) do
		for _, job in ipairs(queue) do
			if job.root == root then
				return true
			end
		end
	end
	return false
end

function M.history()
	return vim.deepcopy(history)
end

function M.clear_history()
	history = {}
end

runtime.before_shutdown(function()
	local function cancel(job)
		finish(job, "cancelled", nil, "Cancelled: editor shutdown", {
			code = 130,
			stdout = "",
			stderr = "Cancelled: editor shutdown",
			cancelled = true,
			reason = "editor shutdown",
		})
	end
	for vcs, queue in pairs(queues) do
		queues[vcs] = {}
		for _, job in ipairs(queue) do
			cancel(job)
		end
	end
	for _, job in pairs(running) do
		if job.scope ~= "mutation" then
			cancel(job)
		end
	end
end)

return M
