-- Draws the sidebar buffer: one line per visible node with right-aligned
-- metadata, highlights, auto-fit width, and the cursor and view kept across
-- redraws.
local config = require("lazyvcs.config")
local compat = require("lazyvcs.compat")
local display = require("lazyvcs.source_control.display")
local model = require("lazyvcs.source_control.model")
local util = require("lazyvcs.util")
local window = require("lazyvcs.source_control.window")

local M = {}

local states = window.states
local tabid = window.tabid
local valid_buf = window.valid_buf
local owns_window = window.owns_window

local ns = vim.api.nvim_create_namespace("lazyvcs_native")
local strwidth = vim.api.nvim_strwidth

local function setup_highlights()
	vim.api.nvim_set_hl(0, "LazyVcsDisabled", { default = true, link = "Comment" })
	vim.api.nvim_set_hl(0, "LazyVcsBusy", { default = true, link = "DiagnosticInfo" })
	vim.api.nvim_set_hl(0, "LazyVcsFile", { default = true, link = "Normal" })
	vim.api.nvim_set_hl(0, "LazyVcsSection", { default = true, link = "Title" })
	vim.api.nvim_set_hl(0, "LazyVcsSecondary", { default = true, link = "Comment" })
end

setup_highlights()
vim.api.nvim_create_autocmd("ColorScheme", {
	group = vim.api.nvim_create_augroup("lazyvcs_source_control_highlights", { clear = true }),
	callback = util.safe_callback(setup_highlights),
})

local function truncate_left(text, max_width)
	text = text or ""
	if max_width <= 0 then
		return ""
	end
	if strwidth(text) <= max_width then
		return text
	end
	if max_width <= 3 then
		local chars = vim.fn.strchars(text)
		return vim.fn.strcharpart(text, math.max(0, chars - max_width), max_width)
	end
	local suffix_width = max_width - 3
	local out = ""
	for index = vim.fn.strchars(text) - 1, 0, -1 do
		local next_text = vim.fn.strcharpart(text, index, 1) .. out
		if strwidth(next_text) > suffix_width then
			break
		end
		out = next_text
	end
	return "..." .. out
end

local function compact_sync_text(sync)
	local text = sync and sync.text or ""
	local status = sync and sync.status or ""
	if text == "" then
		return ""
	end
	if status == "publish" then
		return "Pub"
	end
	-- Parenthesised so this returns one value, not (string, count) -- see the
	-- note on `util.trim`.
	return (text:gsub("%s+", ""))
end

local function repo_count_text(counts)
	if counts and counts.complete == false then
		return "?"
	end
	local local_changes = counts and counts.local_changes or 0
	if local_changes <= 0 then
		return ""
	end
	return tostring(local_changes)
end

local function status_text_for_width(sync, counts, max_width)
	local full = sync and sync.text or ""
	local compact = compact_sync_text(sync)
	local count = repo_count_text(counts)
	for _, candidate in ipairs({ full, compact, count }) do
		if candidate ~= "" and strwidth(candidate) <= max_width then
			return candidate
		end
	end
	return nil
end

local function fit_right_text(text, max_width, min_width)
	text = text or ""
	min_width = min_width or 1
	if text == "" or max_width < min_width then
		return nil
	end
	if strwidth(text) <= max_width then
		return text
	end
	local truncated = truncate_left(text, max_width)
	if strwidth(truncated) < min_width then
		return nil
	end
	return truncated
end

local function compose_right_meta(primary, sync, counts, max_width)
	max_width = math.max(0, max_width or 0)
	local status = status_text_for_width(sync, counts, max_width)
	if not primary or primary == "" then
		return status or ""
	end
	if status and status ~= "" then
		local primary_budget = max_width - strwidth(status) - 1
		if primary_budget >= 8 then
			local display = fit_right_text(primary, primary_budget, 8)
			if display then
				return display .. " " .. status
			end
		end
		return status
	end
	return fit_right_text(primary, max_width, 8) or ""
end

local ICONS = {
	root = "󰉋",
	commit_input = "󰏫",
	action_button = "󰒓",
	view_section = "󰉋",
	section = "󰉋",
	folder = "",
	message = "󰍩",
}

local function icon(node)
	if node.type == "repo_selector" or node.type == "repo_changes" then
		return node.extra and node.extra.vcs == "svn" and "󰘦" or "󰊢"
	end
	return ICONS[node.type] or "󰈙"
