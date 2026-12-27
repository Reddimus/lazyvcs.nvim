-- Live diff hunks: computes them against the base, reloads a stale base, and
-- runs the hunk jump and revert commands.
local backends = require("lazyvcs.backends")
local compare_text = require("lazyvcs.compare_text")
local diff = require("lazyvcs.diff")
local confirm = require("lazyvcs.source_control.confirm")
local state = require("lazyvcs.state")
local util = require("lazyvcs.util")
local M = {}

-- `deps.safe_callback` reports errors as lazyvcs.actions does, and
-- `deps.text_limit` bounds the buffer text a diff may capture.
function M.new(deps)
	local layout = require("lazyvcs.layout")
	local safe_callback, TEXT_LIMIT = deps.safe_callback, deps.text_limit
	local hunks = {}
	local refresh, reload_session

	refresh = function(bufnr, reuse)
		local session = state.get(bufnr)
		if not session or session.closing or session.phase ~= "active" or session.base_changing then
			return
		end

		if not session.readonly_comparison then
			local profile = compare_text.profile(session.editable_bufnr)
			if session.failed_profile_key and profile and session.failed_profile_key == profile.key then
				session.hunk_cache = nil
				session.hunks = {}
				return
			end
			local path_changed = util.buf_path(session.editable_bufnr) ~= session.source_path
			if
				session.base_invalid
				or not profile
				or not session.base_text
				or session.base_text.profile_key ~= profile.key
				or path_changed
			then
				session.hunk_cache = nil
				layout.clear_rail(session)
				session.hunks, session.base_invalid = {}, true
				if
					not path_changed
					and not session.refresh_job
					and (not session.reload_retry_at or vim.uv.now() >= session.reload_retry_at)
				then
					reload_session(session)
				end
				return
			end
		end
		local identity = compare_text.identity(session.editable_bufnr)
		local diffopt = vim.o.diffopt
		local cache = session.hunk_cache
		if
			reuse
			and identity
			and cache
			and cache.bufnr == bufnr
			and cache.path == session.source_path
			and cache.base == (session.base_text or session.base_lines)
			and cache.generation == session.base_generation
			and cache.hunks == session.hunks
			and cache.current == session.current_text
			and cache.diffopt == diffopt
			and vim.deep_equal(cache.identity, identity)
		then
			return
		end
		session.hunk_cache = nil
		local computed
		-- Keep what produced the hunks, so an unchanged refresh can reuse them.
		local function publish(result, base, generation, current)
			session.hunks = result
			session.hunk_cache = {
				bufnr = bufnr,
				path = session.source_path,
				base = base,
				generation = generation,
				identity = identity,
				diffopt = diffopt,
				current = current,
				hunks = result,
			}
			layout.refresh(session)
		end
		if not session.readonly_comparison then
			local current, err = compare_text.capture(session.editable_bufnr, TEXT_LIMIT)
			if not current then
				layout.clear_rail(session)
				session.hunks = {}
				if session.capture_error ~= err then
					session.capture_error = err
					util.notify(err, vim.log.levels.WARN)
				end
				return
			end
			session.capture_error = nil
			session.current_text = current
			local base, generation = session.base_text, session.base_generation
			local left, right = compare_text.serialize(base), compare_text.serialize(current)
			if #left + #right > 32768 and left ~= right then
				session.hunks, session.hunks_pending = {}, true
				session.diff_queue = session.diff_queue or require("lazyvcs.diff_work").latest()
				session.diff_queue:request(left, right, function(raw, failure)
					if
						state.get(bufnr) ~= session
						or session.closing
						or session.base_text ~= base
						or session.base_generation ~= generation
						or not util.buf_is_valid(bufnr)
					then
						return
					end
					if not vim.deep_equal(compare_text.identity(bufnr), identity) then
						return refresh(bufnr)
					end
					if vim.o.diffopt ~= diffopt then
						return refresh(bufnr)
					end
					session.hunks_pending = nil
					if not raw then
						return util.notify(failure or "Could not update live diff hunks", vim.log.levels.WARN)
					end
					publish(diff.text_hunks(raw, base, current), base, generation, current)
				end)
				return
			end
			session.hunks_pending = nil
			computed = diff.compute_text_hunks(session.base_text, current)
		elseif session.base_text and session.current_text then
			computed = diff.compute_text_hunks(session.base_text, session.current_text)
		else
			computed = diff.compute_hunks(session.base_lines, util.get_buf_lines(session.editable_bufnr))
		end
		publish(computed, session.base_text or session.base_lines, session.base_generation, session.current_text)
	end

	local function schedule_refresh(bufnr)
		local session = state.get(bufnr)
		if not session or session.closing or session.phase ~= "active" then
			return
		end

		session.refresh_tick = (session.refresh_tick or 0) + 1
		local tick = session.refresh_tick
		vim.defer_fn(function()
			local live = state.get(bufnr)
			if not live or live ~= session or live.closing or live.phase ~= "active" or live.refresh_tick ~= tick then
				return
			end
			safe_callback(refresh)(bufnr)
		end, session.opts.debounce_ms)
	end

	local function hunk_window(session)
		local win = vim.api.nvim_get_current_win()
		if
			vim.api.nvim_win_get_tabpage(win) == session.tabpage
			and vim.api.nvim_win_get_buf(win) == session.editable_bufnr
			and util.get_win_option(win, "diff")
		then
			return win
		end
		return session.editable_win
	end

	local function hunk_pane(session)
		local win = vim.api.nvim_get_current_win()
		if vim.api.nvim_win_get_tabpage(win) ~= session.tabpage then
			return nil
		end
		local buf = vim.api.nvim_win_get_buf(win)
		if win == session.base_win and buf == session.base_bufnr then
			return "base"
		end
		if buf == session.editable_bufnr and util.get_win_option(win, "diff") then
			return "editable"
		end
	end

	-- A sidebar row can show a different index from the buffer's signs.
	-- Stage the hunks on screen, including when gitsigns owns the gutter.
	function hunks.stage_comparison(session, context, operation, range)
		local comparison = session.comparison
		local function owns()
			return state.get(context.bufnr) == session
				and session.comparison == comparison
				and session.phase == "active"
				and not session.closing
				and not session.paused
				and not session.readonly_comparison
				and not session.refresh_job
				and not session.base_changing
				and not session.base_invalid
				and util.win_is_valid(context.winid)
				and util.get_win_option(context.winid, "diff")
		end
		local supported, err = diff.native_hunks_supported()
		if not supported or not comparison.git_dir or hunk_pane(session) ~= "editable" or not owns() then
			util.notify(err or "Hunk staging is unavailable in this comparison", vim.log.levels.WARN)
			return false
		end
		refresh(context.bufnr, true)
		if not owns() or session.hunks_pending or not session.hunk_cache then
			util.notify("Wait for the live diff to update before staging a hunk", vim.log.levels.WARN)
			return false
		end
		return require("lazyvcs.signs_stage").run(context, operation, range, {
			git_dir = comparison.git_dir,
			git_dir_stamp = comparison.git_dir_stamp,
			git_common_stamp = comparison.git_common_stamp,
			owns = owns,
			with_current_state = function(_, ready)
				return ready(session, function() end)
			end,
		})
	end

	function hunks.revert_hunk()
		if require("lazyvcs.compare_navigation").owns(require("lazyvcs.compare").current()) then
			util.notify("Hunk revert is unavailable in Compare", vim.log.levels.WARN)
			return false
		end
		local session = state.current()
		if not session then
			return require("lazyvcs.signs").revert_hunk()
		end
		if session.readonly_comparison then
			util.notify("This comparison is read-only", vim.log.levels.WARN)
			return false
		end

		if session.paused then
			util.notify(
				"Hunk revert is unavailable while the live diff is paused; select a supported file to resume",
				vim.log.levels.WARN
			)
			return false
		end
		if not vim.bo[session.editable_bufnr].modifiable then
			util.notify("Buffer is not modifiable; nothing was reverted", vim.log.levels.WARN)
			return false
		end
		local supported, unsupported = diff.native_hunks_supported()
		if not supported then
			util.notify(unsupported, vim.log.levels.WARN)
			return false
		end
		local pane = hunk_pane(session)
		if not pane then
			util.notify("Live diff panes changed; hunk revert is unavailable", vim.log.levels.WARN)
			return false
		end
		local action_win = hunk_window(session)
		local base_line = pane == "base" and vim.api.nvim_win_get_cursor(session.base_win)[1] or nil
		local function at_cursor(hunks, line)
			if not base_line then
				return diff.find_current_hunk(hunks, line)
			end
			local found = diff.find_current_hunk(diff.base_side(hunks), base_line)
			return found and found.original
		end
		local function can_mutate()
			return state.get(session.editable_bufnr) == session
				and not session.closing
				and session.phase == "active"
				and vim.bo[session.editable_bufnr].modifiable
				and not session.base_changing
				and (not base_line or (util.win_is_valid(session.base_win) and vim.api.nvim_win_get_buf(
					session.base_win
				) == session.base_bufnr and vim.api.nvim_win_get_tabpage(session.base_win) == session.tabpage))
				and util.win_is_valid(action_win)
				and vim.api.nvim_win_get_buf(action_win) == session.editable_bufnr
				and util.get_win_option(action_win, "diff")
				and util.win_is_valid(session.editable_win)
				and vim.api.nvim_win_get_buf(session.editable_win) == session.editable_bufnr
		end
		if not can_mutate() then
			util.notify("Wait for the live diff transfer to finish before reverting a hunk", vim.log.levels.WARN)
			return false
		end

		refresh(session.editable_bufnr, true)
		if session.hunks_pending then
			util.notify("Updating diff hunks; try again shortly", vim.log.levels.INFO)
			return false
		end
		local line = vim.api.nvim_win_get_cursor(action_win)[1]
		local hunk = at_cursor(session.hunks or {}, line)
		if not hunk then
			util.notify("No modified hunk at the cursor", vim.log.levels.WARN)
			return
		end
		local context = util.capture_buffer_context(action_win)
		if not context or context.bufnr ~= session.editable_bufnr then
			return false
		end
		local confirmed_base = vim.deepcopy(session.base_text)
		local confirmed_hunk = vim.deepcopy(hunk)
		local function context_is_unchanged()
			local supported_now, why = diff.native_hunks_supported()
			if not supported_now then
				util.notify(why, vim.log.levels.WARN)
				return false
			end
			if not can_mutate() or context.bufnr ~= session.editable_bufnr then
				return false
			end
			if not util.buffer_context_is_unchanged(context) then
				util.notify(
					"Hunk context changed while confirmation was open; nothing was reverted",
					vim.log.levels.WARN
				)
				return false
			end
			refresh(session.editable_bufnr, true)
			if session.base_invalid then
				return false
			end
			local current_hunk = at_cursor(session.hunks or {}, context.cursor[1])
			if
				not vim.deep_equal(session.base_text, confirmed_base)
				or not vim.deep_equal(current_hunk, confirmed_hunk)
			then
				util.notify("Hunk base changed while confirmation was open; nothing was reverted", vim.log.levels.WARN)
				return false
			end
			return true
		end

		return confirm.mutation(
			{ prompt = "Revert hunk under cursor?", before_confirm = context_is_unchanged },
			function()
				if not context_is_unchanged() then
					return false
				end
				local function reset()
					if not context_is_unchanged() then
						return false
					end
					local ok, result = pcall(vim.api.nvim_win_call, action_win, function()
						diff.reset_text_hunk(
							session.editable_bufnr,
							confirmed_base,
							session.current_text,
							confirmed_hunk
						)

						schedule_refresh(session.editable_bufnr)
						return true
					end)
					if not ok then
						util.notify(
							"Could not revert hunk: " .. tostring(result):gsub("[\r\n]+", " "),
							vim.log.levels.WARN
						)
						return false
					end
					return result
				end
				if not session.base_identity then
					return reset()
				end
				return backends.validate_editable_base_async(
					context.path,
					session.base_identity,
					util.safe_callback(function(valid, err)
						if state.get(session.editable_bufnr) ~= session or session.closing then
							return
						end
						if not valid then
							session.hunks = {}
							session.base_invalid = true
							reload_session(session)
							return util.notify(err or "Hunk base is no longer editable", vim.log.levels.WARN)
						end
						reset()
					end),
					{ index_at_root = session.comparison ~= nil }
				)
			end
		)
	end

	function hunks.jump_to_hunk(direction)
		if require("lazyvcs.compare").jump_to_hunk(direction) then
			return
		end
		local session = state.current()
		if not session then
			return require("lazyvcs.signs").jump_to_hunk(direction)
		end

		local supported, why = diff.native_hunks_supported()
		if not supported then
			util.notify(why, vim.log.levels.WARN)
			return
		end

		local pane = hunk_pane(session)
		local action_win = pane and hunk_window(session) or nil
		if not pane or not action_win then
			util.notify("Live diff panes changed; hunk navigation is unavailable", vim.log.levels.WARN)
			return
		end
		local function panes_valid()
			return not session.closing
				and session.phase == "active"
				and util.win_is_valid(action_win)
				and vim.api.nvim_win_get_buf(action_win) == session.editable_bufnr
				and (
					pane ~= "base"
					or (
						util.win_is_valid(session.base_win)
						and vim.api.nvim_win_get_buf(session.base_win) == session.base_bufnr
					)
				)
		end
		if not panes_valid() then
			util.notify("Live diff panes changed; hunk navigation is unavailable", vim.log.levels.WARN)
			return
		end

		refresh(session.editable_bufnr, true)
		if session.hunks_pending then
			util.notify("Updating diff hunks; try again shortly", vim.log.levels.INFO)
			return
		end
		if not panes_valid() then
			util.notify("Live diff panes changed; hunk navigation is unavailable", vim.log.levels.WARN)
			return
		end
		local hunks = session.hunks or {}
		if #hunks == 0 then
			util.notify("No hunks in the current buffer", vim.log.levels.INFO)
			return
		end

		local base = pane == "base"
		if base then
			local line = vim.api.nvim_win_get_cursor(session.base_win)[1]
			local target = diff.find_neighbor_hunk(diff.base_side(hunks), line, direction)
			if target then
				vim.cmd("normal! m'")
				diff.focus_hunk(session.base_win, session.base_bufnr, target)
				diff.focus_hunk(action_win, session.editable_bufnr, target.original)
			end
			return
		end
		local line = vim.api.nvim_win_get_cursor(action_win)[1]
		local hunk = diff.find_neighbor_hunk(hunks, line, direction)
		vim.api.nvim_win_call(action_win, function()
			vim.cmd("normal! m'")
		end)
		diff.focus_hunk(action_win, session.editable_bufnr, hunk)
	end

	reload_session = function(session)
		if not session or session.closing or session.phase ~= "active" then
			return
		end
		if not session.readonly_comparison and util.buf_path(session.editable_bufnr) ~= session.source_path then
			return
		end
		if session.refresh_job and type(session.refresh_job.kill) == "function" then
			pcall(session.refresh_job.kill, session.refresh_job, 15)
		end
		session.base_generation = (session.base_generation or 0) + 1
		local generation = session.base_generation
		local profile = compare_text.profile(session.editable_bufnr)
		local source_path = util.buf_path(session.editable_bufnr)
		local function loaded_impl(result, err)
			local live = state.get(session.editable_bufnr)
			if not live or live ~= session or live.closing or live.base_generation ~= generation then
				return
			end
			live.refresh_job = nil
			local pending = state.peek_pending_transfer(live.editable_win)
			if live.phase ~= "active" and pending and pending.session == live and pending.detached then
				pending.refresh_completion = function()
					loaded_impl(result, err)
				end
				return
			end
			local current_profile = compare_text.profile(live.editable_bufnr)
			if not current_profile or not profile or util.buf_path(live.editable_bufnr) ~= source_path then
				return
			end
			if current_profile.key ~= profile.key then
				if live.phase == "active" then
					return reload_session(live)
				end
				return
			end
			if not result then
				live.hunks, live.base_invalid = {}, true
				local message = err or "Could not refresh the VCS comparison base"
				live.reload_retry_at = vim.uv.now() + 3000
				if live.reload_error ~= message then
					live.reload_error = message
					util.notify(message, vim.log.levels.WARN)
				end
				return
			end
			live.reload_error, live.reload_retry_at = nil, nil
			if live.comparison then
				live.comparison = result
				live.left_label = result.left.label
				live.right_label = result.right.label
				result.base_label = result.left.label
				result.base_lines = result.left.lines or {}
				result.base_encoding = result.left.base_encoding
				result.base_bytes = result.left.bytes
					or (result.left.source and result.left.source.kind == "empty" and "" or nil)
				if live.readonly_comparison and util.buf_is_valid(live.editable_bufnr) then
					local rail = require("lazyvcs.absent_rail")
					live.rail_text = rail.text_lines(result.left.lines or {})
						and rail.text_lines(result.right.lines or {})
					vim.bo[live.editable_bufnr].modifiable = true
					vim.bo[live.editable_bufnr].readonly = false
					vim.api.nvim_buf_set_lines(live.editable_bufnr, 0, -1, false, result.right.lines or {})
					live.base_text, live.current_text = result.left.document, result.right.document
					if live.current_text then
						vim.bo[live.editable_bufnr].endofline = live.current_text.eol
						vim.bo[live.editable_bufnr].fixendofline = false
					end
					vim.bo[live.editable_bufnr].modifiable = false
					vim.bo[live.editable_bufnr].readonly = true
				end
			end
			if not live.comparison then
				local backend = backends.resolve_cached(live.source_path, { display_only = true })
				if backend then
					live.backend = backend.name
				end
			end
			live.root = result.root
			live.relpath = result.relpath
			live.base_label = result.base_label
			if not live.readonly_comparison then
				local document, decode_err = diff.decode_base(live.editable_bufnr, result, TEXT_LIMIT)
				if not document then
					live.hunks, live.base_invalid = {}, true
					live.failed_profile_key = profile.key
					util.notify(decode_err, vim.log.levels.WARN)
					return
				end
				live.base_text, live.base_lines = document, document.lines
				if live.comparison then
					live.comparison.left.bytes = nil
				end
				live.base_invalid = false
				live.failed_profile_key = nil
			else
				live.base_lines = result.base_lines
			end
			live.base_identity = result.base_identity
			live.presence = result.presence
			if util.buf_is_valid(live.base_bufnr) then
				vim.bo[live.base_bufnr].modifiable = true
				vim.bo[live.base_bufnr].readonly = false
				vim.api.nvim_buf_set_lines(live.base_bufnr, 0, -1, false, live.base_lines)
				if live.base_text then
					vim.bo[live.base_bufnr].endofline = live.base_text.eol
					vim.bo[live.base_bufnr].fixendofline = false
				end
				vim.bo[live.base_bufnr].modifiable = false
				vim.bo[live.base_bufnr].readonly = true
			end
			refresh(live.editable_bufnr)
		end
		local loaded = safe_callback(loaded_impl)
		if session.comparison then
			session.refresh_job = backends.load_diff_target_async(session.comparison, loaded)
		else
			session.refresh_job = backends.load_base_async(session.source_path, loaded)
		end
	end

	hunks.refresh, hunks.reload_session, hunks.schedule_refresh = refresh, reload_session, schedule_refresh
	return hunks
end

return M
