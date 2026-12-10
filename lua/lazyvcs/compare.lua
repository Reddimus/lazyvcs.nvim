-- Compare: a tab that reviews every changed file against a chosen base. This
-- module builds the session, wires its keys and autocmds, and is the public
-- entry point; the compare_* modules below it do the work.
local util = require("lazyvcs.util")
local view = require("lazyvcs.compare_view")
local highlighting = require("lazyvcs.highlighting")
local navigation = require("lazyvcs.compare_navigation")
local compat = require("lazyvcs.compat")
local config = require("lazyvcs.config")
local buffers = require("lazyvcs.compare_buffers")
local catalog = require("lazyvcs.compare_actions")
local worktree = require("lazyvcs.compare_worktree")
local rail = require("lazyvcs.absent_rail")
local panes = require("lazyvcs.compare_panes")
local show = require("lazyvcs.compare_display")
local load = require("lazyvcs.compare_load")
local editing = require("lazyvcs.compare_edit")
local help = require("lazyvcs.compare_help").toggle
local M = {}
local sessions, protected, schedule, autocmd = panes.sessions, panes.protected, panes.schedule, panes.autocmd
local valid, alive, cancel, capture, bind = panes.valid, panes.alive, panes.cancel, panes.capture, panes.bind
local sidebar_shown, is_shown, selected, target = panes.sidebar_shown, panes.is_shown, panes.selected, panes.target
local preview_options, sidebar_options, layout_constraints =
	panes.preview_options, panes.sidebar_options, panes.layout_constraints
local set_label, resize, release_pane_buffer, origin_window =
	panes.set_label, panes.resize, panes.release_pane_buffer, panes.origin_window
local panes_usable, invalidate_panes, pane_request = panes.panes_usable, panes.invalidate_panes, panes.pane_request
local set_panes, file_stamp, result_display, show_result =
	show.set_panes, show.file_stamp, show.result_display, show.show_result
local preview, update_worktree, worktree_event = show.preview, show.update_worktree, show.worktree_event
local open_item_preview, request_preview = show.open_item_preview, show.request_preview
local choose_base = load.choose_base
local edit, edit_buffer = editing.edit, editing.edit_buffer
M.refresh, M.close = load.refresh, panes.close

function M.base()
	local s = sessions[vim.api.nvim_get_current_tabpage()]
	if s and s.context then
		navigation.cancel(s)
		choose_base(s)
	else
		M.open({ choose_base = true })
	end
end
function M.jump_to_hunk(direction)
	local s = sessions[vim.api.nvim_get_current_tabpage()]
	if not navigation.owns(s) then
		return false
	end
	if vim.api.nvim_get_current_win() == s.sidewin then
		request_preview(s, direction == "next" and "first" or "last")
	else
		navigation.cancel(s)
		if s.preview_result and s.preview_result.loaded and not s.preview_result.loaded.text then
			preview(
				s,
				s.shown_item,
				"text",
				nil,
				navigation.intent(s, s.shown_item, direction == "next" and "first" or "last")
			)
			return true
		end
		if s.preview_result and s.mode ~= "text" then
			show_result(s, "text")
		end
		navigation.jump(s, direction)
	end
	return true
end

