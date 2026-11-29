local util = require("lazyvcs.util")

-- Native diff filler aligns buffer lines. Optional virtual-line padding also
-- aligns their wrapped screen heights without changing either buffer's text.

local M = {}

local ns = vim.api.nvim_create_namespace("lazyvcs_align")

---Screen rows occupied by one buffer line, excluding anything virtual above it.
---`start_vcol` is what excludes diff filler and our own padding
---(:h nvim_win_text_height) -- without it a measurement includes the padding
---from the previous pass and every run would pad on top of the last one.
local function line_rows(winid, lnum)
	local ok, res = pcall(vim.api.nvim_win_text_height, winid, {
		start_row = lnum - 1,
		end_row = lnum - 1,
		start_vcol = 0,
	})
	if not ok or type(res) ~= "table" then
		return 1
	end
	return math.max(res.all or 1, 1)
end

local function range_rows(winid, first, last)
	local total = 0
	for lnum = first, last do
		total = total + line_rows(winid, lnum)
	end
	return total
end

---An inclusive 1-based line range, `{ first, last }`.
---@alias lazyvcs.align.Range integer[]

---Corresponding text on the two sides. Either side is absent for a pure
---insertion or deletion.
---@class lazyvcs.align.Unit
---@field base lazyvcs.align.Range|nil
---@field current lazyvcs.align.Range|nil
---@field base_anchor integer|nil end of a changed block, or its empty-side anchor
---@field current_anchor integer|nil

