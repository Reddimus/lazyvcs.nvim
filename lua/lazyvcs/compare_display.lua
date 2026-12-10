-- What Compare's two panes show: builds a display from a preview, installs it
-- as one transaction that rolls back on failure, and keeps an editable
-- worktree buffer's hunks and the file list current while it changes.
local util = require("lazyvcs.util")
local view = require("lazyvcs.compare_view")
local highlighting = require("lazyvcs.highlighting")
local navigation = require("lazyvcs.compare_navigation")
local config = require("lazyvcs.config")
local buffers = require("lazyvcs.compare_buffers")
local worktree = require("lazyvcs.compare_worktree")
local rail = require("lazyvcs.absent_rail")
local panes = require("lazyvcs.compare_panes")
local M = {}
local worktree_event
local write, display = view.write, view.display
local schedule, close, valid, alive, panes_usable =
	panes.schedule, panes.close, panes.valid, panes.alive, panes.panes_usable
local capture, restore, bind, is_shown, selected =
	panes.capture, panes.restore, panes.bind, panes.is_shown, panes.selected
local preview_options, set_label, resize, message, labels, show_slot =
	panes.preview_options, panes.set_label, panes.resize, panes.message, panes.labels, panes.show_slot

local set_panes
set_panes = rail.guard(function(s, next_display)
	if
		not panes_usable(s, next_display.pane_epoch)
		or next_display.generation ~= s.generation
		or next_display.preview_generation ~= s.preview_generation
	then
		return "stale"
	end
	if not next_display.routing_win and (s.transitioning or s.router and s.router.busy()) then
		s.deferred_display = next_display
		return "deferred"
	end
	rail.release(s)
	local before = {
		left = s.left,
		right = s.right,
		mode = s.mode,
		result = s.preview_result,
		presence = s.presence,
		item = s.shown_item,
		stamp = s.preview_stamp,
		text_views = s.text_views,
		display = s.display,
		navigation = s.navigation,
		intent = s.navigation_intent,
		left_label = s.left_label,
		right_label = s.right_label,
		views = { capture(s.leftwin), capture(s.rightwin) },
		worktree = s.worktree,
		capture_failed_record = s.capture_failed_record,
	}
	local borrowed = {}
	for _, win in ipairs({ s.leftwin, s.rightwin }) do
		local buf = vim.api.nvim_win_get_buf(win)
		if not buffers.is_managed(buf) and borrowed[buf] == nil then
			borrowed[buf] = vim.bo[buf].bufhidden
			vim.bo[buf].bufhidden = "hide"
		end
	end
	local acquired_worktree
	local presentation = {}
	for _, buf in ipairs({ s.message_left, s.message_right }) do
		presentation[buf] = { lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false), ft = vim.bo[buf].filetype }
	end
	local function check()
		assert(panes_usable(s, next_display.pane_epoch), "Comparison panes changed during installation")
	end
	-- Show `buf` in a pane. An autocommand must not have shown another buffer.
	local function install(win, buf, redirected)
		panes.release_pane_buffer(s, win, buf)
		show_slot(s, win, buf)
		check()
		assert(vim.api.nvim_win_get_buf(win) == buf, redirected or "Comparison installation was redirected")
	end
	s.transitioning, s.swapping = true, (s.swapping or 0) + 1
	local ok, err = pcall(function()
		check()
		if next_display.routing_win then
			local win = next_display.routing_win
			local buf = win == s.sidewin and s.sidebar or win == s.leftwin and s.left or s.right
			show_slot(s, win, buf)
			check()
			assert(vim.api.nvim_win_get_buf(win) == buf, "Comparison restoration was redirected")
			if win == s.sidewin then
				panes.sidebar_options(s)
				view.labels(s)
			else
				preview_options(s, win)
				set_label(s, win, win == s.leftwin and s.left_label or s.right_label, buf)
			end
			bind(s, buf)
			if s.mode == "text" then
				vim.api.nvim_win_call(s.leftwin, function()
					vim.cmd("diffupdate")
				end)
			end
			local saved = next_display.views or {}
			for index, pane in ipairs({ s.leftwin, s.rightwin, s.sidewin }) do
				if vim.api.nvim_win_get_buf(pane) == ({ s.left, s.right, s.sidebar })[index] then
					restore(pane, saved[index])
				end
			end
			return
		end
		local d = next_display
		local left, right = s.message_left, s.message_right
		local result, item = d.result, d.item
		local text_views = d.text_views
		if d.mode == "metadata" and s.mode == "text" then
			text_views = { capture(s.leftwin), capture(s.rightwin) }
		end
		for _, win in ipairs({ s.leftwin, s.rightwin }) do
			if s.rail and s.rail.win == win then
				rail.release(s)
			end
			highlighting.release(win)
			if panes.owns_shown(s, win) then
				util.diff_off(win)
			end
		end
		local next_worktree
		if
			d.mode == "text"
			and result
			and not (item.kind == "dir" or item.property_only or result.right_label == "SUBMODULE / DIRECTORY")
		then
			local acquire_error
			next_worktree, acquire_error = worktree.acquire(s, item, result, function(kind, record)
				worktree_event(s, kind, record)
			end)
			local acquired_result = next_worktree and acquire_error or nil
			if not next_worktree and type(acquire_error) == "string" then
				s.worktree_errors = s.worktree_errors or {}
				if s.worktree_errors[item.relpath] ~= acquire_error then
					s.worktree_errors[item.relpath] = acquire_error
					util.notify(acquire_error, vim.log.levels.WARN)
				end
			end
			acquired_worktree = next_worktree
			if next_worktree then
				result = assert(worktree.result(next_worktree, result, acquired_result))
			end
			local pair = buffers.store(s, item, next_worktree and result or result.disk_result or result)
			left, right = pair.left, next_worktree and next_worktree.buf or pair.right
			if next_worktree then
				vim.bo[left].tabstop = vim.bo[right].tabstop
				vim.bo[left].vartabstop = vim.bo[right].vartabstop
			end
		end
		install(s.leftwin, left)
		install(s.rightwin, right)
		check()
		if left == s.message_left then
			write(left, d.left or {})
			write(right, d.right or {})
			vim.bo[left].filetype, vim.bo[right].filetype = d.left_ft or "", d.right_ft or ""
			check()
		end
		s.worktree = next_worktree
		if next_worktree then
			local current = worktree.capture(next_worktree)
			if current then
				s.capture_failed_record = nil
				result = assert(worktree.result(next_worktree, result, current))
				local pair = buffers.store(s, item, result)
				if left ~= pair.left then
					left = pair.left
					panes.release_pane_buffer(s, s.leftwin, left)
					show_slot(s, s.leftwin, left)
					check()
				end
				d.right_label = (vim.bo[right].modified and "WORKTREE (unsaved)" or "WORKTREE") .. " | " .. item.relpath
			elseif vim.api.nvim_buf_is_valid(next_worktree.buf) and not next_worktree.deleted then
				s.capture_failed_record = next_worktree
				d.right_label = (vim.bo[right].modified and "WORKTREE (unsaved)" or "WORKTREE")
					.. " | "
					.. item.relpath
					.. " | hunks unavailable"
			else
				s.worktree = nil
				if s.capture_failed_record == next_worktree then
					s.capture_failed_record = nil
				end
				result = result.disk_result or result
				local fallback_pair = buffers.store(s, item, result)
				left, right = fallback_pair.left, fallback_pair.right
				for _, slot in ipairs({ { s.leftwin, left }, { s.rightwin, right } }) do
					if vim.api.nvim_win_get_buf(slot[1]) ~= slot[2] then
						install(slot[1], slot[2])
					end
				end
				if acquired_worktree == next_worktree then
					acquired_worktree = nil
				end
				worktree.release(s, next_worktree)
			end
		end
		s.left, s.right, s.mode = left, right, d.mode
		s.preview_result, s.shown_item, s.preview_stamp, s.text_views = result, item, d.stamp, text_views
		s.presence = d.mode == "text" and result and result.presence or nil
		if item then
			rail.identity(
				s,
				table.concat({ s.base or "", s.snapshot and s.snapshot.revision or "", item.relpath }, "\0")
			)
		end
		if not d.keep_labels then
			local left_label, right_label = d.left_label or "", d.right_label or ""
			if d.mode == "text" and result then
				left_label, right_label = require("lazyvcs.diff_labels").labels(
					left_label,
					right_label,
					result.left_label,
					s.presence,
					result.left_document,
					result.right_document
				)
			end
			labels(s, left_label, right_label)
		end
		preview_options(s, s.leftwin)
		preview_options(s, s.rightwin)
		bind(s, left)
		bind(s, right)
		if d.mode == "text" then
			vim.api.nvim_win_call(s.leftwin, function()
				vim.cmd("diffupdate")
			end)
			if s.text_views then
				restore(s.leftwin, s.text_views[1])
				restore(s.rightwin, s.text_views[2])
				s.text_views = nil
			end
		end
		check()
		s.display = d
		local documents = result and { result.left_document, result.right_document }
		local changed_documents = d.mode == "text"
			and s.navigation
			and not vim.deep_equal(s.navigation.documents, documents)
		if d.load_navigation or changed_documents then
			if changed_documents and s.file_views then
				s.file_views[item.relpath] = nil
			end
			navigation.load(s, result, item)
			local remembered = s.file_views and s.file_views[item.relpath]
			if
				remembered
				and (not result.loaded or result.loaded.text)
				and remembered.profile_key ~= result.profile_key
			then
				s.file_views[item.relpath], remembered = nil, nil
				d.saved_views, d.saved_reviewed = nil, nil
			end
			if not d.saved_views and remembered and remembered.old_path == item.old_path then
				if s.mode == "metadata" then
					s.text_views = vim.deepcopy(remembered.views)
				else
					restore(s.leftwin, remembered.views[1])
					restore(s.rightwin, remembered.views[2])
				end
				navigation.restore(s, remembered, d.stamp)
			end
			if d.saved_views and s.mode == "text" then
				restore(s.leftwin, d.saved_views[1])
				restore(s.rightwin, d.saved_views[2])
				if remembered then
					navigation.restore(s, remembered, d.stamp)
				end
			end
			if (d.saved_views and s.mode == "text") or d.saved_reviewed ~= nil then
				s.navigation.reviewed = d.saved_reviewed == true
			end
		end
		view.marker(s)
		buffers.trim(s)
		worktree.trim_jumps(s)
	end)
	if not ok then
		local rolled_back = pcall(function()
			check()
			install(s.leftwin, before.left, "Comparison rollback was redirected")
			install(s.rightwin, before.right, "Comparison rollback was redirected")
			local previous_pair = before.item and s.buffer_cache.pairs[before.item.relpath]
			if
				before.result
				and previous_pair
				and previous_pair.left == before.left
				and previous_pair.right == before.right
			then
				buffers.store(s, before.item, before.result)
			end
			for buf, value in pairs(presentation) do
				write(buf, value.lines)
				vim.bo[buf].filetype = value.ft
			end
			s.worktree = before.worktree
			s.capture_failed_record = before.capture_failed_record
			s.left, s.right, s.mode = before.left, before.right, before.mode
			s.preview_result, s.shown_item, s.preview_stamp = before.result, before.item, before.stamp
			s.presence = before.presence
			s.text_views, s.display = before.text_views, before.display
			s.navigation, s.navigation_intent = before.navigation, before.intent
			s.left_label, s.right_label = before.left_label, before.right_label
			set_label(s, s.leftwin, before.left_label, s.left)
			set_label(s, s.rightwin, before.right_label, s.right)
			preview_options(s, s.leftwin)
			preview_options(s, s.rightwin)
			restore(s.leftwin, before.views[1])
			restore(s.rightwin, before.views[2])
		end)
		if not rolled_back then
			panes.invalidate_panes(s)
			s.preview_result, s.mode, s.presence = nil, "message", nil
			schedule(function()
				local closed, close_err = pcall(close, s)
				if not closed then
					util.notify(tostring(close_err):gsub("%s+", " "), vim.log.levels.ERROR)
				end
			end)
		end
	end
	for buf, hidden in pairs(borrowed) do
		if vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].bufhidden == "hide" then
			vim.bo[buf].bufhidden = hidden
		end
	end
	if ok then
		if before.worktree ~= s.worktree then
			worktree.release(s, before.worktree)
		end
	elseif acquired_worktree and acquired_worktree ~= before.worktree then
		worktree.release(s, acquired_worktree)
	end
	s.transitioning, s.swapping = false, s.swapping - 1
	if not ok then
		util.notify("Could not update comparison: " .. tostring(err):gsub("%s+", " "), vim.log.levels.ERROR)
		return "stale", tostring(err)
	end
	if next_display.load_navigation then
		s.navigation_intent = next_display.intent
		navigation.complete(s, next_display.intent)
	end
	if s.deferred_display and not s.pending_transition then
		s.pending_transition = true
		schedule(function()
			s.pending_transition = false
			if s.closed or not s.deferred_display then
				return
			end
			if not s.transitioning and (not s.router or not s.router.busy()) then
				local deferred = s.deferred_display
				s.deferred_display = nil
				if deferred then
					set_panes(s, deferred)
				end
			end
		end)
	end
	schedule(function()
		if alive(s) then
			resize(s)
		end
	end)
	return "installed"
