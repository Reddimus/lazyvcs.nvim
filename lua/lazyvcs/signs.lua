-- Gutter signs: load each file's VCS base, render its hunks, and leave Git
-- buffers to gitsigns.nvim when it owns them. Hunk commands live in signs_hunks
-- and signs_stage.
local backends = require("lazyvcs.backends")
local config = require("lazyvcs.config")
local compare_text = require("lazyvcs.compare_text")
local diff = require("lazyvcs.diff")
local util = require("lazyvcs.util")

local M = {}

local ns_id = vim.api.nvim_create_namespace("lazyvcs_signs")
local augroup
local buffers = {}
local timers = {}
local base_changes = {}

local function stop_timer(bufnr)
	local timer = timers[bufnr]
	timers[bufnr] = nil
	util.close_timer(timer)
end

local function opts()
	return config.get().signs
end

local sign_batch_size = 500

local function retire_signs(bufnr, state)
	local marks = state and state.sign_marks or {}
	if state then
		state.sign_marks, state.sign_render = {}, nil
		state.decorated_hunks, state.decorated_enabled = nil, nil
	end
	local function remove()
		if not vim.api.nvim_buf_is_loaded(bufnr) then
			return
		end
		for _ = 1, sign_batch_size do
			local id = table.remove(marks)
			if not id then
				return
			end
			pcall(vim.api.nvim_buf_del_extmark, bufnr, ns_id, id)
		end
		if #marks > 0 then
			vim.defer_fn(util.safe_callback(remove), 1)
		end
	end
	remove()
end

local notify_waiters

local function clear(bufnr, reason)
	local state = buffers[bufnr]
	retire_signs(bufnr, state)
	buffers[bufnr] = nil
	if state and state.preview_pending then
		state.preview_pending.cancel()
	end
	for cancel in pairs(state and state.gitsigns_waiters or {}) do
		cancel()
	end
	if state and state.large_revert_pending then
		state.large_revert_pending()
	end
	stop_timer(bufnr)
	if state and state.command then
		pcall(state.command.kill, state.command, 15)
	end
	if state and state.job and type(state.job.kill) == "function" then
		pcall(state.job.kill, state.job, 15)
	end
	if state then
		notify_waiters(bufnr, state, { "load_waiters", "compute_waiters", "base_waiters" }, nil, reason)
	end
end

-- Delegate only when gitsigns can report this buffer's hunks.
local function defers_to_gitsigns(backend_name, bufnr)
	if backend_name ~= "git" or not config.get().use_gitsigns then
		return false
	end
	local gs = package.loaded.gitsigns
	if type(gs) ~= "table" or type(gs.get_hunks) ~= "function" then
		return false
	end
	local ok, cache = pcall(require, "gitsigns.cache")
	if ok and type(cache) == "table" and type(cache.cache) == "table" then
		return cache.cache[bufnr] ~= nil
	end
	local usable, hunks = pcall(gs.get_hunks, bufnr)
	return usable and type(hunks) == "table"
end

local function supported_buffer(bufnr)
	if not vim.api.nvim_buf_is_loaded(bufnr) or not util.is_real_file_buffer(bufnr) then
		return nil
	end
	local path = util.buf_path(bufnr)
	if not path then
		return nil
	end
	local size, bo = util.buffer_size(bufnr), vim.bo[bufnr]
	-- The offset counts the final newline 'fixendofline' would write; capture
	-- omits it for an unmodified buffer. Full text validation stays in capture.
	if size == 1 and vim.api.nvim_buf_call(bufnr, function()
		return vim.fn.wordcount().chars == 0
	end) then
		size = 0
	elseif not bo.endofline and bo.fixendofline and not bo.binary and not bo.modified then
		size = size - 1
	end
	if util.file_size(path) > opts().max_file_bytes or size > opts().max_file_bytes then
		return nil, "too_large", path
	end

	return path
end

local function hunk_kind(hunk)
	if hunk.current_count == 0 then
		return hunk.current_start == 0 and "topdelete" or "delete"
	end
	if hunk.base_count == 0 then
		return "add"
	end
	if hunk.current_count < hunk.base_count then
		return "changedelete"
	end
	return "change"
