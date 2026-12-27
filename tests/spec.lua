local helpers = require("helpers")

-- Redirect persisted UI state to a throwaway dir so tests never touch the real
-- stdpath("state") file and cannot leak the inline-blame toggle between runs.
local store = require("lazyvcs.store")
local STORE_DIR = vim.fs.normalize(vim.fn.tempname())
store._test_set_dir(STORE_DIR)

local function wait_for(predicate, msg, timeout)
	local ok = vim.wait(timeout or 2000, predicate, 10)
	assert(ok, msg or "timed out")
end

-- Allow time for contended VCS spawns on Windows. Negative assertions retain the short
-- default timeout.
local ASYNC_TIMEOUT_MS = 15000

-- Discovery can run before the first queued job, and Compare reads the
-- saved file between Git commands. Extend the wait if work has started
-- or a command finished in this interval, even when the queue is empty.
local function wait_for_vcs(root, predicate, msg, mutation_timeout_ms)
	local jobs = require("lazyvcs.source_control.jobs")
	local was_active = false
	-- Compare can run over a dozen reads. A commit has preflight, optional staging and commit.
	local intervals = mutation_timeout_ms and 3 or 20
	for _ = 1, intervals do
		local since = vim.uv.hrtime()
		local ok, reason = vim.wait(mutation_timeout_ms or 35000, predicate, 10)
		if ok then
			return
		end
		if reason ~= -1 then
			break
		end
		local active = jobs.has_active_repo(root)
		local progressed = active and not was_active
		for _, job in ipairs(jobs.history()) do
			if job.root == root and job.ended_at >= since then
				progressed = true
				break
			end
		end
		if not progressed then
			break
		end
		was_active = active
	end
	error(msg)
end

local function wait_for_comparison(s, predicate, msg)
	wait_for_vcs(s.root or s.path, function()
		-- Binary and oversized files deliberately finish without a preview.
		if predicate() then
			return true
		end
		local unavailable = s.message == "Comparison unavailable"
			or vim.startswith(s.left_label or "", "Preview unavailable:")
		if unavailable and not s.job and not s.preview_job then
			error(table.concat(vim.api.nvim_buf_get_lines(s.left, 0, -1, false), "\n"))
		end
		return false
	end, msg)
end

-- Await asynchronous discovery before reading repository specs, caches, or rows.
local function wait_for_discovery(state, msg)
	wait_for(function()
		return state.lazyvcs_discovering ~= true and state.lazyvcs_repo_specs ~= nil
	end, msg or "repository discovery should complete", ASYNC_TIMEOUT_MS)
	return state
end

-- Await the session delivered by asynchronous open. An existing session may return
-- synchronously.
local function open_diff(opts)
	local actions = require("lazyvcs.actions")
	local opened
	local immediate = actions.open(vim.tbl_extend("force", opts or {}, {
		on_open = function(session)
			opened = session
		end,
	}))
	if type(immediate) == "table" and immediate.editable_bufnr then
		return immediate
	end
	-- Allow contended backend and signs subprocesses time to finish on Windows.
	wait_for(function()
		return opened ~= nil
	end, "live diff session should open", ASYNC_TIMEOUT_MS)
	return assert(opened)
end

local cases = {}

-- Every tests/spec_*.lua module returns its cases. Modules run in file-name order.
local ctx = {
	helpers = helpers,
	store_dir = STORE_DIR,
	wait_for = wait_for,
	wait_for_comparison = wait_for_comparison,
	wait_for_discovery = wait_for_discovery,
	open_diff = open_diff,
	async_timeout_ms = ASYNC_TIMEOUT_MS,
	wait_for_vcs = wait_for_vcs,
}
-- List the directory instead of globbing it, so a checkout path with glob characters works.
local modules = {}
for name, kind in vim.fs.dir(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2))) do
	if kind == "file" and name:match("^spec_.+%.lua$") then
		modules[#modules + 1] = name:sub(1, -5)
	end
end
table.sort(modules)
for _, module in ipairs(modules) do
	vim.list_extend(cases, require(module)(ctx))
end

local svn_group_overrides = {
	test_blame_inline_follows_cursor_without_waiting = true,
	test_source_control_collects_dirty_nested_repos = true,
}

local live_diff_prefixes = {
	"test_git_integration",
	"test_git_reopen",
	"test_git_sessions",
	"test_git_buffer",
	"test_git_rebalance",
	"test_git_win",
	"test_git_base",
}

local function group_for(name)
	if vim.startswith(name, "test_live_diff_") then
		return "live_diff"
	end
	if svn_group_overrides[name] or name:find("svn", 1, true) then
		return "svn"
	end
	if name:find("blame", 1, true) or name:find("sign", 1, true) then
		return "blame_signs"
	end
	local is_live_diff = name:find("live_diff", 1, true)
		or name:find("markdown_transfer", 1, true)
		or name:find("open_change", 1, true)
		or name:find("aerial_integration", 1, true)
		or name:find("transfer_to_unsupported", 1, true)
	for _, prefix in ipairs(live_diff_prefixes) do
		is_live_diff = is_live_diff or vim.startswith(name, prefix)
	end
	if is_live_diff then
		return "live_diff"
	end
	if name:find("source_control", 1, true) then
		return "source_control"
	end
	return "core"
end

local selected_group = assert(vim.env.LAZYVCS_TEST_GROUP, "tests/spec.lua must run through tests/run.lua")
local selected_case = vim.env.LAZYVCS_TEST_CASE
local passed, skipped = 0, 0
local failures = {}
for _, case in ipairs(cases) do
	local name, fn = case[1], case[2]
	if group_for(name) == selected_group and (not selected_case or selected_case == "" or selected_case == name) then
		local ok, err = xpcall(fn, function(e)
			if type(e) == "table" then
				return e
			end
			return debug.traceback(tostring(e), 2)
		end)
		local cleanup_ok, cleanup_err = pcall(helpers.finish_case)
		if ok and cleanup_ok then
			passed = passed + 1
			print(string.format("PASS  %s", name))
		elseif type(err) == "table" and err.lazyvcs_skip and cleanup_ok then
			skipped = skipped + 1
			print(string.format("SKIP  %s — %s", name, err.lazyvcs_skip))
		else
			failures[#failures + 1] = name
			local reason = cleanup_ok and err or ("fixture cleanup failed: " .. tostring(cleanup_err))
			print(string.format("FAIL  %s\n%s", name, tostring(reason)))
		end
	end
end

pcall(vim.fn.delete, STORE_DIR, "rf")
if passed + skipped + #failures == 0 then
	failures[#failures + 1] = "No test matched the selected group/case"
end
print(string.format("\nlazyvcs %s tests: %d passed, %d skipped, %d failed", selected_group, passed, skipped, #failures))
if #failures > 0 then
	print("FAILED: " .. table.concat(failures, ", "))
	_G.LAZYVCS_TEST_FAILED = true
else
	print("lazyvcs tests: ok")
	_G.LAZYVCS_TEST_FAILED = false
end
