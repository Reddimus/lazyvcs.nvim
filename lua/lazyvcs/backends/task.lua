-- Cancellable owner for a chain (or fan-out) of asynchronous VCS processes.
-- Backends replace several short-lived child processes while loading a single
-- logical result; exposing only the newest process made cancellation race-prone.
local util = require("lazyvcs.util")
local M = {}

function M.new(on_done, opts)
	opts = opts or {}
	local task = {
		cancelled = false,
		done = false,
		handles = {},
		cancel_callbacks = {},
	}

	local function stop_handle(handle, signal, reason)
		if type(handle) == "table" or type(handle) == "userdata" then
			local ok, cancel = pcall(function()
				return handle.cancel or handle.kill
			end)
			if ok and type(cancel) == "function" then
				pcall(cancel, handle, signal or 15, reason)
			end
		elseif type(handle) == "number" and type(opts.cancel_id) == "function" then
			pcall(opts.cancel_id, handle, reason)
		end
	end

	local deadline_timer
	-- Stop the deadline and every child. A cancellation or timeout also runs the
	-- cancel callbacks; a normal finish drops them.
	local function stop(self, signal, notify, reason)
		util.close_timer(deadline_timer)
		deadline_timer = nil
		local handles, callbacks = self.handles, self.cancel_callbacks
		self.handles, self.cancel_callbacks = {}, {}
		for handle in pairs(handles) do
			stop_handle(handle, signal, reason)
		end
		if notify then
			for _, callback in ipairs(callbacks) do
				pcall(callback, self, signal, reason)
			end
		end
	end

	-- A deadline belongs to the whole operation, including non-command
	-- callbacks. Complete before stopping children so cancellation callbacks
	-- cannot deliver a late result or replace the timeout error.
	function task:set_deadline(timeout_ms, message)
		assert(
			type(timeout_ms) == "number"
				and timeout_ms >= 1
				and timeout_ms < 2147483647
				and timeout_ms == math.floor(timeout_ms)
		)
		if not self:is_active() or deadline_timer then
			return self
		end
		deadline_timer = vim.uv.new_timer()
		if not deadline_timer then
			self:finish(nil, "Comparison deadline unavailable")
			return self
		end
		deadline_timer:start(
			timeout_ms,
			0,
			vim.schedule_wrap(util.safe_callback(function()
				if not self:is_active() then
					util.close_timer(deadline_timer)
					deadline_timer = nil
					return
				end
				self.done = true
				-- Preserve the deadline through nested tasks so the process
				-- layer can stop the entire command tree on Windows.
				stop(self, 15, true, "deadline")
				if type(on_done) == "function" then
					on_done(nil, message or "Comparison timed out")
				end
			end))
		)
		return self
	end

	function task:add(handle)
		if handle == nil then
			return handle
		end
		if self.done or self.cancelled then
			stop_handle(handle, 15)
			return handle
		end
		self.handles[handle] = true
		return handle
	end

	function task:remove(handle)
		if handle ~= nil then
			self.handles[handle] = nil
		end
		return handle
	end

	function task:is_active()
		return not self.done and not self.cancelled
	end

	-- Wrap a callback so it runs only while the task is still active.
	function task:guard(fn)
		return function(...)
			if self:is_active() then
				return fn(...)
			end
		end
	end

	function task:on_cancel(callback)
		if type(callback) ~= "function" then
			return self
		end
		if self.cancelled then
			pcall(callback, self)
		elseif not self.done then
			self.cancel_callbacks[#self.cancel_callbacks + 1] = callback
		end
		return self
	end

	function task:finish(...)
		if self.done or self.cancelled then
			return false
		end
		self.done = true
		stop(self, 15)
		if type(on_done) == "function" then
			on_done(...)
		end
		return true
	end

	-- Finish on a later tick, so callers always receive their callback asynchronously.
	function task:finish_later(...)
		local count, values = select("#", ...), { ... }
		vim.schedule(util.safe_callback(function()
			self:finish(unpack(values, 1, count))
		end))
		return self
	end

	function task:kill(signal, reason)
		if self.done or self.cancelled then
			return false
		end
		self.cancelled = true
		stop(self, signal, true, reason)
		return true
	end

	task.cancel = task.kill
	return task
end

return M
