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

local function settle()
	if group and not next(pending) then
		pcall(vim.api.nvim_del_augroup_by_id, group)
		group = nil
	end
end

local function activate()
	for _, name in ipairs(features) do
		if pending[name] then
			require(name)
		end
	end
	settle()
end

-- Autocmds created while an event runs miss that event. Signs setup() refreshes
-- the current buffer, so only a read or write of another buffer is passed on.
local handoff = { BufReadPost = true, BufFilePost = true, BufWritePost = true }

local function first_file(args)
	local signs_waiting = pending["lazyvcs.signs"]
	activate()
	if
		signs_waiting
		and handoff[args.event]
		and args.buf ~= vim.api.nvim_get_current_buf()
		and require("lazyvcs.config").get().signs.enabled
	then
		require("lazyvcs.signs").refresh(args.buf, true)
	end
end

---Run a feature module's setup() if lazyvcs.setup() ran before it loaded.
---Feature modules return through this.
function M.attach(name, module)
	if pending[name] then
		pending[name] = nil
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
function M.snapshots()
	vim.api.nvim_create_autocmd("BufReadCmd", {
		group = vim.api.nvim_create_augroup("lazyvcs_compare_snapshots", { clear = true }),
		pattern = "lazyvcs://compare/*",
		callback = function(args)
			require("lazyvcs.compare_buffers").read(args)
		end,
	})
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
	if not next(pending) then
		return
	end
	group = vim.api.nvim_create_augroup("lazyvcs_first_file", { clear = true })
	vim.api.nvim_create_autocmd(
		{ "BufReadPost", "BufNewFile", "BufFilePost", "BufEnter", "BufWinEnter", "BufWritePost" },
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
