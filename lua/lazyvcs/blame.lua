-- Inline blame, history-change tracking and setup. Split windows and line-log
-- popups live in blame_views.
local backends = require("lazyvcs.backends")
local context = require("lazyvcs.blame_context")
local compat = require("lazyvcs.compat")
local config = require("lazyvcs.config")
local store = require("lazyvcs.store")
local util = require("lazyvcs.util")
local text = require("lazyvcs.compare_text")

local M = {}

local ns_id = vim.api.nvim_create_namespace("lazyvcs_blame_inline")
local augroup
local inline_views = {}
local inline_enabled = false
local history_changes = {}
local STORE_KEY = "blame_inline_enabled"

local function notify(message, level)
	util.notify(tostring(message):gsub("[\r\n]+", " "), level)
end

local function protect(callback, on_error)
	return function(...)
		local ok, err = pcall(callback, ...)
		if not ok then
			if on_error then
				pcall(on_error)
			end
			notify("Blame failed: " .. tostring(err):gsub("[\r\n]+", " "), vim.log.levels.ERROR)
		end
	end
end

-- Use the shared cached resolver; cursor movement must not spawn repository probes.
local function backend_for_path(path)
	local backend = backends.resolve_cached(path)
	if backend and backend.blame_lines_async then
		return backend
	end
	return nil
end

local function supported_blame_buffer(bufnr)
	if not util.is_real_file_buffer(bufnr) then
		return nil, nil, "Current buffer is not a file buffer"
	end
	local name = util.buf_path(bufnr)
	if not name then
		return nil, nil, "Current buffer has no file path"
	end
	local path = context.path(name)
	if not path then
		return nil, nil, "Could not resolve the buffer file path"
	end
	if math.max(util.file_size(path), util.buffer_size(bufnr)) > config.get().signs.max_file_bytes then
		return nil, nil, "File exceeds the blame byte limit"
	end
	local backend = backend_for_path(path)
	return path, backend
end

local function stop_timer(timer)
	if not timer then
		return
	end
	local ok, closing = pcall(timer.is_closing, timer)
	if ok and not closing then
		pcall(timer.stop, timer)
		pcall(timer.close, timer)
	end
end

local function belongs_to_root(path, root)
	local _, cached_root = backends.resolve_cached(path)
	return cached_root and cached_root == root or not cached_root and util.relative_literal_path(root, path) ~= nil
end

local function history_changing(path)
	for root in pairs(history_changes) do
		if belongs_to_root(path, root) then
			return true
		end
	end
	return false
end

local views = require("lazyvcs.blame_views").bind({
	notify = notify,
	protect = protect,
	supported_blame_buffer = supported_blame_buffer,
	stop_timer = stop_timer,
	history_changing = history_changing,
})
local blame_views, line_log_views = views.blame_views, views.line_log_views
local close_blame, close_line_log = views.close_blame, views.close_line_log
M.blame_split, M.line_log = views.blame_split, views.line_log

local function clear_inline(bufnr)
	local view = inline_views[bufnr]
	if view and view.timer then
		stop_timer(view.timer)
		view.timer = nil
	end
	if view and view.loading_timer then
		stop_timer(view.loading_timer)
		view.loading_timer = nil
	end
	if view and view.handle then
		pcall(view.handle.kill, view.handle, 15)
	end
	if util.buf_is_valid(bufnr) then
		pcall(vim.api.nvim_buf_clear_namespace, bufnr, ns_id, 0, -1)
	end
	inline_views[bufnr] = nil
end

local function set_inline_text(bufnr, line, text)
	if not text or text == "" then
		return
	end
	pcall(vim.api.nvim_buf_set_extmark, bufnr, ns_id, line - 1, 0, {
		virt_text = { { "  " .. text, "LazyVcsBlame" } },
		virt_text_pos = "eol",
		hl_mode = "combine",
		priority = 5,
	})
end

local function current_visible_line(bufnr)
	local view = inline_views[bufnr]
	local win = vim.api.nvim_get_current_win()
	if vim.api.nvim_win_get_buf(win) ~= bufnr then
		win = view and view.origin_win
		if not util.win_is_valid(win) or vim.api.nvim_win_get_buf(win) ~= bufnr then
			win = vim.fn.bufwinid(bufnr)
		end
	end
	if not util.win_is_valid(win) then
		return nil
	end
	return vim.api.nvim_win_get_cursor(win)[1]
end