end)

-- Show text instead of a preview: labels and lines for each pane.
local function show_message(s, value)
	value.mode = "message"
	return set_panes(s, panes.pane_request(s, value))
end
local function failure(s, err)
	navigation.cancel(s)
	s.navigation = nil
	message(s, "Comparison unavailable")
	show_message(s, {
		left_label = "Comparison unavailable",
		right_label = "Recovery",
		left = util.split_text_lines(tostring(err)),
		right = s.context and {
			":LazyVCS compare base: choose another base",
			":LazyVCS compare refresh: retry",
			":LazyVCS compare close: close",
		} or { ":LazyVCS compare refresh: retry", ":LazyVCS compare close: close" },
	})
end
local function file_stamp(path)
	local stat = vim.uv.fs_lstat(path)
	return stat and table.concat({ stat.type, stat.size, stat.mtime.sec, stat.mtime.nsec, stat.mode }, ":") or "missing"
end
local function result_display(s, result, item, mode)
	local d =
		{ mode = mode or "text", result = result, item = item, text_views = s.text_views, stamp = s.preview_stamp }
	if d.mode == "metadata" then
		d.left = result.properties or result.details or { "No metadata or property changes for this path." }
		if result.properties and result.details then
			d.left = vim.list_extend(vim.deepcopy(result.details), result.properties)
		end
		d.right = { ":LazyVCS compare metadata: return to text" }
		d.left_ft = result.properties and "diff" or ""
		d.left_label, d.right_label = "METADATA / PROPERTIES: " .. item.relpath, "Return to text"
	else
		d.left, d.right, d.left_ft = result.left, result.right, "diff"
		d.left_label = result.left_label .. " | " .. (item.old_path or item.relpath)
		d.right_label = result.right_label .. " | " .. item.relpath
	end
	return panes.pane_request(s, d)
