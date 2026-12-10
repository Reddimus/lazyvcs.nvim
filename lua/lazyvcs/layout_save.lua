-- Session saves for live diffs: before :mksession writes window options, put
-- each pane back to the user's own options; afterwards, restore the diff.
local util = require("lazyvcs.util")
local highlighting = require("lazyvcs.highlighting")
local fold_state = require("lazyvcs.fold_state")
local rail = require("lazyvcs.absent_rail")
local M = {}

-- `valid_pair` and `capture_window_options` are lazyvcs.layout's own checks.
function M.new(valid_pair, capture_window_options)
	local save = {}
	local function save_owned(token)
		local s = token.session
		return require("lazyvcs.state").get(token.buf) == s
			and s.id == token.id
			and s.editable_bufnr == token.buf
			and s.editable_win == token.win
			and s.base_win == token.base_win
			and s.base_bufnr == token.base_buf
			and valid_pair(s)
	end

	local function save_window_owned(win, record)
		return util.win_is_valid(win)
			and vim.api.nvim_win_get_buf(win) == record.buf
			and require("lazyvcs.state").for_window(win) == record.owner
			and (not record.owner or (record.owner.id == record.owner_id and not record.owner.closing))
			and (not record.token or save_owned(record.token))
	end

	function save.prepare(sessions, transaction)
		transaction.sessions, transaction.windows, transaction.tabs = {}, {}, {}
		local by_buffer, by_window = {}, {}
		for _, session in ipairs(sessions) do
			if session.phase == "active" and not session.readonly_comparison and valid_pair(session) then
				local token = {
					session = session,
					id = session.id,
					win = session.editable_win,
					buf = session.editable_bufnr,
					base_win = session.base_win,
					base_buf = session.base_bufnr,
					windows = {},
					changedtick = vim.api.nvim_buf_get_changedtick(session.editable_bufnr),
				}
				transaction.sessions[#transaction.sessions + 1] = token
				transaction.tabs[session.tabpage] = true
				by_buffer[token.buf] = token
				by_window[token.win], by_window[token.base_win] = token, token
			end
		end
		-- Capture every rollback record before projecting any session.
		for tab in pairs(transaction.tabs) do
			for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
				local buf = vim.api.nvim_win_get_buf(win)
				local diff = util.get_win_option(win, "diff")
				if by_window[win] or diff then
					local owner = require("lazyvcs.state").for_window(win)
					local record = {
						tab = tab,
						buf = buf,
						owner = owner,
						owner_id = owner and owner.id,
						changedtick = vim.api.nvim_buf_get_changedtick(buf),
						view = vim.api.nvim_win_call(win, vim.fn.winsaveview),
						foldenable = util.get_win_option(win, "foldenable"),
						folds = fold_state.capture(win),
					}
					transaction.windows[win] = record
					local token = by_window[win] or by_buffer[buf]
					if
						token
						and tab == token.session.tabpage
						and (
							win == token.win
							or win == token.base_win
							or (diff and not (token.session.preexisting_diff_windows or {})[win])
						)
					then
						record.token = token
						record.options = capture_window_options(win)
						record.winbar = util.get_win_option(win, "winbar")
						record.fillchars = vim.api.nvim_get_option_value("fillchars", { win = win, scope = "local" })
						record.projected_fillchars = highlighting.user_fillchars(win)
						local user = highlighting.user_winhighlight(win)
						local live = util.get_win_option(win, "winhighlight")
						if user ~= live then
							record.winhighlight, record.projected = live, user
						end
						token.windows[win] = record
					end
				end
			end
		end
		transaction.projecting = true
		for _, token in ipairs(transaction.sessions) do
			token.session.phase = "saving"
		end
		for _, token in ipairs(transaction.sessions) do
			local session = token.session
			for win, record in pairs(token.windows) do
				local base = win == token.base_win
				local original = base and session.base_window_options or session.editable_window_options
				local applied = base and session.base_applied_options or session.editable_applied_options
				local uncollapsed = rail.user_options(session, win, record.options)
				for name, value in pairs(original) do
					-- Reassigning an unchanged foldmethod recomputes non-diff folds.
					local target = value
					if uncollapsed[name] ~= (applied or {})[name] then
						target = uncollapsed[name]
					end
					if util.get_win_option(win, name) ~= target then
						util.set_win_option_noautocmd(win, name, target)
					end
				end
				local label = base and session.base_label_winbar or session.editable_label
				local previous = base and session.base_prev_winbar or session.editable_prev_winbar
				if label and record.winbar == label then
					util.set_win_option_noautocmd(win, "winbar", previous)
				end
				if record.fillchars ~= record.projected_fillchars then
					util.set_win_option_noautocmd(win, "fillchars", record.projected_fillchars)
				end
				if record.winhighlight ~= nil then
					util.set_win_option_noautocmd(win, "winhighlight", record.projected)
				end
			end
		end
	end

	function save.finish(transaction)
		local resume, errors = {}, {}
		if transaction.finished or transaction.finishing then
			return resume, errors
		end
		transaction.finishing = true
		local function restore(fn, ...)
			local ok, err = pcall(fn, ...)
			if not ok then
				errors[#errors + 1] = tostring(err)
			end
		end
		if transaction.projecting then
			for _, token in ipairs(transaction.sessions) do
				if save_owned(token) then
					for win, record in pairs(token.windows) do
						if save_window_owned(win, record) then
							for name, value in pairs(record.options) do
								-- Reassigning foldmethod recomputes non-diff folds too.
								if name ~= "foldmethod" or util.get_win_option(win, name) ~= value then
									restore(util.set_win_option_noautocmd, win, name, value)
								end
							end
							restore(util.set_win_option_noautocmd, win, "winbar", record.winbar)
							if
								vim.api.nvim_get_option_value("fillchars", { win = win, scope = "local" })
								== record.projected_fillchars
							then
								restore(util.set_win_option_noautocmd, win, "fillchars", record.fillchars)
							end
							restore(function()
								if
									record.winhighlight ~= nil
									and util.get_win_option(win, "winhighlight") == record.projected
								then
									util.set_win_option_noautocmd(win, "winhighlight", record.winhighlight)
								end
							end)
						end
					end
				end
			end
			for tab in pairs(transaction.tabs) do
				if vim.api.nvim_tabpage_is_valid(tab) then
					restore(vim.api.nvim_win_call, vim.api.nvim_tabpage_get_win(tab), function()
						vim.cmd("silent! noautocmd diffupdate")
					end)
				end
			end
			local changed_tabs = {}
			for _, record in pairs(transaction.windows) do
				if
					not util.buf_is_valid(record.buf)
					or vim.api.nvim_buf_get_changedtick(record.buf) ~= record.changedtick
				then
					changed_tabs[record.tab] = true
				end
			end
			for win, record in pairs(transaction.windows) do
				if save_window_owned(win, record) then
					restore(util.set_win_option_noautocmd, win, "foldenable", record.foldenable)
					if
						record.folds
						and vim.api.nvim_buf_get_changedtick(record.buf) == record.changedtick
						and not (record.folds.method == "diff" and changed_tabs[record.tab])
					then
						restore(fold_state.restore, win, record.folds)
					end
				end
			end
			for win, record in pairs(transaction.windows) do
				if save_window_owned(win, record) then
					restore(vim.api.nvim_win_call, win, function()
						vim.fn.winrestview(record.view)
					end)
				end
			end
			for _, token in ipairs(transaction.sessions) do
				local session = token.session
				if session.phase == "saving" then
					session.phase = "active"
					if
						not save_owned(token)
						or session.source_detached
						or vim.api.nvim_buf_get_changedtick(token.buf) ~= token.changedtick
					then
						resume[#resume + 1] = session
					end
				end
			end
		end
		transaction.finished, transaction.finishing = true, false
		return resume, errors
	end
	return save
end

return M
