-- Loads a Compare session: finds the repository, asks for and remembers the
-- base for each branch, and lists the changed files.
local backends = require("lazyvcs.backends")
local common = require("lazyvcs.backends.comparison")
local util = require("lazyvcs.util")
local json = require("lazyvcs.json_file")
local view = require("lazyvcs.compare_view")
local navigation = require("lazyvcs.compare_navigation")
local buffers = require("lazyvcs.compare_buffers")
local panes = require("lazyvcs.compare_panes")
local show = require("lazyvcs.compare_display")
local M = {}
local display = view.display
local sessions, protected, close, alive, cancel =
	panes.sessions, panes.protected, panes.close, panes.alive, panes.cancel
local sidebar_shown, selected, capture, restore = panes.sidebar_shown, panes.selected, panes.capture, panes.restore
local resize, message, panes_usable, pane_request = panes.resize, panes.message, panes.panes_usable, panes.pane_request
local set_panes, failure, preview, summarize_items = show.set_panes, show.failure, show.preview, show.summarize_items

local function state_path()
	return vim.fn.stdpath("state") .. "/lazyvcs/comparisons.json"
end
local function choose_base(s)
	if s.prompting then
		return
	end
	s.prompting = true
	local ok, err = pcall(
		vim.ui.input,
		{
			prompt = s.vcs == "git" and "Comparison base (branch or commit): " or "SVN base URL@revision: ",
			default = s.base or s.context.suggestion or "",
		},
		protected(function(value)
			s.prompting = false
			if not alive(s) then
				return
			end
			if not value or value == "" then
				if not s.base then
					close(s)
				elseif not s.snapshot then
					M.refresh(s)
				end
				return
			end
			s.base, s.explicit_base = value, true
			M.refresh(s)
		end)
	)
	if not ok then
		s.prompting = false
		error(err, 0)
	end
end
local function matching(s)
	for _, other in pairs(sessions) do
		if other ~= s and alive(other) and other.origin_tab == s.origin_tab and other.root == s.root then
			return other
		end
	end
end
function M.refresh(s, context_checked)
	s = s or sessions[vim.api.nvim_get_current_tabpage()]
	if not s or not alive(s) then
		return
	end
	if not context_checked then
		s.worktree_deleted = nil
		navigation.cancel(s)
		navigation.remember(s)
		if not s.restore and s.snapshot then
			local cursor = selected(s)
			s.restore = {
				cursor = cursor and cursor.relpath,
				shown = s.shown_item and s.shown_item.relpath,
				side = capture(s.sidewin),
				index = cursor and s.rows_cache.by_path[cursor.relpath],
				views = s.text_views or { capture(s.leftwin), capture(s.rightwin) },
				reviewed = s.navigation and s.navigation.reviewed,
			}
		end
		s.navigation = nil
		s.generation, s.preview_generation = (s.generation or 0) + 1, (s.preview_generation or 0) + 1
		cancel(s, "job")
		cancel(s, "preview_job")
		cancel(s, "worktree_list_job")
		s.preview_result, s.text_views, s.snapshot = nil, nil, nil
	end
	local generation, epoch = s.generation, s.pane_epoch or 0
	if not s.provider then
		if s.resolution_failed then
			backends.invalidate()
		end
		message(s, "Finding repository...")
		s.job = backends.resolve_async(s.path, function(backend, root, err)
			if not panes_usable(s, epoch) or generation ~= s.generation then
				return
			end
			s.job = nil
			if not backend then
				s.resolution_failed = true
				return failure(s, err)
			end
			s.resolution_failed = nil
			s.root, s.vcs, s.provider = root, backend.name, common.provider(backend.name)
			local other = matching(s)
			if other then
				if s.explicit_base then
					other.base, other.explicit_base = s.base, true
				end
				if s.explicit_untracked ~= nil then
					other.include_untracked = s.explicit_untracked
				end
				if s.explicit_editable ~= nil then
					other.editable = s.explicit_editable
				end
				other.choose_base_requested = s.choose_base_requested
				close(s, false)
				vim.api.nvim_set_current_tabpage(other.tab)
				vim.api.nvim_set_current_win(other.sidewin)
				M.refresh(other)
				return
			end
			M.refresh(s)
		end)
		return
	end
	if not context_checked then
		message(s, "Loading saved changes...")
		s.job = s.provider.context(s, function(context, err)
			if not panes_usable(s, epoch) or generation ~= s.generation then
				return
			end
			s.job = nil
			if not context then
				return failure(s, err)
			end
			if (not s.context or s.context.branch ~= context.branch) and not s.explicit_base then
				s.base = context.branch and json.read(state_path())[s.root .. "\n" .. context.branch] or nil
			end
			s.context = context
			M.refresh(s, true)
		end)
		return
	end
	s.explicit_base = false
	if s.choose_base_requested then
		s.choose_base_requested = nil
		return choose_base(s)
	end
	if not s.base then
		message(s, "Select a comparison base")
		return choose_base(s)
	end
	s.items, s.snapshot, s.uncounted = {}, nil, nil
	message(s, "Loading saved changes...")
	set_panes(
		s,
		pane_request(s, {
			mode = "message",
			left = {},
			right = {},
			keep_labels = true,
		})
	)
	s.job = s.provider.resolve(s, s.base, function(snapshot, err)
		if not panes_usable(s, epoch) or generation ~= s.generation then
			return
		end
		if not snapshot then
			s.job = nil
			return failure(s, err)
		end
		s.job = s.provider.list(snapshot, s.include_untracked, function(items, list_err)
			if not panes_usable(s, epoch) or generation ~= s.generation then
				return
			end
			s.job = nil
			if not items then
				return failure(s, list_err)
			end
			local paths = {}
			for _, item in ipairs(items) do
				if paths[item.relpath] then
					return failure(s, "Duplicate comparison path: " .. display(item.relpath))
				end
				paths[item.relpath] = true
			end
			buffers.reconcile(s, snapshot, items)
			navigation.reconcile(s, snapshot, items)
			s.snapshot, s.items = snapshot, items
			if s.context.branch and s.context.branch ~= "" then
				local saved = json.read(state_path())
				saved[s.root .. "\n" .. s.context.branch] = s.base
				local ok, save_err = json.write(state_path(), saved)
				if not ok then
					util.notify(save_err, vim.log.levels.WARN)
				end
			end
			summarize_items(s, items)
			resize(s)
			local saved = s.restore
			s.restore = nil
			if #items > 0 then
				local index = saved and saved.cursor and s.rows_cache.by_path[saved.cursor]
				index = index or math.min(#items, saved and saved.index or 1)
				local item = items[index]
				if sidebar_shown(s) then
					vim.api.nvim_win_set_cursor(s.sidewin, { s.row_by_path[item.relpath], 0 })
					if saved and saved.side then
						saved.side.lnum = s.row_by_path[item.relpath]
						restore(s.sidewin, saved.side)
					end
				end
				local shown = saved and saved.shown and s.rows_cache.by_path[saved.shown]
				preview(s, shown and items[shown] or item, "text", shown and saved.views, nil, shown and saved.reviewed)
			else
				set_panes(
					s,
					pane_request(s, {
						mode = "message",
						left = {},
						right = {},
						left_label = "No saved changes",
						right_label = "SAVED WORKTREE",
					})
				)
			end
		end)
	end)
end

M.choose_base = choose_base
return M
