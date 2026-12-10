-- Hunk commands for signs: revert, stage, jump and preview. Buffers gitsigns.nvim
-- owns go through its API; the rest use the signs engine in lazyvcs.signs.
local backends = require("lazyvcs.backends")
local compare_text = require("lazyvcs.compare_text")
local compat = require("lazyvcs.compat")
local diff = require("lazyvcs.diff")
local confirm = require("lazyvcs.source_control.confirm")
local util = require("lazyvcs.util")
local runtime = require("lazyvcs.process_runtime")
local start_diff_work = require("lazyvcs.diff_work").start
local M = {}

local preview_workers = {}
-- Engine internals from lazyvcs.signs, which calls M.bind once while loading.
local buffers, augroup, changing_base, clear, defers_to_gitsigns, ensure_state
local hold_native, refresh, render, schedule, supported_buffer

function M.bind(engine)
	buffers, augroup, changing_base = engine.buffers, engine.augroup, engine.changing_base
	clear, defers_to_gitsigns, ensure_state = engine.clear, engine.defers_to_gitsigns, engine.ensure_state
	hold_native, refresh, render = engine.hold_native, engine.refresh, engine.render
	schedule, supported_buffer = engine.schedule, engine.supported_buffer
	return M
end

local function gitsigns_api()
	local bufnr = vim.api.nvim_get_current_buf()
	local path = util.buf_path(bufnr)
	local backend = path and backends.resolve_cached(path) or nil
	if not backend or not defers_to_gitsigns(backend.name, bufnr) then
		return nil
	end
	return package.loaded.gitsigns
end

local function gitsigns_method(method)
	local gitsigns = gitsigns_api()
	local fn = gitsigns and gitsigns[method]
	return type(fn) == "function" and fn or nil
end

local function call_gitsigns(method, ...)
	local fn = gitsigns_method(method)
	if not fn then
		return false
	end
	return (pcall(fn, ...))
end

local function with_unchanged_buffer(context, callback)
	if not util.buffer_context_is_unchanged(context) then
		util.notify("Hunk context changed while confirmation was open; nothing was reverted", vim.log.levels.WARN)
		return false
	end

	local ok, result = pcall(vim.api.nvim_win_call, context.winid, callback)
	if not ok then
		util.notify("Unable to restore the confirmed hunk context", vim.log.levels.WARN)
		return false
	end
	return result
end

local function with_current_state(context, on_ready, asynchronous, on_failure)
	local bufnr = context.bufnr
	local path = supported_buffer(bufnr)
	local state = path and ensure_state(bufnr, path)
	if not state then
		refresh(bufnr, true, function(_, err)
			util.notify(err or "No VCS signs state for the current buffer", vim.log.levels.WARN)
		end, true)
		return true
	end
	local release = hold_native(bufnr, state)
	local result = false
	local function ready(loaded, err)
		if loaded and vim.api.nvim_get_current_win() == context.winid and util.buffer_context_is_unchanged(context) then
			local ok, value = pcall(on_ready, loaded, release)
			if not asynchronous or not ok then
				release()
			end
			if not ok then
				error(value)
			end
			result = value
		else
			release()
			if not loaded and on_failure and on_failure(state.unavailable_kind) then
				return
			end
			if not loaded or err then
				util.notify(err or "No VCS signs state for the current buffer", vim.log.levels.WARN)
			end
		end
	end
	local profile = compare_text.profile(bufnr)
	if state.loaded and profile and state.base_text and state.base_text.profile_key == profile.key then
		local completed = render(bufnr, ready)
		if completed and result ~= nil then
			return result
		end
		return true
	end
	refresh(bufnr, true, ready, true)
	return true
end

