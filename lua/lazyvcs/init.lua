-- Public Lua API. Every function here is a supported entry point for user
-- configs and keymaps; `:LazyVCS` is the command-line equivalent.
local config = require("lazyvcs.config")

local M = {}
local initialized = false

function M.is_initialized()
	return initialized
end

local function source_control_enabled()
	if config.get().source_control.enabled then
		return true
	end
	require("lazyvcs.util").notify("lazyvcs source control is disabled", vim.log.levels.WARN)
	return false
end

function M.setup(opts)
	local resolved = config.setup(opts)
	-- Remove messages left by crashed commits without delaying startup. Without
	-- the directory there is nothing to remove, so the module isn't loaded.
	vim.schedule(function()
		if vim.uv.fs_stat(vim.fn.stdpath("cache") .. "/lazyvcs/commit") then
			require("lazyvcs.source_control.commit_files").prune()
		end
	end)
	local bootstrap = require("lazyvcs.bootstrap")
	bootstrap.setup()
	-- Until Resession loads, bootstrap watches for it in place of the integration.
	if package.loaded.resession or package.loaded["lazyvcs.integrations.resession"] then
		require("lazyvcs.integrations.resession").setup()
	else
		bootstrap.watch_resession()
	end
	initialized = true
	return resolved
end

-- Live diff ------------------------------------------------------------------

function M.open(opts)
	return require("lazyvcs.actions").open(opts)
end

function M.close()
	return require("lazyvcs.actions").close()
end

function M.toggle()
	return require("lazyvcs.actions").toggle()
end

function M.refresh()
	return require("lazyvcs.actions").refresh_current()
end

---@class lazyvcs.PatchOptions
---@field path? string Literal directory or file path; defaults to the current window's cwd.
---@field include_untracked? boolean Include nonignored untracked files (default: config.patch.include_untracked).
---@field on_done? fun(text: string?, err: string?) Receive raw patch bytes without opening a window.
---@field smods? table Structured command modifiers.

---Read the working directory's Git or SVN patch asynchronously.
---@param opts? lazyvcs.PatchOptions
---@return table handle Cancellable request with a cancel() method.
function M.patch(opts)
	return require("lazyvcs.patch").open(opts)
end

function M.compare(opts)
	return require("lazyvcs.compare").open(opts)
end

function M.compare_refresh()
	return require("lazyvcs.compare").refresh()
end

function M.compare_base()
	return require("lazyvcs.compare").base()
end

function M.compare_close()
	return require("lazyvcs.compare").close()
end

function M.compare_next(count)
	return require("lazyvcs.compare").navigate_file("next", count)
end

function M.compare_prev(count)
	return require("lazyvcs.compare").navigate_file("prev", count)
end

function M.compare_action(action)
	return require("lazyvcs.compare").action(action)
end

-- Hunks ----------------------------------------------------------------------

function M.revert_hunk()
	return require("lazyvcs.actions").revert_hunk()
end

function M.next_hunk()
	return require("lazyvcs.actions").next_hunk()
end

function M.prev_hunk()
	return require("lazyvcs.actions").prev_hunk()
end

-- Blame ----------------------------------------------------------------------

function M.blame()
	return require("lazyvcs.blame").blame()
end

function M.blame_split()
	return require("lazyvcs.blame").blame_split()
end

function M.blame_selection(first, last)
	return require("lazyvcs.blame_selection").open(first, last)
end

function M.blame_clear()
	return require("lazyvcs.blame").blame_clear()
end

function M.line_log()
	return require("lazyvcs.blame").line_log()
end

-- Buffer operations (Git and SVN) --------------------------------------------

function M.preview_diff()
	return require("lazyvcs.buffer_ops").preview_diff()
end

function M.revert_buffer()
	return require("lazyvcs.buffer_ops").revert_buffer()
end

function M.files()
	return require("lazyvcs.buffer_ops").files()
end

function M.signs_refresh()
	return require("lazyvcs.buffer_ops").refresh()
end

-- Source-control sidebar -----------------------------------------------------

function M.source_control_open(opts)
	if not source_control_enabled() then
		return
	end
	return require("lazyvcs.source_control.native").open(opts)
end

function M.source_control_close()
	return require("lazyvcs.source_control.native").close()
end

function M.source_control_toggle(opts)
	if not source_control_enabled() then
		return
	end
	return require("lazyvcs.source_control.native").toggle(opts)
end

function M.source_control_refresh()
	if not source_control_enabled() then
		return
	end
	return require("lazyvcs.source_control.native").refresh(true)
end

---Cancel source-control work.
---@param path? string Repository root. When omitted, cancels all source-control jobs.
---@return integer count Number of queued or running jobs cancelled.
function M.source_control_cancel(path)
	return require("lazyvcs.source_control.native").cancel(path)
end

return M