end

local function root_meta(extra, max_width)
	local total = extra.hydration_total
	if not total then
		return extra.hydration_active and "󰑓" or ""
	end
	if not extra.hydration_visible then
		return ""
	end
	local settled = total - extra.hydration_pending
	local count = string.format("%d/%d", settled, total)
	local bar_width = 6
	local filled = math.floor(bar_width * settled / total)
	local bar = string.rep("█", filled) .. string.rep("░", bar_width - filled) .. " " .. count
	return strwidth(bar) <= max_width and bar or count
end

local function right_meta(node, max_width)
	local extra = node.extra or {}
	if node.type == "repo_selector" then
		return compose_right_meta(display.label(extra.path_label), extra.sync, extra.counts, max_width)
	end
	if node.type == "repo_changes" then
		return compose_right_meta(display.label(extra.branch), extra.sync, extra.counts, max_width)
	end
	if node.type == "commit_input" and extra.show_input_action_button then
		local label = extra.primary_label or ""
		if strwidth(label) > (max_width or 0) then
			label = label:match("^(%S+)") or label
			if label:match("^Loading") then
				label = "Loading"
			end
		end
		return strwidth(label) <= (max_width or 0) and label or ""
	end
	if node.type == "file" and extra.status then
		return vim.trim(extra.status)
	end
	return ""
end

local function display_name(node)
	if node.type == "repo_selector" then
		local prefix = node.extra and node.extra.visible and "● " or "○ "
		if node.extra and node.extra.focused then
			prefix = "▸ "
		end
		return prefix .. display.label(node.name)
	end
	return display.label(node.name)
end

local TYPE_HIGHLIGHTS = {
	repo_selector = "Directory",
	repo_changes = "Directory",
	folder = "Directory",
	commit_input = "String",
	action_button = "Function",
	file = "LazyVcsFile",
	section = "LazyVcsSection",
	view_section = "LazyVcsSection",
}

local function highlight_for(node)
	if node.extra and node.extra.disabled then
		return "LazyVcsDisabled"
	end
	if node.extra and node.extra.error then
		return "DiagnosticError"
	end
	return TYPE_HIGHLIGHTS[node.type] or "LazyVcsSecondary"
end

local function desired_line_width(node, depth)
	local has_children = #(node.children or {}) > 0
	local marker = has_children and "▾ " or "  "
	local left = string.rep("  ", depth) .. marker .. icon(node) .. " " .. display_name(node)
	local extra = node.extra or {}
	local meta = ""
	if node.type == "root" and extra.hydration_active and not extra.hydration_total then
		meta = "󰑓"
	elseif node.type == "repo_selector" then
		local primary = display.label(extra.path_label)
		local sync = extra.sync and extra.sync.text or ""
		meta = vim.trim((primary .. " " .. sync):gsub("%s+", " "))
	elseif node.type == "repo_changes" then
		local primary = display.label(extra.branch)
		local sync = extra.sync and extra.sync.text or ""
		meta = vim.trim((primary .. " " .. sync):gsub("%s+", " "))
	elseif node.type == "commit_input" and extra.show_input_action_button then
		meta = extra.primary_label or ""
	elseif node.type == "file" and extra.status then
		meta = vim.trim(extra.status)
	end
	if meta == "" then
		return strwidth(left)
	end
	return strwidth(left) + 1 + strwidth(meta)
end

local function line_for_node(node, depth, width)
	local expanded = node.is_expanded and node:is_expanded() or false
	local has_children = #(node.children or {}) > 0
	local marker = has_children and (expanded and "▾ " or "▸ ") or "  "
	local prefix = string.rep("  ", depth) .. marker .. icon(node) .. " "
	local left = prefix .. display_name(node)
	local left_width = strwidth(left)
	local meta
	if node.type == "root" then
		prefix = prefix .. "SC: "
		local min_path_width = 8
		meta = root_meta(node.extra, width - strwidth(prefix) - min_path_width - 1)
		local budget = width - (node.extra.hydration_visible and strwidth(meta) + 1 or 0)
		if left_width >= budget then
			left = prefix .. truncate_left(display.label(node.path), budget - strwidth(prefix))
			left_width = strwidth(left)
		end
	elseif left_width >= width then
		return util.truncate_display(left, width)
	else
		meta = right_meta(node, width - left_width - 1)
	end

	if meta == "" then
		return left
	end
	local padding = width - left_width - strwidth(meta)
	if padding < 1 then
		return left
	end
	return left .. string.rep(" ", padding) .. meta, #left + padding