-- Index settlement precedes gitsigns' debounced watcher. Share one deadline
-- between the refresh request and its buffer-specific update event.
local function after_gitsigns_refresh(context, state, release, on_ready)
	local bufnr = context.bufnr
	if
		buffers[bufnr] ~= state
		or vim.api.nvim_get_current_win() ~= context.winid
		or not util.buffer_context_is_unchanged(context)
	then
		release()
		return false
	end
	local gs = package.loaded.gitsigns
	local timer = vim.uv.new_timer()
	local autocmd, finished, cancel
	local function finish(refreshed)
		if finished then
			return
		end
		finished = true
		if state.gitsigns_waiters then
			state.gitsigns_waiters[cancel] = nil
		end
		util.close_timer(timer)
		if autocmd then
			pcall(vim.api.nvim_del_autocmd, autocmd)
		end
		if not refreshed or package.loaded.gitsigns ~= gs then
			release()
			return
		end
		local ok, err = pcall(on_ready)
		if not ok then
			release()
			error(err, 0)
		end
	end
	cancel = function(reason)
		if finished then
			return
		end
		finish(false)
		if reason == "base_changed" then
			util.notify("Hunk base changed while waiting; nothing was reverted", vim.log.levels.WARN)
		end
	end
	state.gitsigns_waiters = state.gitsigns_waiters or {}
	state.gitsigns_waiters[cancel] = true
	local function timeout()
		if finished then
			return
		end
		-- Keep the freshness mark: without native validation, a retry could reset
		-- against hunks gitsigns computed from the previous base.
		cancel()
		util.notify(
			"gitsigns.nvim has not refreshed its hunks, so nothing was reverted; retry after its signs update",
			vim.log.levels.WARN
		)
	end
	if not timer then
		timeout()
		return false
	end
	local ok, err = pcall(function()
		autocmd = vim.api.nvim_create_autocmd("User", {
			group = augroup(),
			pattern = "GitSignsUpdate",
			callback = util.safe_callback(function(args)
				if (args.data and args.data.buffer or args.buf) == bufnr then
					finish(true)
				end
			end),
		})
		timer:start(2000, 0, vim.schedule_wrap(util.safe_callback(timeout)))
		-- The public API refreshes all attached buffers; only this buffer's update
		-- releases the wait. Install the listener before calling it.
		if type(gs) == "table" and type(gs.refresh) == "function" then
			vim.api.nvim_buf_call(bufnr, gs.refresh)
		end
	end)
	if not ok then
		cancel()
		util.notify("Unable to refresh gitsigns.nvim hunks: " .. tostring(err), vim.log.levels.WARN)
		return false
	end
	return true
end

-- Match gitsigns' all-or-nothing DOS normalization, preserving an unterminated
-- last line (and LF base blobs) when it has no CR to strip.
local function strip_gitsigns_cr(lines)
	for i = 1, #lines - 1 do
		if lines[i]:sub(-1) ~= "\r" then
			return lines
		end
	end
	local result = {}
	for i, line in ipairs(lines) do
		result[i] = line:sub(-1) == "\r" and line:sub(1, -2) or line
	end
	return result
end

