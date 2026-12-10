-- Live diff events: per-session keymaps and autocmds, the shared global
-- autocmds, and the coalesced rebalance and scroll sync they trigger.
local compat = require("lazyvcs.compat")
local state = require("lazyvcs.state")
local util = require("lazyvcs.util")
local M = {}

-- `deps.actions` is lazyvcs.actions, whose commands the keymaps call. The rest
-- are its transfer, automatic close, refresh scheduling, and error reporting.
function M.new(deps)
	local layout = require("lazyvcs.layout")
	local actions, transfer, close_automatically = deps.actions, deps.transfer, deps.close_automatically
	local schedule_refresh, safe_callback = deps.schedule_refresh, deps.safe_callback
	local events = {}
	local global_augroup
	local source_attachments = {}
	local schedule_scroll_sync, schedule_rebalance, rebalance_tab, scroll_event_source

	local function clear_session_maps(session)
		require("lazyvcs.window_controls").unregister(session)
		session.maps_installed = false
	end

	schedule_rebalance = function(session)
		if not session or session.closing or session.phase ~= "active" then
			return
		end

		session.rebalance_tick = (session.rebalance_tick or 0) + 1
		local tick = session.rebalance_tick
		vim.defer_fn(function()
			local live = state.get(session.editable_bufnr)
			if not live or live ~= session or live.closing or live.phase ~= "active" or live.rebalance_tick ~= tick then
				return
			end
			safe_callback(layout.rebalance)(live)
		end, 20)
	end

	-- Coalesce scroll gestures, then sync 20 ms after the last event. Earlier syncs feed a
	-- moving relative offset back into scrollbind and misalign the panes.
	schedule_scroll_sync = function(session, source_win)
		if not session or session.closing or session.phase ~= "active" then
			return
		end

		session.scroll_sync_tick = (session.scroll_sync_tick or 0) + 1
		local tick = session.scroll_sync_tick
		vim.defer_fn(function()
			local live = state.get(session.editable_bufnr)
			if
				not live
				or live ~= session
				or live.closing
				or live.phase ~= "active"
				or live.scroll_sync_tick ~= tick
			then
				return
			end
			safe_callback(layout.sync_scroll)(live, source_win)
		end, 20)
	end

	local function has_scroll_delta(entry)
		return entry
			and (
				(entry.topline or 0) ~= 0
				or (entry.topfill or 0) ~= 0
				or (entry.leftcol or 0) ~= 0
				or (entry.skipcol or 0) ~= 0
			)
	end

	-- Choose the authoritative pane from WinScrolled window-ID entries. The optional windows
	-- field supports pre-shaped callers.
	scroll_event_source = function(session, event)
		if not session then
			return nil
		end

		local windows = (event or {}).windows or event or {}
		local editable_scrolled = has_scroll_delta(windows[tostring(session.editable_win)])
		local base_scrolled = has_scroll_delta(windows[tostring(session.base_win)])

		-- Exactly one pane moved. This is the case Vim deliberately does not handle:
		-- the wheel over a window without cursor focus ignores 'scrollbind'
		-- (:h scrollbind-quickadj), so the moved pane is authoritative.
		if base_scrolled and not editable_scrolled then
			return session.base_win
		end
		if editable_scrolled and not base_scrolled then
			return session.editable_win
		end

		-- Both moved, which is what 'scrollbind' does when the focused pane scrolls.
		if base_scrolled and editable_scrolled then
			-- With wrapped alignment, keep native binding. Extra syncbind applies a drifting
			-- relative offset that padding cannot correct.
			if require("lazyvcs.align").is_active(session) then
				return nil
			end

			-- Without wrapping there is no drift, and following the focused pane
			-- corrects the topfill and sub-line offsets that returning nil here used
			-- to decline silently.
			local current = vim.api.nvim_get_current_win()
			if current == session.editable_win or current == session.base_win then
				return current
			end
			return session.editable_win
		end

		return nil
	end

	rebalance_tab = function(tabpage)
		for _, session in ipairs(state.list()) do
			if
				not session.closing
				and util.win_is_valid(session.editable_win)
				and util.win_is_valid(session.base_win)
			then
				local editable_tab = vim.api.nvim_win_get_tabpage(session.editable_win)
				local base_tab = vim.api.nvim_win_get_tabpage(session.base_win)
				if editable_tab == tabpage and base_tab == tabpage then
					schedule_rebalance(session)
				end
			end
		end
	end

	local function set_session_maps(session)
		if not session.opts.session_keymaps then
			return
		end
		local maps = session.opts.keymaps
		local close = { { key = maps.close, callback = actions.close, desc = "lazyvcs close diff view" } }
		local base = vim.deepcopy(close)
		local function key_identity(key)
			return key and key ~= false and vim.api.nvim_replace_termcodes(key, true, true, true) or nil
		end
		if key_identity(maps.close) ~= key_identity("<leader>q") then
			base[#base + 1] = { key = "<leader>q", callback = actions.close, desc = "lazyvcs close diff view" }
		end
		for _, definition in ipairs(base) do
			if definition.key and definition.key ~= false then
				compat.keymap_set("n", definition.key, definition.callback, {
					buffer = session.base_bufnr,
					silent = true,
					desc = definition.desc,
				})
			end
		end
		local source = vim.list_extend(vim.deepcopy(close), {
			{ key = maps.next_hunk, callback = actions.next_hunk, desc = "lazyvcs next hunk" },
			{ key = maps.prev_hunk, callback = actions.prev_hunk, desc = "lazyvcs previous hunk" },
		})
		if not session.readonly_comparison and not session.paused then
			source[#source + 1] =
				{ key = maps.revert_hunk, callback = actions.revert_hunk, desc = "lazyvcs revert current hunk" }
		end
		require("lazyvcs.window_controls").register(
			session,
			function(win, buf)
				if session.closing or session.phase == "closed" or vim.w[win].lazyvcs_compare then
					return
				end
				-- A paused view can share a buffer and tab with another view's window.
				local owner = state.for_window(win)
				if owner and owner ~= session then
					return
				end
				if win == session.base_win and buf == session.base_bufnr then
					return base
				end
				-- Other diff windows on the buffer, such as splits of the editable
				-- window, belong to the view that owns the buffer. A paused view owns
				-- none, so it claims only its own windows.
				if
					buf == session.editable_bufnr
					and (
						win == session.editable_win
						or (
							vim.wo[win].diff
							and vim.api.nvim_win_get_tabpage(win) == session.tabpage
							and state.get(buf) == session
						)
					)
				then
					return session.phase == "active" and source or close
				end
			end,
			10,
			function(win)
				return state.for_window(win) == session
			end
		)
		session.maps_installed = true
	end

	local function has_pending_transfer(bufnr)
		for _, pending in pairs(state.pending_transfers) do
			if pending.editable_bufnr == bufnr or pending.target_bufnr == bufnr then
				return true
			end
		end
		return false
	end

	local function attach_source(session, reattach)
		if
			not session.paused
			and not session.readonly_comparison
			and not source_attachments[session.editable_bufnr]
		then
			source_attachments[session.editable_bufnr] = vim.api.nvim_buf_attach(session.editable_bufnr, false, {
				on_lines = safe_callback(function(_, bufnr)
					local live = state.get(bufnr)
					if live and live.editable_bufnr == bufnr and not live.closing then
						schedule_refresh(bufnr)
						return
					end
					if not has_pending_transfer(bufnr) then
						source_attachments[bufnr] = nil
						return true
					end
				end),
				on_detach = safe_callback(function(_, bufnr)
					source_attachments[bufnr] = nil
					local live = state.get(bufnr)
					if live and live.editable_bufnr == bufnr then
						transfer.detached(live)
					end
				end),
			})
			-- A reload detaches the source; refresh hunks against the reloaded text.
			if reattach then
				schedule_refresh(session.editable_bufnr)
			end
		end
	end

	local function attach_session(session)
		attach_source(session)
		session.augroup = vim.api.nvim_create_augroup("lazyvcs_view_" .. session.view_id, { clear = true })

		vim.api.nvim_create_autocmd("OptionSet", {
			group = session.augroup,
			pattern = { "fileencoding", "fileformat", "bomb", "binary", "endofline", "endoffile", "fixendofline" },
			callback = safe_callback(function()
				if vim.api.nvim_get_current_buf() == session.editable_bufnr then
					if session.paused then
						transfer.retry(session)
					else
						schedule_refresh(session.editable_bufnr)
					end
				end
			end),
		})
		vim.api.nvim_create_autocmd("OptionSet", {
			group = session.augroup,
			pattern = {
				"wrap",
				"linebreak",
				"breakindent",
				"breakindentopt",
				"showbreak",
				"tabstop",
				"vartabstop",
				"diffopt",
			},
			callback = safe_callback(function(args)
				if state.get(session.editable_bufnr) ~= session or session.closing then
					return
				end
				for _, pane in ipairs({ session.editable_win, session.base_win }) do
					local buf = pane == session.editable_win and session.editable_bufnr or session.base_bufnr
					if not util.win_is_valid(pane) or vim.api.nvim_win_get_buf(pane) ~= buf then
						return
					end
				end
				if args.match == "diffopt" then
					session.hunk_cache = nil
					schedule_refresh(session.editable_bufnr)
				elseif
					(args.match == "tabstop" or args.match == "vartabstop")
					and vim.api.nvim_get_current_buf() == session.editable_bufnr
				then
					vim.bo[session.base_bufnr][args.match] = vim.bo[session.editable_bufnr][args.match]
				end
				local win = vim.api.nvim_get_current_win()
				if
					args.match == "diffopt"
					or (args.match == "showbreak" and vim.v.option_type == "global")
					or win == session.editable_win
					or win == session.base_win
				then
					require("lazyvcs.align").schedule(session)
				end
			end),
		})

		vim.api.nvim_create_autocmd("BufFilePost", {
			group = session.augroup,
			buffer = session.editable_bufnr,
			callback = safe_callback(function()
				if session.paused then
					return transfer.retry(session)
				end
				session.base_invalid, session.hunks = true, {}
				vim.schedule(safe_callback(function()
					close_automatically(session)
				end))
			end),
		})
		if session.paused then
			vim.api.nvim_create_autocmd({ "BufWritePost", "BufReadPost" }, {
				group = session.augroup,
				buffer = session.editable_bufnr,
				callback = safe_callback(function()
					transfer.retry(session)
				end),
			})
		end

		vim.api.nvim_create_autocmd("WinScrolled", {
			group = session.augroup,
			callback = safe_callback(function()
				local live = state.get(session.editable_bufnr)
				if not live or live ~= session or live.closing or live.phase ~= "active" or live.syncing_scroll then
					return
				end

				-- WinScrolled is global and one callback is registered per live
				-- session, so bail immediately when neither pane is involved --
				-- otherwise every session pays for every unrelated scroll.
				local event = vim.v.event or {}
				local windows = event.windows or event
				if not (windows[tostring(live.editable_win)] or windows[tostring(live.base_win)]) then
					return
				end

				-- Refresh visible padding after every relevant scroll, even when native binding needs
				-- no correction.
				require("lazyvcs.align").schedule(live)

				local source_win = scroll_event_source(live, event)
				if source_win then
					schedule_scroll_sync(live, source_win)
				end
			end),
		})

		vim.api.nvim_create_autocmd("BufWipeout", {
			group = session.augroup,
			buffer = session.editable_bufnr,
			callback = safe_callback(function()
				session.editable_wiping = true
				transfer.detached(session)
			end),
		})

		vim.api.nvim_create_autocmd("BufWipeout", {
			group = session.augroup,
			buffer = session.base_bufnr,
			callback = safe_callback(function()
				-- Deleting a buffer during its BufWipeout raises E937. Mark it so layout.close skips
				-- deletion.
				session.base_wiping = true
				vim.schedule(safe_callback(function()
					if state.owns(session) then
						close_automatically(session)
					end
				end))
			end),
		})

		if not session.readonly_comparison then
			vim.api.nvim_create_autocmd("BufWinLeave", {
				group = session.augroup,
				buffer = session.editable_bufnr,
				callback = safe_callback(function()
					transfer.leave(session)
				end),
			})
		end

		vim.api.nvim_create_autocmd("WinClosed", {
			group = session.augroup,
			pattern = tostring(session.base_win),
			callback = safe_callback(function()
				state.clear_pending_transfer(session.editable_win)
				session.phase = "closed"
				vim.schedule(safe_callback(function()
					if state.owns(session) then
						close_automatically(session)
					end
				end))
			end),
		})

		vim.api.nvim_create_autocmd("WinClosed", {
			group = session.augroup,
			pattern = tostring(session.editable_win),
			callback = safe_callback(function()
				state.clear_pending_transfer(session.editable_win)
				session.phase = "closed"
				vim.schedule(safe_callback(function()
					if state.owns(session) then
						close_automatically(session)
					end
				end))
			end),
		})
	end

	local function ensure_global_autocmds()
		if global_augroup then
			return
		end

		global_augroup = vim.api.nvim_create_augroup("lazyvcs_global", { clear = true })
		vim.api.nvim_create_autocmd("WinEnter", {
			group = global_augroup,
			callback = safe_callback(function()
				local session = state.for_window(vim.api.nvim_get_current_win())
				if session then
					layout.rail_focus(session)
				end
			end),
		})
		vim.api.nvim_create_autocmd("BufWinEnter", {
			group = global_augroup,
			callback = safe_callback(function(args)
				layout.cleanup_buffer(args.buf, vim.api.nvim_get_current_win())
			end),
		})
		vim.api.nvim_create_autocmd("BufWipeout", {
			group = global_augroup,
			callback = safe_callback(function(args)
				layout.forget_departed(args.buf)
			end),
		})
		vim.api.nvim_create_autocmd({ "BufEnter", "BufWinEnter", "TabEnter" }, {
			group = global_augroup,
			callback = safe_callback(function()
				for _, session in ipairs(state.list()) do
					transfer.schedule(session)
					require("lazyvcs.align").schedule(session)
				end
			end),
		})
		vim.api.nvim_create_autocmd({ "WinNew", "WinClosed", "BufWinLeave" }, {
			group = global_augroup,
			callback = safe_callback(function(args)
				if args.event == "WinClosed" then
					layout.forget_departed(nil, tonumber(args.match))
				end
				for _, session in ipairs(state.list()) do
					require("lazyvcs.align").schedule(session)
				end
			end),
		})
		vim.api.nvim_create_autocmd("TabEnter", {
			group = global_augroup,
			callback = safe_callback(function()
				rebalance_tab(vim.api.nvim_get_current_tabpage())
			end),
		})
		vim.api.nvim_create_autocmd({ "BufReadPre", "BufNewFile" }, {
			group = global_augroup,
			callback = safe_callback(function(args)
				local win = vim.api.nvim_get_current_win()
				local session = state.for_window(win)
				if session and win == session.editable_win then
					transfer.guard(session, args.buf, args.match)
				end
			end),
		})
		vim.api.nvim_create_autocmd({ "WinResized", "VimResized" }, {
			group = global_augroup,
			callback = safe_callback(function()
				for _, session in ipairs(state.list()) do
					schedule_rebalance(session)
				end
			end),
		})
	end

	events.clear_session_maps, events.set_session_maps = clear_session_maps, set_session_maps
	events.attach_source, events.attach_session = attach_source, attach_session
	events.ensure_global_autocmds, events.rebalance_tab = ensure_global_autocmds, rebalance_tab
	events.scroll_event_source = scroll_event_source
	return events
end

return M