end

local function selection_identity(node)
	local extra = node and node.extra or {}
	if node and node.type == "file" then
		return table.concat({ extra.repo_root or "", extra.section or "", extra.relpath or "" }, "\0")
	end
end

local function capture_view(state)
	if not owns_window(state) then
		return nil
	end
	local ok, cursor = pcall(vim.api.nvim_win_get_cursor, state.winid)
	if not ok then
		return nil
	end
	local node = state.lazyvcs_line_nodes and state.lazyvcs_line_nodes[cursor[1]] or nil
	local view
	pcall(vim.api.nvim_win_call, state.winid, function()
		view = vim.fn.winsaveview()
	end)
	return {
		node_id = node and node.id or nil,
		selection_identity = selection_identity(node),
		lnum = cursor[1],
		col = cursor[2],
		view = view,
	}
end

local function line_for_node_id(state, node_id, identity)
	if not node_id then
		return nil
	end
	for line, node in pairs(state.lazyvcs_line_nodes or {}) do
		if node.id == node_id or (identity and selection_identity(node) == identity) then
			return line
		end
	end
	return nil
end

local function restore_view(state, saved)
	if not saved or not owns_window(state) then
		return
	end
	local current_win = vim.api.nvim_get_current_win()
	pcall(vim.api.nvim_win_call, state.winid, function()
		if saved.view then
			pcall(vim.fn.winrestview, saved.view)
		end
		local line_count = math.max(1, vim.api.nvim_buf_line_count(state.bufnr))
		local lnum = line_for_node_id(state, saved.node_id, saved.selection_identity)
			or math.min(saved.lnum or 1, line_count)
		local line = vim.api.nvim_buf_get_lines(state.bufnr, lnum - 1, lnum, false)[1] or ""
		vim.api.nvim_win_set_cursor(state.winid, { lnum, math.min(saved.col or 0, #line) })
	end)
	if window.valid_win(current_win) and vim.api.nvim_get_current_win() ~= current_win then
		pcall(vim.api.nvim_set_current_win, current_win)
	end
end

local function attach_node_methods(state, node)
	node.is_expanded = function(current)
		return state.lazyvcs_expanded[current.id] == true
	end
	return node
end

local function apply_force_expand(state, node)
	if not node then
		return
	end
	if state.lazyvcs_force_expand and state.lazyvcs_force_expand[node.id] then
		state.lazyvcs_expanded[node.id] = true
		local repo = node.type == "repo_changes" and state.lazyvcs_repo_cache[node.extra.repo_root]
		if not repo or repo.details_loaded or repo.detail_error or repo.error then
			state.lazyvcs_force_expand[node.id] = nil
		end
		if node.type == "repo_changes" then
			for _, child in ipairs(node.children or {}) do
				if child.type == "section" then
					state.lazyvcs_expanded[child.id] = true
				end
			end
		end
	end
	for _, child in ipairs(node.children or {}) do
		apply_force_expand(state, child)
	end
end

local function add_line(state, lines, marks, node, depth, width)
	attach_node_methods(state, node)
	local expanded = state.lazyvcs_expanded[node.id] == true
	local has_children = #(node.children or {}) > 0
	if state.lazyvcs_auto_expand_width then
		state.lazyvcs_longest_line_width =
			math.max(state.lazyvcs_longest_line_width or 0, desired_line_width(node, depth))
	end
	local line, meta_start = line_for_node(node, depth, width)
	lines[#lines + 1] = line
	marks[#lines] = {
		node = node,
		highlight = highlight_for(node),
		meta_start = meta_start,
		meta_highlight = node.type == "root" and "LazyVcsBusy"
			or node.extra and node.extra.sync and node.extra.sync.highlight,
	}
	if not has_children or not expanded then
		return
	end
	for _, child in ipairs(node.children or {}) do
		add_line(state, lines, marks, child, depth + 1, width)
	end
end

local function sidebar_width(state)
	if owns_window(state) then
		return vim.api.nvim_win_get_width(state.winid)
	end
	return config.get().source_control.width
end

local function max_auto_width()
	local source_opts = config.get().source_control
	return math.max(20, math.floor(vim.o.columns * source_opts.auto_expand_max_width_ratio))
end

local function auto_width_target(state)
	local source_opts = config.get().source_control
	local base_width = state.lazyvcs_last_user_width or source_opts.width
	local desired = (state.lazyvcs_longest_line_width or base_width) + 1
	return math.min(max_auto_width(), math.max(base_width, desired))
end

local function maybe_apply_auto_width(state)
	if not owns_window(state) or not state.lazyvcs_auto_expand_width then
		return false
	end
	local target = auto_width_target(state)
	if target == vim.api.nvim_win_get_width(state.winid) then
		return false
	end
	compat.win_set_width(state.winid, target)
	return true
end

local function build_lines(state, root)
	local width = math.max(20, sidebar_width(state))
	local lines = {}
	local marks = {}
	state.lazyvcs_longest_line_width = 0
	add_line(state, lines, marks, root, 0, width)
	return lines, marks
end

function M.schedule_render(state)
	if not state or state.lazyvcs_render_pending then
		return
	end
	state.lazyvcs_render_pending = true
	window.schedule(function()
		state.lazyvcs_render_pending = false
		if states[state.tabid] == state and owns_window(state) then
			M.render(state)
		end
	end)
end

local function render(state)
	state = state or states[tabid()]
	if not state or not valid_buf(state.bufnr) then
		return
	end
	local saved_view = capture_view(state)
	local pending = state.lazyvcs_refresh_view
	if pending and not vim.deep_equal(saved_view, pending.expected) then
		state.lazyvcs_refresh_view = nil
		pending = nil
	end
	if pending then
		saved_view = pending.saved
	end
	state.lazyvcs_commit_drafts = state.lazyvcs_commit_drafts or {}
	local root = model.collect(state, {
		root = state.path,
		scan_depth = config.get().source_control.scan_depth,
	})
	state.lazyvcs_expanded[root.id] = true
	for _, child in ipairs(root.children or {}) do
		state.lazyvcs_expanded[child.id] = state.lazyvcs_expanded[child.id] ~= false
	end
	apply_force_expand(state, root)

	local lines, marks = build_lines(state, root)
	if maybe_apply_auto_width(state) then
		lines, marks = build_lines(state, root)
	end
	local nodes = {}
	for index, mark in ipairs(marks) do
		nodes[index] = mark.node
	end

	vim.bo[state.bufnr].modifiable = true
	vim.api.nvim_buf_set_lines(state.bufnr, 0, -1, false, lines)
	vim.bo[state.bufnr].modifiable = false
	state.lazyvcs_line_nodes = nodes
	vim.api.nvim_buf_clear_namespace(state.bufnr, ns, 0, -1)
	for index, mark in ipairs(marks) do
		vim.api.nvim_buf_set_extmark(state.bufnr, ns, index - 1, 0, {
			end_row = index,
			hl_group = mark.highlight,
			hl_eol = true,
			priority = 100,
		})
		if mark.meta_start and mark.meta_highlight then
			vim.api.nvim_buf_set_extmark(state.bufnr, ns, index - 1, mark.meta_start, {
				end_col = #lines[index],
				hl_group = mark.meta_highlight,
				priority = 110,
			})
		end
	end
	restore_view(state, saved_view)
	if pending then
		if
			line_for_node_id(state, saved_view and saved_view.node_id, saved_view and saved_view.selection_identity)
			or (
				not state.lazyvcs_discovering
				and not state.lazyvcs_hydration_active
				and not next(state.lazyvcs_restore_details or {})
				and not next(state.lazyvcs_loading_details or {})
			)
		then
			state.lazyvcs_refresh_view = nil
		else
			pending.expected = capture_view(state)
		end
	end
	if owns_window(state) then
		state.lazyvcs_rendered_width = vim.api.nvim_win_get_width(state.winid)
		state.lazyvcs_rendered_columns = vim.o.columns
	end
end

function M.render(state)
	state = state or states[tabid()]
	local ok, err = pcall(render, state)
	if state and valid_buf(state.bufnr) then
		vim.bo[state.bufnr].modifiable = false
	end
	if not ok then
		util.notify("Could not render source control: " .. tostring(err):gsub("[\r\n]+", " "), vim.log.levels.ERROR)
		return false
	end
	return true
end

M.setup_highlights = setup_highlights
M.capture_view = capture_view

return M