function M.navigate_file(direction, count)
	count = count == nil and 1 or count
	if type(count) ~= "number" or count < 1 or count == math.huge or count ~= math.floor(count) then
		error("lazyvcs comparison file count must be a positive integer")
	end
	local s = sessions[vim.api.nvim_get_current_tabpage()]
	if not navigation.owns(s) then
		return false
	end
	if not s.snapshot or #s.items == 0 then
		util.notify(s.snapshot and "No comparison files" or "Comparison is still loading", vim.log.levels.INFO)
		return true
	end
	local item = vim.api.nvim_get_current_win() == s.sidewin and selected(s) or s.shown_item
	item = item or s.shown_item
	local index = item and s.rows_cache.by_path[item.relpath]
	local step = direction == "next" and count or -count
	index = index and (index - 1 + step % #s.items) % #s.items + 1 or (direction == "next" and 1 or #s.items)
	item = s.items[index]
	if is_shown(s, item) and vim.api.nvim_get_current_win() ~= s.sidewin and (s.preview_result or s.preview_job) then
		return true
	end
	if
		s.mode == "text"
		and (
			buffers.resource(vim.api.nvim_get_current_buf())
			or (
				s.worktree
				and vim.api.nvim_get_current_win() == s.rightwin
				and vim.api.nvim_get_current_buf() == s.worktree.buf
			)
		)
	then
		vim.cmd("normal! m'")
	end
	if sidebar_shown(s) then
		vim.api.nvim_win_set_cursor(s.sidewin, { s.row_by_path[item.relpath], 0 })
	end
	local intent = navigation.intent(s, item, "file")
	open_item_preview(s, item, intent)
	return true
end
function M.source_control(action, opts)
	local s = sessions[vim.api.nvim_get_current_tabpage()]
	if not s then
		return
	end
	vim.api.nvim_set_current_win(origin_window(s, false))
	local native = require("lazyvcs.source_control.native")
	if action == "open" or action == "toggle" then
		local current = native._state()
		local path = opts and (opts.path or opts.root)
		if current and valid(current.winid) and not path then
			vim.api.nvim_set_current_win(current.winid)
			return current
		end
		return native.open({ path = path or s.origin_sidebar_path or s.root or s.path })
	end
	if action == "refresh" then
		return native.refresh(true)
	end
	if action == "cancel" then
		return native.cancel(opts)
	end
	return native.close()
end
local function construct_session(s)
	local width, stacked, err = view.layout(vim.o.columns, s.manual_width, false, 0, layout_constraints())
	if err then
		error(err)
	end
	s.sidebar = buffers.scratch(s)
	buffers.init(s)
	local previous_tabs = {}
	for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
		previous_tabs[tab] = true
	end
	local opened, open_err = pcall(function()
		vim.cmd("tab split")
	end)
	for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
		if not previous_tabs[tab] then
			s.tab = tab
			break
		end
	end
	if not opened then
		error(open_err)
	end
	if not s.tab or vim.api.nvim_get_current_tabpage() ~= s.tab then
		error("Comparison tab changed while opening")
	end
	s.sidewin = vim.api.nvim_get_current_win()
	util.show_win_buffer(s.sidewin, s.sidebar)
	for label, buf in pairs({ files = s.sidebar, base = s.left, saved = s.right }) do
		vim.api.nvim_buf_set_name(buf, "lazyvcs://compare/" .. s.buffer_id .. "/" .. label)
	end
	util.set_win_option(0, "winfixbuf", false)
	vim.cmd("rightbelow vsplit")
	s.leftwin = vim.api.nvim_get_current_win()
	util.show_win_buffer(s.leftwin, s.left)
	compat.win_set_width(s.sidewin, width)
	vim.cmd(stacked and "rightbelow split" or "rightbelow vsplit")
	s.rightwin, s.stacked = vim.api.nvim_get_current_win(), stacked
	util.show_win_buffer(s.rightwin, s.right)
	preview_options(s, s.leftwin)
	preview_options(s, s.rightwin)
	vim.bo[s.sidebar].filetype = "lazyvcs-comparison"
	sidebar_options(s)
	sessions[s.tab] = s
	s.resize = function()
		resize(s)
	end
	resize(s)
	s.actions = {
		review = function()
			request_preview(s, "review")
		end,
		preview = function()
			request_preview(s, "preview")
		end,
		edit = function()
			edit(s)
		end,
		files = function()
			navigation.cancel(s)
			vim.api.nvim_set_current_win(s.sidewin)
		end,
		close = function()
			M.close(s)
		end,
		refresh = function()
			M.refresh(s)
		end,
		base = function()
			return M.base()
		end,
		help = function()
			help(s)
		end,
		metadata = function()
			navigation.cancel(s)
			local item = target(s)
			if s.preview_result and is_shown(s, item) then
				show_result(s, s.mode == "metadata" and "text" or "metadata")
			else
				preview(s, item, "metadata")
			end
		end,
		width = function()
			local width = vim.api.nvim_win_get_width(s.sidewin)
			if not s.auto_width then
				s.manual_width = width
			end
			s.auto_width = not s.auto_width
			resize(s)
			if s.auto_width and vim.api.nvim_win_get_width(s.sidewin) == width then
				util.notify(
					(s.rows_cache and s.rows_cache.width or 0) < width and "Comparison file list already fits"
						or "Comparison file list is at its width limit; enlarge the terminal",
					vim.log.levels.INFO
				)
			end
		end,
	}
	s.pane_mappings = {}
	local sidebar_mappings, opts = {}, config.get()
	for _, action in ipairs(catalog) do
		local callback = function()
			local win, buf = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
			if
				not s.closed
				and (
					(win == s.sidewin and buf == s.sidebar)
					or (win == s.leftwin and buf == s.left)
					or (win == s.rightwin and buf == s.right)
				)
			then
				s.actions[action.name]()
			end
		end
		if action.key then
			sidebar_mappings[#sidebar_mappings + 1] =
				{ key = action.key, callback = callback, nowait = true, desc = "lazyvcs " .. action.description }
		end
		local key = opts.compare.keymaps[action.name]
		if opts.session_keymaps and key then
			s.pane_mappings[#s.pane_mappings + 1] =
				{ key = key, callback = callback, desc = "lazyvcs " .. action.description }
		end
	end
	if opts.session_keymaps then
		for _, mapping in ipairs({
			{ opts.keymaps.next_file, "next", "file" },
			{ opts.keymaps.prev_file, "prev", "file" },
			{ opts.keymaps.next_hunk, "next", "hunk" },
			{ opts.keymaps.prev_hunk, "previous", "hunk" },
		}) do
			if mapping[1] then
				local definition = {
					key = mapping[1],
					callback = function()
						if mapping[3] == "file" then
							M.navigate_file(mapping[2], vim.v.count1)
						else
							M.jump_to_hunk(mapping[2])
						end
					end,
					desc = "lazyvcs " .. mapping[2] .. " comparison " .. mapping[3],
				}
				s.pane_mappings[#s.pane_mappings + 1] = definition
				sidebar_mappings[#sidebar_mappings + 1] = definition
			end
		end
	end
	require("lazyvcs.window_controls").register(s, function(win, buf)
		if not s.closed then
			if win == s.sidewin and buf == s.sidebar then
				return sidebar_mappings
			end
			if (win == s.leftwin and buf == s.left) or (win == s.rightwin and buf == s.right) then
				return s.pane_mappings
			end
		end
	end, 20)
	for _, buf in ipairs({ s.sidebar, s.left, s.right }) do
		bind(s, buf)
	end
	compat.keymap_set("n", "<2-LeftMouse>", s.actions.review, { buffer = s.sidebar, silent = true })
	s.select_snapshot = function(resource, position)
		local index = s.rows_cache and s.rows_cache.by_path[resource.pair.path]
		if not index then
			return
		end
		local item = s.items[index]
		if sidebar_shown(s) then
			vim.api.nvim_win_set_cursor(s.sidewin, { s.row_by_path[item.relpath], 0 })
		end
		local intent = navigation.intent(s, item, "native")
		intent.position, intent.side = position, resource.side
		preview(s, item, "text", nil, intent)
	end
	s.reload = function(resource)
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
	s.augroup = vim.api.nvim_create_augroup("lazyvcs_compare_" .. s.tab, { clear = true })
	vim.api.nvim_create_autocmd("WinEnter", {
		group = s.augroup,
		callback = util.safe_callback(function()
			rail.focus(s, function()
				return not alive(s)
					or s.transitioning
					or s.resizing
					or (s.swapping or 0) > 0
					or (s.router and s.router.busy())
			end, function()
				resize(s)
			end)
		end),
	})
	s.router = require("lazyvcs.compare_open").setup(s, {
		remember = navigation.remember,
		restore = function(win, views)
			local status = set_panes(s, pane_request(s, { routing_win = win, views = views }))
			if status == "installed" then
				resize(s)
			end
			return status
		end,
		-- A slot got its own buffer back from a picker without a routing restore.
		-- Its window record holds the labels from before the picker opened.
		relabel = function()
			preview_options(s, s.leftwin)
			preview_options(s, s.rightwin)
			set_label(s, s.leftwin, s.left_label, s.left)
			set_label(s, s.rightwin, s.right_label, s.right)
			view.labels(s)
		end,
		resume = function()
			local deferred = s.deferred_display
			s.deferred_display = nil
			if deferred then
				set_panes(s, deferred)
			end
			resize(s)
		end,
		snapshot = function(resource, position)
			local owner = resource.session
			if owner and alive(owner) then
				if owner ~= s then
					vim.api.nvim_set_current_tabpage(owner.tab)
					vim.api.nvim_set_current_win(resource.side == "base" and owner.leftwin or owner.rightwin)
				end
				owner.select_snapshot(resource, position)
			end
		end,
		jump = function(buf, position)
			local name = util.buf_path(buf)
			local path = name and s.root and util.relative_literal_path(s.root, name)
			if path and s.rows_cache and s.rows_cache.by_path[path] then
				s.select_snapshot({ pair = { path = path }, side = "saved" }, position)
				return true
			end
		end,
		edit = function(buf, position)
			edit_buffer(s, buf, position)
		end,
	})
	autocmd({ "WinLeave", "TabLeave", "CursorMoved" }, {
		group = s.augroup,
		callback = function(args)
			local intent = s.navigation_intent
			if intent and not s.resizing and (s.swapping or 0) == 0 then
				local item = selected(s)
				if
					args.event ~= "CursorMoved"
					or (vim.api.nvim_get_current_win() == s.sidewin and item ~= intent.item)
				then
					navigation.cancel(s)
				end
			end
		end,
	})
	autocmd("OptionSet", {
		group = s.augroup,
		pattern = "diffopt",
		callback = function()
			if alive(s) and s.preview_result and s.shown_item and s.mode == "text" then
				if s.worktree then
					update_worktree(s, s.worktree)
					return
				end
				local reviewed = s.navigation and s.navigation.reviewed
				navigation.load(s, s.preview_result, s.shown_item)
				s.navigation.reviewed = reviewed == true
			end
		end,
	})
	autocmd("TabClosed", {
		group = s.augroup,
		callback = function()
			schedule(function()
				if not vim.api.nvim_tabpage_is_valid(s.tab) then
					M.close(s, false)
				end
			end)
		end,
	})
	autocmd({ "VimResized", "TabEnter", "WinResized" }, {
		group = s.augroup,
		callback = function(args)
			resize(s, args.event == "WinResized")
		end,
	})
	-- A session sourced from this tab closes all but one of Compare's windows
	-- (:only) and edits its own files in the one that is left.
	autocmd("SessionLoadPost", {
		group = s.augroup,
		callback = function()
			local left = 0
			for _, win in ipairs({ s.sidewin, s.leftwin, s.rightwin }) do
				if valid(win) then
					left = left + 1
				end
			end
			if vim.api.nvim_tabpage_is_valid(s.tab) and left <= 1 then
				s.session_replaced = true
			end
		end,
	})
	autocmd("WinClosed", {
		group = s.augroup,
		callback = function(event)
			local win = tonumber(event.match)
			if win == s.sidewin or win == s.leftwin or win == s.rightwin then
				-- End owned pane state while the surviving panes still show their
				-- buffers. A session's :only closes siblings before hiding the last
				-- pane's file, when the router can no longer restore the layout.
				for _, pane in ipairs({ s.leftwin, s.rightwin }) do
					release_pane_buffer(s, pane)
				end
				local record = win == s.rightwin and s.worktree or nil
				invalidate_panes(s)
				schedule(function()
					if record and record.deleted and alive(s) and s.worktree == record then
						worktree_event(s, "deleted", record)
					elseif not valid(s.rightwin) or not valid(s.leftwin) or not valid(s.sidewin) then
						M.close(s, vim.api.nvim_get_current_tabpage() == s.tab)
					end
				end)
			end
		end,
	})
	vim.api.nvim_set_current_win(s.sidewin)
	M.refresh(s)
	return s
end
local function open_session(opts, origin)
	local current_buf = vim.api.nvim_get_current_buf()
	local path = opts.path or (util.is_real_file_buffer(current_buf) and util.buf_path(current_buf)) or vim.fn.getcwd()
	path = util.canonical_path(path)
	for _, existing in pairs(sessions) do
		if
			alive(existing)
			and existing.origin_tab == origin.origin_tab
			and (existing.path == path or existing.root == path)
		then
			vim.api.nvim_set_current_tabpage(existing.tab)
			vim.api.nvim_set_current_win(existing.sidewin)
			if opts.base then
				existing.base, existing.explicit_base = opts.base, true
			end
			if opts.include_untracked ~= nil then
				existing.include_untracked = opts.include_untracked
			end
			if opts.editable ~= nil then
				existing.editable = opts.editable
			end
			existing.choose_base_requested = opts.choose_base or nil
			M.refresh(existing)
			return existing
		end
	end
	local s = vim.tbl_extend("force", origin, {
		path = path,
		base = opts.base,
		explicit_base = opts.base ~= nil,
		include_untracked = opts.include_untracked ~= false,
		explicit_untracked = opts.include_untracked,
		choose_base_requested = opts.choose_base,
		items = {},
		rows = {},
		row_by_path = {},
		mode = "message",
		editable = opts.editable,
		explicit_editable = opts.editable,
		pane_epoch = 0,
		manual_width = math.min(38, math.max(20, math.floor(vim.o.columns / 4))),
	})

	if s.editable == nil then
		s.editable = config.get().compare.editable
	end
	local ok, result = pcall(construct_session, s)
	if ok then
		return result
	end
	s.closed = true
	require("lazyvcs.window_controls").unregister(s)
	for _, field in ipairs({ "job", "preview_job", "worktree_list_job" }) do
		pcall(cancel, s, field)
	end
	if s.router then
		pcall(s.router.close)
	end
	if s.augroup then
		pcall(vim.api.nvim_del_augroup_by_id, s.augroup)
	end
	if s.tab then
		sessions[s.tab] = nil
		if vim.api.nvim_tabpage_is_valid(s.tab) then
			pcall(function()
				vim.cmd("tabclose! " .. vim.api.nvim_tabpage_get_number(s.tab))
			end)
		end
	end
	for _, win in ipairs({ s.leftwin, s.rightwin }) do
		pcall(highlighting.release, win)
	end
	worktree.release(s, s.worktree)
	worktree.trim_jumps(s, true)
	buffers.abort(s)
	if valid(s.origin_win) then
		pcall(vim.api.nvim_set_current_win, s.origin_win)
	end
	util.notify("Could not open comparison: " .. tostring(result):gsub("%s+", " "), vim.log.levels.ERROR)
	return nil
end
function M.action(name)
	local found = false
	for _, action in ipairs(catalog) do
		if action.name == name and action.public then
			found = true
			break
		end
	end
	if not found then
		error("lazyvcs unknown comparison action: " .. tostring(name))
	end
	local s = sessions[vim.api.nvim_get_current_tabpage()]
	if not s or s.closed then
		return false
	end
	s.actions[name]()
	return true
end

function M.open(opts)
	opts = opts or {}
	if opts.editable ~= nil then
		vim.validate("compare editable", opts.editable, "boolean")
	end
	local existing = sessions[vim.api.nvim_get_current_tabpage()]
	if existing and (not opts.path or opts.path == existing.root or opts.path == existing.path) then
		if opts.base then
			existing.base, existing.explicit_base = opts.base, true
		end
		if opts.include_untracked ~= nil then
			existing.include_untracked = opts.include_untracked
		end
		if opts.editable ~= nil then
			existing.editable = opts.editable
		end
		existing.choose_base_requested = opts.choose_base or nil
		M.refresh(existing)
		return existing
	end
	local native = package.loaded["lazyvcs.source_control.native"]
	local context = native and native.comparison_context()
	local origin = existing
			and {
				origin_tab = existing.origin_tab,
				origin_win = existing.origin_win,
				origin_edit_win = existing.origin_edit_win,
				origin_sidebar_path = existing.origin_sidebar_path,
			}
		or context
		or {
			origin_tab = vim.api.nvim_get_current_tabpage(),
			origin_win = vim.api.nvim_get_current_win(),
			origin_edit_win = vim.api.nvim_get_current_win(),
		}
	if context and not opts.path then
		if context.path then
			opts = vim.tbl_extend("force", opts, { path = context.path })
		elseif #context.repos == 1 then
			opts = vim.tbl_extend("force", opts, { path = context.repos[1].root })
		elseif #context.repos > 1 then
			return require("lazyvcs.picker").select(
				context.repos,
				{
					prompt = "Repository to compare",
					format_item = function(repo)
						return repo.root
					end,
				},
				protected(function(repo)
					if repo and valid(origin.origin_win) then
						open_session(vim.tbl_extend("force", opts, { path = repo.root }), origin)
					end
				end)
			)
		else
			return util.notify(
				"No visible repository to compare. Wait for discovery or select a repository.",
				vim.log.levels.INFO
			)
		end
	end
	return open_session(opts, origin)
end
function M.blame_target(buf)
	local s = sessions[vim.api.nvim_get_current_tabpage()]
	if not s or (buf ~= s.left and buf ~= s.right) then
		return nil
	end
	if s.mode ~= "text" or not s.preview_result or not s.shown_item then
		return nil, "Select a text preview before requesting blame"
	end
	if s.worktree and buf == s.worktree.buf then
		return nil
	end
	local item, snapshot, result = s.shown_item, s.snapshot, s.preview_result
	local side = buf == s.left and "base" or "saved"
	local lines = side == "base" and result.left or result.right
	if
		#lines == 0
		or (item.kind == "dir" and not item.kind_before)
		or (side == "base" and item.kind_before == "dir")
		or (side == "saved" and (item.kind_after == "dir" or item.obstructed or result.right_label == "OBSTRUCTED WORKTREE"))
		or item.property_only
		or result.right_label == "SUBMODULE / DIRECTORY"
	then
		return nil, "This preview has no file lines to blame"
	end
	return {
		path = s.root .. "/" .. item.relpath,
		snapshot = snapshot,
		item = item,
		side = side,
		bytes = side == "base" and result.left_bytes or result.right_bytes,
		text = side == "base" and result.left_document or result.right_document,
		valid = function()
			return alive(s) and s.snapshot == snapshot and s.preview_result == result and s.mode == "text"
		end,
	}
end

function M.current()
	return sessions[vim.api.nvim_get_current_tabpage()]
end
M._state = M.current
return M
