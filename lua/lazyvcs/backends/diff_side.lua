-- Comparison sides that Git and SVN diff targets build the same way.
local util = require("lazyvcs.util")
local Task = require("lazyvcs.backends.task")
local executable = require("lazyvcs.backends.executable")
local M = {}

---@param label? string
---@return table side
function M.empty(label)
	return {
		label = label or "EMPTY",
		source = { kind = "empty" },
		lines = {},
		modifiable = false,
	}
end

---The editable side keeps its path so the UI can attach the user's buffer.
---@param path string
---@return table side
function M.worktree(path)
	return {
		label = "WORKTREE",
		source = { kind = "worktree", path = path },
		path = path,
		modifiable = true,
	}
end

-- Capture the physical root before reading an editable base. Neovim and
-- fresh ownership checks resolve directory links, but panel roots may not.
function M.load(backend, target, on_done, opts, load_sides)
	opts = opts or {}
	local task = Task.new(on_done)
	local comparison, err
	if target and target.left and target.right then
		comparison = vim.deepcopy(target)
	else
		comparison, err = backend.resolve_diff_target(target)
	end
	if not comparison then
		return task:finish_later(nil, err)
	end
	if comparison.editable_side ~= "right" or comparison.property_only then
		return load_sides(task, comparison, opts)
	end

	local lookup = task:add(Task.new(function(root, read_err)
		if not root then
			return task:finish(nil, read_err)
		end
		root = util.normalize_literal_path(root)
		local path = comparison.path
		if
			root ~= comparison.root
			and util.relative_literal_path(comparison.root, path, false) == comparison.relpath
		then
			comparison.path = util.normalize_literal_path(root .. "/" .. comparison.relpath)
			comparison.right = M.worktree(comparison.path)
			if comparison.left.source and comparison.left.source.path == path then
				comparison.left.source.path = comparison.path
			end
		end
		comparison.root = root
		load_sides(task, comparison, opts)
	end))
	local limit = opts.timeout_ms or executable.TIMEOUT_MS
	if limit > 0 then
		lookup:set_deadline(math.min(math.ceil(limit), 2147483646), "Comparison root lookup timed out")
	end
	local request, read_err = vim.uv.fs_realpath(
		comparison.root,
		vim.schedule_wrap(util.safe_callback(function(why, root)
			lookup:finish(root, why)
		end))
	)
	if request then
		lookup:on_cancel(function()
			pcall(vim.uv.cancel, request)
		end)
	elseif read_err then
		lookup:finish_later(nil, read_err)
	end
	return task
end

return M
