local MiniTest = require("mini.test")

local child = MiniTest.new_child_neovim()
local eq = MiniTest.expect.equality
local T = MiniTest.new_set()
local repo_root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":h:h")

local function child_setup()
	child.restart({ "--cmd", "set lines=40 columns=120" })
	child.cmd("let $LAZYVCS_REPO_ROOT = " .. vim.fn.string(repo_root))
	child.cmd("luafile " .. vim.fn.fnameescape(repo_root .. "/tests/minitest_child_init.lua"))
	child.cmd("set lines=40 columns=120")
end

local function make_workspace()
	return child.lua_get([[(function()
local function exec(args, cwd)
  local result = vim.system(args, { cwd = cwd, text = true }):wait()
  assert(result.code == 0, table.concat(args, " ") .. "\n" .. (result.stderr or ""))
end

local root = vim.fn.tempname()
workspaces[#workspaces + 1] = root
local repos = {
  root .. "/team-a/demo-webserver",
  root .. "/team-b/libadn",
}
for _, repo in ipairs(repos) do
  vim.fn.mkdir(repo, "p")
  exec({ "git", "init" }, repo)
  vim.fn.writefile({ "changed" }, repo .. "/changed.txt")
end
return root
end)()]])
end

-- Await discovery before inspecting sidebar node tables.
local function wait_for_discovery()
	child.lua([[
local state = require("lazyvcs.source_control.native")._state()
if state then
  -- Assert on the wait: swallowing a timeout would surface as a confusing
  -- downstream assertion about missing repository rows rather than naming the
  -- real cause.
  assert(vim.wait(15000, function()
    return state.lazyvcs_discovering ~= true and state.lazyvcs_repo_specs ~= nil
  end, 10), "repository discovery did not finish")
end
]])
end

-- Await discovery before capturing the sidebar; the first frame contains no repository
-- rows.
local function sidebar_state()
	return child.lua_get([[(function()
local state = require("lazyvcs.source_control.native")._state()
if not state then
  return nil
end
assert(vim.wait(15000, function()
  return state.lazyvcs_discovering ~= true and state.lazyvcs_repo_specs ~= nil
end, 10), "repository discovery did not finish")
return {
  winid = state.winid,
  bufnr = state.bufnr,
  width = vim.api.nvim_win_is_valid(state.winid) and vim.api.nvim_win_get_width(state.winid) or nil,
  current_win = vim.api.nvim_get_current_win(),
  cursor = vim.api.nvim_win_is_valid(state.winid) and vim.api.nvim_win_get_cursor(state.winid) or nil,
  text = vim.api.nvim_buf_is_valid(state.bufnr) and table.concat(vim.api.nvim_buf_get_lines(state.bufnr, 0, -1, false), "\n") or "",
}
end)()]])
end

T["native sidebar"] = MiniTest.new_set({
	hooks = {
		pre_case = function()
			child_setup()
			child.lua("workspaces = {}")
		end,
		post_case = function()
			pcall(
				child.lua,
				[[
for _, dir in ipairs(workspaces or {}) do
  vim.fn.delete(dir, "rf")
end
workspaces = {}
]]
			)
		end,
		post_once = function()
			child.stop()
		end,
	},
})

T["native sidebar"]["opens with command"] = function()
	local workspace = make_workspace()
	child.cmd("LazyVCS sidebar open " .. vim.fn.fnameescape(workspace))

	local state = sidebar_state()
	eq(type(state.winid), "number")
	eq(state.width, 24)
	assert(state.text:match("Repositories %(2%)"), state.text)
	assert(state.text:match("demo%-webserver"), state.text)
end

T["native sidebar"]["opens from leader mapping"] = function()
	local workspace = make_workspace()
	child.cmd("nnoremap <leader>vs <cmd>LazyVCS sidebar toggle " .. vim.fn.fnameescape(workspace) .. "<cr>")
	child.type_keys("<Space>vs")

	local state = sidebar_state()
	eq(type(state.winid), "number")
	assert(state.text:match("Repositories %(2%)"), state.text)
end

T["native sidebar"]["e toggles auto width and preserves cursor"] = function()
	local workspace = make_workspace()
	child.cmd("LazyVCS sidebar open " .. vim.fn.fnameescape(workspace))
	wait_for_discovery()
	child.lua([[
local state = require("lazyvcs.source_control.native")._state()
require("lazyvcs.compat").win_set_width(state.winid, 24)
vim.api.nvim_set_current_win(state.winid)
vim.api.nvim_win_set_cursor(state.winid, { 1, 0 })
]])

	child.type_keys("e")
	child.lua([[
assert(vim.wait(5000, function()
  local s = require("lazyvcs.source_control.native")._state()
  return s and vim.api.nvim_win_is_valid(s.winid) and vim.api.nvim_win_get_width(s.winid) > 24
end, 10), "expected auto-fit to expand the sidebar")
]])
	local expanded = sidebar_state()
	eq(expanded.cursor, { 1, 0 })
	assert(expanded.width > 24, "expected auto-fit to expand the sidebar")
	assert(expanded.width <= 60, "expected auto-fit to respect the 50% width cap")

	child.type_keys("e")
	child.lua([[
assert(vim.wait(5000, function()
  local s = require("lazyvcs.source_control.native")._state()
  return s and vim.api.nvim_win_is_valid(s.winid) and vim.api.nvim_win_get_width(s.winid) == 24
end, 10), "expected e to restore sidebar width")
]])
	local restored = sidebar_state()
	eq(restored.width, 24)
	eq(restored.cursor, { 1, 0 })
end

T["native sidebar"]["space toggles section rows without repo lookup errors"] = function()
	local workspace = make_workspace()
	child.cmd("LazyVCS sidebar open " .. vim.fn.fnameescape(workspace))
	wait_for_discovery()
	child.lua([[
local state = require("lazyvcs.source_control.native")._state()
vim.api.nvim_set_current_win(state.winid)
vim.api.nvim_win_set_cursor(state.winid, { 2, 0 })
]])

	child.type_keys(" ")
	assert(
		vim.wait(5000, function()
			return not child.is_blocked()
		end, 10),
		"Space did not resolve its leader-prefix timeout"
	)
	local after = child.lua_get([[(function()
local state = require("lazyvcs.source_control.native")._state()
local node = state.lazyvcs_line_nodes[2]
return {
  expanded = state.lazyvcs_expanded[node.id],
  node_type = node.type,
  text = table.concat(vim.api.nvim_buf_get_lines(state.bufnr, 0, -1, false), "\n"),
}
end)()]])
	assert(after.text:match("Repositories %(2%)"), after.text)
	eq(after.node_type, "view_section")
	eq(after.expanded, false)

	child.type_keys("<Space>vs")
	assert(
		vim.wait(5000, function()
			return not child.is_blocked()
		end, 10),
		"global sidebar leader mapping remained blocked"
	)
	eq(child.lua_get("require('lazyvcs.source_control.native')._state() == nil"), true)
end

T["native sidebar"]["render preserves editor focus and metadata spacing"] = function()
	local workspace = make_workspace()
	child.cmd("LazyVCS sidebar open " .. vim.fn.fnameescape(workspace))
	wait_for_discovery()
	local result = child.lua_get([[(function()
local native = require("lazyvcs.source_control.native")
local state = native._state()
local editor_win = vim.api.nvim_get_current_win()
vim.cmd("wincmd l")
editor_win = vim.api.nvim_get_current_win()
local spec = state.lazyvcs_repo_specs[1]
state.lazyvcs_repo_cache[spec.root] = {
  root = spec.root,
  name = spec.name,
  vcs = "git",
  order = 1,
  relpath = spec.relpath,
  path_label = spec.path_label,
  branch = "feature/spacing-check",
  sections = {},
  counts = { local_changes = 2, staged = 0, remote = 0 },
  sync = { text = "Publish Branch", status = "publish", highlight = "DiagnosticInfo" },
  summary_loaded = true,
  details_loaded = true,
  loading_details = false,
  loading_summary = false,
}
require("lazyvcs.compat").win_set_width(state.winid, 80)
native.render(state)
local text = table.concat(vim.api.nvim_buf_get_lines(state.bufnr, 0, -1, false), "\n")
local line = text:match("[^\n]*spacing%-check[^\n]*")
return {
  focus_preserved = vim.api.nvim_get_current_win() == editor_win,
  line = line,
  text = text,
  repo_name = spec.name,
}
end)()]])

	eq(result.focus_preserved, true)
	assert(result.line, result.text)
	local name_start = assert(result.line:find(result.repo_name, 1, true), result.line)
	local after_name = result.line:sub(name_start + #result.repo_name, name_start + #result.repo_name)
	eq(after_name, " ")
	assert(result.line:find("spacing-check", 1, true), result.line)
end

T["native sidebar"]["confirmation popup supports numeric keys and restores focus"] = function()
	local workspace = make_workspace()
	child.cmd("LazyVCS sidebar open " .. vim.fn.fnameescape(workspace))
	wait_for_discovery()
	-- Open the popup from sidebar row 2. Moving the popup cursor to another
	-- choice first shows that each numeric key ignores the cursor row.
	local function open_popup(popup_row)
		return child.lua_get(
			[[(function(popup_row)
local state = require("lazyvcs.source_control.native")._state()
vim.api.nvim_set_current_win(state.winid)
vim.api.nvim_win_set_cursor(state.winid, { 2, 0 })
vim.g.lazyvcs_confirm_test_result = nil
local handle = require("lazyvcs.source_control.confirm").open({
  prompt = "Sync example?",
}, function(choice)
  vim.g.lazyvcs_confirm_test_result = choice
end)
local initial_row = vim.api.nvim_win_get_cursor(handle.winid)[1]
if popup_row > 0 then
  vim.api.nvim_win_set_cursor(handle.winid, { popup_row, 0 })
end
return {
  popup_win = handle.winid,
  current_win = vim.api.nvim_get_current_win(),
  initial_row = initial_row,
  popup_lines = vim.api.nvim_buf_get_lines(handle.bufnr, 0, -1, false),
}
end)(...)]],
			{ popup_row or 0 }
		)
	end
	local function press(key, popup)
		child.type_keys(key)
		return child.lua_get(
			[[(function(popup_win)
local state = require("lazyvcs.source_control.native")._state()
return {
  result = vim.g.lazyvcs_confirm_test_result,
  popup_open = vim.api.nvim_win_is_valid(popup_win),
  focus_restored = vim.api.nvim_get_current_win() == state.winid,
  cursor = vim.api.nvim_win_get_cursor(state.winid),
}
end)(...)]],
			{ popup.popup_win }
		)
	end

	local popup = open_popup()
	-- The prompt names the target above the choices, and the cursor starts on
	-- the first choice.
	eq(popup.popup_lines, {
		"Sync example?",
		"",
		"1. Confirm",
		"2. Confirm and do not ask again this session",
		"3. Cancel",
	})
	eq(popup.current_win, popup.popup_win)
	eq(popup.initial_row, 3)
	eq(press("2", popup), { result = "confirm_session", popup_open = false, focus_restored = true, cursor = { 2, 0 } })

	popup = open_popup(5)
	eq(press("1", popup), { result = "confirm", popup_open = false, focus_restored = true, cursor = { 2, 0 } })

	popup = open_popup(4)
	eq(press("3", popup), { result = "cancel", popup_open = false, focus_restored = true, cursor = { 2, 0 } })
end

T["native sidebar"]["confirmation popup supports navigation and escape"] = function()
	local workspace = make_workspace()
	child.cmd("LazyVCS sidebar open " .. vim.fn.fnameescape(workspace))
	child.lua([[
local state = require("lazyvcs.source_control.native")._state()
vim.api.nvim_set_current_win(state.winid)
vim.g.lazyvcs_confirm_test_result = nil
require("lazyvcs.source_control.confirm").open({
  prompt = "Sync example?",
}, function(choice)
  vim.g.lazyvcs_confirm_test_result = choice
end)
]])

	child.type_keys("j<CR>")
	eq(child.lua_get("vim.g.lazyvcs_confirm_test_result"), "confirm_session")

	child.lua([[
local state = require("lazyvcs.source_control.native")._state()
vim.api.nvim_set_current_win(state.winid)
vim.g.lazyvcs_confirm_test_result = nil
require("lazyvcs.source_control.confirm").open({
  prompt = "Sync example?",
}, function(choice)
  vim.g.lazyvcs_confirm_test_result = choice
end)
]])
	child.type_keys("<CR>")
	eq(child.lua_get("vim.g.lazyvcs_confirm_test_result"), "confirm")

	child.lua([[
local state = require("lazyvcs.source_control.native")._state()
vim.api.nvim_set_current_win(state.winid)
vim.g.lazyvcs_confirm_test_result = nil
require("lazyvcs.source_control.confirm").open({
  prompt = "Sync example?",
}, function(choice)
  vim.g.lazyvcs_confirm_test_result = choice
end)
]])
	child.type_keys("q")
	eq(child.lua_get("vim.g.lazyvcs_confirm_test_result"), "cancel")

	child.lua([[
local state = require("lazyvcs.source_control.native")._state()
vim.api.nvim_set_current_win(state.winid)
vim.g.lazyvcs_confirm_test_result = nil
require("lazyvcs.source_control.confirm").open({
  prompt = "Sync example?",
}, function(choice)
  vim.g.lazyvcs_confirm_test_result = choice
end)
]])
	local popup = child.lua_get("vim.api.nvim_get_current_win()")
	child.type_keys("<Esc>")
	eq(child.lua_get("vim.g.lazyvcs_confirm_test_result"), "cancel")
	eq(child.lua_get("vim.api.nvim_win_is_valid(...)", { popup }), false)
	eq(child.lua_get("vim.api.nvim_get_current_win() == require('lazyvcs.source_control.native')._state().winid"), true)
end

return T
