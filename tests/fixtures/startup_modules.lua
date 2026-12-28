-- Report which lazyvcs modules load at startup and on each first use.
local root, file, option = arg[1], arg[2], arg[3]
local without_svn = option == "without-svn"
local svn_checks, blocking_stats = 0, 0
vim.opt.runtimepath:prepend(root)
if without_svn then
	local executable = vim.fn.executable
	vim.fn.executable = function(name)
		if name == "svn" then
			svn_checks = svn_checks + 1
			return 0
		end
		return executable(name)
	end
	local stat = vim.uv.fs_stat
	vim.uv.fs_stat = function(path, callback)
		if not callback and path:match("/[._]svn$") then
			blocking_stats = blocking_stats + 1
		end
		return stat(path, callback)
	end
end

local function loaded()
	local names = {}
	for name in pairs(package.loaded) do
		if name == "lazyvcs" or vim.startswith(name, "lazyvcs.") then
			names[#names + 1] = name
		end
	end
	table.sort(names)
	return names
end

local report = {}
vim.cmd.runtime("plugin/lazyvcs.lua")
report.plugin = loaded()
require("lazyvcs").setup(option == "blame-off" and { blame = { mode = "off" } } or {})
report.setup = loaded()
report.completion = vim.fn.getcompletion("LazyVCS ", "cmdline")
vim.cmd.edit("lazyvcs://compare/closed/base/file.txt")
report.snapshot = vim.api.nvim_buf_get_lines(0, 0, -1, false)
report.before_file = loaded()
vim.cmd.edit(vim.fn.fnameescape(file))
local ns = vim.api.nvim_create_namespace("lazyvcs_signs")
report.signs = vim.wait(10000, function()
	return #vim.api.nvim_buf_get_extmarks(0, ns, 0, -1, {}) > 0
end, 10)
report.file = loaded()
if without_svn then
	assert(svn_checks == 0, "searched PATH for svn outside a working copy")
	assert(blocking_stats == 0, "checked SVN ancestors synchronously on BufEnter")
	local backends = require("lazyvcs.backends")
	backends.invalidate()
	for _, path in ipairs({ file, vim.fs.dirname(file) .. "/new/file.txt" }) do
		assert(backends.resolve(path).name == "git")
	end
	assert(blocking_stats == 0 and svn_checks == 1, "repeated SVN discovery on a Git-only machine")
end
io.stdout:write(vim.json.encode(report))
vim.cmd("qa!")
