local MiniTest = require("mini.test")
local child = MiniTest.new_child_neovim()
local eq = MiniTest.expect.equality
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":h:h")
local T = MiniTest.new_set({
	hooks = {
		pre_case = function()
			child.restart({ "--cmd", "set lines=40 columns=160" })
			child.cmd("let $LAZYVCS_REPO_ROOT = " .. vim.fn.string(root))
			child.cmd("luafile " .. vim.fn.fnameescape(root .. "/tests/minitest_child_init.lua"))
			child.lua([[
package.path = vim.env.LAZYVCS_REPO_ROOT .. '/tests/?.lua;' .. package.path
fixture = require('helpers').make_git_fixture()
vim.cmd.edit(vim.fn.fnameescape(fixture.file))
vim.keymap.set('x', '<leader>vb', '<Plug>(LazyVCSBlameSelection)')
]])
		end,
		post_case = function()
			pcall(child.lua, "if package.loaded.helpers then require('helpers').cleanup() end")
		end,
		post_once = function()
			child.stop()
		end,
	},
})
local function ready()
	child.lua([[
assert(vim.wait(15000, function()
 local s = require('lazyvcs.compare').current()
 return s and s.preview_result ~= nil
end, 10), 'preview did not load')
]])
end
T["comparison width, help, and return use real keys"] = function()
	child.cmd("lua require('lazyvcs').compare({path=fixture.root,base='HEAD'})")
	ready()
	child.type_keys("e")
	eq(child.lua_get("require('lazyvcs.compare').current().auto_width"), true)
	child.type_keys("?")
	eq(child.lua_get("vim.api.nvim_get_current_win() == require('lazyvcs.compare').current().helpwin"), true)
	child.type_keys("q", "e")
	eq(child.lua_get("require('lazyvcs.compare').current().auto_width"), false)
	child.type_keys("<Space>vs")
	eq(child.lua_get("vim.bo.filetype"), "lazyvcs-source-control")
	child.lua([[
local s = require('lazyvcs.source_control.native')._state()
assert(vim.wait(15000,function() return not s.lazyvcs_discovering and s.lazyvcs_line_nodes end,10))
for row,node in pairs(s.lazyvcs_line_nodes) do
 if node.extra and node.extra.repo_root == fixture.root then vim.api.nvim_win_set_cursor(s.winid,{row,0});break end
end
]])
	child.type_keys("C")
	ready()
	eq(child.lua_get("#vim.api.nvim_list_tabpages()"), 2)
	child.type_keys("o")
	eq(child.lua_get("vim.api.nvim_buf_get_name(0)"), child.lua_get("fixture.file"))
end
T["visual blame handles reversed line and block selections"] = function()
	for _, keys in ipairs({ { "3G", "V", "k" }, { "2G", "0", "<C-v>", "j", "l" }, { "2G", "0", "v", "j" } }) do
		child.type_keys(unpack(keys))
		child.type_keys("<Space>vb")
		child.lua([[
assert(vim.wait(15000,function()
 return table.concat(vim.api.nvim_buf_get_lines(0,0,-1,false),'\n'):find('Buffer at request time',1,true)
end,10), 'selection blame did not load')
]])
		local text = child.lua_get([[table.concat(vim.api.nvim_buf_get_lines(0,0,-1,false),"\n")]])
		assert(text:find("2  Uncommitted", 1, true), text)
		assert(text:find("3  ", 1, true), text)
		assert(not text:find("\n1  ", 1, true), text)
		child.type_keys("q")
	end