end
local preview
local function show_result(s, mode)
	if s.preview_result and s.shown_item then
		if mode == "text" and s.preview_result.loaded and not s.preview_result.loaded.text then
			return preview(s, s.shown_item, "text")
		end
		set_panes(s, result_display(s, s.preview_result, s.shown_item, mode))
	end
end
preview = function(s, item, mode, saved_views, intent, saved_reviewed)
	item = item or selected(s)
	if not item or not s.snapshot then
		return
	end
	navigation.remember(s)
	s.preview_generation = (s.preview_generation or 0) + 1
	panes.cancel(s, "preview_job")
	navigation.cancel(s)
	s.navigation, s.preview_mode = nil, mode or "text"
	local generation, epoch = s.preview_generation, s.pane_epoch or 0
	if s.worktree_deleted ~= item.relpath then
		s.worktree_deleted = nil
	end
	local path = s.root .. "/" .. item.relpath
	local stamp = file_stamp(path)
	show_message(s, {
		item = item,
		left_label = "Loading: " .. item.relpath,
		right_label = "SAVED WORKTREE",
		left = { "Loading " .. display(item.relpath) .. "..." },
	})
	s.navigation_intent = intent
	s.preview_job = s.provider.preview(s.snapshot, item, function(result, err)
		if not panes_usable(s, epoch) or generation ~= s.preview_generation then
			return
		end
		s.preview_job = nil
		if result and (not result.loaded or result.loaded.text) and stamp ~= file_stamp(path) then
			result, err = nil, "File changed during preview; use :LazyVCS compare refresh"
		end
		if not result then
			navigation.cancel(s)
			show_message(s, {
				item = item,
				left_label = "Preview unavailable: " .. item.relpath,
				right_label = "SAVED WORKTREE",
				left = vim.list_extend({ "Preview unavailable" }, util.split_text_lines(tostring(err))),
			})
			return
		end
		if s.preview_mode == "text" and result.loaded and not result.loaded.text then
			return preview(s, item, "text", saved_views, s.navigation_intent, saved_reviewed)
		end
		local d = result_display(s, result, item, s.preview_mode)
		d.stamp, d.load_navigation, d.intent = stamp, true, s.navigation_intent
		d.saved_views, d.saved_reviewed = saved_views, saved_reviewed
		s.navigation_intent = nil
		set_panes(s, d)
	end, { mode = mode or "text", editable = s.editable })