end

local function render_signs(bufnr, state)
	if state.delegate_after_command and defers_to_gitsigns(state.backend or "git", bufnr) then
		retire_signs(bufnr, state)
		return
	end
	if state.decorated_hunks == state.hunks and state.decorated_enabled == opts().enabled then
		return
	end
	state.decorated_hunks, state.decorated_enabled = state.hunks, opts().enabled
	if not opts().enabled then
		return retire_signs(bufnr, state)
	end
	local token, identity, generation = {}, compare_text.identity(bufnr), state.base_generation
	state.sign_render = token
	state.sign_marks = state.sign_marks or {}
	local marks, hunks = state.sign_marks, state.hunks
	local index, hunk_index, offset = 1, 1, 0
	local last_row, last_kind
	local line_count = math.max(vim.api.nvim_buf_line_count(bufnr), 1)
	local function batch()
		if buffers[bufnr] ~= state or state.sign_render ~= token or not vim.api.nvim_buf_is_loaded(bufnr) then
			return
		end
		if
			not opts().enabled
			or state.base_generation ~= generation
			or util.buf_path(bufnr) ~= state.path
			or not vim.deep_equal(compare_text.identity(bufnr), identity)
		then
			return retire_signs(bufnr, state)
		end
		for _ = 1, sign_batch_size do
			local hunk = hunks[hunk_index]
			if not hunk then
				if #marks < index then
					state.sign_render = nil
					return
				end
				pcall(vim.api.nvim_buf_del_extmark, bufnr, ns_id, table.remove(marks))
			else
				local kind = hunk_kind(hunk)
				local row = math.max(
					math.min(
						hunk.current_count == 0 and diff.hunk_anchor(hunk) or hunk.current_start + offset,
						line_count
					),
					1
				) - 1
				local duplicate = row == last_row
				if duplicate then
					index = index - 1
					if kind ~= last_kind then
						kind = "changedelete"
					end
				end
				last_row, last_kind = row, kind
				local ok, id = pcall(vim.api.nvim_buf_set_extmark, bufnr, ns_id, row, 0, {
					id = marks[index],
					sign_text = opts().text[kind] or opts().text.change,
					sign_hl_group = kind == "add" and "LazyVcsSignAdd"
						or (kind == "delete" or kind == "topdelete") and "LazyVcsSignDelete"
						or "LazyVcsSignChange",
					priority = opts().sign_priority,
				})
				if ok then
					marks[index] = id
					index = index + 1
				elseif state.sign_error_generation ~= state.generation then
					state.sign_error_generation = state.generation
					util.notify("Could not render native sign: " .. tostring(id), vim.log.levels.WARN)
				end
				offset = offset + 1
				if offset >= math.max(hunk.current_count, 1) then
					hunk_index, offset = hunk_index + 1, 0
				end
			end
		end
		-- A timer yields to input and redraw; schedule alone can drain in one turn.
		vim.defer_fn(util.safe_callback(batch), 1)
	end
	batch()
end

local start_diff_work = require("lazyvcs.diff_work").start

local delegate_to_gitsigns
local threaded_diff
local render

local function delegate_after_command(bufnr, state)
	if
		buffers[bufnr] == state
		and state.delegate_after_command
		and (state.native_holds or 0) == 0
		and (state.notifying_waiters or 0) == 0
	then
		if not delegate_to_gitsigns(bufnr, state) then
			state.delegate_after_command = nil
			render(bufnr)
		end
	end
end

notify_waiters = function(bufnr, state, keys, loaded, err)
	local waiters = {}
	for _, key in ipairs(keys) do
		vim.list_extend(waiters, state[key] or {})
		state[key] = nil
	end
	state.notifying_waiters = (state.notifying_waiters or 0) + 1
	for _, waiter in ipairs(waiters) do
		util.safe_callback(waiter)(loaded, err)
	end
	state.notifying_waiters = state.notifying_waiters - 1
	delegate_after_command(bufnr, state)
end