end
local function navigation_fixture()
	child.lua([[
local helpers = require('helpers')
local lines = {}
for i=1,60 do lines[i]='line ' .. i end
helpers.write_file(fixture.file,table.concat(lines,'\n') .. '\n')
helpers.exec({'git','add','sample.txt'},fixture.root)
helpers.exec({'git','commit','-m','keyboard navigation'},fixture.root)
lines[8],lines[30],lines[50]='changed eight','changed thirty','changed fifty'
helpers.write_file(fixture.file,table.concat(lines,'\n') .. '\n')
vim.ui.input=function(_,cb) cb('HEAD') end
]])
end
local function position()
	return child.lua_get([[(function()
local s=require('lazyvcs.compare').current()
return {vim.api.nvim_get_current_win()==s.sidewin, vim.api.nvim_get_current_win()==s.rightwin,
vim.api.nvim_win_get_cursor(s.rightwin)[1]}
end)()]])
end
T["compare shortcuts, activation, hunk wrap, and return use real keys"] = function()
	navigation_fixture()
	child.type_keys("<Space>vc")
	ready()
	eq(position(), { true, false, 1 })
	child.type_keys("P", "<CR>")
	eq(position(), { false, true, 8 })
	child.type_keys("]v")
	eq(position(), { false, true, 30 })
	child.type_keys("]v", "]v", "[v")
	eq(position(), { false, true, 50 })
	child.type_keys("<Space>vf", "<CR>")
	eq(position(), { false, true, 50 })
	child.type_keys("<Space>vf", "[v")
	eq(position(), { false, true, 50 })
	child.type_keys("<Space>vC")
	ready()
	eq(position(), { false, true, 50 })
end
T["mouse selection stays in the list and double click starts review"] = function()
	child.api.nvim_ui_attach(160, 40, {})
	navigation_fixture()
	child.type_keys("<Space>vc")
	ready()
	local coords = child.lua_get([[(function()
local s=require('lazyvcs.compare').current()
local pos=vim.api.nvim_win_get_position(s.sidewin)
return {pos[1]+s.row_by_path['sample.txt'], pos[2]+5}
end)()]])
	child.lua("vim.o.mouse='a'")
	child.api.nvim_input_mouse("left", "press", "", 0, coords[1], coords[2])
	child.cmd("redraw")
	child.api.nvim_input_mouse("left", "release", "", 0, coords[1], coords[2])
	child.cmd("redraw")
	eq(position()[1], true)
	child.api.nvim_input_mouse("left", "press", "2", 0, coords[1], coords[2])
	child.cmd("redraw")
	child.api.nvim_input_mouse("left", "release", "", 0, coords[1], coords[2])
	child.cmd("redraw")
	eq(position(), { false, true, 8 })
end
T["comparison files cycle with counts and restore review positions"] = function()
	navigation_fixture()
	child.lua([[
local h=require('helpers')
for _,name in ipairs({'second.txt','third.txt'}) do
 h.write_file(fixture.root .. '/' .. name,h.exec({'git','show','HEAD:sample.txt'},fixture.root))
end
h.exec({'git','add','second.txt','third.txt'},fixture.root)
h.exec({'git','commit','-m','additional files'},fixture.root)
for _,name in ipairs({'second.txt','third.txt'}) do
 h.write_file(fixture.root .. '/' .. name,table.concat(vim.fn.readfile(fixture.file),'\n') .. '\n')
end
]])
	child.type_keys("<Space>vc")
	ready()
	child.type_keys("<CR>", "]v")
	eq(position(), { false, true, 30 })
	child.type_keys("]b")
	ready()
	eq(child.lua_get("require('lazyvcs.compare').current().shown_item.relpath"), "second.txt")
	eq(position(), { false, true, 8 })
	child.type_keys("[b")
	ready()
	eq(position(), { false, true, 30 })
	child.type_keys("2]b")
	ready()
	eq(child.lua_get("require('lazyvcs.compare').current().shown_item.relpath"), "third.txt")
	child.type_keys("]b")
	ready()
	eq(child.lua_get("require('lazyvcs.compare').current().shown_item.relpath"), "sample.txt")
	eq(position(), { false, true, 30 })
	child.type_keys("<Space>vf", "/second.txt<CR>", "<CR>")
	ready()
	eq(child.lua_get("require('lazyvcs.compare').current().shown_item.relpath"), "second.txt")
	child.type_keys(":LazyVCS compare width<CR>")
	eq(child.lua_get("require('lazyvcs.compare').current().auto_width"), true)
	eq(position(), { false, true, 8 })
	child.type_keys(":LazyVCS compare width<CR>")
	eq(child.lua_get("require('lazyvcs.compare').current().auto_width"), false)