end
local function update_worktree(s, record)
	if not alive(s) or s.worktree ~= record or s.mode ~= "text" or not s.preview_result then
		return
	end
	if record.unloading then
		return
	end
	local current, why = worktree.capture(record)
	if not current then
		if not vim.api.nvim_buf_is_valid(record.buf) or record.deleted then
			return worktree_event(s, "deleted", record)
		end
		if s.worktree_diff then
			s.worktree_diff:close()
			s.worktree_diff = nil
		end
		s.navigation = { base = {}, saved = {}, reviewed = false, pending = true }
		s.right_label = display(
			"WORKTREE (unsaved) | " .. s.shown_item.relpath .. " | hunks unavailable: " .. (why or "unsupported text")
		):gsub("%%", "%%%%")
		set_label(s, s.rightwin, s.right_label, s.right)
		-- Shared buffers notify several views; each view owns its recovery state.
		s.capture_failed_record = record
		local capture_error = why or "Working buffer hunks are unavailable"
		if record.capture_error ~= capture_error then
			record.capture_error = capture_error
			util.notify(capture_error, vim.log.levels.WARN)
		end
		if s.rail then
			resize(s)
		end
		return
	end
	local recovered = s.capture_failed_record == record
	s.capture_failed_record = nil
	record.capture_error = nil
	local result = assert(worktree.result(record, s.preview_result, current))
	if result.profile_key ~= s.preview_result.profile_key then
		if set_panes(s, result_display(s, result, s.shown_item, "text")) ~= "installed" then
			return
		end
		result = s.preview_result
	end
	s.preview_result = result
	-- Clear stale navigation while one worker coalesces edits off the UI thread.
	s.navigation = { base = {}, saved = {}, reviewed = s.navigation and s.navigation.reviewed or false, pending = true }
	s.worktree_diff = s.worktree_diff or require("lazyvcs.diff_work").latest()
	local tick, item, version, diffopt =
		vim.api.nvim_buf_get_changedtick(record.buf), s.shown_item, record.version, vim.o.diffopt
	local text = require("lazyvcs.compare_text")
	s.worktree_diff:request(text.serialize(result.left_document), text.serialize(current), function(raw, failure)
		if
			not alive(s)
			or s.worktree ~= record
			or s.preview_result ~= result
			or record.version ~= version
			or not vim.api.nvim_buf_is_valid(record.buf)
			or vim.api.nvim_buf_get_changedtick(record.buf) ~= tick
		then
			return
		end
		if vim.o.diffopt ~= diffopt then
			return update_worktree(s, record)
		end
		if not raw then
			return util.notify(failure or "Could not update comparison hunks", vim.log.levels.WARN)
		end
		local hunks = require("lazyvcs.diff").text_hunks(raw, result.left_document, current)
		local reviewed = s.navigation and s.navigation.reviewed
		navigation.load(s, result, item, hunks)
		s.navigation.reviewed = reviewed == true
	end)
	local left_label, right_label = require("lazyvcs.diff_labels").labels(
		result.left_label .. " | " .. (s.shown_item.old_path or s.shown_item.relpath),
		(vim.bo[record.buf].modified and "WORKTREE (unsaved)" or "WORKTREE") .. " | " .. s.shown_item.relpath,
		result.left_label,
		s.presence,
		result.left_document,
		current
	)
	labels(s, left_label, right_label)
	if recovered then
		resize(s)
	end
