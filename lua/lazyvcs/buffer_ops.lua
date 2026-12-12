-- Buffer operations dispatch through lazyvcs.backends for both Git and SVN.
local backends = require("lazyvcs.backends")
local buffer_guard = require("lazyvcs.source_control.buffer_guard")
local display = require("lazyvcs.source_control.display")
local editor_target = require("lazyvcs.editor_target")
local picker = require("lazyvcs.picker")
local signs = require("lazyvcs.signs")
local confirm = require("lazyvcs.source_control.confirm")
local util = require("lazyvcs.util")

local M = {}

local function current_path()
	local bufnr = vim.api.nvim_get_current_buf()
	if util.is_real_file_buffer(bufnr) then
		return util.buf_path(bufnr)
	end
	return util.normalize_literal_path(vim.fn.getcwd())
end

local latest_target

local function open_file(target, origin_bufnr, item, root, conflicts_only)
	if conflicts_only then
		local stat = vim.uv.fs_lstat(item.absolute_path)
		if not stat or stat.type ~= "file" or util.relpath(root, item.absolute_path) ~= item.path then
			return util.notify("No regular working-copy file for " .. display.label(item.path), vim.log.levels.WARN)
		end
	end
	local bufnr = vim.fn.bufadd(item.absolute_path)
	if bufnr <= 0 then
		return util.notify("Unable to open " .. display.label(item.path), vim.log.levels.WARN)
	end
	vim.bo[bufnr].buflisted = true
	local source = vim.bo[target.bufnr]
	local can_hide = source.bufhidden == "hide" or (source.bufhidden == "" and vim.o.hidden)
	if target.fallback or (source.modified and not can_hide and target.bufnr ~= bufnr) then
		vim.cmd.tabnew()
		vim.cmd.buffer(bufnr)
	else
		vim.api.nvim_set_current_win(target.winid)
		if require("lazyvcs.state").for_window(target.winid) then
			util.show_win_buffer(target.winid, bufnr)
		elseif target.bufnr ~= bufnr then
			vim.cmd.buffer(bufnr)
		end
	end
	local reselect = bufnr == origin_bufnr or bufnr == target.bufnr
	if reselect and vim.api.nvim_get_current_buf() == bufnr and not vim.bo[bufnr].modified then
		vim.cmd.edit()
	end
end

local function pick_files(conflicts_only)
	local description = conflicts_only and "conflicts" or "changed files"
	local path = current_path()
	local origin, source = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
	local target = editor_target.capture(origin)
	local changedtick = vim.api.nvim_buf_get_changedtick(target.bufnr)
	latest_target = target
	local function current()
		return vim.api.nvim_get_current_win() == origin
			and vim.api.nvim_get_current_buf() == source
			and current_path() == path
			and editor_target.valid(target)
			and (target.fallback or vim.api.nvim_buf_get_changedtick(target.bufnr) == changedtick)
	end
	local function show(items, err, owner)
		if latest_target ~= target or not current() then
			return
		end
		if not items then
			return util.notify(err or ("Unable to list " .. description), vim.log.levels.WARN)
		end
		if #items == 0 then
			return util.notify("No " .. description, vim.log.levels.INFO)
		end

		picker.select(
			items,
			{
				prompt = string.format("%s %s", owner.vcs:upper(), description),
				format_item = function(item)
					return string.format("%s %s", item.status, display.label(item.path))
				end,
			},
			util.safe_callback(function(item)
				if latest_target ~= target then
					return
				end
				latest_target = nil
				if not item then
					return
				end
				if not current() then
					return util.notify("File destination changed; select the file again", vim.log.levels.WARN)
				end
				open_file(target, source, item, owner.root, conflicts_only)
			end)
		)
	end
	local opts = conflicts_only and { conflicts_only = true, revalidate = true } or nil
	return backends.changed_files_async(path, util.safe_callback(show), opts)
end

function M.files()
	return pick_files(false)
end

function M.conflicts()
	return pick_files(true)
end