local function format_inline_blame(entry)
	local blame_opts = config.get().blame
	if entry.uncommitted then
		return util.truncate_display(blame_opts.uncommitted_text, blame_opts.max_width)
	end
	-- Parenthesised: `gsub` returns (string, count) and this is a return value.
	local text = (
		blame_opts.format:gsub("{([%w_]+)}", function(key)
			if key == "revision_label" then
				return (entry.backend == "svn" and "r" or "") .. tostring(entry.revision or "")
			end
			return tostring(entry[key] or "")
		end)
	)
	-- `max_width` is a column budget, so measure cells rather than bytes: a CJK
	-- author name or an emoji in a commit subject otherwise produced virtual
	-- text about twice the configured width.
	return util.truncate_display(text, blame_opts.max_width)
end

local function render_loading_inline(bufnr)
	local view = inline_views[bufnr]
	if not view or not view.enabled or not util.buf_is_valid(bufnr) then
		return
	end
	pcall(vim.api.nvim_buf_clear_namespace, bufnr, ns_id, 0, -1)
	local line = current_visible_line(bufnr)
	if not line then
		return
	end
	view.last_line = line
	view.loading_visible = true
	set_inline_text(bufnr, line, util.truncate_display(config.get().blame.loading_text, config.get().blame.max_width))
end

local function render_inline(bufnr)
	local view = inline_views[bufnr]
	if not view or not view.enabled or not util.buf_is_valid(bufnr) then
		return
	end
	pcall(vim.api.nvim_buf_clear_namespace, bufnr, ns_id, 0, -1)
	if not view.entries then
		return
	end

	local line = current_visible_line(bufnr)
	if not line then
		return
	end
	view.last_line = line
	local entry = view.entries[line]
	if not entry then
		return
	end
	set_inline_text(bufnr, line, format_inline_blame(entry))
end

local function load_inline(bufnr, path, backend)
	local view = inline_views[bufnr]
	if not view or view.loading or not backend or history_changing(path) then
		return
	end

	local capture, capture_err = text.capture_file(bufnr, config.get().signs.max_file_bytes)
	if not capture then
		view.error = capture_err
		notify(capture_err, vim.log.levels.DEBUG)
		return
	end
	view.identity = capture.identity

	view.loading = true
	view.loading_visible = false
	view.generation = (view.generation or 0) + 1
	local generation = view.generation
	pcall(vim.api.nvim_buf_clear_namespace, bufnr, ns_id, 0, -1)
	local function failed()
		if inline_views[bufnr] ~= view then
			return
		end
		if view.loading_timer then
			stop_timer(view.loading_timer)
			view.loading_timer = nil
		end
		if view.handle then
			pcall(view.handle.kill, view.handle, 15)
			view.handle = nil
		end
		view.loading = false
		view.loading_visible = false
		view.error = true
	end
	view.loading_timer = vim.defer_fn(
		protect(function()
			view.loading_timer = nil
			local live = inline_views[bufnr]
			if live ~= view or live.generation ~= generation or not live.loading then
				return
			end
			live.loading_visible = true
			render_loading_inline(bufnr)
		end, failed),
		config.get().blame.loading_delay_ms
	)
	protect(function()
		view.handle = backend.blame_lines_async(
			path,
			protect(function(lines, err)
				local live = inline_views[bufnr]
				if live ~= view or live.generation ~= generation or not util.buf_is_valid(bufnr) then
					return
				end
				if not vim.deep_equal(text.identity(bufnr), view.identity) then
					clear_inline(bufnr)
					return
				end
				if live.loading_timer then
					stop_timer(live.loading_timer)
					live.loading_timer = nil
				end
				live.loading = false
				live.loading_visible = false
				live.handle = nil
				if not lines then
					live.entries = nil
					live.error = (not err or not err:match("^Cancelled")) and (err or true) or nil
					pcall(vim.api.nvim_buf_clear_namespace, bufnr, ns_id, 0, -1)
					if err and not err:match("^Cancelled") and live.warned_error ~= err then
						live.warned_error = err
						notify(err, vim.log.levels.WARN)
					end
					return
				end
				live.error = nil
				live.entries = backend.parse_blame_entries(lines)
				render_inline(bufnr)
			end, failed),
			{
				contents = capture.bytes,
				text = capture.text,
				profile = capture.profile,
				root = select(2, backends.resolve_cached(path)),
			}
		)
	end, failed)()
end

local function shown_in_window(bufnr)
	-- bufload() uses a temporary autocommand window and fires BufWinEnter too.
	for _, win in ipairs(vim.fn.win_findbuf(bufnr)) do
		if vim.fn.win_gettype(win) ~= "autocmd" then
			return true
		end
	end
	return false
end

local invalidate_inline

