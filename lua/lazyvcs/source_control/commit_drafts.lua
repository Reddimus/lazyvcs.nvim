-- Commit message drafts per repository, and the tickets that keep a late AI
-- generation from overwriting a draft the user has edited since it started.
local ai = require("lazyvcs.source_control.ai")
local util = require("lazyvcs.util")

local M = {}
local draft_states = setmetatable({}, { __mode = "k" })

local function draft_record(state, root)
	state.lazyvcs_commit_generations = state.lazyvcs_commit_generations or {}
	local record = state.lazyvcs_commit_generations[root]
	if not record then
		record = { revision = 0 }
		state.lazyvcs_commit_generations[root] = record
	end
	return record
end

local function detach_generation(state, record)
	local ticket = record.current
	if not ticket then
		return
	end
	record.current = nil
	state.lazyvcs_commit_pending[ticket.root] = nil
	ticket.active = false
	if state.lazyvcs_repaint then
		state.lazyvcs_repaint(state)
	end
	state.lazyvcs_commit_generation_count = state.lazyvcs_commit_generation_count - 1
	if state.lazyvcs_commit_generation_count == 0 then
		draft_states[state] = nil
	end
	return ticket
end

local function cancel_ticket(ticket)
	local task = ticket and ticket.task
	if task then
		local cancel = task.cancel or task.kill
		if type(cancel) == "function" then
			pcall(cancel, task)
		end
		ticket.task = nil
	end
end

function M.cancel_commit_generations(state, root)
	local records = state.lazyvcs_commit_generations or {}
	if root then
		local record = records[root]
		local ticket = record and detach_generation(state, record)
		cancel_ticket(ticket)
		return ticket and 1 or 0
	end
	local count = 0
	for _, record in pairs(state.lazyvcs_commit_pending or {}) do
		local ticket = detach_generation(state, record)
		if ticket then
			count = count + 1
			cancel_ticket(ticket)
		end
	end
	return count
end

local function set_commit_draft(state, root, value)
	local record = draft_record(state, root)
	record.revision = record.revision + 1
	M.cancel_commit_generations(state, root)
	state.lazyvcs_commit_drafts = state.lazyvcs_commit_drafts or {}
	state.lazyvcs_commit_drafts[root] = value
end

local function begin_commit_generation(state, root)
	M.cancel_commit_generations(state, root)
	local record = draft_record(state, root)
	local ticket = { state = state, root = root, revision = record.revision, active = true }
	record.current = ticket
	state.lazyvcs_commit_pending = state.lazyvcs_commit_pending or {}
	state.lazyvcs_commit_pending[root] = record
	state.lazyvcs_commit_generation_count = (state.lazyvcs_commit_generation_count or 0) + 1
	draft_states[state] = true
	return ticket
end

local function finish_commit_generation(ticket, message)
	local state = ticket.state
	local record = draft_record(state, ticket.root)
	if not ticket.active or record.current ~= ticket or record.revision ~= ticket.revision then
		return false
	end
	detach_generation(state, record)
	if message and util.trim(message) ~= "" then
		set_commit_draft(state, ticket.root, message)
		ai.clear_error(ticket.root)
		if state.lazyvcs_repaint then
			state.lazyvcs_repaint(state)
		end
	end
	return true
end

-- `opts` selects sidebars the way `ops.cancel` does: every owner, or only `opts.owner`.
function M.cancel_matching_generations(root, opts)
	local count = 0
	for state in pairs(draft_states) do
		if opts.all_owners or opts.owner == nil or opts.owner == state then
			count = count + M.cancel_commit_generations(state, root)
		end
	end
	return count
end

M.draft_record = draft_record
M.cancel_ticket = cancel_ticket
M.set_commit_draft = set_commit_draft
M.begin_commit_generation = begin_commit_generation
M.finish_commit_generation = finish_commit_generation

return M