---Pair unchanged lines and changed blocks intersecting either viewport.
---Empty hunk sides anchor after their start line. Two binary searches and
---bounded walks avoid visiting hunks between distant viewports.
---@param hunks table[]
---@param base_count integer
---@param current_count integer
---@param base_stop integer|nil last base line worth pairing
---@param current_stop integer|nil last current line worth pairing
---@return lazyvcs.align.Unit[]
function M.pair_units(hunks, base_count, current_count, base_stop, current_stop, base_first, current_first)
	hunks = hunks or {}
	local function walk(side, first, stop)
		local units = {}
		local start_key, count_key = side .. "_start", side .. "_count"
		local low, high = 1, #hunks + 1
		while low < high do
			local middle = math.floor((low + high) / 2)
			local hunk = hunks[middle]
			if hunk[start_key] + math.max(hunk[count_key] - 1, 0) < first then
				low = middle + 1
			else
				high = middle
			end
		end
		local b, c = 1, 1
		if low > 1 then
			local previous = hunks[low - 1]
			b = previous.base_start + math.max(previous.base_count, 1)
			c = previous.current_start + math.max(previous.current_count, 1)
		end
		local function position()
			return side == "base" and b or c
		end
		local function unchanged(b_last, c_last)
			local length = math.max(0, math.min(b_last - b + 1, c_last - c + 1))
			local anchor = position()
			for offset = math.max(0, first - anchor), math.min(length - 1, stop - anchor) do
				units[#units + 1] = {
					position = b + c + 2 * offset,
					unit = { base = { b + offset, b + offset }, current = { c + offset, c + offset } },
				}
			end
			b, c = b + length, c + length
		end
		for index = low, #hunks do
			if position() > stop then
				break
			end
			local hunk = hunks[index]
			unchanged(
				hunk.base_start - (hunk.base_count > 0 and 1 or 0),
				hunk.current_start - (hunk.current_count > 0 and 1 or 0)
			)
			local count, start = hunk[count_key], hunk[start_key]
			if count > 0 and start <= stop and start + count - 1 >= first then
				units[#units + 1] = {
					position = b + c,
					unit = {
						base_anchor = hunk.base_start + math.max(hunk.base_count - 1, 0),
						current_anchor = hunk.current_start + math.max(hunk.current_count - 1, 0),
						base = hunk.base_count > 0 and { hunk.base_start, hunk.base_start + hunk.base_count - 1 }
							or nil,
						current = hunk.current_count > 0
								and { hunk.current_start, hunk.current_start + hunk.current_count - 1 }
							or nil,
					},
				}
			end
			b = hunk.base_start + math.max(hunk.base_count, 1)
			c = hunk.current_start + math.max(hunk.current_count, 1)
		end
		unchanged(base_count, current_count)
		return units
	end

	-- Walk each viewport separately so distant panes never scan the intervening hunks.
	local left = walk("base", base_first or 1, base_stop or base_count)
	local right = walk("current", current_first or 1, current_stop or current_count)
	local units, i, j = {}, 1, 1
	while i <= #left or j <= #right do
		local l, r = left[i], right[j]
		if l and (not r or l.position <= r.position) then
			units[#units + 1] = l.unit
			i = i + 1
			if r and l.position == r.position then
				j = j + 1
			end
		else
			units[#units + 1] = r.unit
			j = j + 1
		end
	end
	return units
end

local function blank_rows(count)
	local rows = {}
	for _ = 1, count do
		rows[#rows + 1] = { { "", "NonText" } }
	end
	return rows
end

---Lines currently on screen, widened by a margin so a scroll of a few rows does
---not immediately fall off the computed range.
local function visible_range(winid, bufnr, margin)
	local range = vim.api.nvim_win_call(winid, function()
		local first, count = vim.fn.line("w0"), vim.api.nvim_buf_line_count(bufnr)
		local segments, line = {}, first
		local budget = vim.api.nvim_win_get_height(winid) + margin * 2
		for _ = 1, budget do
			if line > count then
				break
			end
			local closed = vim.wo[winid].foldenable and vim.fn.foldclosed(line) or -1
			if closed == -1 then
				segments[#segments + 1] = line
				line = line + 1
			else
				line = vim.fn.foldclosedend(line) + 1
			end
		end
		return { first, math.min(line - 1, count), segments }
	end)
	return unpack(range)
end

local function overlaps(range, first, last)
	return range and range[1] <= last and range[2] >= first
end

-- diff_filler excludes virtual lines, so previous alignment passes cannot
-- inflate these measurements. Filler after a changed block belongs to it.
local function rendered_rows(win, range, anchor)
	local rows = range and range_rows(win, range[1], range[2]) or 0
	if anchor then
		rows = rows
			+ vim.api.nvim_win_call(win, function()
				local filler = 0
				for lnum = range and range[1] or anchor + 1, anchor + 1 do
					filler = filler + vim.fn.diff_filler(lnum)
				end
				return filler
			end)
	end
	return rows
end

-- Linematch can split one replacement into adjacent insertion/change ranges.
-- Wrapped-row padding measures their combined block, including native filler.
local function alignment_hunks(hunks)
	local blocks = {}
	for _, h in ipairs(hunks or {}) do
		local b = h.base_count == 0 and h.base_start or h.base_start - 1
		local c = h.current_count == 0 and h.current_start or h.current_start - 1
		local last = blocks[#blocks]
		if last and b <= last.b_end and c <= last.c_end then
			last.b_end, last.c_end = math.max(last.b_end, b + h.base_count), math.max(last.c_end, c + h.current_count)
		else
			blocks[#blocks + 1] = { b = b, c = c, b_end = b + h.base_count, c_end = c + h.current_count }
		end
	end
	local result = {}
	for _, block in ipairs(blocks) do
		local bc, cc = block.b_end - block.b, block.c_end - block.c
		result[#result + 1] = {
			base_start = block.b + (bc > 0 and 1 or 0),
			base_count = bc,
			current_start = block.c + (cc > 0 and 1 or 0),
			current_count = cc,
		}
	end
	return result
end

local function contiguous_runs(lines)
	local runs = {}
	local first, last
	for _, lnum in ipairs(lines) do
		if not first then
			first, last = lnum, lnum
		elseif lnum == last + 1 then
			last = lnum
		else
			runs[#runs + 1] = { first, last }
			first, last = lnum, lnum
		end
	end
	if first then
		runs[#runs + 1] = { first, last }
	end
	return runs
end

---@return boolean applied
function M.apply(session)
	if not session or session.closing or session.phase ~= "active" then
		return false
	end
	if (session.opts.base_window.align_wrapped or "off") ~= "auto" then
		return false
	end

	local base_win, edit_win = session.base_win, session.editable_win
	local base_buf, edit_buf = session.base_bufnr, session.editable_bufnr
	if not (util.win_is_valid(base_win) and util.win_is_valid(edit_win)) then
		return false
	end
	if vim.api.nvim_win_get_buf(base_win) ~= base_buf or vim.api.nvim_win_get_buf(edit_win) ~= edit_buf then
		return false
	end
	if not (util.buf_is_valid(base_buf) and util.buf_is_valid(edit_buf)) then
		return false
	end
	if vim.api.nvim_win_get_tabpage(base_win) ~= vim.api.nvim_win_get_tabpage(edit_win) then
		-- The panes have been split across tabs (`<C-w>T`), so the padding has no
		-- partner to line up with. Clear it rather than stranding it.
		M.clear(session)
		return false
	end

	-- Nothing to reconcile when neither pane wraps: one buffer line is one screen
	-- row on both sides and Neovim's own filler already does the whole job.
	if not (vim.wo[base_win].wrap or vim.wo[edit_win].wrap) then
		M.clear(session)
		return false
	end

	-- Padding extmarks appear in every window showing the buffer. Skip alignment when
	-- another window shows this file.
	if #vim.fn.win_findbuf(edit_buf) > 1 or #vim.fn.win_findbuf(base_buf) > 1 then
		M.clear(session)
		return false
	end

	local base_first, base_last, base_segments = visible_range(base_win, base_buf, 10)
	local edit_first, edit_last, edit_segments = visible_range(edit_win, edit_buf, 10)
	local units, seen = {}, {}
	if session._align_hunks_src ~= session.hunks then
		session._align_hunks_src = session.hunks
		session._align_hunks = alignment_hunks(session.hunks)
	end
	local hunks = session._align_hunks
	local base_count, edit_count = vim.api.nvim_buf_line_count(base_buf), vim.api.nvim_buf_line_count(edit_buf)
	for _, side in ipairs({ { contiguous_runs(base_segments), true }, { contiguous_runs(edit_segments), false } }) do
		for _, run in ipairs(side[1]) do
			for _, unit in
				ipairs(
					M.pair_units(
						hunks,
						base_count,
						edit_count,
						side[2] and run[2] or 0,
						side[2] and 0 or run[2],
						side[2] and run[1] or 1,
						side[2] and 1 or run[1]
					)
				)
			do
				local b, c = unit.base, unit.current
				local key = string.format(
					"%d:%d:%d:%d:%d:%d",
					b and b[1] or 0,
					b and b[2] or 0,
					unit.base_anchor or -1,
					c and c[1] or 0,
					c and c[2] or 0,
					unit.current_anchor or -1
				)
				if not seen[key] then
					seen[key] = true
					units[#units + 1] = unit
				end
			end
		end
	end

	-- Build the whole plan before touching the buffers. Measuring is read-only,
	-- so the heights below are all taken against one consistent screen state.
	local plan = { [base_buf] = {}, [edit_buf] = {} }
	for _, unit in ipairs(units) do
		if overlaps(unit.base, base_first, base_last) or overlaps(unit.current, edit_first, edit_last) then
			local base_range, current_range = unit.base, unit.current
			local base_anchor = unit.base_anchor or assert(base_range)[2]
			local edit_anchor = unit.current_anchor or assert(current_range)[2]
			-- A change before line 1 anchors at 0. Padding there would sit above
			-- line 1 and stop the pane from scrolling, so native filler covers it.
			if
				base_anchor > 0
				and edit_anchor > 0
				and (not base_range or base_range[2] - base_range[1] < 1000)
				and (not current_range or current_range[2] - current_range[1] < 1000)
			then
				local base_height = rendered_rows(base_win, base_range, unit.base_anchor)
				local edit_height = rendered_rows(edit_win, current_range, unit.current_anchor)
				if math.abs(base_height - edit_height) > 1000 then
					-- Keep native diff filler for unusually large wrapped blocks.
				elseif base_height < edit_height then
					plan[base_buf][base_anchor] = (plan[base_buf][base_anchor] or 0) + edit_height - base_height
				elseif edit_height < base_height then
					plan[edit_buf][edit_anchor] = (plan[edit_buf][edit_anchor] or 0) + base_height - edit_height
				end
			end
		end
	end

	-- Only rewrite the extmarks when the plan actually differs. Re-applying an
	-- identical plan on every scroll event would make `apply` always report a
	-- change, and the caller re-syncs on change -- which would loop forever.
	if vim.deep_equal(plan, session.align_plan) then
		return false
	end
	session.align_plan = plan

	for buf, rows in pairs(plan) do
		vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
		for lnum, deficit in pairs(rows) do
			pcall(vim.api.nvim_buf_set_extmark, buf, ns, lnum - 1, 0, {
				virt_lines = blank_rows(deficit),
				virt_lines_above = false,
				right_gravity = false,
			})
		end
	end

	return true
end

---Coalesce to one pass per event-loop turn. Scroll and edit events arrive in
---bursts, and the whole point is that the result is idempotent, so running once
---after the burst is both cheaper and identical.
function M.schedule(session)
	if not session or session.closing or session.phase ~= "active" then
		return
	end
	if (session.opts.base_window.align_wrapped or "off") ~= "auto" then
		return
	end
	if session.align_pending then
		return
	end

	session.align_pending = true
	vim.schedule(function()
		if require("lazyvcs.state").get(session.editable_bufnr) ~= session then
			return
		end
		session.align_pending = false
		local ok, changed = pcall(M.apply, session)
		if not ok then
			-- Alignment is cosmetic. An error here must never escape into an
			-- autocmd callback, where it would block interactive Neovim on the
			-- hit-enter prompt over a purely visual concern.
			util.notify(
				"lazyvcs: diff alignment failed: " .. tostring(changed):gsub("%s*\n%s*", " "),
				vim.log.levels.DEBUG
			)
			return
		end
		if changed then
			-- Padding changes screen heights. Sync against the new geometry; the idempotent next
			-- pass ends the sequence.
			local layout = require("lazyvcs.layout")
			local focused = vim.api.nvim_get_current_win()
			local source = (focused == session.base_win) and session.base_win or session.editable_win
			pcall(layout.sync_scroll, session, source)
		end
	end)
end

---True when alignment is padding this session right now, i.e. it is enabled, the
---panes wrap, and the layout is one it can act on. Callers use this to decide
---whether Neovim's own binding has already produced the correct result.
function M.is_active(session)
	if not session or session.closing or session.phase ~= "active" then
		return false
	end
	if (session.opts.base_window.align_wrapped or "off") ~= "auto" then
		return false
	end
	if not (util.win_is_valid(session.base_win) and util.win_is_valid(session.editable_win)) then
		return false
	end
	local base, edit = session.base_win, session.editable_win
	if
		vim.api.nvim_win_get_tabpage(base) ~= vim.api.nvim_win_get_tabpage(edit)
		or vim.api.nvim_win_get_buf(base) ~= session.base_bufnr
		or vim.api.nvim_win_get_buf(edit) ~= session.editable_bufnr
		or #vim.fn.win_findbuf(session.base_bufnr) > 1
		or #vim.fn.win_findbuf(session.editable_bufnr) > 1
	then
		return false
	end
	return vim.wo[base].wrap or vim.wo[edit].wrap
end

function M.clear(session)
	if not session then
		return
	end
	-- Drop the plan too, or a session reopened on the same table would compare
	-- equal to the stale plan and skip re-applying padding it no longer has.
	session.align_plan = nil
	session.align_geometry = nil
	session._align_hunks_src = nil
	session._align_hunks = nil
	for _, bufnr in ipairs({ session.base_bufnr, session.editable_bufnr }) do
		if bufnr and util.buf_is_valid(bufnr) then
			pcall(vim.api.nvim_buf_clear_namespace, bufnr, ns, 0, -1)
		end
	end
end

-- Sign/fold columns settle at the end of a redraw, after TextChanged hooks.
vim.api.nvim_set_decoration_provider(ns, {
	on_end = function()
		for _, session in ipairs(require("lazyvcs.state").list()) do
			if
				M.is_active(session)
				and #vim.fn.win_findbuf(session.editable_bufnr) == 1
				and #vim.fn.win_findbuf(session.base_bufnr) == 1
			then
				local geometry = {}
				for _, win in ipairs({ session.base_win, session.editable_win }) do
					local info = vim.fn.getwininfo(win)[1]
					geometry[#geometry + 1] = info and { info.width, info.textoff } or {}
				end
				if not vim.deep_equal(geometry, session.align_geometry) then
					session.align_geometry = geometry
					M.schedule(session)
				end
			end
		end
	end,
})

function M.namespace()
	return ns
end

return M