end
T["worktree editing, undo, save, and file cycling use native buffers"] = function()
	navigation_fixture()
	child.lua([[
local h=require('helpers')
h.write_file(fixture.root .. '/second.txt','second file\n')
]])
	child.type_keys("<Space>vc")
	ready()
	child.lua([[
local s=require('lazyvcs.compare').current()
vim.api.nvim_win_set_cursor(s.sidewin,{s.row_by_path['sample.txt'],0})
]])
	child.type_keys("<CR>", "0", "i", "native edit ", "<Esc>")
	eq(child.lua_get("vim.bo.modified and vim.bo.buftype=='' and vim.bo.buflisted"), true)
	child.type_keys("u")
	eq(child.lua_get("vim.api.nvim_get_current_line()"), "changed eight")
	child.type_keys("<C-r>", ":write<CR>")
	child.lua([[
assert(vim.wait(15000,function()
 local s=require('lazyvcs.compare').current()
 return not s.worktree_list_job and #s.navigation.saved>0
end,10))
assert(vim.fn.readfile(fixture.file)[8]=='native edit changed eight')
assert(not vim.bo.modified)
edited_buffer=vim.api.nvim_get_current_buf()
]])
	eq(position(), { false, true, 8 })
	child.type_keys("]b")
	ready()
	child.type_keys("[b")
	ready()
	eq(child.lua_get("vim.api.nvim_get_current_buf()==edited_buffer"), true)
	child.type_keys(":LazyVCS compare close<CR>")
	eq(child.lua_get("vim.api.nvim_buf_is_valid(edited_buffer) and vim.bo[edited_buffer].buflisted"), true)
end

T["absent rails follow real file keys and expand with window focus"] = function()
	child.lua([[
local h=require('helpers')
h.write_file(fixture.root .. '/z_deleted.txt','removed first\nremoved second\n')
h.exec({'git','add','z_deleted.txt'},fixture.root)
h.exec({'git','commit','-m','rail deletion base'},fixture.root)
h.exec({'git','rm','z_deleted.txt'},fixture.root)
h.write_file(fixture.root .. '/added.txt','addition one\naddition two\n')
h.exec({'git','add','added.txt'},fixture.root)
vim.ui.input=function(_,cb) cb('HEAD') end
]])
	child.type_keys("<Space>vc")
	ready()
	child.type_keys("<CR>")
	local function sizes(path)
		child.lua(
			"assert(vim.wait(15000,function() local s=require('lazyvcs.compare').current(); return s.preview_result and s.shown_item.relpath=="
				.. vim.inspect(path)
				.. " end,10))"
		)
		-- Drain scheduled layout and WinResized handlers before reading sizes.
		child.lua(
			"local flushed=false; vim.schedule(function() flushed=true end); assert(vim.wait(5000,function() return flushed end,5))"
		)
		return child.lua_get([[(function()
local s=require('lazyvcs.compare').current()
return {vim.api.nvim_win_get_width(s.leftwin),vim.api.nvim_win_get_width(s.rightwin),s.rail~=nil}
end)()]])
	end
	local added = sizes("added.txt")
	eq(added[1], 3)
	eq(added[3], true)
	assert(added[2] > added[1])
	child.type_keys("]b")
	local modified = sizes("sample.txt")
	assert(math.abs(modified[1] - modified[2]) <= 1)
	eq(modified[3], false)
	child.type_keys("]b")
	local deleted = sizes("z_deleted.txt")
	eq(deleted[2], 3)
	eq(deleted[3], true)
	eq(child.lua_get("vim.api.nvim_get_current_win()==require('lazyvcs.compare').current().leftwin"), true)
	child.type_keys("[b")
	sizes("sample.txt")
	child.type_keys("[b")
	eq(sizes("added.txt")[1], 3)
	child.type_keys("<C-w>h")
	local expanded = sizes("added.txt")
	assert(math.abs(expanded[1] - expanded[2]) <= 1)
	eq(expanded[3], false)
end
return T
