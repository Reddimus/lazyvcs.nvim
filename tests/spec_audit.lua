local h = require("helpers")
return function(ctx)
	local function wait_for(predicate, message, timeout)
		return ctx.wait_for(predicate, message, timeout or 15000)
	end
	local function provider(vcs)
		return require("lazyvcs.backends.comparison").provider(vcs)
	end
	-- Resolves `base` for the repository and lists its changes. Returns the items, the
	-- error, and the snapshot.
	local function list(vcs, root, base)
		local p, snapshot = provider(vcs), nil
		local items, err = h.await(function(done)
			p.resolve({ root = root, vcs = vcs }, base, function(value, failure)
				snapshot = value
				if not value then
					return done(nil, failure)
				end
				p.list(value, true, done)
			end)
		end)
		return items, err, snapshot
	end
	local function preview(vcs, snapshot, item)
		return h.await(function(done)
			provider(vcs).preview(snapshot, item, done)
		end)
	end
	local function blame(vcs, path, opts)
		local backend = require("lazyvcs.backends." .. vcs)
		local lines, err = h.await(function(done)
			backend.blame_lines_async(path, done, opts)
		end)
		return backend.parse_blame_entries(lines), err
	end
	return {
		h.case("test_comparison_retry_recovers_repository_resolution", function()
			local fixture = h.make_git_fixture()
			local gitdir, hidden = fixture.root .. "/.git", fixture.root .. "/saved-git"
			assert(vim.uv.fs_rename(gitdir, hidden))
			require("lazyvcs.backends").invalidate()
			local compare = require("lazyvcs.compare")
			local s = assert(compare.open({ editable = false, path = fixture.file, base = "HEAD" }))
			wait_for(function()
				return s.message == "Comparison unavailable"
			end)
			assert(not h.buf_text(s.right):find("b:", 1, true))
			assert(vim.uv.fs_rename(hidden, gitdir))
			compare.refresh(s)
			wait_for(function()
				return s.snapshot ~= nil or (s.message == "Comparison unavailable" and s.job == nil)
			end)
			assert(s.snapshot and #s.items == 1, s.message)
			compare.close(s)
		end),
		h.case("test_git_conflict_comparison_missing_index_stages", function()
			local fixture = h.make_git_fixture()
			local util, git = require("lazyvcs.util"), require("lazyvcs.backends.git")
			local oid = util.trim(h.exec({ "git", "rev-parse", "HEAD:sample.txt" }, fixture.root))
			for _, stages in ipairs({ { 2, 3 }, { 1, 2 }, { 1, 3 } }) do
				local records, present = { "0 " .. string.rep("0", #oid) .. "\tsample.txt" }, {}
				for _, stage in ipairs(stages) do
					present[stage] = true
					records[#records + 1] = "100644 " .. oid .. " " .. stage .. "\tsample.txt"
				end
				local result = vim.system({ "git", "update-index", "--index-info" }, {
					cwd = fixture.root,
					stdin = table.concat(records, "\n") .. "\n",
					text = true,
				}):wait()
				assert(result.code == 0, result.stderr)
				local loaded, failure = h.await(function(done)
					local target =
						{ root = fixture.root .. "/.", path = fixture.file, relpath = "sample.txt", section = "merge" }
					git.load_diff_target_async(target, done)
				end)
				assert(loaded, failure)
				assert(loaded.base_identity.root == fixture.root, "conflict base kept an alias of the Git root")
				for stage, key in ipairs({ "base", "ours", "theirs" }) do
					local side = loaded[key]
					assert(
						#(side.bytes and util.split_lines(side.bytes) or side.lines) == (present[stage] and 3 or 0),
						key
					)
				end
				loaded, failure = h.await(function(done)
					git.load_base_async(fixture.file, done)
				end)
				assert(loaded == nil and failure == nil, failure or "unmerged index was used for automatic signs")
			end
		end),
		h.case("test_source_control_buffer_workers_reserve_capacity_and_cancel_scope", function()
			local jobs = require("lazyvcs.source_control.jobs")
			for _, vcs in ipairs({ "git", "svn" }) do
				local repo = { root = vim.fn.getcwd(), vcs = vcs }
				local pending, started = {}, {}
				local function start(args, _, callback)
					local name = args[1]
					started[name], pending[name] = true, callback
					return {
						kill = function()
							callback(nil, "Cancelled", { code = 130, cancelled = true })
						end,
					}
				end
				for i = 1, vcs == "git" and 4 or 1 do
					jobs.command(repo, "hydration", { "background" .. i }, { start = start })
				end
				local reserved = vcs == "git" and 2 or 1
				local last = "buffer" .. (reserved + 1)
				for i = 1, reserved + 1 do
					jobs.command(repo, "buffer", { "buffer" .. i }, { start = start })
				end
				assert(started.buffer1 and not started[last])
				require("lazyvcs.source_control.ops").cancel(nil, { all_owners = true })
				assert(not started[last], "sidebar cancellation consumed editor work")
				pending.buffer1({ code = 0, stdout = "", stderr = "" })
				assert(started[last], "reserved worker was not released")
				for i = 2, reserved + 1 do
					pending["buffer" .. i]({ code = 0, stdout = "", stderr = "" })
				end
			end
		end),
		h.case("test_svn_comparison_skips_vanished_untracked_file", function()
			local fixture = h.make_svn_fixture()
			local path = fixture.root .. "/vanishes.txt"
			h.write_file(path, "temporary\n")
			local url = require("lazyvcs.util").trim(
				h.exec({ "svn", "info", "--show-item", "url", fixture.root }, fixture.root)
			)
			local original, vanished = vim.uv.fs_lstat, false
			h.stub(vim.uv, "fs_lstat", function(target, callback)
				if vim.fs.normalize(target) == vim.fs.normalize(path) then
					vim.fn.delete(path)
					vanished = true
				end
				return original(target, callback)
			end)
			local items, failure = h.await(function(done)
				local snapshot = { root = fixture.root, vcs = "svn", url = url, revision = "1", base = url .. "@1" }
				provider("svn").list(snapshot, true, done)
			end)
			assert(vanished and items, failure or "vanished path was not exercised")
			for _, item in ipairs(items) do
				assert(item.relpath ~= "vanishes.txt")
			end
		end),
		h.case("test_git_comparison_remote_default_suggestion", function()
			local fixture = h.make_git_fixture()
			h.exec({ "git", "update-ref", "refs/remotes/origin/trunk", "HEAD" }, fixture.root)
			h.exec({ "git", "symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/trunk" }, fixture.root)
			local context, failure = h.await(function(done)
				provider("git").context({ root = fixture.root, vcs = "git" }, done)
			end)
			assert(context and context.suggestion == "origin/trunk", failure or vim.inspect(context))
		end),
		h.case("test_git_comparison_recreated_rename_source_is_net_addition", function()
			local fixture = h.make_git_fixture()
			h.exec({ "git", "restore", "--", "sample.txt" }, fixture.root)
			h.exec({ "git", "mv", "sample.txt", "renamed.txt" }, fixture.root)
			h.write_file(fixture.file, "one\ntwo\nthree\n")
			local items, failure = list("git", fixture.root, "HEAD")
			assert(
				items
					and #items == 1
					and items[1].status == "A"
					and items[1].relpath == "renamed.txt"
					and not items[1].old_path,
				failure or vim.inspect(items)
			)
		end),
		h.case("test_comparison_special_buffer_uses_cwd_and_refresh_recovers_context", function()
			local fixture = h.make_git_fixture()
			local cwd = vim.fn.getcwd()
			local buf = vim.api.nvim_create_buf(false, true)
			vim.api.nvim_buf_set_name(buf, "lazyvcs://audit-special")
			vim.api.nvim_set_current_buf(buf)
			vim.cmd.cd(vim.fn.fnameescape(fixture.root))
			local compare = require("lazyvcs.compare")
			local session = assert(compare.open({ editable = false, base = "HEAD" }))
			h.defer(function()
				compare.close(session)
				vim.cmd.cd(vim.fn.fnameescape(cwd))
			end)
			wait_for(function()
				return session.snapshot ~= nil
			end)
			assert(session.root == fixture.root)
			session.context, session.snapshot, session.explicit_base = nil, nil, true
			compare.refresh(session)
			wait_for(function()
				return session.snapshot ~= nil
			end)
		end),
		h.case("test_alignment_hunk_lookup_skips_offscreen_prefix", function()
			local reads, hunks = 0, {}
			for index = 1, 10000 do
				local values =
					{ base_start = index * 10, base_count = 1, current_start = index * 10, current_count = 1 }
				hunks[index] = setmetatable({}, {
					__index = function(_, key)
						reads = reads + 1
						return values[key]
					end,
				})
			end
			local align = require("lazyvcs.align")
			local units = align.pair_units(hunks, 100000, 100000, 100000, 100000, 99921, 99921)
			assert(#units == 80 and reads < 600, "viewport lookup inspected " .. reads .. " hunk fields")
			reads = 0
			units = align.pair_units(hunks, 100000, 100000, 80, 100000, 1, 99921)
			assert(#units == 160 and reads < 1200, "separated viewports inspected " .. reads .. " hunk fields")
		end),
		h.case("test_git_comparison_rename_metadata_and_binary_preview", function()
			local fixture = h.make_git_fixture()
			h.exec({ "git", "restore", "--", "sample.txt" }, fixture.root)
			local name = vim.fn.has("win32") == 1 and "a@b [literal].txt" or "a@b [literal]\r\n.txt"
			h.exec({ "git", "mv", "sample.txt", name }, fixture.root)
			local items, failure, snapshot = list("git", fixture.root, "HEAD")
			assert(
				items and #items == 1 and items[1].status == "R" and items[1].relpath == name,
				failure or vim.inspect(items)
			)
			local shown, err = preview("git", snapshot, items[1])
			assert(shown and shown.details and vim.deep_equal(shown.left, shown.right), err or vim.inspect(shown))
			vim.fn.writefile({ "binary\ncontent" }, fixture.root .. "/binary.dat", "b")
			shown, err = preview("git", snapshot, { relpath = "binary.dat", untracked = true, status = "?" })
			assert(not shown and err:match("Binary"), tostring(err))
		end),
		h.case("test_svn_comparison_filters_nested_ignores_and_shows_properties", function()
			local fixture = h.make_svn_fixture()
			vim.fn.mkdir(fixture.root .. "/new-dir")
			for _, name in ipairs({ "keep.txt", "ignored.o", "ignored.trash", "two words" }) do
				h.write_file(fixture.root .. "/new-dir/" .. name, "content\n")
			end
			h.exec({ "svn", "propset", "svn:global-ignores", "*.trash\ntwo words", fixture.root }, fixture.root)
			h.exec({ "svn", "propset", "custom", "value", fixture.file }, fixture.root)
			local context, context_err = h.await(function(done)
				provider("svn").context({ root = fixture.root, vcs = "svn" }, done)
			end, "SVN comparison timed out")
			assert(context, context_err)
			local items, failure, snapshot = list("svn", fixture.root, context.suggestion)
			assert(items, failure)
			local found = {}
			for _, item in ipairs(items) do
				found[item.relpath] = item
			end
			assert(
				found["new-dir/keep.txt"]
					and not found["new-dir/ignored.o"]
					and not found["new-dir/ignored.trash"]
					and not found["new-dir/two words"],
				vim.inspect(items)
			)
			local shown, err = preview("svn", snapshot, assert(found["sample.txt"]))
			assert(
				shown and shown.properties and table.concat(shown.properties, "\n"):match("custom"),
				err or vim.inspect(shown)
			)
		end),
		h.case("test_git_blame_unborn_index_is_uncommitted", function()
			local fixture = h.make_git_fixture()
			h.exec({ "git", "checkout", "--orphan", "unborn" }, fixture.root)
			local entries, failure = blame("git", fixture.file, { contents = "unsaved\nline\n" })
			assert(
				not failure and #entries == 2 and entries[1].uncommitted and entries[2].uncommitted,
				failure or vim.inspect(entries)
			)
		end),
		h.case("test_git_staged_refresh_preserves_head_to_index", function()
			local fixture = h.make_git_fixture()
			h.exec({ "git", "add", "sample.txt" }, fixture.root)
			require("lazyvcs").setup({ signs = { enabled = false }, blame = { persist = false } })
			local loaded, err = h.await(function(done)
				require("lazyvcs.backends").load_diff_target_async({
					vcs = "git",
					root = fixture.root,
					path = fixture.file,
					relpath = "sample.txt",
					section = "staged",
					status = "M",
				}, done)
			end)
			assert(loaded, err)
			local actions = require("lazyvcs.actions")
			actions.open_target(loaded)
			local session = require("lazyvcs.state").current()
			assert(session and session.base_lines[2] == "two")
			actions.refresh_current()
			wait_for(function()
				return session.refresh_job == nil
			end)
			assert(session.base_lines[2] == "two" and #session.hunks == 1)
			actions.close()
		end),
		h.case("test_backend_probe_callback_failure_preserves_subscribers", function()
			local fixture = h.make_git_fixture()
			local backends = require("lazyvcs.backends")
			backends.invalidate()
			local called, reported = 0, 0
			h.stub(vim, "notify", function(message)
				if message:find("Repository resolution callback failed", 1, true) then
					reported = reported + 1
				end
			end)
			for _ = 1, 3 do
				backends.resolve_async(fixture.file, function()
					called = called + 1
					error("subscriber failure")
				end)
			end
			wait_for(function()
				return called == 3 and reported == 3
			end)
		end),
		h.case("test_backend_probe_shared_cancellation_preserves_other_subscriber", function()
			local fixture = h.make_git_fixture()
			local backends = require("lazyvcs.backends")
			backends.invalidate()
			local cancelled_calls = 0
			local resolved = h.await(function(done)
				local first = backends.resolve_async(fixture.file, function()
					cancelled_calls = cancelled_calls + 1
				end)
				backends.resolve_async(fixture.file, done)
				first:kill()
			end)
			assert(resolved and resolved.name == "git")
			assert(cancelled_calls == 0, "cancelled subscriber ran")
		end),
		h.case("test_git_signs_delegate_without_loading_base", function()
			local fixture = h.make_git_fixture()
			h.stub(package.loaded, "gitsigns", {
				get_hunks = function()
					return {}
				end,
			})
			h.stub(require("lazyvcs.backends"), "load_base_async", function()
				error("delegated signs loaded content")
			end)
			require("lazyvcs").setup({ use_gitsigns = true, blame = { persist = false } })
			vim.cmd.edit(vim.fn.fnameescape(fixture.file))
			h.await(function(callback)
				require("lazyvcs.signs").refresh(0, true, callback)
			end)
		end),
		h.case("test_git_comparison_saved_net_changes_and_readonly_ui", function()
			local fixture = h.make_git_fixture()
			h.write_file(fixture.root .. "/new.txt", "new file\n")
			vim.cmd.edit(vim.fn.fnameescape(fixture.file))
			local origin = vim.api.nvim_get_current_win()
			local compare = require("lazyvcs.compare")
			local session = assert(compare.open({ editable = false, path = fixture.root, base = "HEAD" }))
			wait_for(function()
				return session.snapshot ~= nil or session.message == "Comparison unavailable"
			end)
			assert(session.snapshot, session.message)
			assert(#session.items == 2, vim.inspect(session.items))
			wait_for(function()
				return session.preview_job == nil
			end)
			assert(not vim.bo[session.left].modifiable and not vim.bo[session.right].modifiable)
			assert(
				vim.wo[session.leftwin].diff and vim.wo[session.rightwin].diff,
				"both panes must remain in diff mode"
			)
			assert(vim.api.nvim_buf_get_lines(session.right, 0, -1, false)[1] == "new file")
			vim.api.nvim_feedkeys("o", "x", false)
			assert(vim.api.nvim_get_current_win() == origin and vim.bo.buflisted, "Edit must open a listed buffer")
			compare.close(session)
			assert(vim.api.nvim_get_current_win() == origin)
		end),
		h.case("test_git_comparison_deduplicates_index_delete_recreated_path", function()
			local fixture = h.make_git_fixture()
			h.exec({ "git", "restore", "--", "sample.txt" }, fixture.root)
			h.exec({ "git", "rm", "--cached", "sample.txt" }, fixture.root)
			local items, err = list("git", fixture.root, "HEAD")
			assert(items and #items == 0, err or vim.inspect(items))
		end),
		h.case("test_svn_comparison_explicit_branch_and_untracked", function()
			local fixture = h.make_svn_switch_fixture()
			h.write_file(fixture.root .. "/new.txt", "new\n")
			local items, err, snapshot = list("svn", fixture.root, fixture.release_url .. "@1")
			assert(items and #items >= 2, err or vim.inspect(items))
			local sample
			for _, item in ipairs(items) do
				sample = item.relpath == "sample.txt" and item or sample
			end
			local shown, failure = preview("svn", snapshot, assert(sample, vim.inspect(items)))
			assert(shown and shown.left[1] == "release" and shown.right[1] == "trunk", failure or vim.inspect(shown))
		end),
		h.case("test_svn_blame_maps_saved_and_unsaved_lines", function()
			local fixture = h.make_svn_fixture()
			local entries, err = blame("svn", fixture.file, { contents = "inserted\none\nchanged\nthree\n" })
			assert(not err, err)
			assert(#entries == 4 and entries[1].uncommitted and entries[3].uncommitted)
			assert(entries[2].revision == "1" and entries[4].revision == "1")
		end),
		h.case("test_alignment_large_file_only_allocates_viewport", function()
			local units = require("lazyvcs.align").pair_units({}, 200000, 200000, 200000, 200000, 199921, 199921)
			assert(#units == 80 and units[1].base[1] == 199921)
		end),
		h.case("test_svn_literal_at_filename", function()
			local fixture = h.make_svn_fixture()
			local path = fixture.root .. "/a@b.txt"
			h.write_file(path, "literal\n")
			h.exec({ "svn", "add", path .. "@" }, fixture.root)
			h.exec({ "svn", "commit", "-m", "literal", path .. "@" }, fixture.root)
			local result, err = h.await(function(done)
				require("lazyvcs.backends.svn").load_async(path, done)
			end)
			assert(result and result.base_bytes == "literal\n", err)
		end),
		h.case("test_command_lines_reject_truncated_success", function()
			local lines, err = h.await(function(done)
				require("lazyvcs.util").system_lines_start(h.nvim("-l", "-"), {
					stdin = 'io.stdout:write(string.rep("line\\n", 1000))',
					output_limit_bytes = 512,
				}, done)
			end)
			assert(lines == nil and err and err:match("truncated"), "partial contents must be rejected")
		end),
		h.case("test_git_blame_sha256_headers", function()
			local oid = string.rep("a", 64)
			local entries = require("lazyvcs.backends.git").parse_blame_entries({
				oid .. " 1 1 1",
				"author Someone",
				"author-time 0",
				"\tcontent",
			})
			assert(#entries == 1 and entries[1].full_revision == oid)
		end),
		h.case("test_svn_blame_ignored_file_is_ineligible", function()
			local fixture = h.make_svn_fixture()
			local path = fixture.root .. "/ignored.txt"
			h.write_file(path, "ignored\n")
			h.exec({ "svn", "propset", "svn:ignore", "ignored.txt", fixture.root }, fixture.root)
			local lines, err = h.await(function(callback)
				require("lazyvcs.backends.svn").blame_lines_async(path, callback)
			end)
			assert(lines == nil and err == nil, "ignored files should have no blame and no error: " .. tostring(err))
		end),
	}
end