function M.conflict_markers(action)
	local marker = [[\m^<\{7,}\%(\s\|$\)]]
	if action == "list" then
		local bufnr = vim.api.nvim_get_current_buf()
		local function location(match)
			return { bufnr = bufnr, lnum = match.lnum, col = 1, text = match.text }
		end
		local items = vim.tbl_map(location, vim.fn.matchbufline(bufnr, marker .. [[.\{0,80}]], 1, "$"))
		if #items == 0 then
			return util.notify("No conflict markers", vim.log.levels.INFO)
		end
		vim.fn.setloclist(0, {}, " ", { title = "Conflict markers", items = items })
		return vim.cmd.lopen()
	end

	local line = vim.fn.line(".")
	local found = vim.fn.search(marker, action == "prev" and "bW" or "W", 0, 0, function()
		return vim.fn.line(".") == line
	end)
	if found == 0 then
		return util.notify("No more conflict markers in this direction", vim.log.levels.INFO)
	end
	vim.cmd("normal! zv")
end

local function request_owner()
	local owner = { active = true }
	function owner:set(handle)
		if not self.active and handle and type(handle.kill) == "function" then
			pcall(handle.kill, handle, 15)
			return
		end
		self.handle = handle
	end
	function owner:finish()
		self.active = false
		self.handle = nil
	end
	function owner:kill()
		if not self.active then
			return false
		end
		self.active = false
		if self.handle and type(self.handle.kill) == "function" then
			pcall(self.handle.kill, self.handle, 15)
		end
		self.handle = nil
		return true
	end
	owner.cancel = owner.kill
	return owner
end

function M.preview_diff()
	return signs.preview_diff()
end

function M.revert_buffer()
	local bufnr = vim.api.nvim_get_current_buf()
	local path = util.is_real_file_buffer(bufnr) and util.buf_path(bufnr)
	if not path then
		return util.notify("Current buffer is not a tracked Git or SVN file", vim.log.levels.WARN)
	end
	local context = util.capture_buffer_context()
	if not context then
		return util.notify("Unable to capture the discard context", vim.log.levels.WARN)
	end
	local owner = request_owner()
	local function unchanged(require_current)
		if
			util.buffer_context_is_unchanged(context, { ignore_cursor = true })
			and (not require_current or vim.api.nvim_get_current_win() == context.winid)
		then
			return true
		end
		owner:finish()
		util.notify("Discard context changed; nothing was restored", vim.log.levels.WARN)
		return false
	end
	owner:set(backends.is_versioned_async(path, function(versioned, version_err)
		if not owner.active then
			return
		end
		owner.handle = nil
		if not versioned then
			owner:finish()
			return util.notify(version_err or "Current buffer is not a tracked Git or SVN file", vim.log.levels.WARN)
		end
		if not unchanged(true) then
			return
		end
		local backend, root = backends.resolve_cached(path)
		if not buffer_guard.check(root or util.dir_of(path), { path }) then
			owner:finish()
			return
		end
		local backend_name = backend and backend.name or "VCS"
		confirm.open({
			prompt = string.format(
				"Discard all %s worktree changes in %s?",
				backend_name:upper(),
				vim.fn.strtrans(path)
			),
			before_confirm = function()
				return unchanged(false)
			end,
		}, function(choice)
			if not owner.active then
				return
			end
			if choice ~= "confirm" and choice ~= "confirm_session" then
				owner:finish()
				return
			end
			if not unchanged(false) then
				return
			end
			if not buffer_guard.check(root or util.dir_of(path), { path }) then
				owner:finish()
				return
			end
			owner:set(backends.revert_file_async(path, function(result, err)
				if not owner.active then
					return
				end
				owner:finish()
				if not result then
					return util.notify(err or "Discard failed", vim.log.levels.ERROR)
				end
				if util.buf_is_valid(bufnr) and util.buf_path(bufnr) == path then
					vim.cmd("checktime " .. bufnr)
					signs.refresh(bufnr, true)
				end
			end, {
				start = function(args, opts, on_exit)
					local guard_err = not unchanged(false) and "Discard context changed; nothing was restored"
						or buffer_guard.error(root or util.dir_of(path), { path })
					if guard_err then
						local raw = {
							code = 1,
							stdout = "",
							stderr = guard_err,
							stdout_truncated = false,
							stderr_truncated = false,
						}
						on_exit(nil, guard_err, raw)
						return {}
					end
					return util.system_start(args, opts, on_exit)
				end,
			}))
		end)
	end))
	return owner
end

function M.refresh()
	local bufnr = vim.api.nvim_get_current_buf()
	return backends.resolve_async(current_path(), function()
		require("lazyvcs.blame").refresh(bufnr)
		signs.refresh(bufnr, true)
	end, { force_resolve = true })
end

return M