local function hold_native(bufnr, state)
	local backend = backends.resolve_cached(state.path)
	if defers_to_gitsigns(state.backend or (backend and backend.name), bufnr) then
		state.delegate_after_command = true
	end
	state.native_holds = (state.native_holds or 0) + 1
	state.native, state.delegated = true, nil
	local released = false
	return function()
		if released then
			return
		end
		released = true
		state.native_holds = state.native_holds - 1
		delegate_after_command(bufnr, state)
	end
end

render = function(bufnr, on_ready)
	local state = buffers[bufnr]
	if not state or not vim.api.nvim_buf_is_loaded(bufnr) then
		return false
	end
	if not state.native and delegate_to_gitsigns(bufnr, state, on_ready) then
		return false
	end
	local function complete(loaded, err)
		notify_waiters(bufnr, state, { "compute_waiters" }, loaded, err)
	end
	if on_ready then
		state.compute_waiters = state.compute_waiters or {}
		state.compute_waiters[#state.compute_waiters + 1] = on_ready
	end
	local identity, identity_err = compare_text.identity(bufnr)
	local diffopt = vim.o.diffopt
	if not identity or not state.base_text or identity.profile_key ~= state.base_text.profile_key then
		state.hunks, state.loaded = {}, false
		render_signs(bufnr, state)
		complete(nil, identity_err or "Buffer decoding profile changed; reload the VCS base")
		return false
	end
	if
		vim.deep_equal(state.rendered_identity, identity)
		and state.rendered_base == state.base_text
		and state.rendered_diffopt == diffopt
	then
		render_signs(bufnr, state)
		complete(state)
		return true
	end
	if state.computing then
		return false
	end
	local current, err = compare_text.capture(bufnr, opts().max_file_bytes)
	if not current then
		state.hunks = {}
		render_signs(bufnr, state)
		complete(nil, err)
		return false
	end
	local base, generation = state.base_text, state.base_generation
	local function apply(hunks)
		if not state.native and delegate_to_gitsigns(bufnr, state) then
			return
		end
		state.rendered_identity, state.rendered_base, state.rendered_diffopt = identity, base, diffopt
		state.current_text, state.hunks = current, hunks
		render_signs(bufnr, state)
		complete(state)
	end
	local base_bytes, current_bytes = compare_text.serialize(base), compare_text.serialize(current)
	if threaded_diff ~= false and #base_bytes + #current_bytes > 32768 and base_bytes ~= current_bytes then
		local work, start_err
		work, start_err = start_diff_work(base_bytes, current_bytes, "indices", function(supported, packed, diff_err)
			if buffers[bufnr] ~= state or state.computing ~= work then
				return
			end
			state.computing = nil
			threaded_diff = supported
			if not vim.api.nvim_buf_is_loaded(bufnr) then
				return clear(bufnr)
			end
			local current_path, reason = supported_buffer(bufnr)
			if current_path ~= state.path then
				complete(
					nil,
					reason == "too_large"
							and string.format(
								"File exceeds signs.max_file_bytes (%d bytes); native hunk commands are unavailable",
								opts().max_file_bytes
							)
						or nil
				)
				return M.refresh(bufnr, false)
			end
			if
				state.base_text ~= base
				or state.base_generation ~= generation
				or not vim.deep_equal(compare_text.identity(bufnr), identity)
				or vim.o.diffopt ~= diffopt
			then
				if not state.base_text and not state.unavailable_reason then
					return
				end
				return render(bufnr)
			end
			if diff_err then
				complete(nil, diff_err)
				return util.notify(diff_err, vim.log.levels.WARN)
			end
			if not supported then
				return render(bufnr)
			end
			apply(diff.text_hunks(vim.mpack.decode(packed), base, current))
		end)
		state.computing = work
		if not work then
			complete(nil, start_err)
			util.notify(start_err, vim.log.levels.WARN)
		end
		return false
	end
	apply(diff.compute_text_hunks(base, current))
	return true
end

local on_edit

local function ensure_state(bufnr, path)
	local state = buffers[bufnr]
	if state and state.path == path then
		return state
	end
	if state then
		clear(bufnr)
	end
	state = {
		path = path,
		generation = 0,
		base_generation = 0,
		base_lines = {},
		hunks = {},
		loading = false,
	}
	buffers[bufnr] = state
	vim.api.nvim_buf_attach(bufnr, false, {
		on_lines = function()
			if buffers[bufnr] ~= state then
				return true
			end
			if not state.lines_pending then
				state.lines_pending = true
				vim.schedule(util.safe_callback(function()
					state.lines_pending = nil
					if buffers[bufnr] == state and on_edit then
						on_edit(bufnr)
					end
				end))
			end
		end,
		on_detach = function()
			state.lines_pending = nil
		end,
	})
	return state
end

-- Only a running base change, which loads this first, needs the build reads.
local function build_reads()
	return require("lazyvcs.live_build_reads")
end

local function matches_change(change, state)
	local _, cached_root = backends.resolve_cached(state.path)
	local root = state.root or cached_root
	local path_identity = build_reads().path_identity
	local path = path_identity(state.path, true, change.ignorecase)
	return (
		root and path_identity(root, false, change.ignorecase) == change.root
		or (not root and util.relative_literal_path(change.root, path, change.ignorecase) ~= nil)
	) and (not change.paths or change.paths[path] == true)
end

local function changing_base(state)
	for change in pairs(base_changes) do
		if matches_change(change, state) then
			return true
		end
	end
	return false
end

local function invalidate_base(bufnr, state, reason)
	if state.preview_pending then
		state.preview_pending.cancel()
	end
	for cancel in pairs(state.gitsigns_waiters or {}) do
		cancel(reason)
	end
	-- Base changes and gitsigns hand-offs retry a suspended base.
	state.unavailable_reason = nil
	state.failed_profile_key, state.unavailable_kind = nil, nil
	state.generation = (state.generation or 0) + 1
	state.base_generation = (state.base_generation or 0) + 1
	local job = state.job
	state.job, state.loading, state.loaded = nil, false, false
	state.base_text, state.base_lines, state.base_identity = nil, nil, nil
	state.current_text, state.rendered_identity, state.rendered_base = nil, nil, nil
	state.hunks = {}
	stop_timer(bufnr)
	if job then
		pcall(job.kill, job, 15)
	end
	retire_signs(bufnr, state)
end

local function suspend_base(bufnr, state, reason, profile_key, rejection)
	reason = reason or "VCS base is unavailable"
	invalidate_base(bufnr, state)
	state.computing = nil
	state.decorated_hunks, state.decorated_enabled = nil, nil
	state.unavailable_reason = reason
	state.failed_profile_key, state.unavailable_kind = profile_key, rejection
	notify_waiters(bufnr, state, { "load_waiters", "compute_waiters" }, nil, reason)
end

-- Release every continuation before abandoning a native load or diff worker.
delegate_to_gitsigns = function(bufnr, state, on_ready)
	local backend = backends.resolve_cached(state.path)
	if not defers_to_gitsigns(state.backend or (backend and backend.name), bufnr) then
		return false
	end
	if (state.native_holds or 0) > 0 or (state.notifying_waiters or 0) > 0 then
		-- Serve commands already using the native base before handing signs over.
		state.delegate_after_command = true
		if on_ready then
			local key = state.loading and "load_waiters" or "compute_waiters"
			state[key] = state[key] or {}
			state[key][#state[key] + 1] = on_ready
		end
		return true
	end
	state.delegate_after_command = nil
	state.delegated, state.native = true, nil
	local waiters = {}
	for _, key in ipairs({ "load_waiters", "compute_waiters", "base_waiters" }) do
		vim.list_extend(waiters, state[key] or {})
		state[key] = nil
	end
	state.computing = nil
	invalidate_base(bufnr, state)
	for _, waiter in ipairs(waiters) do
		util.safe_callback(waiter)(nil, "Git signs are delegated to gitsigns.nvim")
	end
	if on_ready then
		util.safe_callback(on_ready)(nil, "Git signs are delegated to gitsigns.nvim")
	end
	return true
end

function M.begin_base_change(root, paths)
	local change = build_reads().change(root, paths)
	base_changes[change] = true
	for buf, state in pairs(buffers) do
		if matches_change(change, state) then
			invalidate_base(buf, state, "base_changed")
		end
	end
	return change
end

function M.finish_base_change(change)
	if not base_changes[change] then
		return
	end
	base_changes[change] = nil
	for buf, state in pairs(buffers) do
		if matches_change(change, state) then
			invalidate_base(buf, state, "base_changed")
			if not changing_base(state) then
				state.gitsigns_refresh_needed = defers_to_gitsigns(state.backend or "git", buf) or nil
				local waiters = state.base_waiters or {}
				state.base_waiters = nil
				local awaiting = #waiters > 0 or state.load_waiters ~= nil or state.compute_waiters ~= nil
				if awaiting or opts().enabled then
					local ready
					if #waiters > 0 then
						ready = function(loaded, err)
							for _, waiter in ipairs(waiters) do
								util.safe_callback(waiter)(loaded, err)
							end
						end
					end
					M.refresh(buf, false, ready, awaiting)
				end
			end
		end
	end
end

function M.refresh(bufnr, reload_base, on_ready, native)
	bufnr = bufnr or vim.api.nvim_get_current_buf()
	if bufnr == 0 then
		bufnr = vim.api.nvim_get_current_buf()
	end
	local path, reason, skipped_path = supported_buffer(bufnr)
	if not path then
		local state = buffers[bufnr]
		if
			reason == "too_large"
			and state
			and state.path == skipped_path
			and ((state.native_holds or 0) > 0 or state.gitsigns_refresh_needed)
		then
			-- A delegated revert shares the native command hold and settlement waiters,
			-- but cannot load a native base. Preserve it across automatic refreshes.
			if (state.native_holds or 0) == 0 then
				invalidate_base(bufnr, state)
				state.native, state.delegated, state.computing = nil, nil, nil
				state.decorated_hunks, state.decorated_enabled = nil, nil
				state.skipped = true
			end
			if changing_base(state) then
				if on_ready then
					state.base_waiters = state.base_waiters or {}
					state.base_waiters[#state.base_waiters + 1] = on_ready
				end
			elseif on_ready then
				on_ready(state)
			end
			return
		end
		local too_large_err = reason == "too_large"
				and string.format(
					"File exceeds signs.max_file_bytes (%d bytes); native hunk commands are unavailable",
					opts().max_file_bytes
				)
			or nil
		clear(bufnr, too_large_err)
		if reason == "too_large" then
			ensure_state(bufnr, skipped_path).skipped = true
		end
		if on_ready then
			on_ready(nil, too_large_err)
		end
		return
	end

	local state = ensure_state(bufnr, path)
	if reload_base and state.preview_pending then
		state.preview_pending.cancel()
	end
	state.skipped = nil
	if changing_base(state) then
		if on_ready then
			state.base_waiters = state.base_waiters or {}
			state.base_waiters[#state.base_waiters + 1] = on_ready
		end
		return
	end
	if not native and delegate_to_gitsigns(bufnr, state, on_ready) then
		return
	end
	-- Autocmd reloads share the command's native ownership, including async callbacks.
	native = native or (state.native_holds or 0) > 0 or nil
	local profile, profile_err = compare_text.profile(bufnr)
	if not profile then
		clear(bufnr, profile_err)
		if on_ready then
			on_ready(nil, profile_err)
		end
		return
	end
	if on_ready then
		state.load_waiters = state.load_waiters or {}
		state.load_waiters[#state.load_waiters + 1] = on_ready
	end
	if state.loading and not reload_base then
		return state.job
	end
	state.native, state.delegated = native, nil
	on_ready = function(loaded, err)
		local keys = loaded and { "load_waiters" } or { "load_waiters", "compute_waiters" }
		notify_waiters(bufnr, state, keys, loaded, err)
	end
	if not reload_base and state.loaded and state.base_text and state.base_text.profile_key == profile.key then
		render(bufnr, state.load_waiters and on_ready or nil)
		return state
	end

	if state.job and type(state.job.kill) == "function" then
		pcall(state.job.kill, state.job, 15)
	end
	state.base_generation = state.base_generation + 1
	state.generation = state.generation + 1
	state.loaded = false
	local generation = state.generation
	state.loading = true
	local job = require("lazyvcs.backends.task").new()
	local resolved_backend = false
	local function loaded_impl(result, err, rejection)
		local live = buffers[bufnr]
		if not live or live ~= state or live.generation ~= generation then
			return
		end
		if not native and delegate_to_gitsigns(bufnr, live) then
			return
		end
		job:finish()
		local eligible, reason, skipped_path = supported_buffer(bufnr)
		local current_profile = compare_text.profile(bufnr)
		if
			not vim.api.nvim_buf_is_loaded(bufnr)
			or eligible ~= path
			or not current_profile
			or current_profile.key ~= profile.key
		then
			clear(bufnr, "Buffer decoding context changed while loading")
			if reason == "too_large" then
				ensure_state(bufnr, skipped_path).skipped = true
			end
			return
		end
		live.job = nil
		live.loading = false
		if not result then
			if resolved_backend then
				suspend_base(bufnr, live, err)
			else
				clear(bufnr, err)
			end
			if
				err
				and not rejection
				and err:match("tracked") == nil
				and not err:match("No Git or SVN working copy found")
				and not err:match("^Cancelled")
			then
				util.notify(err, vim.log.levels.DEBUG)
			end
			return
		end
		live.root = result.root
		live.relpath = result.relpath
		live.base_label = result.base_label
		local document, decode_err, decode_rejection = diff.decode_base(bufnr, result, opts().max_file_bytes)
		if not document then
			suspend_base(bufnr, live, decode_err, profile.key, decode_rejection)
			return
		end
		live.unavailable_reason = nil
		live.failed_profile_key, live.unavailable_kind = nil, nil
		live.base_text, live.base_lines = document, document.lines
		live.base_identity = result.base_identity
		live.loaded = true
		render(bufnr, state.load_waiters and on_ready or nil)
	end
	local loaded = util.safe_callback(loaded_impl)
	job:add(backends.resolve_async(
		path,
		util.safe_callback(function(backend, root, err)
			if not job:is_active() then
				return
			end
			if not backend then
				return loaded(nil, err)
			end
			resolved_backend = true
			state.backend = backend.name
			if not native and delegate_to_gitsigns(bufnr, state) then
				return
			end
			state.root = root
			if changing_base(state) then
				state.loading = false
				job:finish()
				state.job = nil
				if state.load_waiters then
					state.base_waiters = state.base_waiters or {}
					state.base_waiters[#state.base_waiters + 1] = on_ready
				end
				return
			end
			job:add(backends.load_base_async(path, loaded))
		end)
	))
	state.job = job
	return job
end

local function delegated_owner_available(bufnr, state)
	if not state or not state.delegated then
		return false
	end
	if defers_to_gitsigns(state.backend or "git", bufnr) then
		return true
	end
	state.delegated = nil
	return false
end

local function schedule(bufnr)
	if not opts().enabled or delegated_owner_available(bufnr, buffers[bufnr]) then
		return
	end
	stop_timer(bufnr)
	local timer = vim.uv.new_timer()
	if not timer then
		M.refresh(bufnr, false)
		return
	end
	timers[bufnr] = timer
	timer:start(
		opts().debounce_ms,
		0,
		vim.schedule_wrap(util.safe_callback(function()
			if timers[bufnr] ~= timer or not vim.api.nvim_buf_is_loaded(bufnr) then
				return
			end
			stop_timer(bufnr)
			M.refresh(bufnr, false)
		end))
	)
end

on_edit = function(bufnr)
	local state = buffers[bufnr]
	if opts().enabled and state and not state.unavailable_reason and not delegated_owner_available(bufnr, state) then
		schedule(bufnr)
	end
end

function M.current_state(bufnr)
	bufnr = bufnr or vim.api.nvim_get_current_buf()
	if bufnr == 0 then
		bufnr = vim.api.nvim_get_current_buf()
	end
	return buffers[bufnr]
end

-- Hunk commands load with the first one, not with the first file.
local hunks
local function hunk_command(name)
	return function(...)
		hunks = hunks
			or require("lazyvcs.signs_hunks").bind({
				buffers = buffers,
				augroup = function()
					return augroup
				end,
				changing_base = changing_base,
				clear = clear,
				defers_to_gitsigns = defers_to_gitsigns,
				ensure_state = ensure_state,
				hold_native = hold_native,
				-- Through M so a replaced refresh (tests) still sees command refreshes.
				refresh = function(...)
					return M.refresh(...)
				end,
				render = render,
				schedule = schedule,
				supported_buffer = supported_buffer,
			})
		return hunks[name](...)
	end
end

M.revert_hunk = hunk_command("revert_hunk")
M.stage_hunk = hunk_command("stage_hunk")
M.unstage_hunk = hunk_command("unstage_hunk")
M.jump_to_hunk = hunk_command("jump_to_hunk")
M.preview_diff = hunk_command("preview_diff")

function M.setup()
	if augroup then
		pcall(vim.api.nvim_del_augroup_by_id, augroup)
		augroup = nil
	end

	local attached = vim.tbl_keys(buffers)
	for _, bufnr in ipairs(attached) do
		clear(bufnr)
	end

	augroup = vim.api.nvim_create_augroup("lazyvcs_signs", { clear = true })
	-- GitSignsUpdate also fires after attach; its target can be a background buffer.
	vim.api.nvim_create_autocmd("User", {
		group = augroup,
		pattern = "GitSignsUpdate",
		callback = util.safe_callback(function(args)
			local buf = args.data and args.data.buffer or args.buf
			local state = buffers[buf]
			if state then
				state.gitsigns_refresh_needed = nil
			end
			if state and not state.skipped then
				delegate_to_gitsigns(buf, state)
			end
		end),
	})
	vim.api.nvim_create_autocmd({ "BufReadPost", "BufFilePost" }, {
		group = augroup,
		callback = util.safe_callback(function(args)
			if opts().enabled then
				M.refresh(args.buf, true)
			else
				clear(args.buf)
			end
		end),
	})
	vim.api.nvim_create_autocmd("BufEnter", {
		group = augroup,
		callback = util.safe_callback(function(args)
			-- Reuse the cached base on window changes; reload_base would spawn and cancel a VCS
			-- read on every switch.
			if opts().enabled then
				M.refresh(args.buf, false)
			end
		end),
	})
	vim.api.nvim_create_autocmd("BufWritePost", {
		group = augroup,
		callback = util.safe_callback(function(args)
			if opts().enabled then
				M.refresh(args.buf, true)
			else
				clear(args.buf)
			end
		end),
	})
	vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
		group = augroup,
		callback = util.safe_callback(function(args)
			on_edit(args.buf)
		end),
	})
	vim.api.nvim_create_autocmd("OptionSet", {
		group = augroup,
		pattern = "diffopt",
		callback = util.safe_callback(function()
			for buf, state in pairs(buffers) do
				state.rendered_identity = nil
				if opts().enabled and not state.unavailable_reason then
					schedule(buf)
				end
			end
		end),
	})
	vim.api.nvim_create_autocmd("OptionSet", {
		group = augroup,
		pattern = { "fileencoding", "fileformat", "bomb", "binary", "endofline", "endoffile", "fixendofline" },
		callback = util.safe_callback(function()
			local buf = vim.api.nvim_get_current_buf()
			local state = buffers[buf]
			local profile = state and state.failed_profile_key and compare_text.profile(buf)
			if
				opts().enabled
				and state
				and (not state.unavailable_reason or (profile and profile.key ~= state.failed_profile_key))
			then
				schedule(buf)
			end
		end),
	})

	vim.api.nvim_create_autocmd({ "BufUnload", "BufDelete", "BufWipeout" }, {
		group = augroup,
		callback = util.safe_callback(function(args)
			clear(args.buf)
		end),
	})

	if opts().enabled then
		local current = vim.api.nvim_get_current_buf()
		if not vim.tbl_contains(attached, current) then
			attached[#attached + 1] = current
		end
		for _, bufnr in ipairs(attached) do
			if vim.api.nvim_buf_is_loaded(bufnr) then
				M.refresh(bufnr, true)
			end
		end
	end
end

function M._test_state()
	return {
		buffers = buffers,
		namespace = ns_id,
		hunk_kind = hunk_kind,
	}
end

return require("lazyvcs.bootstrap").attach("lazyvcs.signs", M)