local function update_inline(bufnr)
	if not inline_enabled then
		return
	end
	local path, backend = supported_blame_buffer(bufnr)
	if not path then
		clear_inline(bufnr)
		return
	end

	local view = inline_views[bufnr]
	if not view then
		view = { enabled = true, path = path, backend = backend, generation = 0 }
		inline_views[bufnr] = view
	elseif view.path ~= path or view.backend ~= backend then
		view.path = path
		view.backend = backend
		invalidate_inline(bufnr)
		return
	end

	local current_win = vim.api.nvim_get_current_win()
	if vim.api.nvim_win_get_buf(current_win) == bufnr then
		view.origin_win = current_win
	end
	if history_changing(path) then
		return
	end
	if view.identity and not vim.deep_equal(text.identity(bufnr), view.identity) then
		invalidate_inline(bufnr)
		return
	end
	if view.error then
		return
	end
	if not backend then
		if view.resolving then
			return
		end
		view.resolving = true
		view.generation = (view.generation or 0) + 1
		local generation = view.generation
		protect(function()
			view.handle = backends.resolve_async(
				path,
				protect(function(resolved, _, err)
					local live = inline_views[bufnr]
					if live ~= view or live.generation ~= generation or not util.buf_is_valid(bufnr) then
						return
					end
					live.handle = nil
					live.resolving = false
					if not resolved or not resolved.blame_lines_async then
						live.error = err or "Blame is not supported for this buffer"
						return
					end
					live.backend = resolved
					if not shown_in_window(bufnr) then
						return
					end
					load_inline(bufnr, path, resolved)
				end, function()
					clear_inline(bufnr)
				end)
			)
		end, function()
			clear_inline(bufnr)
		end)()
		return
	end

	if view.entries then
		render_inline(bufnr)
		return
	end

	if view.loading then
		if view.loading_visible then
			render_loading_inline(bufnr)
		end
		return
	end

	if view.timer then
		stop_timer(view.timer)
		view.timer = nil
	end
	view.timer = vim.defer_fn(
		protect(function()
			view.timer = nil
			local live = inline_views[bufnr]
			if live ~= view or not inline_enabled then
				return
			end
			local current_path, current_backend = supported_blame_buffer(bufnr)
			if not current_path then
				clear_inline(bufnr)
				return
			end
			if not current_backend or current_path ~= path then
				update_inline(bufnr)
				return
			end
			if not shown_in_window(bufnr) then
				return
			end
			if not live.entries and not live.loading then
				load_inline(bufnr, current_path, current_backend)
			end
		end, function()
			clear_inline(bufnr)
		end),
		config.get().blame.delay_ms
	)
end

function invalidate_inline(bufnr)
	local view = inline_views[bufnr]
	if not view then
		update_inline(bufnr)
		return
	end
	if view.handle then
		pcall(view.handle.kill, view.handle, 15)
		view.handle = nil
	end
	if view.loading_timer then
		stop_timer(view.loading_timer)
		view.loading_timer = nil
	end
	if view.timer then
		stop_timer(view.timer)
		view.timer = nil
	end
	view.entries = nil
	view.identity = nil
	view.last_line = nil
	view.error = nil
	view.loading = false
	view.loading_visible = false
	view.generation = (view.generation or 0) + 1
	view.resolving = false
	pcall(vim.api.nvim_buf_clear_namespace, bufnr, ns_id, 0, -1)
	update_inline(bufnr)
end

local function clear_all_inline()
	for bufnr in pairs(inline_views) do
		clear_inline(bufnr)
	end
end

local function persist_enabled()
	if config.get().blame.persist then
		store.set(STORE_KEY, inline_enabled)
	end
end

local function set_inline_enabled(enabled)
	enabled = enabled and true or false
	if inline_enabled == enabled then
		return
	end
	inline_enabled = enabled
	persist_enabled()
	if inline_enabled then
		update_inline(vim.api.nvim_get_current_buf())
	else
		clear_all_inline()
	end
end

local function toggle_inline()
	if not inline_enabled then
		local path, _, reason = supported_blame_buffer(vim.api.nvim_get_current_buf())
		if not path then
			notify(reason or "Current buffer is not a Git or SVN file", vim.log.levels.WARN)
			return false
		end
	end
	set_inline_enabled(not inline_enabled)
	return true
end

function M.blame()
	local mode = config.get().blame.mode
	if mode == "off" then
		M.blame_clear()
		return false
	end
	if mode == "split" then
		return M.blame_split()
	end
	return toggle_inline()
end

function M.blame_clear()
	set_inline_enabled(false)
	return true
end