end

local function summarize_items(s, items)
	local added, deleted, unknown = 0, 0, 0
	for _, item in ipairs(items) do
		if item.added and item.deleted then
			added, deleted = added + item.added, deleted + item.deleted
		else
			unknown = unknown + 1
		end
	end
	s.uncounted = unknown > 0 and unknown or nil
	message(s, #items == 0 and "No saved changes" or string.format("%d paths +%d -%d", #items, added, deleted))
end

local function refresh_worktree_list(s, record)
	if not s.snapshot then
		return
	end
	panes.cancel(s, "worktree_list_job")
	local snapshot, generation, epoch = s.snapshot, s.generation, s.pane_epoch or 0
	s.worktree_list_generation = (s.worktree_list_generation or 0) + 1
	local request = s.worktree_list_generation
	s.worktree_list_job = s.provider.list(snapshot, s.include_untracked, function(items, err)
		if s.worktree_list_generation ~= request then
			return
		end
		s.worktree_list_job = nil
		if not panes_usable(s, epoch) or s.snapshot ~= snapshot or s.generation ~= generation then
			return
		end
		if not items then
			return util.notify(err or "Could not refresh comparison files", vim.log.levels.WARN)
		end
		local chosen = selected(s)
		s.items = items
		for _, item in ipairs(items) do
			if is_shown(s, item) then
				s.shown_item = item
				break
			end
		end
		buffers.reconcile(s, snapshot, items)
		navigation.reconcile(s, snapshot, items)
		summarize_items(s, items)
		if chosen and s.row_by_path[chosen.relpath] and panes.sidebar_shown(s) then
			vim.api.nvim_win_set_cursor(s.sidewin, { s.row_by_path[chosen.relpath], 0 })
		end
		view.marker(s)
		update_worktree(s, record)
	end)
end

worktree_event = function(s, kind, record)
	if not alive(s) or s.worktree ~= record then
		return
	end
	if kind == "unloading" then
		s.reload_reviewed = s.navigation and s.navigation.reviewed
		s.navigation = nil
		return
	end
	if kind == "deleted" then
		s.reload_reviewed = nil
		local item = s.shown_item
		if not item then
			return
		end
		if not valid(s.rightwin) then
			if not valid(s.sidewin) or not valid(s.leftwin) then
				return close(s)
			end
			local focused = vim.api.nvim_get_current_win()
			s.swapping = (s.swapping or 0) + 1
			local swap_ok, swap_err = pcall(vim.api.nvim_win_call, s.leftwin, function()
				vim.cmd(s.stacked and "rightbelow split" or "rightbelow vsplit")
				s.rightwin = vim.api.nvim_get_current_win()
				s.right = s.message_right
				util.show_win_buffer(s.rightwin, s.right)
			end)
			s.swapping = math.max(0, s.swapping - 1)
			if not swap_ok then
				error(swap_err, 0)
			end
			s.panes_invalid = nil
			if valid(focused) then
				vim.api.nvim_set_current_win(focused)
			end
		end
		-- Buffer-removal plugins may preserve the pane by showing an alternate.
		-- Accept that settled destination before loading the snapshot, so the
		-- picker router cannot defer recovery behind its own obsolete request.
		if s.router then
			s.router.cancel()
		end
		s.right = vim.api.nvim_win_get_buf(s.rightwin)
		s.worktree_deleted = item.relpath
		s.worktree = nil
		worktree.release(s, record)
		preview(s, item, "text")
		resize(s)
		return
	end
	if kind == "reloaded" then
		-- A native reload invalidates both text bindings and encoding metadata.
		record.retained = true
		local views = { capture(s.leftwin), capture(s.rightwin) }
		local reviewed = s.reload_reviewed
		s.reload_reviewed = nil
		return preview(s, s.shown_item, "text", views, nil, reviewed)
	end
	if kind == "saved" then
		update_worktree(s, record)
		refresh_worktree_list(s, record)
	else
		if s.mode == "text" then
			s.navigation =
				{ base = {}, saved = {}, reviewed = s.navigation and s.navigation.reviewed or false, pending = true }
		end
		s.worktree_update_record = record
		if s.worktree_update_pending then
			return
		end
		s.worktree_update_pending = true
		vim.defer_fn(
			panes.protected(function()
				s.worktree_update_pending = false
				local latest = s.worktree_update_record
				s.worktree_update_record = nil
				update_worktree(s, latest)
			end),
			config.get().debounce_ms
		)
	end
end

local function open_item_preview(s, item, intent)
	if is_shown(s, item) and s.preview_result then
		if s.preview_result.loaded and not s.preview_result.loaded.text then
			preview(s, item, "text", nil, intent)
			return true
		end
		if s.mode ~= "text" then
			show_result(s, "text")
		end
		navigation.complete(s, intent)
		return true
	elseif is_shown(s, item) and s.preview_job then
		s.preview_mode = "text"
	else
		preview(s, item, "text", nil, intent)
	end
end

local function request_preview(s, kind)
	local item = panes.target(s)
	navigation.cancel(s)
	if not item then
		return
	end
	local intent = kind ~= "preview" and navigation.intent(s, item, kind) or nil
	if s.worktree_deleted == item.relpath and kind == "review" then
		s.worktree_deleted = nil
		return preview(s, item, "text", nil, intent)
	end
	return open_item_preview(s, item, intent)
end

-- Show a snapshot buffer's file, at `position`, as a picker or jump selected it.
local function select_snapshot(s, resource, position)
	local index = s.rows_cache and s.rows_cache.by_path[resource.pair.path]
	if not index then
		return
	end
	local item = s.items[index]
	if panes.sidebar_shown(s) then
		vim.api.nvim_win_set_cursor(s.sidewin, { s.row_by_path[item.relpath], 0 })
	end
	local intent = navigation.intent(s, item, "native")
	intent.position, intent.side = position, resource.side
	preview(s, item, "text", nil, intent)
end
-- Rereading a cached snapshot buffer (:edit) loads its file again. The shown
-- display follows only while that file is still the one under review.
local function reload(s, resource)
	local pair = resource.pair
	local index = s.rows_cache and s.rows_cache.by_path[pair.path]
	if not index then
		return
	end
	if not s.snapshot or not s.items[index] then
		return util.notify("Comparison is refreshing; the snapshot is unchanged", vim.log.levels.INFO)
	end
	if pair.reload_job then
		pair.reload_job:cancel()
	end
	local generation, item, version = s.generation, s.items[index], pair.version
	local preview_generation = s.preview_generation
	local epoch = s.pane_epoch or 0
	local path = s.root .. "/" .. item.relpath
	local stamp = file_stamp(path)
	pair.reload_generation = (pair.reload_generation or 0) + 1
	local reload_generation = pair.reload_generation
	pair.reload_job = s.provider.preview(s.snapshot, item, function(result, err)
		if pair.reload_generation ~= reload_generation then
			return
		end
		pair.reload_job = nil
		if not panes_usable(s, epoch) or s.generation ~= generation or s.buffer_cache.pairs[pair.path] ~= pair then
			return
		end
		local ok, update_err = pcall(function()
			if pair.version ~= version then
				buffers.trim(s)
				return
			end
			if result and stamp ~= file_stamp(path) then
				result, err = nil, "File changed during reload; use :LazyVCS compare refresh"
			end
			if result then
				if
					not (
						s.preview_result
						and s.shown_item
						and s.shown_item.relpath == item.relpath
						and s.mode == "text"
					)
				then
					buffers.store(s, item, result)
				end
				if
					preview_generation == s.preview_generation
					and s.display
					and s.display.preview_generation == preview_generation
					and s.preview_result
					and s.shown_item
					and s.shown_item.relpath == item.relpath
				then
					local reviewed = s.navigation and s.navigation.reviewed
					local d = result_display(s, result, item, s.mode)
					d.stamp, d.load_navigation = stamp, true
					d.saved_views = { capture(s.leftwin), capture(s.rightwin) }
					d.saved_reviewed = reviewed
					set_panes(s, d)
				end
			else
				util.notify(err, vim.log.levels.WARN)
			end
			buffers.trim(s)
		end)
		if not ok then
			util.notify(tostring(update_err):gsub("[\r\n]+", " "), vim.log.levels.ERROR)
		end
	end, { mode = "text", editable = s.editable })
end

M.set_panes, M.show_message, M.failure = set_panes, show_message, failure
M.show_result, M.preview, M.update_worktree, M.summarize_items = show_result, preview, update_worktree, summarize_items
M.worktree_event, M.open_item_preview, M.request_preview = worktree_event, open_item_preview, request_preview
M.select_snapshot, M.reload = select_snapshot, reload
return M