-- Only the native size limit is bypassed; gitsigns still owns eligibility and hunks.
local function revert_large_gitsigns_hunk(context)
	local bufnr = context.bufnr
	local state = ensure_state(bufnr, context.path)
	if state.large_revert_pending then
		util.notify("A hunk revert is already pending for this buffer", vim.log.levels.WARN)
		return false
	end
	state.skipped = true
	local release_native = hold_native(bufnr, state)
	local function release()
		if state.large_revert_pending == release then
			state.large_revert_pending = nil
		end
		release_native()
	end
	state.large_revert_pending = release
	local function ready()
		if
			buffers[bufnr] ~= state
			or vim.api.nvim_get_current_win() ~= context.winid
			or not util.buffer_context_is_unchanged(context)
		then
			release()
			return false
		end
		local gs = gitsigns_api()
		if not gs then
			release()
			util.notify("Unable to read gitsigns.nvim hunk state", vim.log.levels.WARN)
			return false
		end
		local ok, hunks = pcall(gs.get_hunks, bufnr)
		if not ok or type(hunks) ~= "table" then
			release()
			util.notify("Unable to read gitsigns.nvim hunk state", vim.log.levels.WARN)
			return false
		end
		local selected
		for _, hunk in ipairs(hunks) do
			if
				diff.find_current_hunk(
					{ {
						current_start = hunk.added.start,
						current_count = hunk.added.count,
					} },
					context.cursor[1]
				)
			then
				selected = vim.deepcopy(hunk)
				break
			end
		end
		if not selected then
			release()
			util.notify("No modified gitsigns hunk at the cursor", vim.log.levels.WARN)
			return false
		end
		local confirmed_generation = state.base_generation
		local confirmed_hunks = vim.deepcopy(hunks)
		local function context_is_unchanged()
			local current_ok, current_hunks = pcall(gs.get_hunks, bufnr)
			local unchanged = util.buffer_context_is_unchanged(context)
				and buffers[bufnr] == state
				and not changing_base(state)
				and state.base_generation == confirmed_generation
				and package.loaded.gitsigns == gs
				and defers_to_gitsigns("git", bufnr)
				and current_ok
				and vim.deep_equal(current_hunks, confirmed_hunks)
			if not unchanged then
				release()
				util.notify(
					"Hunk context or base changed while confirmation was open; nothing was reverted",
					vim.log.levels.WARN
				)
			end
			return unchanged
		end
		local confirmed, result = pcall(confirm.mutation, {
			prompt = "Revert hunk under cursor?",
			before_confirm = context_is_unchanged,
		}, function()
			if not context_is_unchanged() then
				return false
			end
			local reverted = with_unchanged_buffer(context, function()
				local added, removed = selected.added, selected.removed
				local added_lines, removed_lines = vim.deepcopy(added.lines), vim.deepcopy(removed.lines)
				if vim.bo[bufnr].fileformat == "dos" then
					added_lines, removed_lines = strip_gitsigns_cr(added_lines), strip_gitsigns_cr(removed_lines)
				end
				local start_row = added.count == 0 and added.start or math.max(added.start - 1, 0)
				local end_row = start_row + added.count
				local line_count = vim.api.nvim_buf_line_count(bufnr)
				if start_row == 0 and vim.bo[bufnr].bomb then
					if added_lines[1] then
						added_lines[1] = added_lines[1]:gsub("^\239\187\191", "")
					end
					if removed_lines[1] then
						removed_lines[1] = removed_lines[1]:gsub("^\239\187\191", "")
					end
				end
				if
					#added.lines ~= added.count
					or #removed.lines ~= removed.count
					or start_row < 0
					or end_row > line_count
					or not vim.deep_equal(vim.api.nvim_buf_get_lines(bufnr, start_row, end_row, false), added_lines)
				then
					util.notify("Reported hunk no longer matches the buffer; nothing was reverted", vim.log.levels.WARN)
					return false
				end
				local base_eol
				local empty = context.text_identity.empty
				-- A final empty physical row supplies a serialized newline without 'eol'.
				local trailing_empty = not vim.bo[bufnr].endofline
					and end_row == line_count - 1
					and vim.api.nvim_buf_get_lines(bufnr, end_row, -1, false)[1] == ""
				if trailing_empty and added.count > 0 then
					end_row = line_count
				end
				if end_row == line_count or (empty and added.count == 0 and start_row == 0) then
					if
						added.count > 0
						and (added.no_nl_at_eof or false) ~= not (vim.bo[bufnr].endofline or trailing_empty)
					then
						util.notify("Reported hunk EOF state changed; nothing was reverted", vim.log.levels.WARN)
						return false
					end
					base_eol = not removed.no_nl_at_eof
				end
				if empty and added.count == 0 and start_row == 0 then
					end_row = -1
				end
				diff.reset_hunk_lines(bufnr, start_row, end_row, removed_lines, base_eol)
				return true
			end)
			release()
			return reverted
		end, release)
		if not confirmed then
			release()
			error(result, 0)
		end
		return result
	end
	if changing_base(state) then
		state.base_waiters = state.base_waiters or {}
		state.base_waiters[#state.base_waiters + 1] = function()
			return after_gitsigns_refresh(context, state, release, ready)
		end
		return true
	end
	if state.gitsigns_refresh_needed then
		return after_gitsigns_refresh(context, state, release, ready)
	end
	return ready()
end

local function revert_hunk(context)
	if not context then
		return false
	end

	local bufnr = context.bufnr
	local _, reason = supported_buffer(bufnr)
	if reason == "too_large" and gitsigns_api() then
		return revert_large_gitsigns_hunk(context)
	end
	local function ready(state, release)
		if vim.api.nvim_get_current_win() ~= context.winid or not util.buffer_context_is_unchanged(context) then
			release()
			return false
		end
		local line = context.cursor[1]
		local hunk = diff.find_current_hunk(state.hunks or {}, line)
		if not hunk then
			util.notify("No modified hunk at the cursor", vim.log.levels.WARN)
			release()
			return
		end
		local confirmed_generation = state.base_generation
		local confirmed_base = vim.deepcopy(state.base_text)
		local confirmed_identity = vim.deepcopy(state.base_identity)
		local confirmed_hunk = vim.deepcopy(hunk)
		local function release_on_error(callback)
			return function(...)
				local ok, result = pcall(callback, ...)
				if not ok then
					release()
					error(result, 0)
				end
				return result
			end
		end
		local function context_is_unchanged()
			if not util.buffer_context_is_unchanged(context) then
				util.notify(
					"Hunk context changed while confirmation was open; nothing was reverted",
					vim.log.levels.WARN
				)
				return false
			end
			local live = buffers[bufnr]
			if live then
				render(bufnr)
			end
			local current_hunk = live and diff.find_current_hunk(live.hunks or {}, context.cursor[1]) or nil
			if
				live ~= state
				or not live.loaded
				or live.base_generation ~= confirmed_generation
				or not vim.deep_equal(live.base_text, confirmed_base)
				or not vim.deep_equal(live.base_identity, confirmed_identity)
				or not vim.deep_equal(current_hunk, confirmed_hunk)
			then
				util.notify("Hunk base changed while confirmation was open; nothing was reverted", vim.log.levels.WARN)
				return false
			end
			return true
		end
		local function on_confirm()
			if not context_is_unchanged() then
				release()
				return false
			end
			local function reset()
				if not context_is_unchanged() then
					release()
					return false
				end
				local result = with_unchanged_buffer(context, function()
					diff.reset_text_hunk(bufnr, confirmed_base, state.current_text, confirmed_hunk)
					schedule(bufnr)
					return true
				end)
				release()
				return result
			end
			if not state.base_identity then
				return reset()
			end
			return backends.validate_editable_base_async(
				context.path,
				state.base_identity,
				util.safe_callback(release_on_error(function(valid, err)
					if buffers[bufnr] ~= state or state.base_generation ~= confirmed_generation then
						util.notify(
							"Hunk base changed while confirmation was open; nothing was reverted",
							vim.log.levels.WARN
						)
						release()
						return
					end
					if not valid then
						clear(bufnr)
						release()
						return util.notify(err or "Hunk base is no longer editable", vim.log.levels.WARN)
					end
					reset()
				end))
			)
		end
		return confirm.mutation(
			{
				prompt = "Revert hunk under cursor?",
				before_confirm = release_on_error(function()
					local valid = context_is_unchanged()
					if not valid then
						release()
					end
					return valid
				end),
			},
			release_on_error(on_confirm),
			function()
				release()
				return false
			end
		)
	end
	return with_current_state(context, ready, true, function(rejection)
		if rejection == "too_large" and gitsigns_api() then
			return revert_large_gitsigns_hunk(context)
		end
		return false
	end)
end

local function jump_to_hunk(context, direction)
	if call_gitsigns("nav_hunk", direction) or call_gitsigns(direction == "next" and "next_hunk" or "prev_hunk") then
		return true
	end
	local bufnr = vim.api.nvim_get_current_buf()
	return with_current_state(context, function(state)
		local hunks = state.hunks or {}
		if #hunks == 0 then
			util.notify("No hunks in the current buffer", vim.log.levels.INFO)
			return
		end
		local line = vim.api.nvim_win_get_cursor(0)[1]
		vim.cmd("normal! m'")
		diff.focus_hunk(0, bufnr, diff.find_neighbor_hunk(hunks, line, direction))
	end)
end

local function show_preview(text)
	local lines = util.split_lines(text)
	if #lines == 0 then
		lines = { "No changes" }
	end

	local width = math.min(math.max(60, math.floor(vim.o.columns * 0.7)), vim.o.columns - 4)
	local height = math.min(math.max(10, #lines), vim.o.lines - 6)
	if width < 1 or height < 1 then
		return util.notify("Editor is too small for a diff preview", vim.log.levels.INFO)
	end
	local buf, win
	local ok, err = pcall(function()
		buf = vim.api.nvim_create_buf(false, true)
		vim.bo[buf].buftype = "nofile"
		vim.bo[buf].bufhidden = "wipe"
		vim.bo[buf].swapfile = false
		vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
		vim.bo[buf].filetype = "diff"
		vim.bo[buf].modifiable = false
		vim.bo[buf].readonly = true
		win = vim.api.nvim_open_win(buf, true, {
			relative = "editor",
			width = width,
			height = height,
			row = math.max(1, math.floor((vim.o.lines - height) / 2)),
			col = math.max(1, math.floor((vim.o.columns - width) / 2)),
			style = "minimal",
			border = "rounded",
			title = " LazyVCS Diff ",
		})
		util.unbind_window(win)
		util.set_win_option(win, "foldenable", false)
		local close_preview = util.safe_callback(function()
			if util.win_is_valid(win) then
				vim.api.nvim_win_close(win, true)
			end
		end)
		compat.keymap_set("n", "q", close_preview, { buffer = buf, silent = true, nowait = true })
		compat.keymap_set("n", "<Esc>", close_preview, { buffer = buf, silent = true, nowait = true })
	end)
	if not ok then
		if win and util.win_is_valid(win) then
			pcall(vim.api.nvim_win_close, win, true)
		end
		if buf and util.buf_is_valid(buf) then
			pcall(vim.api.nvim_buf_delete, buf, { force = true })
		end
		util.notify("Unable to open diff preview: " .. tostring(err), vim.log.levels.WARN)
	end
end

local function preview_request(context, loaded, release)
	local bufnr = context.bufnr
	local generation, base = loaded.base_generation, loaded.base_text
	local request = { context = context }
	function request.valid()
		return loaded.preview_pending == request
			and buffers[bufnr] == loaded
			and not runtime.is_shutting_down()
			and loaded.base_text == base
			and loaded.base_generation == generation
			and vim.api.nvim_get_current_win() == context.winid
			and util.buffer_context_is_unchanged(context)
	end
	local group = vim.api.nvim_create_augroup("lazyvcs_preview_" .. bufnr, { clear = true })
	loaded.preview_pending = request
	function request.cancel()
		if loaded.preview_pending ~= request then
			return
		end
		loaded.preview_pending = nil
		pcall(vim.api.nvim_del_augroup_by_id, group)
		release()
	end
	local configured, configure_err = pcall(function()
		vim.api.nvim_create_autocmd(
			{ "TextChanged", "TextChangedI", "BufLeave", "WinLeave", "BufFilePost", "BufUnload", "VimLeavePre" },
			{
				group = group,
				buffer = bufnr,
				callback = util.safe_callback(request.cancel),
			}
		)
		vim.api.nvim_create_autocmd("WinClosed", {
			group = group,
			pattern = tostring(context.winid),
			callback = util.safe_callback(request.cancel),
		})
	end)
	if not configured then
		request.cancel()
		util.notify(configure_err, vim.log.levels.WARN)
		return nil
	end
	return request
end

local function preview_diff(context)
	local bufnr = context.bufnr
	local _, reason = supported_buffer(bufnr)
	if reason == "too_large" then
		local gs = gitsigns_api()
		if gs and type(gs.get_hunks) == "function" then
			local ok, hunks = pcall(gs.get_hunks, bufnr)
			if ok and type(hunks) == "table" then
				if #hunks == 0 then
					util.notify("No changes", vim.log.levels.INFO)
					return true
				end
				for _, h in ipairs(hunks) do
					if
						diff.find_current_hunk(
							{ { current_start = h.added.start, current_count = h.added.count } },
							context.cursor[1]
						)
					then
						return call_gitsigns("preview_hunk")
					end
				end
				util.notify("No hunk at the cursor", vim.log.levels.INFO)
				return true
			end
		end
	end
	local function queue_if_busy()
		local busy = preview_workers[bufnr]
		if not busy then
			return false
		end
		local state = buffers[bufnr]
		if state then
			local pending = state.preview_pending
			if pending and pending.valid() then
				return true
			end
			if pending then
				pending.cancel()
			end
			-- Queue only the context. A cancelled physical worker owns no command hold.
			busy.latest = preview_request(context, state, function() end)
		end
		return true
	end
	if queue_if_busy() then
		return true
	end
	return with_current_state(context, function(loaded, release)
		if queue_if_busy() then
			release()
			return true
		end
		local base, current = loaded.base_text, loaded.current_text
		local left, right = compare_text.serialize(base), compare_text.serialize(current)
		if #left + #right <= 32768 or left == right then
			release()
			return show_preview(compat.diff(left, right, { algorithm = "histogram", result_type = "unified" }))
		end
		local request = preview_request(context, loaded, release)
		if not request then
			return true
		end
		local work, err
		work, err = start_diff_work(left, right, "unified", function(supported, output, diff_err)
			if preview_workers[bufnr] == request then
				preview_workers[bufnr] = nil
			end
			if loaded.preview_work == work then
				loaded.preview_work = nil
			end
			local latest = request.latest
			if latest then
				local checked, valid = pcall(latest.valid)
				valid = checked and valid
				latest.cancel()
				request.cancel()
				if valid then
					preview_diff(latest.context)
				end
				return
			end
			local ok, valid = pcall(request.valid)
			request.cancel()
			if not ok then
				return util.notify(valid, vim.log.levels.WARN)
			end
			if not valid then
				return
			end
			if diff_err or not supported then
				return util.notify(
					diff_err or "Threaded diff is unavailable for a large native preview",
					vim.log.levels.WARN
				)
			end
			show_preview(output)
		end)
		loaded.preview_work = work
		preview_workers[bufnr] = work and request or nil
		if not work then
			request.cancel()
			util.notify(err, vim.log.levels.WARN)
		end
		return true
	end, true)
end

local function dispatch_command(operation, range)
	local context = util.capture_buffer_context()
	if
		not context
		or not context.path
		or not vim.api.nvim_buf_is_loaded(context.bufnr)
		or not util.is_real_file_buffer(context.bufnr)
	then
		util.notify("No supported VCS buffer", vim.log.levels.WARN)
		return false
	end
	local command
	local settled = false
	local state = supported_buffer(context.bufnr) and ensure_state(context.bufnr, context.path)
		or buffers[context.bufnr]
	if state and state.command and type(state.command.kill) == "function" then
		pcall(state.command.kill, state.command, 15)
		state.command = nil
	end
	local function dispatch(backend, _, err)
		if state and command ~= nil and state.command ~= command then
			return
		end
		if state and command ~= nil and state.command == command then
			state.command = nil
		end
		settled = true
		local current = buffers[context.bufnr]
		if
			(state and current ~= state or (not state and current ~= nil and current.path ~= context.path))
			or not vim.api.nvim_buf_is_loaded(context.bufnr)
			or vim.api.nvim_get_current_win() ~= context.winid
			or not util.buffer_context_is_unchanged(context)
		then
			return
		end
		if not backend then
			return util.notify(err or "No supported VCS buffer", vim.log.levels.WARN)
		end
		if operation == "revert" then
			return revert_hunk(context)
		elseif operation == "stage" or operation == "unstage" then
			if backend.name ~= "git" then
				return util.notify("SVN has no staging area; nothing was " .. operation .. "d", vim.log.levels.WARN)
			end
			return require("lazyvcs.signs_stage").run(context, operation, range, {
				buffers = buffers,
				with_current_state = with_current_state,
				gitsigns_stage = gitsigns_method("stage_hunk"),
			})
		elseif operation == "preview" then
			return preview_diff(context)
		end
		return jump_to_hunk(context, operation)
	end
	local backend = backends.resolve_cached(context.path)
	if backend then
		return dispatch(backend)
	end
	command = backends.resolve_async(context.path, util.safe_callback(dispatch))
	if state and not settled then
		state.command = command
	end
	return true
end

function M.revert_hunk()
	return dispatch_command("revert")
end

-- Compare panes show hunks against another base, so staging from them would
-- act on hunks the review does not show.
local function stage_command(operation, range)
	local compare = package.loaded["lazyvcs.compare"]
	if compare and require("lazyvcs.compare_navigation").owns(compare.current()) then
		util.notify("Hunk staging is unavailable in Compare", vim.log.levels.WARN)
		return false
	end
	return dispatch_command(operation, range)
end

---@param range? integer[] first and last buffer line; defaults to the cursor
function M.stage_hunk(range)
	return stage_command("stage", range)
end

---@param range? integer[] first and last buffer line; defaults to the cursor
function M.unstage_hunk(range)
	return stage_command("unstage", range)
end

function M.jump_to_hunk(direction)
	return dispatch_command(direction)
end

function M.preview_diff()
	return dispatch_command("preview")
end

return M
