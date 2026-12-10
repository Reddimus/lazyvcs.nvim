-- Registrations that must exist from startup. Their callbacks load feature
-- modules on first use, so starting Neovim loads almost none of lazyvcs.
local M = {}

-- Buffer features whose setup() waits for their first use: the first real file,
-- or any earlier require (see M.attach).
local features = { "lazyvcs.signs", "lazyvcs.blame" }
local pending = {}
local group

-- Broader than util.is_real_file_buffer, which would load util. Loading the
-- features for a buffer they then ignore is harmless.
local function real_file(bufnr)
	return vim.api.nvim_buf_is_valid(bufnr)
		and vim.api.nvim_buf_is_loaded(bufnr)
		and vim.bo[bufnr].buftype == ""
		and vim.api.nvim_buf_get_name(bufnr) ~= ""
end

-- Features set up since the last first_file() call or main-loop tick.
local fresh = {}

-- With blame off, a file shows nothing from blame, so blame waits for a
-- command; its setup() still runs then.
local function wanted(name)
	return name ~= "lazyvcs.blame" or require("lazyvcs.config").get().blame.mode ~= "off"
end

local function waiting()
	for name in pairs(pending) do
		if wanted(name) then
			return true
		end
	end
	return false
end

local function settle()
	if group and not waiting() then
		-- Delete after the current event, so first_file() still runs for it.
		group = nil
		vim.schedule(function()
			if not group then
				pcall(vim.api.nvim_del_augroup_by_name, "lazyvcs_first_file")
			end
		end)
	end
end

local function activate()
	for _, name in ipairs(features) do
		if pending[name] and wanted(name) then
			require(name)
		end
	end
	settle()
end

-- Autocmds created while an event runs miss that event, even when an earlier
-- callback set signs up. Signs setup() refreshes the current buffer, so an event
-- for another buffer is passed on, with the reload_base value signs uses for it.
local handoff = { BufReadPost = true, BufFilePost = true, BufWritePost = true, BufEnter = false }

local function first_file(args)
	activate()
	local signs_new = fresh["lazyvcs.signs"]
	fresh = {}
	local reload = handoff[args.event]
	if
		signs_new
		and reload ~= nil
		and args.buf ~= vim.api.nvim_get_current_buf()
		and require("lazyvcs.config").get().signs.enabled
	then
		require("lazyvcs.signs").refresh(args.buf, reload)
	end
end

---Run a feature module's setup() if lazyvcs.setup() ran before it loaded.
---Feature modules return through this.
function M.attach(name, module)
	if pending[name] then
		pending[name] = nil
		fresh[name] = true
		vim.schedule(function()
			fresh[name] = nil
		end)
		-- setup() can reach code that requires the module still being loaded.
		package.loaded[name] = module
		module.setup()
		settle()
	end
	return module
end

-- Link to standard groups so any colorscheme (TokyoNight, AstroDark, ...) themes
-- them. `:colorscheme` clears these definitions, so they are re-applied on
-- ColorScheme. Blame uses them too, so they are set even with signs disabled.
local function link_highlights()
	vim.api.nvim_set_hl(0, "LazyVcsSignAdd", { default = true, link = "DiffAdd" })
	vim.api.nvim_set_hl(0, "LazyVcsSignChange", { default = true, link = "DiffChange" })
	vim.api.nvim_set_hl(0, "LazyVcsSignDelete", { default = true, link = "DiffDelete" })
	vim.api.nvim_set_hl(0, "LazyVcsBlame", { default = true, link = "Comment" })
	vim.api.nvim_set_hl(0, "LazyVcsBlameRevision", { default = true, link = "Comment" })
	vim.api.nvim_set_hl(0, "LazyVcsBlameAuthor", { default = true, link = "Comment" })
end

function M.highlights()
	link_highlights()
	vim.api.nvim_create_autocmd("ColorScheme", {
		group = vim.api.nvim_create_augroup("lazyvcs_highlights", { clear = true }),
		callback = link_highlights,
	})
end

function M.text()
	vim.api.nvim_create_autocmd("BufWritePost", {
		group = vim.api.nvim_create_augroup("lazyvcs_text", { clear = true }),
		callback = function(args)
			require("lazyvcs.compare_text").after_write(args)
		end,
	})
end

function M.commands()
	vim.keymap.set("x", "<Plug>(LazyVCSBlameSelection)", function()
		require("lazyvcs.blame_selection").open()
	end, { desc = "Blame selected lines" })
	pcall(vim.api.nvim_del_user_command, "LazyVCS")
	vim.api.nvim_create_user_command("LazyVCS", function(opts)
		return require("lazyvcs.commands").dispatch(opts)
	end, {
		desc = "lazyvcs: Git/SVN source control, diff, hunks, blame",
		nargs = "*",
		range = true,
		complete = function(arg_lead, cmd_line, cursor_pos)
			return require("lazyvcs.commands").complete(arg_lead, cmd_line, cursor_pos)
		end,
	})
end

-- A restored session can reread a Compare snapshot before any Compare opens.
-- Registering only once keeps the reader's place among other BufReadCmd handlers.
function M.snapshots()
	local group = vim.api.nvim_create_augroup("lazyvcs_compare_snapshots", { clear = false })
	if #vim.api.nvim_get_autocmds({ group = group }) > 0 then
		return
	end
	vim.api.nvim_create_autocmd("BufReadCmd", {
		group = group,
		pattern = "lazyvcs://compare/*",
		callback = function(args)
			require("lazyvcs.compare_buffers").read(args)
		end,
	})
end

-- Resession can load after setup(), for example through lazy.nvim's LazyLoad
-- event. This watch keeps the integration unloaded until then.
local resession_watch

function M.watch_resession()
	if resession_watch then
		return
	end
	resession_watch = vim.api.nvim_create_augroup("LazyVCSResession", { clear = true })
	vim.api.nvim_create_autocmd("User", {
		group = resession_watch,
		pattern = "LazyLoad",
		callback = function()
			-- Check first so another plugin's LazyLoad doesn't load util.
			if package.loaded.resession then
				local setup = require("lazyvcs.integrations.resession").setup
				require("lazyvcs.util").safe_callback(setup)()
			end
		end,
	})
end

function M.unwatch_resession()
	if resession_watch then
		pcall(vim.api.nvim_del_augroup_by_id, resession_watch)
		resession_watch = nil
	end
end

function M.setup()
	M.highlights()
	M.text()
	M.commands()
	for _, name in ipairs(features) do
		local module = package.loaded[name]
		if module then
			module.setup()
		else
			pending[name] = true
		end
	end
	if not waiting() then
		return
	end
	group = vim.api.nvim_create_augroup("lazyvcs_first_file", { clear = true })
	vim.api.nvim_create_autocmd(
		-- CursorMoved covers a first file opened with :noautocmd.
		{ "BufReadPost", "BufNewFile", "BufFilePost", "BufEnter", "BufWinEnter", "BufWritePost", "CursorMoved" },
		{
			group = group,
			callback = function(args)
				if real_file(args.buf) then
					require("lazyvcs.util").safe_callback(first_file)(args)
				end
			end,
		}
	)
	-- A plugin manager can run setup() after files are already open.
	for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
		if real_file(bufnr) then
			return activate()
		end
	end
end

return M
