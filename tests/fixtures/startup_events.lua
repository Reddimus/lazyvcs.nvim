-- Start lazyvcs, run one first-use scenario, and report what happened.
local root, file, scenario = arg[1], arg[2], arg[3]
vim.opt.runtimepath:prepend(root)
local ns = vim.api.nvim_create_namespace("lazyvcs_signs")
local report = {}

local hooks = 0
local resession = {
	add_hook = function()
		hooks = hooks + 1
	end,
	remove_hook = function() end,
}

local function signs(bufnr)
	return vim.wait(10000, function()
		return #vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, {}) > 0
	end, 10)
end

-- Load `file` without events, then send `event` to it while the startup
-- buffer stays current, as an integration calling nvim_exec_autocmds() does.
local function send(event)
	local bufnr = vim.fn.bufadd(file)
	vim.cmd("noautocmd call bufload(" .. bufnr .. ")")
	vim.api.nvim_exec_autocmds(event, { buffer = bufnr, modeline = false })
	return bufnr
end

if scenario == "earlier_callback" then
	-- Another plugin's BufReadPost handler, registered first, loads signs.
	vim.api.nvim_create_autocmd("BufReadPost", {
		callback = function()
			require("lazyvcs.signs")
		end,
	})
end
local split_buf
if scenario == "delayed_setup_split" then
	vim.cmd.edit(vim.fn.fnameescape(file))
	split_buf = vim.api.nvim_get_current_buf()
	vim.cmd("vnew")
	vim.bo.buftype = "nofile"
end
if scenario == "resession_loaded" then
	package.loaded.resession = resession
end
vim.cmd.runtime("plugin/lazyvcs.lua")
require("lazyvcs").setup({})

if scenario == "earlier_callback" then
	report.ok = signs(send("BufReadPost"))
elseif scenario == "buf_enter" then
	report.ok = signs(send("BufEnter"))
elseif scenario == "noautocmd_edit" then
	vim.cmd("noautocmd edit " .. vim.fn.fnameescape(file))
	vim.api.nvim_exec_autocmds("CursorMoved", { buffer = 0, modeline = false })
	report.ok = package.loaded["lazyvcs.blame"] ~= nil and signs(0)
elseif scenario == "snapshot_order" then
	local function ids()
		return vim.tbl_map(function(autocmd)
			return autocmd.id
		end, vim.api.nvim_get_autocmds({ group = "lazyvcs_compare_snapshots" }))
	end
	local before = ids()
	require("lazyvcs.compare_buffers").setup()
	report.ok = #before == 1 and vim.deep_equal(before, ids())
elseif scenario == "lazy_load" then
	-- Another plugin's LazyLoad loads nothing; Resession's attaches the save hooks.
	vim.api.nvim_exec_autocmds("User", { pattern = "LazyLoad", data = "other.nvim" })
	local idle = package.loaded["lazyvcs.util"] == nil and package.loaded["lazyvcs.integrations.resession"] == nil
	package.loaded.resession = resession
	vim.api.nvim_exec_autocmds("User", { pattern = "LazyLoad", data = "resession.nvim" })
	report.ok = idle and hooks == 2
elseif scenario == "delayed_setup_split" then
	report.ok = signs(split_buf)
elseif scenario == "resession_loaded" then
	report.ok = hooks == 2
end
io.stdout:write(vim.json.encode(report))
vim.cmd("qa!")
