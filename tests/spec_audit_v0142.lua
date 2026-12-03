return function(ctx)
	local h, wait_for = ctx.helpers, ctx.wait_for

	local function eq(actual, expected, msg)
		assert(
			vim.deep_equal(actual, expected),
			string.format("%s: expected %s, got %s", msg or "mismatch", vim.inspect(expected), vim.inspect(actual))
		)
	end

	local function skip(reason)
		error({ lazyvcs_skip = reason }, 0)
	end

	local function git_status(root, counts, extra)
		return vim.tbl_extend("force", {
			root = root,
			name = "repo",
			vcs = "git",
			branch = "main",
			sections = {},
			counts = counts,
			sync = {},
			summary_loaded = true,
		}, extra or {})
	end

	return {
		{
			"test_core_canonical_entry_path_filesystem_root",
			function()
				if vim.fn.has("win32") == 1 then
					skip("POSIX root paths only")
				end
				local util = require("lazyvcs.util")
				eq(util.canonical_entry_path("/"), "/", "filesystem root")
				eq(util.canonical_entry_path("/tmp"), "/tmp", "entry below the filesystem root")
			end,
		},
		{
			"test_core_xml_decode_rejects_nul_and_unterminated_entities",
			function()
				local xml = require("lazyvcs.backends.xml")
				eq(xml.decode("a &#0; b"), "a &#0; b", "NUL character reference")
				eq(xml.decode("&amp &lt;"), "&amp <", "entity after an unterminated one")
				eq(xml.decode("plain"), "plain", "text without entities")
			end,
		},
		{
			"test_core_task_remove_releases_settled_handle",
			function()
				local Task = require("lazyvcs.backends.task")
				local stopped = {}
				local function handle(name)
					return {
						kill = function()
							stopped[#stopped + 1] = name
						end,
					}
				end
				local task = Task.new()
				local settled, running = handle("settled"), handle("running")
				task:add(settled)
				task:add(running)
				task:remove(settled)
				task:cancel()
				eq(stopped, { "running" }, "cancel stopped a handle that had already settled")
			end,
		},
		{
			"test_core_merge_summary_keeps_loaded_detail_counts",
			function()
				local model = require("lazyvcs.source_control.model")
				local root = h.tempdir()
				local sections = { { id = "changes", label = "Changes", items = {} } }
				local current = git_status(root, { local_changes = 3, staged = 1, conflicts = 0, remote = 0 }, {
					sections = sections,
					details_loaded = true,
					detail_incomplete = true,
				})
				-- A summary-only refresh copies the previous detail flags.
				local summary = git_status(root, { local_changes = 9, staged = 9, conflicts = 9, remote = 0 }, {
					sections = sections,
					details_loaded = true,
				})
				local merged = model.merge_summary(current, summary)
				eq(merged.counts.local_changes, 3, "summary replaced loaded detail counts")
				eq(merged.detail_incomplete, true, "summary dropped incomplete details")

				local fresh_sections = { { id = "changes", label = "Changes", items = { { relpath = "a" } } } }
				local fresh = git_status(root, { local_changes = 1, staged = 0, conflicts = 0, remote = 0 }, {
					sections = fresh_sections,
					details_loaded = true,
					details_fresh = true,
					detail_incomplete = false,
				})
				merged = model.merge_summary(current, fresh)
				eq(merged.sections, fresh_sections, "fresh details were not published")
				eq(merged.counts.local_changes, 1, "fresh detail counts were not published")
				eq(merged.detail_incomplete, false, "fresh complete details stayed incomplete")
				eq(merged.details_fresh, nil, "merge kept its private fresh-details flag")
			end,
		},
		{
			"test_svn_summary_with_details_replaces_loaded_rows",
			function()
				local f = h.make_svn_fixture()
				local model = require("lazyvcs.source_control.model")
				local repo = { root = f.root, name = "wc", vcs = "svn", order = 1 }
				local done, summary, err
				model.load_repo_summary_async(repo, { include_details = true }, function(args, opts, callback)
					return require("lazyvcs.util").system_start(
						args,
						{ cwd = repo.root, timeout = opts.timeout_ms },
						callback
					)
				end, function(value, load_err)
					summary, err, done = value, load_err, true
				end)
				wait_for(function()
					return done
				end, "SVN summary did not finish", 15000)
				summary = assert(summary, err)
				assert(summary.details_fresh, "SVN summary dropped its fresh-details marker")
				-- A detail load that finished first must not hide the summary's rows.
				local cached = git_status(f.root, { local_changes = 0, staged = 0, conflicts = 0, remote = 0 }, {
					vcs = "svn",
					sections = {},
					details_loaded = true,
				})
				local merged = model.merge_summary(cached, summary)
				eq(merged.counts.local_changes, 1, "summary rows lost to earlier details")
				eq(merged.details_fresh, nil, "cache kept the fresh-details marker")
			end,
		},
		{
			"test_core_git_revision_log_treats_dash_revision_as_revision",
			function()
				local f = h.make_git_fixture()
				local git = require("lazyvcs.backends.git")
				local target = h.tempdir() .. "/written.txt"
				local revision = "--output=" .. target
				local rows = git.revision_log(f.file, revision)
				assert(not rows, "dash-prefixed revision produced a log")
				assert(not vim.uv.fs_stat(target), "dash-prefixed revision was parsed as an option")

				local done, async_rows
				git.revision_log_async(f.file, revision, function(value)
					async_rows, done = value, true
				end)
				wait_for(function()
					return done
				end, "async revision log did not finish", 10000)
				assert(not async_rows, "dash-prefixed revision produced an async log")
				assert(not vim.uv.fs_stat(target), "async dash-prefixed revision was parsed as an option")
			end,
		},
		{
			"test_core_compare_git_group_execute_bit_matches_git",
			function()
				if vim.fn.has("win32") == 1 then
					skip("POSIX file modes only")
				end
				local f = h.make_git_fixture()
				h.exec({ "git", "checkout", "--", "sample.txt" }, f.root)
				h.exec({ "git", "rm", "--cached", "--quiet", "--", "sample.txt" }, f.root)
				-- Git records only the owner execute bit; 0654 is still mode 100644.
				assert(vim.uv.fs_chmod(f.file, tonumber("654", 8)))
				local done, items, err
				require("lazyvcs.backends.compare_git").list(
					{ root = f.root, vcs = "git", revision = "HEAD" },
					true,
					function(value, failure)
						items, err, done = value, failure, true
					end
				)
				wait_for(function()
					return done
				end, "comparison discovery did not finish", 15000)
				items = assert(items, err)
				eq(#items, 0, "group execute bit reported a mode change")
			end,
		},
		{
			"test_core_compare_git_ignores_execute_bits_without_filemode",
			function()
				if vim.fn.has("win32") == 1 then
					skip("POSIX file modes only")
				end
				local f = h.make_git_fixture()
				h.exec({ "git", "checkout", "--", "sample.txt" }, f.root)
				h.exec({ "git", "update-index", "--chmod=+x", "sample.txt" }, f.root)
				h.exec({ "git", "commit", "--quiet", "-m", "executable" }, f.root)
				h.exec({ "git", "rm", "--cached", "--quiet", "--", "sample.txt" }, f.root)
				assert(vim.uv.fs_chmod(f.file, tonumber("644", 8)))
				local function count()
					local done, items, err
					require("lazyvcs.backends.compare_git").list(
						{ root = f.root, vcs = "git", revision = "HEAD" },
						true,
						function(value, failure)
							items, err, done = value, failure, true
						end
					)
					wait_for(function()
						return done
					end, "comparison discovery did not finish", 15000)
					return #assert(items, err)
				end
				h.exec({ "git", "config", "core.filemode", "true" }, f.root)
				eq(count(), 1, "execute bit change was hidden while core.filemode is true")
				h.exec({ "git", "config", "core.filemode", "false" }, f.root)
				eq(count(), 0, "execute bit change was reported while core.filemode is false")
			end,
		},
		{
			"test_core_entry_classify_ignores_enoent_in_path_names",
			function()
				if vim.fn.has("win32") == 1 or (vim.uv.getuid and vim.uv.getuid() == 0) then
					skip("needs POSIX permissions as a regular user")
				end
				local parent = h.tempdir() .. "/ENOENT"
				assert(vim.uv.fs_mkdir(parent, tonumber("755", 8)))
				h.write_file(parent .. "/file.txt", "x\n")
				assert(vim.uv.fs_chmod(parent, 0))
				local done, kind, err
				local ok, failure = pcall(function()
					require("lazyvcs.backends.entry").classify_async(parent .. "/file.txt", function(value, why)
						kind, err, done = value, why, true
					end)
					wait_for(function()
						return done
					end, "entry classification did not finish", 10000)
				end)
				vim.uv.fs_chmod(parent, tonumber("755", 8))
				assert(ok, failure)
				assert(kind ~= "missing", "permission error was reported as a missing entry")
				assert(err and tostring(err):match("^EACCES"), "expected EACCES, got " .. tostring(err))
			end,
		},
	}
end