function M.refresh(bufnr)
	bufnr = bufnr or vim.api.nvim_get_current_buf()
	invalidate_inline(bufnr)
	local view = blame_views[bufnr]
	if view and type(view.reload) == "function" then
		view.reload()
	end
end

function M.begin_history_change(root)
	root = util.normalize_literal_path(root)
	history_changes[root] = (history_changes[root] or 0) + 1
	for buf, view in pairs(inline_views) do
		if belongs_to_root(view.path, root) then
			invalidate_inline(buf)
		end
	end
	for buf, view in pairs(blame_views) do
		local path = context.path(util.buf_path(buf))
		if path and belongs_to_root(path, root) then
			view.generation = view.generation + 1
			if view.handle then
				pcall(view.handle.kill, view.handle, 15)
				view.handle = nil
			end
			if view.timer then
				stop_timer(view.timer)
				view.timer = nil
			end
		end
	end
	return { root = root }
end

function M.finish_history_change(change)
	if change.finished then
		return
	end
	change.finished = true
	local root = change.root
	history_changes[root] = history_changes[root] > 1 and history_changes[root] - 1 or nil
	if history_changes[root] then
		return
	end
	for buf, view in pairs(inline_views) do
		if belongs_to_root(view.path, root) then
			invalidate_inline(buf)
		end
	end
	for buf, view in pairs(blame_views) do
		local path = context.path(util.buf_path(buf))
		if path and belongs_to_root(path, root) then
			view.reload()
		end
	end
end

function M.setup()
	local restore = vim.tbl_keys(inline_views)
	if augroup then
		pcall(vim.api.nvim_del_augroup_by_id, augroup)
		augroup = nil
	end
	for bufnr in pairs(inline_views) do
		clear_inline(bufnr)
	end
	for bufnr in pairs(blame_views) do
		close_blame(bufnr)
	end
	for bufnr in pairs(line_log_views) do
		close_line_log(bufnr)
	end

	local blame_opts = config.get().blame
	if blame_opts.persist and blame_opts.mode == "inline" then
		inline_enabled = store.get(STORE_KEY, false) and true or false
	else
		inline_enabled = false
	end

	augroup = vim.api.nvim_create_augroup("lazyvcs_blame_inline", { clear = true })
	vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI", "WinEnter", "BufWinEnter" }, {
		group = augroup,
		callback = protect(function(args)
			if inline_views[args.buf] or shown_in_window(args.buf) then
				update_inline(args.buf)
			end
		end),
	})
	-- Loads, writes, renames and 'modified' changes of hidden buffers leave no inline view to invalidate.
	local function buffer_changed(bufnr, load_like)
		local hidden_load = load_like and not inline_views[bufnr] and not shown_in_window(bufnr)
		if inline_enabled and not hidden_load then
			invalidate_inline(bufnr)
		end
	end
	vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI", "BufWritePost", "BufReadPost", "BufFilePost" }, {
		group = augroup,
		callback = protect(function(args)
			buffer_changed(args.buf, args.event ~= "TextChanged" and args.event ~= "TextChangedI")
		end),
	})
	compat.on_modified({
		group = augroup,
		callback = protect(function(args)
			buffer_changed(args.buf, true)
		end),
	})
	vim.api.nvim_create_autocmd("OptionSet", {
		group = augroup,
		pattern = context.options,
		callback = protect(function()
			if inline_enabled and inline_views[vim.api.nvim_get_current_buf()] then
				invalidate_inline(vim.api.nvim_get_current_buf())
			end
		end),
	})
	vim.api.nvim_create_autocmd({ "BufUnload", "BufDelete", "BufWipeout" }, {
		group = augroup,
		callback = protect(function(args)
			clear_inline(args.buf)
		end),
	})

	if inline_enabled then
		local current = vim.api.nvim_get_current_buf()
		for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
			restore[#restore + 1] = vim.api.nvim_win_get_buf(win)
		end
		restore[#restore + 1] = current
		vim.schedule(protect(function()
			local seen = {}
			for _, bufnr in ipairs(restore) do
				if bufnr ~= current and not seen[bufnr] and util.buf_is_valid(bufnr) and shown_in_window(bufnr) then
					seen[bufnr] = true
					update_inline(bufnr)
				end
			end
			if util.buf_is_valid(current) and shown_in_window(current) then
				update_inline(current)
			end
		end))
	end
end

function M._test_blame_views()
	return blame_views
end

function M._test_line_log_views()
	return line_log_views
end

function M._test_inline_state()
	return {
		namespace = ns_id,
		views = inline_views,
	}
end

function M._test_inline_enabled()
	return inline_enabled
end

return require("lazyvcs.bootstrap").attach("lazyvcs.blame", M)
