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

-- Put new cases in sibling spec modules; they run in this order.
local ctx = {
	helpers = helpers,
	store_dir = STORE_DIR,
	wait_for = wait_for,
	wait_for_discovery = wait_for_discovery,
	open_diff = open_diff,
	async_timeout_ms = ASYNC_TIMEOUT_MS,
}
for _, module in ipairs({
	"spec_core",
	"spec_backend_basics",
	"spec_blame_signs_basics",
	"spec_live_diff_basics",
	"spec_source_control_model",
	"spec_source_control_actions",
	"spec_backends_a2",
	"spec_blame_signs_a2",
	"spec_highlight_regressions",
	"spec_live_regressions",
	"spec_patch",
	"spec_patch_review",
	"spec_patch_ownership",
	"spec_patch_reads",
	"spec_patch_native_identity",
	"spec_patch_git_entries",
	"spec_patch_git_boundaries",
	"spec_patch_admin_alias",
	"spec_patch_physical_case",
	"spec_patch_bundle",
	"spec_patch_context",
	"spec_patch_directory",
	"spec_patch_lifecycle_paths",
	"spec_patch_svn_descendant",
	"spec_patch_svn_peg",
	"spec_patch_svn_encoding",
	"spec_patch_svn_control_names",
	"spec_patch_svn_truncation",
	"spec_patch_reload_owners",
	"spec_patch_reuse_lifetime",
	"spec_patch_setup_lifetime",
	"spec_patch_cancel_ownership",
	"spec_patch_fill_precondition",
	"spec_patch_rerun_cancel",
	"spec_patch_cancel_display",
	"spec_patch_constructor_claim",
	"spec_patch_active_ownership",
	"spec_patch_clone_cancel",
	"spec_patch_parent_alias",
	"spec_discovery",
	"spec_safety",
	"spec_backend_fixes",
	"spec_audit",
	"spec_compare_regressions",
	"spec_compare_construction",
	"spec_compare",
	"spec_compare_navigation",
	"spec_compare_files",
	"spec_compare_native",
	"spec_live_diff",
	"spec_source_control_ops_safety",
	"spec_mutation_start",
	"spec_copilotchat_context",
	"spec_confirm",
	"spec_commit_messages",
	"spec_ai_drafts",
	"spec_commit_draft_owner",
	"spec_ai_context",
	"spec_ai_provider_cwd",
	"spec_switch_refs",
	"spec_source_control_geometry",
	"spec_source_control_reload",
	"spec_source_control_coherence",
	"spec_source_control_refresh",
	"spec_source_control_sidebar",
	"spec_source_control_ui",
	"spec_persistence",
	"spec_blame_signs_a1",
	"spec_signs_performance",
	"spec_signs_attributes",
	"spec_signs_rendering",
	"spec_signs_base_changes",
	"spec_signs_commits",
	"spec_signs_limits",
	"spec_signs_preview",
	"spec_signs_recovery",
	"spec_signs_revert_boundaries",
	"spec_signs_gitsigns",
	"spec_signs_commands",
	"spec_signs_lifecycle",
	"spec_integrations_resession",
	"spec_integrations_editor",
	"spec_a3_config",
	"spec_process_shutdown",
	"spec_preserved_mutation_exit",
	"spec_process_flows",
	"spec_windows_process",
	"spec_harness_regressions",
	"spec_harness_a2",
	"spec_process_regressions",
	"spec_process",
	"spec_copilotchat_files",
	"spec_copilotchat_lifecycle",
	"spec_copilotchat_transport",
	"spec_ai_cancellation",
	"spec_svn_remote_snapshots",
	"spec_source_control_windows",
	"spec_window_options",
	"spec_source_control_discard",
	"spec_svn_switch_paths",
	"spec_source_control_remotes",
	"spec_commit_encoding",
	"spec_revert_integrity",
	"spec_revert_text",
	"spec_compare_text",
	"spec_revert_context",
	"spec_revert_paths",
	"spec_literal_paths",
	"spec_blame_split_labels",
	"spec_blame_a3",
	"spec_blame_pending_history",
	"spec_blame_window_options",
	"spec_blame_selection_changes",
	"spec_blame_ucs2",
	"spec_blame_saved_filters",
	"spec_blame_svn_saved",
	"spec_blame_line_models",
	"spec_blame_inline",
	"spec_blame_lifecycle",
	"spec_blame_history",
	"spec_blame_metadata",
	"spec_highlighting_defaults",
	"spec_palette_source_case",
	"spec_diff_style",
	"spec_live_close_options",
	"spec_diff_style_ita",
	"spec_diff_style_owner",
	"spec_diff_style_palette",
	"spec_diff_style_intent",
	"spec_diff_style_svn_target",
	"spec_diff_style_staged",
	"spec_diff_style_staged_replacements",
	"spec_diff_style_eligibility",
	"spec_diff_style_shared_recovery",
	"spec_diff_style_reacquire",
	"spec_diff_style_presence_edges",
	"spec_diff_style_resume",
	"spec_absent_rail_reentry",
	"spec_absent_rail_initial",
	"spec_absent_rail_resume",
	"spec_absent_rail_resume_copy",
	"spec_diff_style_resume_intent",
	"spec_absent_rail_ownership",
	"spec_diff_style_saved",
	"spec_highlighting_release",
	"spec_highlighting",
	"spec_compat_events",
	"spec_blame_bytes",
	"spec_blame_reload",
	"spec_blame_viewport",
	"spec_blame_errors",
	"spec_highlighting_edges",
	"spec_compare_transitions",
	"spec_compare_sparse",
	"spec_compare_svn_metadata",
	"spec_backend_limits",
	"spec_backend_crlf",
	"spec_backend_status",
	"spec_backend_revalidation",
	"spec_backend_paths",
	"spec_backend_resolution",
	"spec_svn_ignores",
	"spec_svn_ignore_targets",
	"spec_svn_unicode_roots",
	"spec_svn_copy_origin",
	"spec_commands_config",
	"spec_startup",
	"spec_live_diff_lifecycle",
	"spec_live_diff_alignment",
	"spec_live_diff_a2",
	"spec_integrations_resession_batch",
	"spec_git_conflicts",
	"spec_compare_svn_content",
	"spec_compare_encoding",
	"spec_compare_review",
	"spec_config_width",
	"spec_live_diff_ownership",
	"spec_live_diff_nested_folds",
	"spec_live_diff_fold_methods",
	"spec_highlighting_links",
	"spec_highlighting_a2",
	"spec_json_file",
	"spec_command_paths",
	"spec_source_control_tracked_discard",
	"spec_commit_file_ownership",
	"spec_commit_file_helpers",
	"spec_svn_summary",
	"spec_window_controls",
	"spec_diff_work",
	"spec_compare_worktree",
	"spec_live_diff_pause",
	"spec_compare_worktree_windows",
	"spec_repository_audit",
	"spec_compare_worktree_state",
	"spec_compare_user_state",
	"spec_compare_a3",
	"spec_views_a3",
	"spec_views_review_a3",
	"spec_live_build_a3",
	"spec_case_policy_a3",
	"spec_worker_profile_a3",
	"spec_live_reload_profile",
	"spec_live_transfer_settlement",
	"spec_backend_a3",
	"spec_git_intent",
	"spec_git_intent_tree",
	"spec_backend_review_a3",
	"spec_backend_contract",
	"spec_svn_external_scope",
	"spec_svn_admin_links",
	"spec_snapshot_boundaries_a3",
	"spec_source_control_a3",
	"spec_source_control_a3_followup",
	"spec_source_control_staged_intent",
	"spec_source_control_a3_v3",
	"spec_absent_rail",
	"spec_file_reads",
	"spec_jobs_reentrancy",
	"spec_audit_v0140",
	"spec_audit_v0141",
	"spec_audit_v0142",
}) do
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
