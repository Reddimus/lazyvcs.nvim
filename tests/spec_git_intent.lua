return function(ctx)
	local h = ctx.helpers
	local write = h.write_bytes
	local function await(start)
		local result, failure = h.await(start, "discard did not finish", 15000)
		return result, failure
	end
	local bytes = h.read_bytes
	return {
		h.case("test_core_git_discard_rechecks_intent_after_directory_lookup", function()
			local f = h.make_git_fixture()
			local rel, path = "staged.txt", f.root .. "/staged.txt"
			write(path, "")
			h.exec({ "git", "add", "--", rel }, f.root)
			write(path, "keep this work\n")
			local backends = require("lazyvcs.backends")
			local tracked, err, repo = h.await(function(cb)
				backends.is_versioned_async(path, cb)
			end, "missing staged addition", 15000)
			assert(tracked, err)
			local util = require("lazyvcs.util")
			local start, changed = util.system_start, false
			h.stub(util, "system_start", function(args, opts, cb)
				if not changed and vim.tbl_contains(args, "--absolute-git-dir") then
					return start(args, opts, function(...)
						-- Both entries have the empty blob ID. Only the second is intent-to-add.
						changed = true
						h.exec({ "git", "reset", "-q", "HEAD", "--", rel }, f.root)
						h.exec({ "git", "add", "-N", "--", rel }, f.root)
						cb(...)
					end)
				end
				return start(args, opts, cb)
			end)
			local restored, why = await(function(cb)
				backends.revert_file_async(path, cb, { confirmed_repo = repo, force_resolve = true })
			end)
			assert(changed and bytes(path) == "keep this work\n", "discard erased the worktree file")
			assert(not restored and why and why:find("Intent-to-add", 1, true), tostring(why))
		end),
		h.case("test_core_git_discard_refuses_hidden_intent_to_add", function()
			local git = require("lazyvcs.backends.git")
			for _, flags in ipairs({
				{},
				{ "--assume-unchanged" },
				{ "--skip-worktree" },
				{ "--assume-unchanged", "--skip-worktree" },
			}) do
				for _, async in ipairs({ false, true }) do
					local f = h.make_git_fixture()
					local rel = vim.fn.has("win32") == 1 and "literal-[x].txt" or "literal-[?]*.txt"
					local path = f.root .. "/" .. rel
					local expected = "private contents to retain\n"
					write(path, expected)
					h.exec({ "git", "add", "-N", "--", ":(literal)" .. rel }, f.root)
					for _, flag in ipairs(flags) do
						h.exec({ "git", "update-index", flag, "--", rel }, f.root)
					end
					local result, err
					if async then
						result, err = await(function(done)
							git.revert_file_async(path, done, { root = f.root })
						end)
					else
						result, err = git.revert_file(path)
					end
					assert(
						bytes(path) == expected,
						"discard erased hidden intent-to-add bytes ("
							.. table.concat(flags, ",")
							.. ", async="
							.. tostring(async)
							.. ")"
					)
					assert(not result and err and err:find("Intent-to-add", 1, true), tostring(err))
				end
			end
		end),
		h.case("test_core_git_intent_api_keeps_empty_and_hidden_ordinary_controls", function()
			local index = require("lazyvcs.backends.git_index")
			for _, head in ipairs({ false, true }) do
				for _, kind in ipairs({ "ita", "empty", "ordinary", "recreated" }) do
					if head or kind ~= "recreated" then
						for _, flag in ipairs({ false, "--assume-unchanged", "--skip-worktree" }) do
							local f = head and h.make_git_fixture() or { root = h.tempdir() }
							if not head then
								h.exec({ "git", "init" }, f.root)
							end
							local rel = vim.fn.has("win32") == 1 and "control-[x].txt" or "control-[?]*.txt"
							local path = f.root .. "/" .. rel
							local spec = ":(literal)" .. rel
							if head and (kind == "ordinary" or kind == "recreated") then
								write(path, "committed control\n")
								h.exec({ "git", "add", "--", spec }, f.root)
								h.exec({ "git", "commit", "-m", "control" }, f.root)
							end
							if kind == "recreated" then
								h.exec({ "git", "rm", "--cached", "--", spec }, f.root)
							end
							if kind == "ita" or kind == "recreated" then
								write(path, "valuable contents\n")
								h.exec({ "git", "add", "-N", "--", spec }, f.root)
							else
								write(path, kind == "empty" and "" or "indexed contents\n")
								h.exec({ "git", "add", "--", spec }, f.root)
								write(path, "working contents\n")
							end
							if flag then
								h.exec({ "git", "update-index", flag, "--", rel }, f.root)
							end
							local expected = kind == "ita" or kind == "recreated"
							local value, err = index.intent_to_add(f.root, rel)
							assert(value == expected, kind .. " " .. tostring(flag) .. ": " .. tostring(err))
							value, err = await(function(done)
								index.intent_to_add_async(f.root, rel, require("lazyvcs.util").system_start, done)
							end)
							assert(value == expected, kind .. " " .. tostring(flag) .. ": " .. tostring(err))
							if not flag and not expected then
								local result, why = require("lazyvcs.backends.git").revert_file(path)
								assert(result, why)
								assert(
									bytes(path) == (kind == "empty" and "" or "indexed contents\n"),
									"ordinary indexed control was misclassified: "
										.. kind
										.. " "
										.. tostring(head)
										.. " "
										.. vim.inspect(bytes(path))
								)
							end
						end
					end
				end
			end
		end),
		h.case("test_core_git_intent_api_rejects_incomplete_or_wrong_path_results", function()
			local index = require("lazyvcs.backends.git_index")
			local sha = string.rep("a", 40)
			local raw = ":000000 100644 " .. string.rep("0", 40) .. " " .. sha .. " A\0literal*.txt\0"
			assert(index.parse_intent(raw, "", "literal*.txt") == true)
			assert(index.parse_intent(raw, raw, "literal*.txt") == false)
			for _, bad in ipairs({ raw .. raw, raw:gsub("literal%*%.txt", "other.txt"), ":invalid\0literal*.txt\0" }) do
				local value, err = index.parse_intent(bad, "", "literal*.txt")
				assert(value == nil and err, "unsafe raw result accepted")
			end
			for _, result in ipairs({
				{ code = 0, stdout = raw, stdout_truncated = true },
				{ code = 0, stdout = raw, stderr_truncated = true },
				{ code = 128, stdout = "" },
				{ code = 0, signal = 9, stdout = "" },
				{ code = 0, stdout = string.rep("x", 4096) },
			}) do
				local value, err = await(function(done)
					index.intent_to_add_async(h.tempdir(), "literal*.txt", function(_, _, callback)
						callback(result)
						return {}
					end, done)
				end)
				assert(value == nil and err, "failed index inspection was allowed")
			end
			local reads, completed, held = 0, false, nil
			local owner = index.intent_to_add_async(h.tempdir(), "literal*.txt", function(_, _, callback)
				reads = reads + 1
				held = callback
				return { cancel = function() end }
			end, function()
				completed = true
			end)
			owner:kill()
			assert(held)({ code = 0, stdout = raw })
			assert(reads == 1 and not completed, "cancelled index check started a second command")
		end),
		h.case("test_core_git_intent_detects_recreated_committed_empty_file", function()
			local git = require("lazyvcs.backends.git")
			local index = require("lazyvcs.backends.git_index")
			local options = require("lazyvcs.process_options")
			local util = require("lazyvcs.util")
			local ops = require("lazyvcs.source_control.ops")
			local jobs = require("lazyvcs.source_control.jobs")
			local state_store = require("lazyvcs.state")
			local config = require("lazyvcs.config")
			local saved_config = vim.deepcopy(config.get())
			h.defer(function()
				config.setup(saved_config)
			end)
			config.setup({ source_control = { confirm_mutations = false } })
			h.stub(util, "notify", function() end)

			-- Verify raw_pathspecs leaves caller magic pathspecs untouched and does not leak to vim.system opts.
			local raw_opts, raw_args = options.command_options(
				{ "git", "diff", "--cached", "--", ":(literal)a*.txt", ":(exclude,literal)a*.txt/" },
				{ cwd = h.tempdir(), raw_pathspecs = true }
			)
			assert(raw_opts.raw_pathspecs == nil, "raw_pathspecs leaked into process options")
			assert(
				raw_args[#raw_args - 1] == ":(literal)a*.txt" and raw_args[#raw_args] == ":(exclude,literal)a*.txt/",
				"raw_pathspecs double-prefixed magic pathspecs: " .. vim.inspect(raw_args)
			)

			for _, flags in ipairs({
				{},
				{ "--assume-unchanged" },
				{ "--skip-worktree" },
				{ "--assume-unchanged", "--skip-worktree" },
			}) do
				local f = h.make_git_fixture()
				local rel = vim.fn.has("win32") == 1 and "__init__-[x].py" or "__init__-[?]*.py"
				local path = f.root .. "/" .. rel
				local spec = ":(literal)" .. rel
				write(path, "")
				h.exec({ "git", "add", "--", spec }, f.root)
				h.exec({ "git", "commit", "-m", "commit empty file" }, f.root)

				if #flags == 0 then
					-- An ordinary committed 0-byte file edited in the worktree is not ITA and remains revertible.
					write(path, "ordinary edit to committed empty file\n")
					local ordinary, ordinary_err = index.intent_to_add(f.root, rel)
					assert(ordinary == false, "ordinary committed empty file misclassified: " .. tostring(ordinary_err))
					ordinary, ordinary_err = await(function(done)
						index.intent_to_add_async(f.root, rel, util.system_start, done)
					end)
					assert(
						ordinary == false,
						"async ordinary committed empty file misclassified: " .. tostring(ordinary_err)
					)
					local ok, revert_err = git.revert_file(path)
					assert(ok, revert_err)
					assert(bytes(path) == "", "ordinary committed empty file did not restore to empty")
				end

				-- Remove from index, write valuable worktree bytes, and mark intent-to-add.
				local expected = "valuable unindexed bytes (" .. table.concat(flags, ",") .. ")\n"
				h.exec({ "git", "rm", "--cached", "--", spec }, f.root)
				write(path, expected)
				h.exec({ "git", "add", "-N", "--", spec }, f.root)
				for _, flag in ipairs(flags) do
					h.exec({ "git", "update-index", flag, "--", rel }, f.root)
				end

				local detected, detect_err = index.intent_to_add(f.root, rel)
				assert(detected == true, "sync intent_to_add missed recreated empty file: " .. tostring(detect_err))
				detected, detect_err = await(function(done)
					index.intent_to_add_async(f.root, rel, util.system_start, done)
				end)
				assert(detected == true, "async intent_to_add missed recreated empty file: " .. tostring(detect_err))

				local sync_res, sync_err = git.revert_file(path)
				assert(
					not sync_res and sync_err and sync_err:find("Intent-to-add", 1, true),
					"sync revert_file did not refuse recreated empty ITA: " .. tostring(sync_err)
				)
				assert(bytes(path) == expected, "sync revert_file wiped recreated empty ITA bytes")

				local async_res, async_err = await(function(done)
					git.revert_file_async(path, done, { root = f.root })
				end)
				assert(
					not async_res and async_err and async_err:find("Intent-to-add", 1, true),
					"async revert_file did not refuse recreated empty ITA: " .. tostring(async_err)
				)
				assert(bytes(path) == expected, "async revert_file wiped recreated empty ITA bytes")

				for _, target in ipairs({
					{ section = "changes", status = " M", kind = "discard_unstaged" },
					{ section = "staged", status = "M ", kind = "discard_staged" },
				}) do
					jobs.clear_history()
					state_store.clear_repo_job(f.root)
					local repo = {
						root = f.root,
						name = "fixture",
						vcs = "git",
						counts = { local_changes = 1, staged = 1 },
					}
					local node = {
						type = "file",
						path = path,
						extra = {
							repo_root = f.root,
							relpath = rel,
							section = target.section,
							status = target.status,
							index_status = target.status:sub(1, 1),
						},
					}
					ops.revert_file(
						{ path = f.root, lazyvcs_repo_cache = { [f.root] = repo }, lazyvcs_render = function() end },
						node
					)
					ctx.wait_for(function()
						for _, job in ipairs(jobs.history()) do
							if job.root == f.root and job.kind == target.kind then
								return true
							end
						end
					end, "sidebar tracked discard did not settle (" .. target.section .. ")", 15000)
					local job = state_store.get_repo_job(f.root)
					assert(
						job and job.error and job.error:find("intent-to-add", 1, true),
						"sidebar "
							.. target.section
							.. " discard did not refuse recreated empty ITA: "
							.. vim.inspect(job)
					)
					assert(bytes(path) == expected, "sidebar " .. target.section .. " discard wiped ITA bytes")
				end
			end
		end),
	}
end
