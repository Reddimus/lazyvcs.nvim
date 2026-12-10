-- Comparison sides that Git and SVN diff targets build the same way.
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

return M
