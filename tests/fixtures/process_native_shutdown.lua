local root, dir, mode = arg[1], arg[2], arg[3]
vim.opt.runtimepath:prepend(root)
package.path = root .. "/tests/?.lua;" .. package.path
local p, util = require("process_helpers"), require("lazyvcs.util")
local results = {}
local function spawn(name, preserved)
	local path = dir .. "/" .. name
	vim.fn.mkdir(path, "p")
	local tree = { name = name, path = path, exited = false, failure = nil }
	tree.handle = util.system_start({
		vim.v.progpath,
		"--headless",
		"-u",
		"NONE",
		"-i",
		"NONE",
		"-l",
		root .. "/tests/fixtures/process_native_child.lua",
		path,
		"parent",
	}, {
		scope = "mutation",
		preserve_on_shutdown = preserved,
		kill_grace_ms = 50,
		timeout_ms = mode == "timeout" and 15000 or nil,
	}, function(_, err, raw)
		results[name] = raw
		tree.exited, tree.failure = true, tostring(err) .. "\n" .. (raw and raw.stdout or "")
		vim.fn.writefile({ "unexpected" }, path .. "/callback")
	end)
	return tree
end
local mutation = spawn("mutation", true)
local reader = spawn("reader", false)
local path, reader_path = mutation.path, reader.path
assert(
	vim.wait(20000, function()
		return (p.pid(path .. "/leaf.pid") ~= nil and p.pid(reader_path .. "/leaf.pid") ~= nil)
			or mutation.exited
			or reader.exited
	end, 10),
	"tree readiness timed out: mutation="
		.. tostring(p.pid(path .. "/leaf.pid") ~= nil)
		.. ", reader="
		.. tostring(p.pid(reader_path .. "/leaf.pid") ~= nil)
)
for _, tree in ipairs({ mutation, reader }) do
	assert(not tree.exited, "tree exited before readiness (" .. tree.name .. "): " .. tostring(tree.failure))
end
if vim.fn.has("win32") == 1 then
	local mutation_console = vim.fn.readfile(path .. "/leaf.console")[1]
	local reader_console = vim.fn.readfile(reader_path .. "/leaf.console")[1]
	vim.fn.writefile({ "detached=" .. mutation_console, "attached=" .. reader_console }, dir .. "/console-baseline")
	assert(
		mutation_console == "0" or reader_console == "1",
		"detachment introduced a visible native descendant console"
	)
end
if mode == "timeout" then
	assert(
		vim.wait(20000, function()
			return results.mutation and results.reader and p.dead(path) and p.dead(reader_path)
		end, 10),
		"timeout left descendants"
	)
	assert(results.mutation.timed_out and results.reader.timed_out, "timeout result lost")
elseif mode == "cancel" then
	mutation.handle:cancel("explicit cancellation")
	reader.handle:cancel("explicit cancellation")
	assert(
		vim.wait(5000, function()
			return p.dead(path) and p.dead(reader_path)
		end, 10),
		"cancel left descendants"
	)
end
vim.cmd("qa!")
