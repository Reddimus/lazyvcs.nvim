-- Shared steps for the patch specs.
local h = require("helpers")
local M = {}

function M.wait(fn, msg, timeout)
	assert(vim.wait(timeout or 20000, fn, 10), msg or "patch did not finish")
end

-- Collects the patch for `path` (the cwd when nil) through the public API. Returns the
-- text and the error.
function M.collect(path, opts)
	return h.await(function(done)
		require("lazyvcs").patch(vim.tbl_extend("force", opts or {}, { path = path, on_done = done }))
	end, "patch did not finish", 20000)
end

-- The patch text for `path`; fails when collecting reports an error.
function M.text(path, opts)
	local text, err = M.collect(path, opts)
	assert(not err, err)
	return text
end

-- A patch can span several VCS commands. Stop waiting on cancellation so
-- a retired request fails immediately instead of consuming the next interval.
function M.wait_for_task(ctx, root, task)
	ctx.wait_for_vcs(root, function()
		return not task:is_active()
	end, "patch collection did not finish")
	assert(task.done and not task.cancelled, "patch collection was cancelled")
end

-- Opens the patch view for `path` and waits for it to fill. Returns its buffer, its
-- lines, and the task.
function M.view(path, opts)
	local task = require("lazyvcs.patch").open(vim.tbl_extend("force", { path = path }, opts or {}))
	local buf = vim.api.nvim_get_current_buf()
	M.wait(function()
		return task.done
	end)
	return buf, vim.api.nvim_buf_get_lines(buf, 0, -1, false), task
end

-- Moves the cursor to the first of `rows` equal to `line`; returns its row.
function M.go_to(rows, line)
	for row, text in ipairs(rows) do
		if text == line then
			vim.api.nvim_win_set_cursor(0, { row, 0 })
			return row
		end
	end
	error("missing patch line " .. vim.inspect(line))
end

function M.contains(text, ...)
	for _, part in ipairs({ ... }) do
		assert(text:find(part, 1, true), "missing " .. vim.inspect(part) .. " in " .. text)
	end
end

function M.lacks(text, ...)
	for _, part in ipairs({ ... }) do
		assert(not text:find(part, 1, true), "unexpected " .. part .. " in " .. text)
	end
end

-- Opens patch views through the public API and cancels them when the case ends.
-- Returns the opener and its requests.
function M.tracked()
	local handles = {}
	h.defer(function()
		for _, task in ipairs(handles) do
			task:cancel()
		end
	end)
	return function(opts)
		-- Append after patch() returns: a cancel callback can open a request first.
		local task = require("lazyvcs").patch(opts)
		handles[#handles + 1] = task
		return task
	end,
		handles
end

-- Records ERROR and WARN notifications until the case ends, then runs check(errors),
-- which by default requires that no error arrived. Returns both lists.
function M.notices(check)
	local errors, warnings = {}, {}
	h.defer(function()
		if check then
			check(errors)
		else
			assert(#errors == 0, table.concat(errors, "; "))
		end
	end)
	h.stub(vim, "notify", function(message, level)
		local list = level == vim.log.levels.ERROR and errors or level == vim.log.levels.WARN and warnings or {}
		list[#list + 1] = tostring(message)
	end)
	return errors, warnings
end

-- Holds each finished collection while `state.holding` is set, storing its delivery
-- in `state.held`.
function M.hold_collections()
	local backend, state = require("lazyvcs.backends"), { holding = true }
	local original = backend.patch_repository_async
	h.stub(backend, "patch_repository_async", function(repo, path, opts, done)
		return original(repo, path, opts, function(...)
			if not state.holding then
				return done(...)
			end
			local args = vim.F.pack_len(...)
			state.held = function()
				done(vim.F.unpack_len(args))
			end
		end)
	end)
	return state
end

-- Edits `f.file` with unsaved `lines` and returns its buffer.
function M.unsaved(f, lines)
	vim.cmd.edit(vim.fn.fnameescape(f.file))
	local buf = vim.api.nvim_get_current_buf()
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	return buf
end

-- A cleared augroup, deleted when the case ends.
function M.augroup(name)
	local group = vim.api.nvim_create_augroup(name, { clear = true })
	h.defer(function()
		pcall(vim.api.nvim_del_augroup_by_id, group)
	end)
	return group
end

-- A case constructor whose bodies run their teardown before the case ends.
M.case = h.case_with(function(fn)
	return fn
end)

-- Links `path` to `target`, as a junction for Windows directories. Skips the case when
-- Windows refuses the link.
function M.link(target, path, directory)
	local windows = vim.fn.has("win32") == 1
	local ok, err = vim.uv.fs_symlink(target, path, windows and directory and { junction = true } or nil)
	if not ok and windows then
		error({ lazyvcs_skip = "fixture symlink unavailable: " .. tostring(err) }, 0)
	end
	assert(ok, err)
end

return M
