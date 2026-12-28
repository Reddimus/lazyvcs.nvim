-- Run Git and SVN commands through vim.system with bounded output, deadlines,
-- cancellation of whole process trees, and editor-shutdown handling.
local runtime = require("lazyvcs.process_runtime")
local options = require("lazyvcs.process_options")
local M = {}

-- lazyvcs.util re-exports these functions. Callers and tests replace fields on
-- it (system_start, notify), so calls between them go through it.
local function util()
	return require("lazyvcs.util")
end

---Describe a failed `vim.system` spawn, naming the command that failed.
---
---Neovim 0.11.0 raises a bare "ENOENT: no such file or directory" with no
---indication of what could not be spawned, while 0.11.7+ includes the command.
---Prefixing it ourselves keeps the message useful, and identical, on every
---supported version: a missing `git` must say so rather than just "ENOENT".
function M.spawn_error(args, err)
	local command = type(args) == "table" and table.concat(args, " ") or tostring(args)
	return string.format("%s: %s", command, tostring(err))
end

---`value` cut to `limit` bytes, ending with a note of how much was dropped.
function M.bounded_text(value, limit)
	value = type(value) == "string" and value or ""
	if #value <= limit then
		return value
	end
	local suffix = string.format("\n... [truncated %d bytes]", #value - limit)
	return value:sub(1, math.max(0, limit - #suffix)) .. suffix
end

---Raw result for a command cancelled before it finished.
function M.cancelled_result(message, reason)
	return { code = 130, stdout = "", stderr = message, cancelled = true, reason = reason }
end

local function new_stream_capture(output_limit, text_mode, callbacks)
	local stdout_limit = math.floor(output_limit / 2)
	local stderr_limit = output_limit - stdout_limit
	local streams = {
		stdout = { chunks = {}, bytes = 0, omitted = 0, callback = callbacks and callbacks.stdout },
		stderr = { chunks = {}, bytes = 0, omitted = 0, callback = callbacks and callbacks.stderr },
	}
	local function capture(name, err, data)
		local stream = streams[name]
		if err and not data then
			data = tostring(err)
		end
		if type(data) == "string" and data ~= "" then
			local limit = name == "stdout" and stdout_limit or stderr_limit
			local remaining = math.max(0, limit - stream.bytes)
			if remaining > 0 then
				local chunk = data:sub(1, remaining)
				stream.chunks[#stream.chunks + 1] = chunk
				stream.bytes = stream.bytes + #chunk
			end
			stream.omitted = stream.omitted + math.max(0, #data - remaining)
		end
		if not runtime.is_shutting_down() and type(stream.callback) == "function" then
			util().safe_callback(stream.callback)(err, data)
		end
	end
	local function stream_value(name, fallback)
		local stream = streams[name]
		local limit = name == "stdout" and stdout_limit or stderr_limit
		if #stream.chunks == 0 and stream.omitted == 0 then
			return M.bounded_text(text_mode and (fallback or ""):gsub("\r\n", "\n") or fallback, limit)
		end
		local value = table.concat(stream.chunks)
		if text_mode then
			value = value:gsub("\r\n", "\n")
		end
		if stream.omitted > 0 then
			local keep = #value
			local marker
			repeat
				marker = string.format("\n... [truncated at least %d bytes]", stream.omitted + #value - keep)
				local available = math.max(0, limit - #marker)
				if keep <= available then
					break
				end
				keep = available
			until false
			return value:sub(1, keep) .. marker
		end
		return M.bounded_text(value, limit)
	end
	local function stream_truncated(name, fallback)
		local stream = streams[name]
		if stream.omitted > 0 then
			return true
		end
		return #stream.chunks == 0
			and #(type(fallback) == "string" and fallback or "")
				> (name == "stdout" and stdout_limit or stderr_limit)
	end
	local function bounded_result(result)
		if type(result) ~= "table" then
			return result
		end
		return {
			code = result.code,
			signal = result.signal,
			stdout = stream_value("stdout", result.stdout),
			stderr = stream_value("stderr", result.stderr),
			stdout_truncated = stream_truncated("stdout", result.stdout),
			stderr_truncated = stream_truncated("stderr", result.stderr),
			cancelled = result.cancelled,
			timed_out = result.timed_out,
			reason = result.reason,
		}
	end
	return {
		streams = streams,
		stdout = function(err, data)
			capture("stdout", err, data)
		end,
		stderr = function(err, data)
			capture("stderr", err, data)
		end,
		bounded_result = bounded_result,
	}
end

function M.system_result(args, opts)
	opts, args = options.command_options(args, opts)
	opts = vim.tbl_extend("keep", opts, { text = true })
	local timeout_ms = opts.timeout or util().SYNC_TIMEOUT_MS
	local limit_value = opts.output_limit_bytes or opts.output_limit
	opts.timeout = nil
	opts.output_limit = nil
	opts.output_limit_bytes = nil

	local stream_capture
	if limit_value ~= nil then
		local output_limit = math.max(256, math.floor(limit_value))
		stream_capture = new_stream_capture(output_limit, opts.text ~= false, {
			stdout = opts.stdout,
			stderr = opts.stderr,
		})
		if opts.stdout ~= false then
			opts.stdout = stream_capture.stdout
		end
		if opts.stderr ~= false then
			opts.stderr = stream_capture.stderr
		end
	end

	-- vim.system raises synchronously when the executable is missing (ENOENT).
	-- Convert that into a normal non-zero result so callers can handle it via
	-- the usual result.code path instead of crashing.
	local ok, proc = pcall(vim.system, args, options.system_options(opts))
	if not ok or not proc then
		return { code = 127, stdout = "", stderr = util().spawn_error(args, proc) }
	end

	-- Handle a failed wait separately from a completed timeout result (code 124).
	local completed, result = pcall(proc.wait, proc, timeout_ms)
	if not completed or result == nil then
		pcall(proc.kill, proc, "sigkill")
		return {
			code = 124,
			stdout = "",
			stderr = string.format("Timed out after %dms: %s", timeout_ms, table.concat(args, " ")),
			stdout_truncated = stream_capture and stream_capture.streams.stdout.omitted > 0 or nil,
			stderr_truncated = stream_capture and stream_capture.streams.stderr.omitted > 0 or nil,
		}
	end
	return stream_capture and stream_capture.bounded_result(result) or result
end

function M.system_error(result)
	if result and (result.signal or 0) ~= 0 then
		return string.format("Process terminated by signal %d", result.signal)
	end
	local stderr = util().trim(result and result.stderr)
	local stdout = util().trim(result and result.stdout)
	return stderr ~= "" and stderr or stdout
end

function M.system(args, opts)
	local result = util().system_result(args, opts)
	if result.code ~= 0 or (result.signal or 0) ~= 0 then
		return nil, util().system_error(result)
	end
	return result
end

-- Cancellation walks trees only for mutation/remote scopes and the Git/SVN
-- commands below, which can own hooks or credential helpers. Other reads,
-- including URL reads, need only direct termination: their transport helpers
-- exit when the parent's pipes close. Timeouts and shutdown always walk trees.
local function cancel_tree(args, scope)
	if type(args) ~= "table" or type(args[1]) ~= "string" or args[1] == "" then
		return false
	end
	local executable = args[1]:gsub("\\", "/"):match("([^/]+)$")
	if not executable then
		return false
	end
	if scope == "mutation" or scope == "remote" then
		return true
	end
	executable = executable:lower():gsub("%.exe$", "")
	if executable ~= "git" and executable ~= "svn" then
		return false
	end
	local commands = executable == "git"
			and {
				fetch = true,
				pull = true,
				push = true,
				commit = true,
				clone = true,
				["ls-remote"] = true,
			}
		or {
			checkout = true,
			co = true,
			update = true,
			up = true,
			switch = true,
			sw = true,
			merge = true,
			commit = true,
			ci = true,
			import = true,
		}
	local index = 2
	while type(args[index]) == "string" and args[index]:sub(1, 1) == "-" do
		local option = args[index]
		index = index
			+ (
				(
						option == "-C"
						or option == "-c"
						or option == "--git-dir"
						or option == "--work-tree"
						or option == "--namespace"
						or option == "--config-env"
					)
					and 2
				or 1
			)
	end
	if commands[args[index]] or (executable == "git" and args[index] == "remote" and args[index + 1] == "update") then
		return true
	end
	if executable == "svn" and args[index] == "status" then
		for _, arg in ipairs(args) do
			if arg == "-u" or arg == "--show-updates" then
				return true
			end
		end
	end
	return false
end

function M.system_start(args, opts, on_exit)
	if runtime.is_shutting_down() then
		local function finished(_)
			return false
		end
		if opts and opts.on_exit_during_shutdown and type(on_exit) == "function" then
			vim.schedule(function()
				local err = "Cancelled: editor shutdown"
				util().safe_callback(on_exit)(nil, err, M.cancelled_result(err, "editor shutdown"))
			end)
		end
		return { done = true, cancel = finished, kill = finished, force = finished, shutdown = finished }
	end
	local mutation = args[1] == "git" and opts and opts.scope == "mutation"
	local tree_termination = cancel_tree(args, opts and opts.scope)
	local raw_selection = opts and opts.git_selection
	opts, args = options.command_options(args, opts)
	local recovery_selection
	if mutation then
		if type(raw_selection) == "table" then
			recovery_selection = { directory = raw_selection.directory, canonical = raw_selection.canonical }
		elseif raw_selection ~= nil then
			recovery_selection = raw_selection
		elseif opts.env and opts.env.GIT_DIR and opts.env.GIT_WORK_TREE then
			recovery_selection = { directory = opts.env.GIT_DIR, canonical = opts.env.GIT_WORK_TREE }
		else
			recovery_selection = false
		end
	end
	opts.scope = nil
	local text_mode = opts.text ~= false
	local timeout_ms = opts.timeout_ms or opts.timeout
	local output_limit = math.max(256, math.floor(opts.output_limit_bytes or opts.output_limit or 4 * 1024 * 1024))
	local kill_grace_ms = math.max(0, math.floor(opts.kill_grace_ms or 1000))
	local on_terminate = opts.on_terminate
	local shutdown_exit = opts.on_exit_during_shutdown
	local preserve_on_shutdown = opts.preserve_on_shutdown
	opts.on_exit_during_shutdown = nil
	opts.preserve_on_shutdown = nil
	opts.timeout = nil
	opts.timeout_ms = nil
	opts.output_limit = nil
	opts.output_limit_bytes = nil
	opts.kill_grace_ms = nil
	opts.on_terminate = nil
	local done = false
	local process
	local timeout_timer
	local kill_timer
	local reap_timer
	local forced_result
	local hint_pending = false
	local exited_result
	local force_sent = false
	local taskkill_running = false
	local group_gone = false
	local complete_exit
	local reap_retained_pipes
	local windows = vim.fn.has("win32") == 1
	local owned_windows_tree = windows and (preserve_on_shutdown or tree_termination)
	local wrapper = {}
	-- Windows libuv assigns non-detached children to Neovim's kill-on-close
	-- job. Only started mutations may outlive the editor; explicit cancellation
	-- still uses taskkill /T for their complete process tree.
	opts.detach = not windows or preserve_on_shutdown == true

	local function group_alive()
		if windows or group_gone or not process or not process.pid or process.pid <= 0 then
			return false
		end
		local alive = vim.uv.kill(-process.pid, 0) ~= nil
		if not alive and (exited_result or (process.is_closing and process:is_closing())) then
			group_gone = true
		end
		return alive
	end

	-- Signal only the direct process, unless it has finished or is closing.
	local function signal_process(proc, signal)
		local ok, closing = pcall(function()
			return proc:is_closing()
		end)
		if not done and not (ok and closing) then
			pcall(proc.kill, proc, signal)
		end
	end

	local function signal_scope(signal)
		if not process then
			return
		end
		if not windows then
			if force_sent or group_gone then
				return
			end
			group_alive()
			if group_gone then
				return
			end
			if process.pid and process.pid > 0 then
				pcall(vim.uv.kill, -process.pid, signal)
			else
				pcall(process.kill, process, signal)
			end
		elseif owned_windows_tree then
			-- Before the helper establishes its restrictive job it has no
			-- children; afterward killing it closes the job and its entire tree.
			signal_process(process, signal)
		else
			-- Keep the parent alive while taskkill enumerates its descendants.
			if
				tree_termination
				and not taskkill_running
				and not exited_result
				and process.pid
				and not process:is_closing()
			then
				taskkill_running = true
				local ok = pcall(vim.system, { "taskkill", "/T", "/F", "/PID", tostring(process.pid) }, {
					stdout = false,
					stderr = false,
					timeout = 2000,
				}, function()
					taskkill_running = false
					signal_process(process, force_sent and 9 or signal)
				end)
				if not ok then
					taskkill_running = false
				end
			end
			-- Shutdown has a shorter global deadline than taskkill. Otherwise its
			-- own deadline bounds the wait without cutting off the tree walk.
			if not taskkill_running or (signal == 9 and runtime.is_shutting_down()) then
				signal_process(process, signal)
			end
		end
		if signal == 9 then
			force_sent = true
		end
	end

	local close_timer = util().close_timer

	-- vim.system waits for pipe EOF after the process handle closes. Windows
	-- cannot find descendants of an exited parent with taskkill, so an inherited
	-- pipe must not keep a cancelled command's worker forever. After the grace
	-- period, discard those pipes only once the direct process has really exited.
	-- Neovim keeps these handles in SystemObj._state; there is no public
	-- method for closing its output pipes.
	reap_retained_pipes = function()
		if done or reap_timer or not process or not process.is_closing then
			return
		end
		if process:is_closing() then
			---@diagnostic disable-next-line: invisible
			local state = process._state
			if state then
				for _, name in ipairs({ "stdout", "stderr" }) do
					local pipe = state[name]
					if pipe then
						local ok, closing = pcall(function()
							return pipe:is_closing()
						end)
						if ok and not closing then
							pcall(pipe.read_stop, pipe)
							pcall(pipe.close, pipe)
						end
					end
				end
			end
			return
		end
		reap_timer = vim.defer_fn(
			util().safe_callback(function()
				reap_timer = nil
				reap_retained_pipes()
			end),
			10
		)
	end

	local stream_capture = new_stream_capture(output_limit, text_mode, { stdout = opts.stdout, stderr = opts.stderr })
	local streams, bounded_result = stream_capture.streams, stream_capture.bounded_result
	opts.stdout = stream_capture.stdout
	opts.stderr = stream_capture.stderr

	-- SIGKILL the scope, then deliver an exit that was waiting on it.
	local function kill_now()
		signal_scope(9)
		if forced_result then
			reap_retained_pipes()
		end
		if exited_result then
			complete_exit(exited_result)
		end
	end

	local function schedule_kill()
		if done then
			return
		end
		if kill_grace_ms <= 0 then
			return kill_now()
		end
		kill_timer = vim.defer_fn(
			util().safe_callback(function()
				kill_timer = nil
				if not done then
					kill_now()
				end
			end),
			kill_grace_ms
		)
	end

	local function notify_termination(result)
		if not runtime.is_shutting_down() and type(on_terminate) == "function" then
			util().safe_callback(on_terminate)(result.result, result.err, result.raw)
		end
	end

	local function begin_termination(kind, signal, reason)
		if done or forced_result then
			return false
		end
		close_timer(timeout_timer)
		timeout_timer = nil
		local message
		local raw
		if kind == "timeout" then
			message = string.format("Timed out after %dms: %s", timeout_ms, table.concat(args, " "))
			raw = { code = 124, stdout = "", stderr = message, timed_out = true, reason = "timeout" }
		else
			local cancel_reason = reason ~= nil and tostring(reason) or nil
			message = cancel_reason and ("Cancelled: " .. cancel_reason) or ("Cancelled: " .. table.concat(args, " "))
			raw = M.cancelled_result(message, cancel_reason or "cancelled")
		end
		raw.stdout_truncated, raw.stderr_truncated = streams.stdout.omitted > 0, false
		if windows and mutation then
			message = message
				.. "; Windows forced Git termination may leave index or ref locks. After all Git processes stop, remove stale locks before retrying."
			raw.stderr = message
		end
		tree_termination = tree_termination or kind == "timeout" or reason == "deadline" or reason == "editor shutdown"
		forced_result = {
			result = nil,
			err = message,
			raw = raw,
		}
		if process then
			signal_scope(signal or 15)
			if signal == 9 then
				reap_retained_pipes()
			else
				schedule_kill()
			end
		end
		notify_termination(forced_result)
		return true
	end

	local function close_timers()
		close_timer(timeout_timer)
		close_timer(kill_timer)
		close_timer(reap_timer)
		timeout_timer, kill_timer, reap_timer = nil, nil, nil
	end
	wrapper.close_timers = close_timers

	local function complete(result, err, raw)
		if done then
			return false
		end
		done = true
		close_timers()
		if type(on_exit) == "function" then
			runtime.track(wrapper)
			vim.schedule(function()
				if shutdown_exit and runtime.is_shutting_down() and not forced_result and not preserve_on_shutdown then
					result, err = nil, "Cancelled: editor shutdown"
					raw = M.cancelled_result(err, "editor shutdown")
				end
				if shutdown_exit or not runtime.is_shutting_down() then
					util().safe_callback(on_exit)(result, err, raw)
				end
				runtime.untrack(wrapper)
			end)
		else
			runtime.untrack(wrapper)
		end
		return true
	end

	function wrapper:kill(signal)
		return begin_termination("cancelled", signal or 15)
	end

	function wrapper:cancel(signal_or_reason, reason)
		if type(signal_or_reason) == "number" then
			return begin_termination("cancelled", signal_or_reason, reason)
		end
		return begin_termination("cancelled", 15, signal_or_reason)
	end

	function wrapper:force()
		if done then
			return false
		end
		if process and process.is_closing and process:is_closing() and not forced_result then
			reap_retained_pipes()
			return true
		end
		kill_now()
		return true
	end

	function wrapper:shutdown()
		if preserve_on_shutdown and not forced_result then
			self:close_timers()
			runtime.untrack(self)
			-- Same private SystemObj state as reap_retained_pipes.
			---@diagnostic disable-next-line: invisible
			local state = process and process._state
			if state then
				runtime.retain_output({ state.stdout or false, state.stderr or false })
			end
			return
		end
		if not begin_termination("cancelled", 15, "editor shutdown") and not done and not force_sent then
			signal_scope(15)
		end
	end

	-- A command that cannot start still completes, as exit code 127.
	local function fail(stderr)
		local result = bounded_result({ code = 127, stdout = "", stderr = stderr })
		complete(nil, util().system_error(result), result)
		return wrapper
	end

	if type(opts.cwd) == "string" and opts.cwd ~= "" and not vim.uv.fs_stat(opts.cwd) then
		return fail("Working directory does not exist: " .. opts.cwd)
	end

	complete_exit = function(result)
		if done or hint_pending then
			return
		end
		exited_result = result
		if forced_result and not force_sent and group_alive() then
			return
		end
		local bounded_raw = bounded_result(result)
		if forced_result then
			forced_result.raw.stdout = bounded_raw and bounded_raw.stdout or ""
			forced_result.raw.signal = bounded_raw and bounded_raw.signal or nil
			forced_result.raw.stdout_truncated = bounded_raw and bounded_raw.stdout_truncated or false
			forced_result.raw.stderr_truncated = false
			if windows and mutation and not runtime.is_shutting_down() then
				hint_pending = true
				local command = { "git", "rev-parse", "--path-format=absolute", "--git-path", "index.lock" }
				util().system_start(command, {
					cwd = opts.cwd,
					git_selection = recovery_selection,
					timeout_ms = 2000,
					on_exit_during_shutdown = true,
				}, function(location)
					local path = location and util().trim(location.stdout)
					if path and path ~= "" and vim.uv.fs_lstat(path) then
						local hint = "; Git lock remains at "
							.. path
							.. ". After all Git processes stop, remove this lock before retrying."
						forced_result.err = forced_result.err .. hint
						forced_result.raw.stderr = forced_result.err
					end
					complete(forced_result.result, forced_result.err, forced_result.raw)
				end)
				return
			end
			complete(forced_result.result, forced_result.err, forced_result.raw)
			return
		end
		if result.code ~= 0 or (result.signal or 0) ~= 0 then
			complete(nil, util().system_error(bounded_raw), bounded_raw)
			return
		end
		complete(bounded_raw, nil, bounded_raw)
	end
	local spawn_args, spawn_opts = args, opts
	if owned_windows_tree then
		spawn_args, spawn_opts = require("lazyvcs.windows_process").wrap(args, opts)
	end
	local ok, proc = pcall(
		vim.system,
		spawn_args,
		options.system_options(vim.tbl_extend("keep", spawn_opts, { text = true })),
		util().safe_callback(complete_exit)
	)
	if not ok then
		return fail(util().spawn_error(args, proc))
	end
	process = proc
	wrapper.process = proc
	if not done then
		runtime.track(wrapper)
	end
	if not done and timeout_ms and timeout_ms > 0 then
		timeout_timer = vim.defer_fn(
			util().safe_callback(function()
				timeout_timer = nil
				if done then
					return
				end
				if process and process.is_closing and process:is_closing() then
					reap_retained_pipes()
				else
					begin_termination("timeout", 15)
				end
			end),
			timeout_ms
		)
	end
	return wrapper
end

-- Lines of a finished command. Truncated output is refused, not parsed.
local function output_lines(result)
	if result.stdout_truncated or result.stderr_truncated then
		return nil, "Command output was truncated; refusing incomplete contents"
	end
	return util().split_lines(result.stdout), nil
end

function M.system_lines(args, opts)
	local result, err = util().system(args, opts)
	if not result then
		return nil, err
	end
	return output_lines(result)
end

function M.system_lines_start(args, opts, on_exit)
	return util().system_start(args, opts, function(result, err, raw)
		if err then
			return on_exit(nil, err, raw)
		end
		local lines, truncated = output_lines(result)
		on_exit(lines, truncated, raw)
	end)
end

return M
