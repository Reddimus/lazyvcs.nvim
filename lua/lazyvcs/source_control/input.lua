local display = require("lazyvcs.source_control.display")
local config = require("lazyvcs.config")
local compat = require("lazyvcs.compat")
local modal = require("lazyvcs.source_control.modal")
local util = require("lazyvcs.util")

local M = {}

local function popup_size(opts)
	local width = opts.width or math.max(50, math.floor(vim.o.columns * 0.45))
	width = math.min(width, math.max(20, vim.o.columns - 8))
	return {
		width = width,
		height = math.min(
			#vim.split(opts.default_value or "", "\n", { plain = true }),
			math.max(1, math.floor(vim.o.lines * 0.4))
		),
		row = math.max(1, math.floor((vim.o.lines - 1) / 2) - 1),
		col = math.max(0, math.floor((vim.o.columns - width) / 2)),
	}
end

local function footer_text(opts, generating)
	local parts = {}
	if opts.can_generate then
		local cfg = config.get().ai.commit_message
		if generating then
			parts[#parts + 1] = "Generating..."
		else
			parts[#parts + 1] = cfg.generate_key .. " Generate"
			parts[#parts + 1] = cfg.insert_generate_key .. " Generate"
		end
	end
	parts[#parts + 1] = "Esc Cancel"
	return " " .. table.concat(parts, " • ") .. " "
end

local function set_footer(winid, bufnr, opts, generating)
	if not util.win_is_valid(winid) or vim.api.nvim_win_get_buf(winid) ~= bufnr then
		return
	end
	pcall(vim.api.nvim_win_set_config, winid, {
		footer = { { footer_text(opts, generating), "Comment" } },
		footer_pos = "right",
	})
end

local function line_value(bufnr)
	return table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "\n")
end

local function set_line(bufnr, value)
	if util.buf_is_valid(bufnr) then
		local text = value or ""
		vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, vim.split(text, "\n", { plain = true }))
	end
end

function M.open_text(opts, on_submit)
	opts = opts or {}
	local previous_win = vim.api.nvim_get_current_win()
	local size = popup_size(opts)
	local bufnr = vim.api.nvim_create_buf(false, true)
	local title = opts.title or " Input "
	local generating = false
	local generation = 0

	vim.api.nvim_buf_set_name(bufnr, (opts.buffer_prefix or "lazyvcs://input/") .. bufnr)
	vim.bo[bufnr].buftype = "nofile"
	vim.bo[bufnr].bufhidden = "wipe"
	vim.bo[bufnr].swapfile = false
	set_line(bufnr, opts.default_value)

	local winid = vim.api.nvim_open_win(bufnr, true, {
		relative = "editor",
		style = "minimal",
		border = "rounded",
		title = { { title, "FloatTitle" } },
		title_pos = "left",
		footer = { { footer_text(opts, false), "Comment" } },
		footer_pos = "right",
		width = size.width,
		height = size.height,
		row = size.row,
		col = size.col,
	})
	util.unbind_window(winid)
	util.set_win_option(winid, "foldenable", false)
	util.set_win_option(winid, "winblend", 0)
	util.set_win_option(winid, "winhighlight", "Normal:Normal,FloatBorder:FloatBorder,FloatTitle:FloatTitle")
	local function resize()
		if util.win_is_valid(winid) and util.buf_is_valid(bufnr) and vim.api.nvim_win_get_buf(winid) == bufnr then
			vim.api.nvim_win_set_height(
				winid,
				math.min(vim.api.nvim_buf_line_count(bufnr), math.max(1, math.floor(vim.o.lines * 0.4)))
			)
		end
	end
	vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
		buffer = bufnr,
		callback = util.safe_callback(resize),
	})
	vim.cmd("startinsert!")

	local owner = modal.new({
		bufnr = bufnr,
		winid = winid,
		previous_win = previous_win,
		cancel_value = nil,
		on_finish = on_submit,
	})

	local function cancel()
		owner:finish(nil)
	end

	local function submit()
		owner:set_task(nil)
		owner:finish(line_value(bufnr))
	end

	local function refocus_input(line, col)
		if util.win_is_valid(winid) then
			pcall(vim.api.nvim_set_current_win, winid)
			if line and col then
				pcall(vim.api.nvim_win_set_cursor, winid, { line, col })
			end
		end
	end

	local function apply_generated(message, current_generation)
		if not owner:is_live() or current_generation ~= generation then
			return
		end
		local current = util.trim(line_value(bufnr))
		if current ~= "" then
			vim.cmd("stopinsert")
			vim.ui.select(
				{ "Replace current message", "Keep current message" },
				{
					prompt = "Generated message: " .. util.truncate_display(message, 60),
				},
				util.safe_callback(function(choice)
					if not owner:is_live() or current_generation ~= generation then
						return
					end
					if choice == "Replace current message" then
						set_line(bufnr, message)
						resize()
						if type(opts.on_generated_accept) == "function" then
							opts.on_generated_accept(message)
						end
						refocus_input(1, #vim.split(message, "\n", { plain = true })[1])
					else
						refocus_input()
					end
				end)
			)
		else
			set_line(bufnr, message)
			resize()
			if type(opts.on_generated_accept) == "function" then
				opts.on_generated_accept(message)
			end
			if util.win_is_valid(winid) then
				pcall(vim.api.nvim_win_set_cursor, winid, { 1, #vim.split(message, "\n", { plain = true })[1] })
			end
		end
	end

	local function generate()
		if generating or not opts.can_generate or type(opts.on_generate) ~= "function" then
			return
		end
		generating = true
		generation = generation + 1
		local current_generation = generation
		set_footer(winid, bufnr, opts, true)
		local completed = false
		local function cancelled()
			if current_generation ~= generation then
				return
			end
			completed = true
			generation = generation + 1
			generating = false
			owner:set_task(nil)
			set_footer(winid, bufnr, opts, false)
		end
		local task = opts.on_generate(
			util.safe_callback(function(message, err)
				if not owner:is_live() or current_generation ~= generation then
					return
				end
				completed = true
				owner:set_task(nil)
				generating = false
				set_footer(winid, bufnr, opts, false)
				if err then
					if opts.on_error then
						opts.on_error(err)
					else
						require("lazyvcs.source_control.ai").notify_error(nil, err)
					end
					return
				end
				if message and util.trim(message) ~= "" then
					if opts.on_success then
						opts.on_success()
					end
					apply_generated(message, current_generation)
				end
			end),
			util.safe_callback(cancelled)
		)
		if not completed and current_generation == generation and owner:is_live() then
			owner:set_task(type(task) == "table" and task or nil)
		end
	end

	local map_opts = { buffer = bufnr, nowait = true, silent = true }
	compat.keymap_set({ "n", "i" }, "<CR>", submit, map_opts)
	compat.keymap_set({ "n", "i" }, "<Esc>", cancel, map_opts)
	compat.keymap_set("n", "q", cancel, map_opts)
	if opts.can_generate then
		local cfg = config.get().ai.commit_message
		compat.keymap_set("n", cfg.generate_key, generate, map_opts)
		compat.keymap_set("i", cfg.insert_generate_key, generate, map_opts)
	end

	return {
		bufnr = bufnr,
		winid = winid,
		generate = generate,
		close = function(value)
			owner:finish(value)
		end,
		owner = owner,
	}
end

function M.open(_state, repo, default_value, on_submit)
	local name = display.label(repo.name or "")
	local title = string.format(" Commit Message: %s ", name)
	if repo.branch and repo.branch ~= "" then
		title = string.format(" Commit Message: %s (%s) ", name, display.label(repo.branch))
	end

	local ai = require("lazyvcs.source_control.ai")
	return M.open_text({
		buffer_prefix = "lazyvcs://commit-input/",
		title = title,
		default_value = default_value or "",
		can_generate = ai.available(),
		on_success = function()
			ai.clear_error(repo.root)
		end,
		on_error = function(err)
			ai.notify_error(repo.root, err)
		end,
		on_generate = function(done, on_cancel)
			-- Popups outlive sidebar states and cancel through their repository root.
			local ok, start_err =
				ai.generate(repo, done, { owner = util.canonical_path(repo.root), on_cancel = on_cancel })
			if not ok then
				done(nil, start_err)
			end
			return type(ok) == "table" and ok or nil
		end,
	}, on_submit)
end

return M
