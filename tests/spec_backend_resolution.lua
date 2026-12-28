return function(ctx)
	local h, backends = ctx.helpers, require("lazyvcs.backends")
	local function await(start)
		local value, root, err = h.await(start, "resolution did not complete", 15000)
		return value, root, err
	end
	local function nested(defer_init)
		local f = h.make_git_fixture()
		vim.fn.mkdir(f.root .. "/inner", "p")
		local path = f.root .. "/inner/file.txt"
		h.write_file(path, "outer base")
		h.exec({ "git", "add", "." }, f.root)
		h.exec({ "git", "commit", "-m", "outer base" }, f.root)
		backends.invalidate()
		assert(select(
			2,
			await(function(cb)
				backends.resolve_async(path, cb)
			end)
		) == f.root)
		local function init()
			h.exec({ "git", "init" }, f.root .. "/inner")
			h.write_file(path, "inner base")
			h.exec({ "git", "add", "." }, f.root .. "/inner")
		end
		if not defer_init then
			init()
		end
		return f, path, init
	end
	return {
		h.case("test_core_resolution_retries_a_missing_executable_on_refresh_and_expiry", function()
			local f = h.make_git_fixture()
			local executable, now = vim.fn.executable, vim.uv.now()
			local missing, checks = true, 0
			h.defer(backends.invalidate)
			h.stub(vim.uv, "now", function()
				return now
			end)
			h.stub(vim.fn, "executable", function(name)
				if name == "git" then
					checks = checks + 1
					return missing and 0 or executable(name)
				end
				return executable(name)
			end)
			for _, force in ipairs({ false, true }) do
				backends.invalidate()
				missing, checks = true, 0
				assert(not backends.resolve(h.tempdir()))
				now = now + 4900
				missing = false
				assert(not await(function(cb)
					backends.resolve_async(f.file, cb)
				end) and checks == 1, "repeated a missing Git lookup")
				if not force then
					now = now + 100
					assert(not select(3, backends.resolve_cached(f.file)), "directory extended the executable miss")
				end
				local backend, root, err = backends.resolve(f.file, { force_resolve = force })
				assert(backend and root == f.root, err)
			end
		end),
		h.case("test_core_resolution_releases_git_when_an_admin_check_stalls", function()
			local root = h.tempdir()
			backends.invalidate()
			h.defer(backends.invalidate)
			h.stub(require("lazyvcs.backends.git"), "probe_async", function(_, cb)
				cb({ root = root })
			end)
			local stat, held = vim.uv.fs_stat, nil
			h.stub(vim.uv, "fs_stat", function(path, cb)
				if cb and path == root .. "/.svn" then
					held = cb
					return
				end
				return stat(path, cb)
			end)
			local refusal, joined
			local backend, dir = h.await(function(cb)
				backends.resolve_async(root, cb, { timeout_ms = 250 })
				backends.is_versioned_async(root, function(_, err)
					refusal = err
				end, { timeout_ms = 250 })
				backends.resolve_async(root, function(owner, location, err)
					joined = { owner, location, err }
				end, { require_complete = true, timeout_ms = 0 })
			end, "stalled SVN check held the Git result", 3000)
			ctx.wait_for(function()
				return refusal ~= nil
			end, "bounded write did not time out", 3000)
			assert(held and backend and backend.name == "git" and dir == root)
			assert(
				refusal and refusal:find("SVN root discovery timed out", 1, true),
				"discard accepted a partial lookup"
			)
			assert(not backends.resolve_cached(root), "incomplete lookup cached a potentially outer repository")
			assert(backends.resolve_cached(root, { display_only = true }) == backend, "lost the display result")
			assert(not joined, "unlimited writer inherited a shorter deadline")
			held("ENOENT")
			ctx.wait_for(function()
				return joined ~= nil
			end, "unlimited writer did not resume", 3000)
			assert(joined[1] == backend and joined[2] == root, joined[3])
			local reader = backends.resolve_async(root, nil, { revalidate = true, timeout_ms = 0 })
			h.defer(function()
				reader:kill()
			end)
			local bounded, location = h.await(function(cb)
				backends.resolve_async(root, cb, { revalidate = true, timeout_ms = 100 })
			end, "joining an unlimited read lost the reader's deadline", 3000)
			assert(bounded == backend and location == root, "bounded reader lost the completed Git result")
			local _, err = h.await(function(cb)
				backends.is_versioned_async(root, cb, { timeout_ms = 100 })
			end, "joining an unlimited read lost the writer's deadline", 3000)
			assert(err and err:find("timed out") and reader:is_active(), "timeout affected the shared lookup")
			reader:kill()

			-- When the last listener times out before either backend finds a root,
			-- the timeout must not be cached as a five-second negative absence.
			local cold = h.tempdir()
			local stalled = true
			h.stub(require("lazyvcs.backends.git"), "probe_async", function(path, cb)
				if path == cold and stalled then
					return require("lazyvcs.backends.task").new(cb)
				end
				cb({ root = path })
			end)
			local missed, _, miss_err = h.await(function(cb)
				backends.resolve_async(cold, cb, { timeout_ms = 50 })
			end, "cold timeout did not fire", 3000)
			assert(not missed and miss_err and miss_err:find("timed out"), tostring(miss_err))
			stalled = false
			local found, found_root, found_err = h.await(function(cb)
				backends.resolve_async(cold, cb, { timeout_ms = 3000 })
			end, "subsequent lookup did not finish", 3000)
			assert(found and found_root == cold, "timeout cached absence: " .. tostring(found_err))

			-- A stalled directory on PATH must not block async executable retries or bypass deadlines.
			local sep = vim.fn.has("win32") == 1 and ";" or ":"
			local stall_bin = h.tempdir() .. "/stalled-bin"
			vim.fn.mkdir(stall_bin, "p")
			local prev_path = h.stub(vim.env, "PATH", stall_bin .. sep .. (vim.env.PATH or ""))
			local path_held
			h.stub(vim.uv, "fs_stat", function(p, cb)
				if cb and p:sub(1, #stall_bin) == stall_bin and p:find("git", #stall_bin + 1, true) then
					path_held = cb
					return {}
				end
				return stat(p, cb)
			end)
			backends.invalidate()
			local p_owner, _, p_err = h.await(function(cb)
				backends.resolve_async(cold, cb, { timeout_ms = 50 })
			end, "stalled PATH lookup froze Neovim", 3000)
			assert(path_held and not p_owner and p_err and p_err:find("timed out"), tostring(p_err))
			vim.uv.fs_stat = stat
			vim.env.PATH = prev_path
			local p_ok, p_root, p_ok_err = h.await(function(cb)
				backends.resolve_async(cold, cb, { timeout_ms = 3000 })
			end, "recovery after stalled PATH lookup failed", 3000)
			assert(p_ok and p_root == cold, tostring(p_ok_err))

			-- Relative PATH entries must resolve against the lookup's cwd and never leak across :lcd.
			local exec_mod = require("lazyvcs.backends.executable")
			local rel_base = h.tempdir()
			local dir_a, dir_b = rel_base .. "/a", rel_base .. "/b"
			vim.fn.mkdir(dir_a .. "/tools", "p")
			vim.fn.mkdir(dir_b, "p")
			local tool_path = dir_a .. "/tools/" .. (vim.fn.has("win32") == 1 and "myreltool.cmd" or "myreltool")
			h.write_file(tool_path, vim.fn.has("win32") == 1 and "@echo off\r\n" or "#!/bin/sh\n")
			if vim.fn.has("win32") == 0 then
				assert(vim.uv.fs_chmod(tool_path, 493))
			end
			local prev_cwd = assert(vim.uv.cwd())
			local rel_path_saved = h.stub(vim.env, "PATH", "tools")
			local rel_pathext_saved
			if vim.fn.has("win32") == 1 then
				rel_pathext_saved = h.stub(vim.env, "PATHEXT", ".CMD;.EXE")
			end
			h.defer(function()
				pcall(vim.fn.chdir, prev_cwd)
			end)
			exec_mod.invalidate()
			vim.fn.chdir(dir_a)
			local rel_task = require("lazyvcs.backends.task").new()
			local found_a
			exec_mod.check_async(rel_task, "myreltool", function(present)
				found_a = present
			end)
			vim.fn.chdir(dir_b)
			ctx.wait_for(function()
				return found_a ~= nil
			end, "relative PATH lookup did not finish", 3000)
			assert(found_a == true, "relative PATH lookup followed :lcd to another directory")
			assert(exec_mod.cached("myreltool") == nil, "relative PATH cache leaked across cwd")
			local found_b
			exec_mod.check_async(rel_task, "myreltool", function(present)
				found_b = present
			end)
			ctx.wait_for(function()
				return found_b ~= nil
			end, "second relative PATH lookup did not finish", 3000)
			assert(found_b == false, "relative PATH lookup reused previous cwd")
			vim.fn.chdir(prev_cwd)
			vim.env.PATH = rel_path_saved
			if vim.fn.has("win32") == 1 then
				vim.env.PATHEXT = rel_pathext_saved
			end
			exec_mod.invalidate()
		end),
		h.case("test_core_missing_tool_retry_does_not_renew_the_parent_git_index", function()
			local f, path, init = nested(true)
			local executable, now = vim.fn.executable, vim.uv.now
			h.defer(backends.invalidate)
			h.stub(vim.fn, "executable", function(name)
				return name == "svn" and 0 or executable(name)
			end)
			backends.invalidate()
			assert(select(2, backends.resolve(path)) == f.root)
			init()
			h.stub(vim.uv, "now", function()
				return now() + 5000
			end)
			h.stub(require("lazyvcs.backends.git"), "probe", function()
				error("retrying SVN repeated a blocking Git probe")
			end)
			assert(backends.resolve(path))
			local base = assert(await(function(cb)
				backends.load_base_async(path, cb)
			end))
			assert(
				base.root == f.root .. "/inner" and vim.trim(base.base_bytes) == "inner base",
				"read the parent index"
			)
		end),
		h.case("test_core_git_refresh_uses_nested_index_at_shared_root", function()
			local f, path = nested()
			h.defer(backends.invalidate)
			local inner = f.root .. "/inner"
			local function sidebar()
				local target = { vcs = "git", root = f.root, relpath = "inner/file.txt", section = "changes" }
				local diff = assert(await(function(cb)
					backends.load_diff_target_async(target, cb)
				end))
				assert(vim.trim(diff.left.bytes) == "outer base", "sidebar switched to the nested index")
			end
			sidebar()
			h.exec({ "git", "config", "core.worktree", f.root }, inner)
			-- Git 2.34's add skips paths below a nested .git directory.
			h.git(f.root, "--git-dir=" .. inner .. "/.git", "--work-tree=.", "update-index", "--add", "inner/file.txt")
			local base = assert(await(function(cb)
				backends.load_base_async(path, cb, { force_resolve = true })
			end))
			assert(base.root == f.root and vim.trim(base.base_bytes) == "inner base", "refreshed from the outer index")
			sidebar()
		end),
		h.case("test_live_diff_stages_the_displayed_index_in_a_shared_worktree", function()
			h.setup({ source_control = { confirm_mutations = false } })
			local f, path = nested()
			h.defer(backends.invalidate)
			local inner = f.root .. "/inner"
			h.git(inner, "config", "core.worktree", f.root)
			-- Same root, path and blob. Only the selected Git directory distinguishes the indexes.
			h.write_file(path, "outer base")
			h.git(f.root, "--git-dir=" .. inner .. "/.git", "--work-tree=.", "update-index", "--add", "inner/file.txt")
			h.write_file(path, "edited")
			local target = { vcs = "git", root = f.root, relpath = "inner/file.txt", section = "changes" }
			local diff = assert(await(function(cb)
				backends.load_diff_target_async(target, cb)
			end))
			local actions = require("lazyvcs.actions")
			local session = assert(actions.open_target(diff))
			vim.api.nvim_set_current_win(session.editable_win)
			local warning
			h.stub(vim, "notify", function(message, level)
				if level and level >= vim.log.levels.WARN then
					warning = warning or message
				end
			end)
			local function check(operation, expected, refusal)
				local before = session.base_lines[1]
				warning = nil
				vim.cmd("LazyVCS hunk " .. operation)
				ctx.wait_for_vcs(f.root, function()
					return warning ~= nil
						or (not session.base_changing and not session.refresh_job and session.base_lines[1] ~= before)
				end, operation .. " did not finish")
				if refusal then
					assert(warning and warning:find(refusal, 1, true), warning or "staged across checkouts")
				else
					assert(not warning, warning)
				end
				assert(session.base_lines[1] == expected, "wrong index in the sidebar diff")
				assert(h.git(f.root, "show", ":inner/file.txt") == expected)
				assert(h.git(inner, "show", ":inner/file.txt") == "outer base", "changed the nested index")
			end
			local index = require("lazyvcs.backends.git_index")
			local start, sync_inner, in_start_hunk = index.start_hunk, false, false
			local orig_stat = vim.uv.fs_stat
			h.stub(vim.uv, "fs_stat", function(p, cb)
				if in_start_hunk and cb == nil and p == inner then
					sync_inner = true
				end
				if cb and p == inner .. "/.git/index" then
					vim.schedule(function()
						cb("ELOOP: too many symbolic links encountered", nil)
					end)
					return {}
				end
				return orig_stat(p, cb)
			end)
			h.stub(index, "start_hunk", function(args, opts, probe, on_exit, launch)
				in_start_hunk = true
				return start(args, opts, probe, function(...)
					in_start_hunk = false
					return on_exit(...)
				end, launch)
			end)
			check("stage", "edited")
			assert(not sync_inner, "shared-worktree launch called synchronous fs_stat on nested directory")
			check("unstage", "outer base")

			-- Separating the checkouts leaves both .git directories in place.
			h.stub(index, "start_hunk", function(...)
				h.git(inner, "config", "--unset", "core.worktree")
				return start(...)
			end)
			check("stage", "outer base", "worktree changed")
			actions.close(session)
		end),
		h.case("test_core_git_index_rechecks_worktree_link_and_overlapping_scans", function()
			local base = h.tempdir()
			local wt1, wt2, link, outer_git = base .. "/wt1", base .. "/wt2", base .. "/wt-link", base .. "/outer-git"
			vim.fn.mkdir(wt1 .. "/inner", "p")
			vim.fn.mkdir(wt2 .. "/inner", "p")
			local flags = vim.fn.has("win32") == 1 and { junction = true } or { dir = true }
			assert(vim.uv.fs_symlink(wt1, link, flags))
			h.defer(function()
				pcall(vim.uv.fs_unlink, link)
			end)
			h.exec({ "git", "init", "--bare", outer_git }, base)
			h.exec({ "git", "--git-dir=" .. outer_git, "config", "core.bare", "false" }, base)
			h.exec({ "git", "--git-dir=" .. outer_git, "config", "core.worktree", link }, base)
			h.write_file(wt1 .. "/.git", "gitdir: " .. outer_git .. "\n")
			h.write_file(wt1 .. "/inner/file.txt", "outer base\n")
			h.exec({ "git", "--git-dir=" .. outer_git, "--work-tree=" .. wt1, "add", "inner/file.txt" }, wt1)
			h.exec({ "git", "init" }, wt1 .. "/inner")
			h.exec({ "git", "config", "core.worktree", wt1 }, wt1 .. "/inner")
			local index = require("lazyvcs.backends.git_index")
			local dir, err, probe = await(function(cb)
				index.directory_async(wt1, "inner/file.txt", 10000, cb, { at_root = true, track_index = true })
			end)
			assert(dir and probe and probe.owner, err or "missing nested owner probe")
			local util = require("lazyvcs.util")
			local orig_start, rev_calls, launched = util.system_start, 0, false
			h.stub(util, "system_start", function(args, opts, cb)
				if vim.tbl_contains(args, "--absolute-git-dir") then
					rev_calls = rev_calls + 1
					if rev_calls == 2 then
						assert(vim.uv.fs_unlink(link))
						assert(vim.uv.fs_symlink(wt2, link, flags))
					end
				end
				return orig_start(args, opts, cb)
			end)
			local res, why = await(function(cb)
				index.start_hunk(
					{ "git", "status" },
					{ cwd = wt1, git_selection = { canonical = wt1, directory = dir }, timeout = 5000 },
					probe,
					cb,
					function(args, opts, on_exit)
						launched = true
						return orig_start(args, opts, on_exit)
					end
				)
			end)
			assert(not res and not launched and why and why:find("worktree changed"), tostring(why))
			util.system_start = orig_start

			-- Overlapping nested scans must report what this scan observed, not a newer cached miss.
			local f = h.make_git_fixture()
			local sub = f.root .. "/sub"
			vim.fn.mkdir(sub, "p")
			local po, Task = require("lazyvcs.process_options"), require("lazyvcs.backends.task")
			po.invalidate_git_entries()
			local orig_stat, held = vim.uv.fs_stat, nil
			h.stub(vim.uv, "fs_stat", function(p, cb)
				if cb and p == sub .. "/.git" and not held then
					held = cb
					return {}
				end
				return orig_stat(p, cb)
			end)
			local observed, finished, got_nested = {}, false, nil
			po.git_probe_async(Task.new(), f.root, function(_, _, _, is_nested)
				got_nested, finished = is_nested, true
			end, function(_, p, v)
				observed[p] = v
			end, "sub")
			ctx.wait_for(function()
				return held ~= nil
			end, "first scan did not pause on sub/.git", 3000)
			local scan2_done = false
			po.nested_git_async(Task.new(), f.root, "sub", function()
				scan2_done = true
			end)
			ctx.wait_for(function()
				return scan2_done
			end, "second scan did not finish", 3000)
			h.exec({ "git", "init" }, sub)
			assert(held)(nil, orig_stat(sub .. "/.git"))
			ctx.wait_for(function()
				return finished
			end, "first scan did not finish", 3000)
			assert(observed[sub .. "/.git"] ~= nil and got_nested == true, "overlapping scan hid nested .git marker")

			-- Freshly initialized repositories have no index yet; unborn first-file
			-- staging must preserve `false` rather than collapsing it to nil.
			local unborn = h.tempdir()
			h.exec({ "git", "init" }, unborn)
			h.write_file(unborn .. "/first.txt", "hello\n")
			local u_dir, u_err, u_probe = await(function(cb)
				index.directory_async(unborn, "first.txt", 10000, cb, { at_root = true, track_index = true })
			end)
			assert(
				u_dir and u_probe and u_probe.metadata and u_probe.metadata.index == false,
				u_err or "lost false stamp"
			)
			local u_res, u_why = await(function(cb)
				index.start_hunk(
					{ "git", "add", "--", "first.txt" },
					{ cwd = unborn, git_selection = { canonical = unborn, directory = u_dir }, timeout = 5000 },
					u_probe,
					cb
				)
			end)
			assert(u_res, "unborn repo stage failed: " .. tostring(u_why))
			assert(h.exec({ "git", "show", ":first.txt" }, unborn) == "hello\n")

			-- Inactive core.worktree (overridden by GIT_WORK_TREE or shared config in a
			-- linked worktree without extensions.worktreeConfig) must not fail metadata checks.
			local linked_wt = h.tempdir() .. "/wt"
			h.exec({ "git", "worktree", "add", linked_wt, "-b", "wt-check" }, f.root)
			h.exec({ "git", "config", "core.worktree", "../nonexistent-worktree-target" }, f.root)
			local l_dir, l_err, l_probe = await(function(cb)
				index.directory_async(linked_wt, "sample.txt", 10000, cb, { at_root = true, track_index = true })
			end)
			assert(
				l_dir and l_probe and vim.tbl_isempty(l_probe.metadata.worktrees),
				"linked worktree failed on inactive core.worktree: " .. tostring(l_err)
			)
			h.stub(vim.env, "GIT_DIR", f.root .. "/.git")
			h.stub(vim.env, "GIT_WORK_TREE", f.root)
			local e_dir, e_err, e_probe = await(function(cb)
				index.directory_async(f.root, "sample.txt", 10000, cb, { at_root = true, track_index = true })
			end)
			assert(
				e_dir and e_probe and vim.tbl_isempty(e_probe.metadata.worktrees),
				"GIT_WORK_TREE override failed on missing core.worktree: " .. tostring(e_err)
			)
			vim.env.GIT_DIR, vim.env.GIT_WORK_TREE = nil, nil
			h.exec({ "git", "config", "--file", f.root .. "/.git/config", "--unset", "core.worktree" }, base)

			-- includeIf targets are watched even when initially without core.worktree,
			-- and an inactive includeIf pointing to an inaccessible file does not block writes.
			local cond_inc = base .. "/cond.cfg"
			local secret_dir = base .. "/secret-dir"
			local secret_inc = secret_dir .. "/secret.cfg"
			vim.fn.mkdir(secret_dir, "p")
			h.write_file(cond_inc, "[user]\n\tname = temp\n")
			h.exec({ "git", "config", "includeIf.gitdir:" .. f.root .. "/.git.path", cond_inc }, f.root)
			h.exec({ "git", "config", "includeIf.gitdir:/nonexistent-condition/.path", secret_inc }, f.root)
			local real_chmod = vim.fn.has("win32") == 0 and (not vim.uv.getuid or vim.uv.getuid() ~= 0)
			if real_chmod then
				assert(vim.uv.fs_chmod(secret_dir, 0))
				h.defer(function()
					pcall(vim.uv.fs_chmod, secret_dir, 493)
				end)
			else
				h.stub(vim.uv, "fs_stat", function(p, cb)
					if cb and p == secret_inc then
						vim.schedule(function()
							cb("EACCES: permission denied", nil)
						end)
						return {}
					end
					return orig_stat(p, cb)
				end)
			end
			local c_dir, c_err, c_probe = await(function(cb)
				index.directory_async(f.root, "sample.txt", 10000, cb, { at_root = true, track_index = true })
			end)
			assert(c_dir and c_probe and c_probe.metadata.config[secret_inc] == "error:EACCES", c_err)
			if real_chmod then
				local ok_res, ok_why = await(function(cb)
					index.start_hunk(
						{ "git", "status" },
						{ cwd = f.root, git_selection = { canonical = f.root, directory = c_dir }, timeout = 5000 },
						c_probe,
						cb
					)
				end)
				assert(ok_res, "inactive inaccessible includeIf blocked write: " .. tostring(ok_why))
				assert(vim.uv.fs_chmod(secret_dir, 493))
			else
				vim.uv.fs_stat = orig_stat
			end
			h.exec({ "git", "config", "--unset", "includeIf.gitdir:/nonexistent-condition/.path" }, f.root)
			local c2_dir, c2_err, c2_probe = await(function(cb)
				index.directory_async(f.root, "sample.txt", 10000, cb, { at_root = true, track_index = true })
			end)
			assert(c2_dir and c2_probe, c2_err)
			h.stub(util, "system_start", function(args, opts, cb)
				if vim.tbl_contains(args, "--absolute-git-dir") then
					return orig_start(args, opts, function(...)
						h.write_file(cond_inc, "[core]\n\tworktree = " .. wt2 .. "\n")
						cb(...)
					end)
				end
				return orig_start(args, opts, cb)
			end)
			local c_res, c_why = await(function(cb)
				index.start_hunk(
					{ "git", "status" },
					{ cwd = f.root, git_selection = { canonical = f.root, directory = c2_dir }, timeout = 5000 },
					c2_probe,
					cb
				)
			end)
			assert(not c_res and c_why and c_why:find("configuration changed"), tostring(c_why))
			util.system_start = orig_start
			h.exec({ "git", "config", "--unset", "includeIf.gitdir:" .. f.root .. "/.git.path" }, f.root)

			-- An unreadable leftover config.worktree must not block writes when
			-- extensions.worktreeConfig is disabled, and global includeIf rules
			-- must still be watched when local config mentions neither worktree nor include.
			local leftover_wt = f.root .. "/.git/config.worktree"
			h.write_file(leftover_wt, "[broken\n")
			if real_chmod then
				assert(vim.uv.fs_chmod(leftover_wt, 0))
				h.defer(function()
					pcall(vim.uv.fs_chmod, leftover_wt, 420)
				end)
			end
			local g_home = base .. "/global-home"
			vim.fn.mkdir(g_home, "p")
			local g_cfg, g_inc = g_home .. "/.gitconfig", base .. "/global-inc.cfg"
			h.write_file(g_inc, "[user]\n\tname = global-temp\n")
			h.write_file(
				g_cfg,
				"[core]\n\tworktree = "
					.. secret_inc
					.. '\n[includeIf "gitdir:'
					.. f.root
					.. '/.git"]\n\tpath = '
					.. g_inc
					.. "\n"
			)
			if real_chmod then
				assert(vim.uv.fs_chmod(secret_dir, 0))
			end
			local prev_global = h.stub(vim.env, "GIT_CONFIG_GLOBAL", nil)
			local prev_home = h.stub(vim.env, "HOME", g_home)
			local prev_userprofile = h.stub(vim.env, "USERPROFILE", g_home)
			local prev_xdg = h.stub(vim.env, "XDG_CONFIG_HOME", g_home .. "/xdg")
			local g_dir, g_err, g_probe = await(function(cb)
				index.directory_async(f.root, "sample.txt", 10000, cb, { at_root = true, track_index = true })
			end)
			assert(
				g_dir
					and g_probe
					and g_probe.metadata.config[leftover_wt] == nil
					and vim.tbl_isempty(g_probe.metadata.worktrees),
				"disabled config.worktree or global core.worktree failed: " .. tostring(g_err)
			)
			local g_ok, g_ok_why = await(function(cb)
				index.start_hunk(
					{ "git", "status" },
					{ cwd = f.root, git_selection = { canonical = f.root, directory = g_dir }, timeout = 5000 },
					g_probe,
					cb
				)
			end)
			assert(g_ok, "disabled config.worktree blocked write: " .. tostring(g_ok_why))
			h.stub(util, "system_start", function(args, opts, cb)
				if vim.tbl_contains(args, "--absolute-git-dir") then
					return orig_start(args, opts, function(...)
						h.write_file(g_inc, "[core]\n\tworktree = " .. wt2 .. "\n")
						cb(...)
					end)
				end
				return orig_start(args, opts, cb)
			end)
			local g_res, g_why = await(function(cb)
				index.start_hunk(
					{ "git", "status" },
					{ cwd = f.root, git_selection = { canonical = f.root, directory = g_dir }, timeout = 5000 },
					g_probe,
					cb
				)
			end)
			assert(not g_res and g_why and g_why:find("configuration changed"), tostring(g_why))
			util.system_start = orig_start
			vim.env.GIT_CONFIG_GLOBAL = prev_global
			vim.env.HOME = prev_home
			vim.env.USERPROFILE = prev_userprofile
			vim.env.XDG_CONFIG_HOME = prev_xdg
			if real_chmod then
				assert(vim.uv.fs_chmod(secret_dir, 493))
				assert(vim.uv.fs_chmod(leftover_wt, 420))
			end
			assert(vim.uv.fs_unlink(leftover_wt))

			-- Advisory selector errors (EACCES) must not blank read-only Git or sidebar diff loads.
			local blocked_wt = base .. "/blocked-wt"
			h.stub(vim.env, "GIT_DIR", f.root .. "/.git")
			h.stub(vim.env, "GIT_WORK_TREE", blocked_wt)
			local orig_realpath = vim.uv.fs_realpath
			h.stub(vim.uv, "fs_realpath", function(p, cb)
				if cb and p == blocked_wt then
					vim.schedule(function()
						cb("EACCES: permission denied", nil)
					end)
					return {}
				end
				return orig_realpath(p, cb)
			end)
			local payload, payload_err = await(function(cb)
				require("lazyvcs.backends.git").load_base_async(f.file, cb)
			end)
			assert(
				payload and payload.root == f.root,
				"advisory selector EACCES blanked read-only load: " .. tostring(payload_err)
			)
			local diff_target, diff_err = await(function(cb)
				backends.load_diff_target_async(
					{ vcs = "git", root = f.root, relpath = "sample.txt", section = "changes" },
					cb
				)
			end)
			assert(
				diff_target and diff_target.git_dir == f.root .. "/.git",
				"advisory selector EACCES blocked sidebar diff: " .. tostring(diff_err)
			)
			vim.env.GIT_DIR, vim.env.GIT_WORK_TREE = nil, nil
			vim.uv.fs_realpath = orig_realpath

			-- Replacing .git at the same path during Stage confirmation must refuse even with identical blobs.
			h.setup({ use_gitsigns = false, source_control = { confirm_mutations = true } })
			local s1, s2 = h.make_git_fixture(), h.make_git_fixture()
			vim.cmd.edit(vim.fn.fnameescape(s1.file))
			local s_buf = vim.api.nvim_get_current_buf()
			local signs = require("lazyvcs.signs")
			signs.refresh(s_buf, true)
			ctx.wait_for(function()
				local st = signs.current_state(s_buf)
				return st and st.loaded and #st.hunks > 0
			end, "signs did not load for Stage swap test", 15000)
			local seen_warn = nil
			h.stub(vim, "notify", function(msg, level)
				if level and level >= vim.log.levels.WARN then
					seen_warn = seen_warn or tostring(msg)
				end
			end)
			vim.api.nvim_win_set_cursor(0, { 2, 0 })
			vim.cmd("LazyVCS hunk stage")
			ctx.wait_for(function()
				return vim.fn.maparg("1", "n", false, true).callback ~= nil
			end, "Stage confirmation did not open", 15000)
			assert(vim.uv.fs_rename(s1.root .. "/.git", s1.root .. "/.git.orig"))
			assert(vim.uv.fs_rename(s2.root .. "/.git", s1.root .. "/.git"))
			vim.fn.maparg("1", "n", false, true).callback()
			ctx.wait_for(function()
				return seen_warn ~= nil
			end, "Stage did not reject replaced .git", 15000)
			assert(seen_warn and seen_warn:find("changed", 1, true), tostring(seen_warn))
			assert(h.exec({ "git", "diff", "--cached", "--name-only" }, s1.root) == "", "staged into replacement .git")

			-- Common config owns extensions.worktreeConfig and direct core.worktree;
			-- private config.worktree overrides common core.worktree even if common/config
			-- is included later, and inherited GIT_CONFIG must not bypass repo config.
			local wt_common_link, wt_cfg_link = base .. "/wt-common-link", base .. "/wt-cfg-link"
			assert(vim.uv.fs_symlink(linked_wt, wt_common_link, flags))
			assert(vim.uv.fs_symlink(linked_wt, wt_cfg_link, flags))
			h.defer(function()
				pcall(vim.uv.fs_unlink, wt_common_link)
				pcall(vim.uv.fs_unlink, wt_cfg_link)
			end)
			local shadow_inc = base .. "/shadow.cfg"
			h.write_file(shadow_inc, "[extensions]\n\tworktreeConfig = false\n[core]\n\tworktree = " .. wt2 .. "\n")
			h.exec({ "git", "config", "extensions.worktreeConfig", "true" }, f.root)
			h.exec({ "git", "config", "core.worktree", wt_common_link }, f.root)
			h.exec({ "git", "config", "include.path", shadow_inc }, f.root)
			local linked_gitdir = vim.trim(h.exec({ "git", "rev-parse", "--absolute-git-dir" }, linked_wt))
			h.write_file(
				linked_gitdir .. "/config.worktree",
				"[extensions]\n\tworktreeConfig = false\n[core]\n\tworktree = "
					.. wt_cfg_link
					.. "\n[include]\n\tpath = "
					.. f.root
					.. "/.git/config\n"
			)
			local empty_git_cfg = base .. "/empty-git-config"
			h.write_file(empty_git_cfg, "")
			local prev_git_cfg = h.stub(vim.env, "GIT_CONFIG", empty_git_cfg)
			local process_opts = require("lazyvcs.process_options")
			local commit_opts = process_opts.command_options({ "git", "commit", "-m", "ok" }, { cwd = f.root })
			local config_opts = process_opts.command_options(
				{ "git", "config", "--get", "core.worktree" },
				{ cwd = f.root }
			)
			assert(
				commit_opts.env.GIT_CONFIG == empty_git_cfg and config_opts.env.GIT_CONFIG == nil,
				"GIT_CONFIG must stay set for git commit hooks and be stripped for git config"
			)
			local w_dir, w_err, w_probe = await(function(cb)
				index.directory_async(linked_wt, "sample.txt", 10000, cb, { at_root = true, track_index = true })
			end)
			vim.env.GIT_CONFIG = prev_git_cfg
			assert(
				w_dir
					and w_probe
					and w_probe.metadata.config[linked_gitdir .. "/config.worktree"] ~= nil
					and w_probe.metadata.worktrees[wt_cfg_link] ~= nil
					and w_probe.metadata.worktrees[wt_common_link] == nil
					and w_probe.metadata.worktrees[wt2] == nil,
				w_err or "private config.worktree lost precedence or GIT_CONFIG bypassed config check"
			)
			-- Also verify direct common/config core.worktree is not shadowed when config.worktree is absent.
			assert(vim.uv.fs_unlink(linked_gitdir .. "/config.worktree"))
			local m_dir, m_err, m_probe = await(function(cb)
				index.directory_async(linked_wt, "sample.txt", 10000, cb, { at_root = true, track_index = true })
			end)
			assert(
				m_dir
					and m_probe
					and m_probe.metadata.config[linked_gitdir .. "/config.worktree"] == false
					and m_probe.metadata.worktrees[wt_common_link] ~= nil
					and m_probe.metadata.worktrees[wt2] == nil,
				m_err or "local include shadowed extensions.worktreeConfig or direct core.worktree"
			)

			-- Retargeting a symlink stored inside a linked worktree's commondir must fail verify().
			local cm_other = h.make_git_fixture()
			local cm_link = base .. "/commondir-link"
			assert(vim.uv.fs_symlink(f.root .. "/.git", cm_link, flags))
			h.defer(function()
				pcall(vim.uv.fs_unlink, cm_link)
			end)
			local orig_commondir = h.read_bytes(linked_gitdir .. "/commondir")
			h.write_file(linked_gitdir .. "/commondir", cm_link .. "\n")
			h.defer(function()
				h.write_file(linked_gitdir .. "/commondir", orig_commondir)
			end)
			local cm_cap_dir, cm_cap_err, cm_cap_probe = await(function(cb)
				index.directory_async(linked_wt, "sample.txt", 10000, cb, { at_root = true, capture_dir = true })
			end)
			assert(cm_cap_dir and cm_cap_probe and type(cm_cap_probe.common_stamp) == "table", cm_cap_err)
			local cm_dir, cm_err, cm_probe = await(function(cb)
				index.directory_async(linked_wt, "sample.txt", 10000, cb, { at_root = true, track_index = true })
			end)
			assert(
				cm_dir and cm_probe and vim.deep_equal(cm_probe.metadata.commondir, cm_cap_probe.common_stamp),
				cm_err or "capture_dir and initial_index commondir stamps disagreed"
			)
			assert(vim.uv.fs_unlink(cm_link))
			assert(vim.uv.fs_symlink(cm_other.root .. "/.git", cm_link, flags))
			local cm_after_dir, cm_after_err, cm_after_probe = await(function(cb)
				index.directory_async(linked_wt, "sample.txt", 10000, cb, { at_root = true, track_index = true })
			end)
			assert(
				cm_after_dir
					and cm_after_probe
					and not vim.deep_equal(cm_after_probe.metadata.commondir, cm_cap_probe.common_stamp),
				cm_after_err or "retargeted commondir matched pre-confirmation common_stamp"
			)
			local cm_res, cm_why = await(function(cb)
				index.start_hunk({ "git", "status" }, {
					cwd = linked_wt,
					git_selection = { canonical = linked_wt, directory = cm_dir },
					timeout = 5000,
				}, cm_probe, cb)
			end)
			assert(not cm_res and cm_why and cm_why:find("changed", 1, true), tostring(cm_why))
			-- Swapping the shared Git directory between read_commondir_info() and watch(common) must fail.
			assert(vim.uv.fs_unlink(cm_link))
			assert(vim.uv.fs_symlink(f.root .. "/.git", cm_link, flags))
			h.stub(util, "system_start", function(args, opts, cb)
				if vim.tbl_contains(args, "--git-common-dir") then
					assert(vim.uv.fs_unlink(cm_link))
					assert(vim.uv.fs_symlink(cm_other.root .. "/.git", cm_link, flags))
				end
				return orig_start(args, opts, cb)
			end)
			local cm_swap_dir, cm_swap_err = await(function(cb)
				index.directory_async(linked_wt, "sample.txt", 10000, cb, { at_root = true, track_index = true })
			end)
			util.system_start = orig_start
			assert(
				not cm_swap_dir and cm_swap_err and cm_swap_err:find("shared Git directory", 1, true),
				"accepted swapped shared Git directory: " .. tostring(cm_swap_err)
			)
			h.write_file(linked_gitdir .. "/commondir", orig_commondir)

			-- Switching a symlinked HEAD between packed-only branches must invalidate start_hunk.
			if vim.fn.has("win32") == 0 then
				local sym = h.make_git_fixture()
				h.exec({ "git", "branch", "packed-b" }, sym.root)
				local cur_branch = vim.trim(h.exec({ "git", "symbolic-ref", "HEAD" }, sym.root))
				h.exec({ "git", "pack-refs", "--all" }, sym.root)
				local head_path = sym.root .. "/.git/HEAD"
				assert(vim.uv.fs_unlink(head_path))
				assert(vim.uv.fs_symlink(cur_branch, head_path))
				local sym_dir, sym_err, sym_probe = await(function(cb)
					index.directory_async(
						sym.root,
						"sample.txt",
						10000,
						cb,
						{ at_root = true, track_index = true, refs = { head_path } }
					)
				end)
				assert(sym_dir and sym_probe, sym_err)
				assert(vim.uv.fs_unlink(head_path))
				assert(vim.uv.fs_symlink("refs/heads/packed-b", head_path))
				local sym_res, sym_why = await(function(cb)
					index.start_hunk({ "git", "status" }, {
						cwd = sym.root,
						git_selection = { canonical = sym.root, directory = sym_dir },
						timeout = 5000,
					}, sym_probe, cb)
				end)
				assert(not sym_res and sym_why and sym_why:find("changed", 1, true), tostring(sym_why))
			end

			-- Replacing or retargeting a buffer's directory while a tracked hunk stage is queued must abort.
			local dl_a = h.make_git_fixture()
			local dl_sub = dl_a.root .. "/sub"
			local dl_other = dl_a.root .. "/other_sub"
			vim.fn.mkdir(dl_sub, "p")
			vim.fn.mkdir(dl_other, "p")
			local dl_file = dl_sub .. "/sample.txt"
			h.write_file(dl_file, "line 1\nline 2\nline 3\n")
			h.exec({ "git", "add", "sub/sample.txt" }, dl_a.root)
			h.exec({ "git", "commit", "-m", "add sub sample" }, dl_a.root)
			h.write_file(dl_file, "line 1\nchanged\nline 3\n")
			h.write_file(dl_other .. "/sample.txt", "other\n")
			h.setup({ use_gitsigns = false, source_control = { confirm_mutations = false } })
			vim.cmd.edit(vim.fn.fnameescape(dl_file))
			local dl_buf = vim.api.nvim_get_current_buf()
			signs.refresh(dl_buf, true)
			ctx.wait_for(function()
				local st = signs.current_state(dl_buf)
				return st and st.loaded and #st.hunks > 0
			end, "signs did not load for dir-link stage test", 15000)
			seen_warn = nil
			local dl_probes = 0
			h.stub(util, "system_start", function(args, opts, cb)
				if vim.tbl_contains(args, "--absolute-git-dir") then
					dl_probes = dl_probes + 1
					if dl_probes == 3 then
						return orig_start(args, opts, function(...)
							assert(vim.uv.fs_rename(dl_sub, dl_a.root .. "/sub.orig"))
							assert(vim.uv.fs_symlink(dl_other, dl_sub, flags))
							h.defer(function()
								pcall(vim.uv.fs_unlink, dl_sub)
							end)
							cb(...)
						end)
					end
				end
				return orig_start(args, opts, cb)
			end)
			vim.api.nvim_win_set_cursor(0, { 2, 0 })
			vim.cmd("LazyVCS hunk stage")
			ctx.wait_for(function()
				return seen_warn ~= nil
			end, "Stage did not reject retargeted directory link", 15000)
			util.system_start = orig_start
			assert(dl_probes == 3 and seen_warn and seen_warn:find("changed", 1, true), tostring(seen_warn))
			assert(h.exec({ "git", "diff", "--cached", "--name-only" }, dl_a.root) == "", "staged into moved dir_link")

			-- When the immediate parent directory is absent, capture_path must still pin
			-- the nearest existing ancestor so retargeting that ancestor fails verify().
			local anc_a, anc_b = h.make_git_fixture(), h.make_git_fixture()
			local anc_link = base .. "/missing-parent-link"
			assert(vim.uv.fs_symlink(anc_a.root, anc_link, flags))
			h.defer(function()
				pcall(vim.uv.fs_unlink, anc_link)
			end)
			local missing_path = anc_link .. "/removed-sub/sample.txt"
			local ap_dir, ap_err, ap_probe = await(function(cb)
				index.directory_async(
					anc_a.root,
					"sample.txt",
					10000,
					cb,
					{ at_root = true, capture_dir = true, capture_path = missing_path }
				)
			end)
			assert(
				ap_dir and ap_probe and ap_probe.watched_paths and #ap_probe.watched_paths >= 3,
				"capture_path did not walk up to nearest existing ancestor: " .. tostring(ap_err)
			)
			local ap2_dir, ap2_err, ap2_probe = await(function(cb)
				index.directory_async(
					anc_a.root,
					"sample.txt",
					10000,
					cb,
					{ at_root = true, track_index = true, watched_paths = ap_probe.watched_paths }
				)
			end)
			assert(ap2_dir and ap2_probe, ap2_err)
			assert(vim.uv.fs_unlink(anc_link))
			assert(vim.uv.fs_symlink(anc_b.root, anc_link, flags))
			local ap_res, ap_why = await(function(cb)
				index.start_hunk({ "git", "status" }, {
					cwd = anc_a.root,
					git_selection = { canonical = anc_a.root, directory = ap2_dir },
					timeout = 5000,
				}, ap2_probe, cb)
			end)
			assert(not ap_res and ap_why and ap_why:find("changed", 1, true), tostring(ap_why))

			-- Restoring a nested .svn directory after confirmation must abort queued Git Stage and Discard.
			local svn_outer = h.make_git_fixture()
			vim.fn.mkdir(svn_outer.root .. "/nested", "p")
			local svn_nested_file = svn_outer.root .. "/nested/item.txt"
			h.write_file(svn_nested_file, "base\n")
			h.exec({ "git", "add", "nested/item.txt" }, svn_outer.root)
			h.exec({ "git", "commit", "-m", "add nested item" }, svn_outer.root)
			h.write_file(svn_nested_file, "edited\n")
			local sn_dir, sn_err, sn_probe = await(function(cb)
				index.directory_async(
					svn_outer.root,
					"nested/item.txt",
					10000,
					cb,
					{ at_root = true, track_index = true }
				)
			end)
			assert(sn_dir and sn_probe, sn_err)
			local sn_tracked, sn_terr, sn_repo = await(function(cb)
				backends.is_versioned_async(svn_nested_file, cb)
			end)
			assert(sn_tracked and sn_repo, sn_terr)
			vim.fn.mkdir(svn_outer.root .. "/nested/.svn", "p")
			local sn_res, sn_why = await(function(cb)
				index.start_hunk({ "git", "status" }, {
					cwd = svn_outer.root,
					git_selection = { canonical = svn_outer.root, directory = sn_dir },
					timeout = 5000,
				}, sn_probe, cb)
			end)
			assert(
				not sn_res and sn_why and sn_why:find("changed", 1, true),
				"queued Git hunk ignored restored .svn: " .. tostring(sn_why)
			)
			local sn_disc, sn_dwhy = await(function(cb)
				backends.revert_file_async(svn_nested_file, cb, { confirmed_repo = sn_repo, force_resolve = true })
			end)
			assert(
				not sn_disc and sn_dwhy and sn_dwhy:find("changed", 1, true),
				"Git Discard ignored restored .svn: " .. tostring(sn_dwhy)
			)
			assert(h.read_bytes(svn_nested_file) == "edited\n", "Git Discard overwrote nested SVN file")

			-- Retargeting an intermediate symbolic ref (HEAD -> alias -> main) after confirmation
			-- must invalidate a queued Unstage.
			local sym = h.make_git_fixture()
			h.exec({ "git", "branch", "alt" }, sym.root)
			h.exec({ "git", "checkout", "-q", "alt" }, sym.root)
			h.write_file(sym.file, "alt-line 1\nalt-line 2\nalt-line 3\n")
			h.exec({ "git", "add", "sample.txt" }, sym.root)
			h.exec({ "git", "commit", "-m", "alt commit" }, sym.root)
			h.exec({ "git", "checkout", "-q", "-" }, sym.root)
			local main_ref = vim.trim(h.exec({ "git", "symbolic-ref", "HEAD" }, sym.root))
			h.exec({ "git", "symbolic-ref", "refs/heads/alias-chain", main_ref }, sym.root)
			h.exec({ "git", "symbolic-ref", "HEAD", "refs/heads/alias-chain" }, sym.root)
			h.write_file(sym.file, "line 1\nstaged-edit\nline 3\n")
			h.exec({ "git", "add", "sample.txt" }, sym.root)
			h.setup({ use_gitsigns = false, source_control = { confirm_mutations = false } })
			vim.cmd.edit(vim.fn.fnameescape(sym.file))
			local sym_buf = vim.api.nvim_get_current_buf()
			signs.refresh(sym_buf, true)
			ctx.wait_for(function()
				local st = signs.current_state(sym_buf)
				return st and st.loaded
			end, "signs did not load for chained symref test", 15000)
			seen_warn = nil
			local sym_probes = 0
			h.stub(util, "system_start", function(args, opts, cb)
				if vim.tbl_contains(args, "--absolute-git-dir") then
					sym_probes = sym_probes + 1
					if sym_probes == 3 then
						return orig_start(args, opts, function(...)
							h.exec({ "git", "symbolic-ref", "refs/heads/alias-chain", "refs/heads/alt" }, sym.root)
							cb(...)
						end)
					end
				end
				return orig_start(args, opts, cb)
			end)
			vim.api.nvim_win_set_cursor(0, { 2, 0 })
			vim.cmd("LazyVCS hunk unstage")
			ctx.wait_for(function()
				return seen_warn ~= nil
			end, "Unstage did not reject retargeted intermediate symref", 15000)
			util.system_start = orig_start
			assert(sym_probes == 3 and seen_warn and seen_warn:find("changed", 1, true), tostring(seen_warn))
			assert(
				h.exec({ "git", "show", ":sample.txt" }, sym.root) == "line 1\nstaged-edit\nline 3\n",
				"Unstage modified index after intermediate symref moved"
			)

			-- util.canonical_entry_path_async resolves symlinked aliases without sync fs calls.
			local sync_realpath_calls = 0
			local orig_rp = vim.uv.fs_realpath
			h.stub(vim.uv, "fs_realpath", function(p, cb)
				if not cb then
					sync_realpath_calls = sync_realpath_calls + 1
				end
				return orig_rp(p, cb)
			end)
			local Task = require("lazyvcs.backends.task")
			local async_entry, async_err = await(function(cb)
				local t = Task.new(cb)
				util.canonical_entry_path_async(t, anc_link .. "/missing-dir/sample.txt", true, function(entry, e)
					t:finish(entry, e)
				end)
			end)
			vim.uv.fs_realpath = orig_rp
			assert(
				sync_realpath_calls == 0 and async_entry == anc_b.root .. "/missing-dir/sample.txt",
				"canonical_entry_path_async used sync fs_realpath or wrong entry: " .. tostring(async_err)
			)
		end),
		h.case("test_svn_probe_skipped_without_admin_directory", function()
			h.skip_if(vim.fn.executable("svn") ~= 1, "svn is not installed")
			local svn = require("lazyvcs.backends.svn")
			local calls = 0
			local probe, probe_async = svn.probe, svn.probe_async
			h.stub(svn, "probe", function(...)
				calls = calls + 1
				return probe(...)
			end)
			h.stub(svn, "probe_async", function(...)
				calls = calls + 1
				return probe_async(...)
			end)
			local git_fixture, svn_fixture = h.make_git_fixture(), h.make_svn_fixture()
			backends.invalidate()
			assert(select(2, backends.resolve(git_fixture.file)) == git_fixture.root)
			backends.invalidate()
			assert(select(
				2,
				await(function(cb)
					backends.resolve_async(git_fixture.file, cb)
				end)
			) == git_fixture.root)
			assert(calls == 0, "svn was probed outside any working copy")
			local flags = vim.fn.has("win32") == 1 and { junction = true } or { dir = true }
			local git_link = svn_fixture.root .. "/git-link"
			assert(vim.uv.fs_symlink(git_fixture.root, git_link, flags))
			assert(select(2, backends.resolve(git_link .. "/sample.txt")) == git_fixture.root)
			assert(calls == 0, "a link to an independent Git checkout inherited the surrounding SVN root")
			assert(vim.uv.fs_unlink(git_link))
			-- Through a link to a subdirectory, even into a directory that doesn't
			-- exist yet, the admin directory is found from the resolved path.
			vim.fn.mkdir(svn_fixture.root .. "/sub", "p")
			local literal_root = svn_fixture.root .. "-$HOME"
			assert(vim.uv.fs_rename(svn_fixture.root, literal_root))
			local link = vim.fn.tempname()
			assert(vim.uv.fs_symlink(literal_root .. "/sub", link, flags))
			h.defer(function()
				vim.uv.fs_unlink(link)
			end)
			for _, path in ipairs({ link .. "/file.txt", link .. "/new/file.txt" }) do
				local before = calls
				backends.invalidate()
				await(function(cb)
					backends.resolve_async(path, cb)
				end)
				assert(calls > before, "svn was not probed for " .. path)
			end
		end),
		h.case("test_svn_revalidation_drops_removed_working_copy_while_command_is_missing", function()
			local f = h.make_svn_fixture()
			local outer = vim.fs.dirname(f.root)
			h.git_init(outer)
			h.exec({ "git", "add", "--", f.file }, outer)
			h.write_file(f.file, "local edit")
			backends.invalidate()
			h.defer(backends.invalidate)
			local function owner()
				local _, root = await(function(cb)
					backends.resolve_async(f.file, cb, { revalidate = true })
				end)
				return root
			end
			assert(owner() == f.root)
			h.scoped(function()
				h.stub(require("lazyvcs.backends.git"), "probe_async", function(_, cb)
					return require("lazyvcs.backends.task").new(cb):finish_later(nil, "Git timed out")
				end)
				assert(owner() == f.root)
			end)()
			local executable = vim.fn.executable
			h.stub(vim.fn, "executable", function(name)
				return name == "svn" and 0 or executable(name)
			end)
			backends.invalidate(outer)
			assert(owner() == f.root, "a missing command alone changed the owner")
			local later = vim.uv.now() + 5000
			h.stub(vim.uv, "now", function()
				return later
			end)
			assert(select(2, backends.resolve(f.file)) == f.root, "synchronous retry forgot the SVN owner")
			assert(vim.uv.fs_rename(f.root .. "/.svn", f.root .. "/.held-svn"))
			assert(owner() == outer, "a cached command miss hid the removal of the working copy")
			assert(vim.uv.fs_rename(f.root .. "/.held-svn", f.root .. "/.svn"))
			backends.invalidate()
			local restored, err = await(function(cb)
				backends.revert_file_async(f.file, cb)
			end)
			assert(vim.fn.readfile(f.file)[1] == "local edit", "discard used the enclosing Git index")
			assert(not restored and err and err:find("svn executable not found", 1, true), err)
		end),
		h.case("test_svn_discard_checks_git_worktree_outside_admin_directory", function()
			local f = h.make_svn_fixture()
			local outer = vim.fs.dirname(f.root)
			h.git_init(outer)
			h.exec({ "git", "config", "core.worktree", f.root }, outer)
			h.exec({ "git", "add", "sample.txt" }, f.root)
			h.write_file(f.file, "keep this edit")
			h.defer(backends.invalidate)
			assert(backends.resolve(f.file).name == "git")
			local executable = vim.fn.executable
			h.stub(vim.fn, "executable", function(name)
				return name == "git" and 0 or executable(name)
			end)
			backends.invalidate()
			local restored, err = await(function(cb)
				backends.revert_file_async(f.file, cb)
			end)
			assert(vim.fn.readfile(f.file)[1] == "keep this edit", "discard used the wrong repository")
			assert(not restored and err and err:find("git executable not found", 1, true), err)
			-- With an ordinary parent (even with unrelated include/worktree words in URLs
			-- or comments), SVN remains the closest owner even without Git.
			h.exec({ "git", "config", "--unset", "core.worktree" }, outer)
			h.exec({ "git", "remote", "add", "origin", "https://github.com/org/include-library.git" }, outer)
			backends.invalidate()
			local ok, why = await(function(cb)
				backends.revert_file_async(f.file, cb)
			end)
			assert(ok and vim.fn.readfile(f.file)[2] == "two", why or "ordinary Git parent blocked SVN")
			local index = require("lazyvcs.backends.git_index")
			local read_sync = function(method, p)
				return method(p)
			end
			local cfg_repo = h.tempdir()
			vim.fn.mkdir(cfg_repo .. "/.git", "p")
			h.write_file(
				cfg_repo .. "/.git/config",
				'# comment about worktree and include\n[remote "origin"]\n\turl = https://example.com/include-worktree.git\n'
			)
			assert(
				index.default_worktree(cfg_repo, read_sync) == true,
				"comment or remote URL rejected default_worktree"
			)
			for _, bad in ipairs({
				"[core] worktree = /tmp/x\n",
				"[extensions]\n\tworktreeConfig = true\n",
				"[include]\n\tpath = extra.cfg\n",
				'[includeIf "gitdir:/tmp/"]\n\tpath = extra.cfg\n',
				'[remote "origin"]\n\turl = C:\\worktree\\repo.git\n',
			}) do
				h.write_file(cfg_repo .. "/.git/config", bad)
				assert(index.default_worktree(cfg_repo, read_sync) == false, "accepted redirecting config: " .. bad)
			end
		end),
		h.case("test_svn_discard_refuses_a_broken_git_worktree_pointer", function()
			local f = h.make_svn_fixture()
			h.defer(backends.invalidate)
			h.write_file(f.root .. "/.git", "gitdir: ../missing-admin\n")
			local restored, err = await(function(cb)
				backends.revert_file_async(f.file, cb, { force_resolve = true })
			end)
			assert(not restored and err and vim.fn.readfile(f.file)[2] == "changed", "discard restored the SVN base")
		end),
		h.case("test_svn_discard_ignores_an_unrelated_explicit_git_worktree", function()
			local f, git = h.make_svn_fixture(), h.make_git_fixture()
			h.defer(backends.invalidate)
			h.stub(vim.env, "GIT_DIR", git.root .. "/.git")
			local link = git.root .. "/svn-link"
			local flags = vim.fn.has("win32") == 1 and { junction = true } or { dir = true }
			assert(vim.uv.fs_symlink(vim.fs.dirname(f.root), link, flags))
			h.defer(function()
				vim.uv.fs_unlink(link)
			end)
			h.stub(vim.env, "GIT_WORK_TREE", link)
			assert(backends.resolve(f.file).name == "svn")
			assert(vim.uv.fs_unlink(link))
			assert(vim.uv.fs_symlink(f.root, link, flags))
			local owner = await(function(cb)
				backends.resolve_async(f.file, cb, { force_resolve = true, require_complete = true })
			end)
			assert(owner.name == "git", "confirmation used a worktree link's previous target")
			local executable = vim.fn.executable
			h.stub(vim.fn, "executable", function(name)
				return name == "git" and 0 or executable(name)
			end)
			local function discard(path)
				backends.invalidate()
				return await(function(cb)
					backends.revert_file_async(path, cb)
				end)
			end
			assert(not discard(f.file) and vim.fn.readfile(f.file)[2] == "changed", "ignored the selected Git worktree")
			vim.env.GIT_WORK_TREE = vim.fs.dirname(f.root)
			assert(discard(f.file))
			assert(vim.fn.readfile(f.file)[2] == "two", "an enclosing worktree blocked an SVN discard")
			h.write_file(f.file, "local edit")
			vim.env.GIT_WORK_TREE = git.root
			assert(discard(link .. "/sample.txt"))
			assert(vim.fn.readfile(f.file)[2] == "two", "SVN discard did not restore BASE")
			-- An inaccessible explicit GIT_WORK_TREE (EACCES) must block SVN Discard even when
			-- rev-parse falls back to "not a git repository" in the SVN checkout.
			vim.fn.executable = executable
			h.write_file(f.file, "keep eacces edit")
			local blocked_wt = git.root .. "/blocked-wt"
			vim.env.GIT_WORK_TREE = blocked_wt
			local orig_realpath = vim.uv.fs_realpath
			h.stub(vim.uv, "fs_realpath", function(p, cb)
				if p == blocked_wt then
					if cb then
						vim.schedule(function()
							cb("EACCES: permission denied", nil)
						end)
						return {}
					end
					return nil, "EACCES: permission denied", "EACCES"
				end
				return orig_realpath(p, cb)
			end)
			local e_ok, e_err = discard(f.file)
			assert(not e_ok and e_err and e_err:find("EACCES", 1, true), tostring(e_err))
			assert(
				vim.fn.readfile(f.file)[1] == "keep eacces edit",
				"discard restored SVN despite EACCES GIT_WORK_TREE"
			)
			local s_owner, _, s_err = backends.resolve(f.file, { require_complete = true, force_resolve = true })
			assert(not s_owner and s_err and s_err:find("EACCES", 1, true), tostring(s_err))
			vim.uv.fs_realpath = orig_realpath
		end),
		h.case("test_core_discard_rejects_a_redirected_directory_link_in_the_same_repository", function()
			local f = h.make_git_fixture()
			h.defer(backends.invalidate)
			local other, link = f.root .. "/other", h.tempdir() .. "/current"
			vim.fn.mkdir(other)
			h.write_file(other .. "/sample.txt", "tracked")
			h.exec({ "git", "add", "other/sample.txt" }, f.root)
			h.write_file(other .. "/sample.txt", "keep this edit")
			local flags = vim.fn.has("win32") == 1 and { junction = true } or { dir = true }
			assert(vim.uv.fs_symlink(f.root, link, flags))
			h.defer(function()
				vim.uv.fs_unlink(link)
			end)
			local path = link .. "/sample.txt"
			local tracked, err, repo = await(function(cb)
				backends.is_versioned_async(path, cb)
			end)
			assert(tracked, err)
			assert(vim.uv.fs_unlink(link))
			assert(vim.uv.fs_symlink(other, link, flags))
			local restored, why = await(function(cb)
				backends.revert_file_async(path, cb, { confirmed_repo = repo, force_resolve = true })
			end)
			assert(not restored and why:find("changed"), "discard accepted another entry in the same index")
			assert(vim.fn.readfile(path)[1] == "keep this edit" and vim.fn.readfile(f.file)[2] == "changed")
		end),
		h.case("test_core_discard_revalidates_the_git_index_at_the_same_root", function()
			local f, other = h.make_git_fixture(), h.make_git_fixture()
			h.defer(backends.invalidate)
			h.stub(vim.env, "GIT_DIR", other.root .. "/.git")
			h.stub(vim.env, "GIT_WORK_TREE", f.root)
			local tracked, err, repo = await(function(cb)
				backends.is_versioned_async(f.file, cb, { force_resolve = true })
			end)
			assert(tracked and repo.root == f.root, err)
			vim.env.GIT_WORK_TREE = other.root
			local restored, why = await(function(cb)
				backends.revert_file_async(f.file, cb, { confirmed_repo = repo, force_resolve = true })
			end)
			assert(not restored and why:find("changed"), "discard accepted a different Git index")
			-- A direct call still has to restore from the index it inspected.
			vim.env.GIT_WORK_TREE = f.root
			local util = require("lazyvcs.util")
			local start = util.system_start
			h.stub(util, "system_start", function(args, opts, cb)
				if args[2] == "ls-files" then
					return start(args, opts, function(...)
						vim.env.GIT_WORK_TREE = other.root
						cb(...)
					end)
				end
				return start(args, opts, cb)
			end)
			restored, why = await(function(cb)
				backends.revert_file_async(f.file, cb, { force_resolve = true })
			end)
			assert(not restored and why:find("changed"), "direct discard switched Git indexes")
			assert(vim.fn.readfile(f.file)[2] == "changed", "discard overwrote the local edit")

			-- Replacing .git with another checkout's .git at the same path during confirmation
			-- leaves git_dir, root and relpath identical, but must still refuse Discard.
			vim.env.GIT_DIR, vim.env.GIT_WORK_TREE = nil, nil
			util.system_start = start
			backends.invalidate()
			local a, b = h.make_git_fixture(), h.make_git_fixture()
			h.write_file(b.file, "replacement repo content\n")
			h.exec({ "git", "add", "sample.txt" }, b.root)
			h.exec({ "git", "commit", "-m", "replacement" }, b.root)
			h.write_file(a.file, "keep local edit\n")
			local ok_tracked, ok_err, confirmed = await(function(cb)
				backends.is_versioned_async(a.file, cb)
			end)
			assert(ok_tracked, ok_err)
			assert(vim.uv.fs_rename(a.root .. "/.git", a.root .. "/.git.orig"))
			assert(vim.uv.fs_rename(b.root .. "/.git", a.root .. "/.git"))
			restored, why = await(function(cb)
				backends.revert_file_async(a.file, cb, { confirmed_repo = confirmed, force_resolve = true })
			end)
			assert(not restored and why and why:find("changed"), "discard accepted replaced .git: " .. tostring(why))
			assert(h.read_bytes(a.file) == "keep local edit\n", "discard restored replacement checkout content")

			-- Unmerged files resolved in the index during confirmation must not authorize Discard.
			local c = h.make_git_fixture()
			local oid = vim.trim(h.exec({ "git", "rev-parse", ":sample.txt" }, c.root))
			local staged_conflict = vim.system({ "git", "update-index", "--index-info" }, {
				cwd = c.root,
				stdin = string.format(
					"0 0000000000000000000000000000000000000000\tsample.txt\n100644 %s 1\tsample.txt\n100644 %s 2\tsample.txt\n100644 %s 3\tsample.txt\n",
					oid,
					oid,
					oid
				),
			}):wait()
			assert(staged_conflict.code == 0, staged_conflict.stderr)
			h.write_file(c.file, "local conflict edits\n")
			backends.invalidate()
			local c_tracked, c_err, c_repo = await(function(cb)
				backends.is_versioned_async(c.file, cb)
			end)
			assert(c_tracked and c_repo and c_repo.git_entry == false, c_err or "unmerged entry not pinned as false")
			h.exec({ "git", "update-index", "--cacheinfo", "100644," .. oid .. ",sample.txt" }, c.root)
			restored, why = await(function(cb)
				backends.revert_file_async(c.file, cb, { confirmed_repo = c_repo, force_resolve = true })
			end)
			assert(
				not restored and why and why:find("changed"),
				"discard overwrote conflict edits after index resolution: " .. tostring(why)
			)
			assert(h.read_bytes(c.file) == "local conflict edits\n", "discard overwrote conflict edits")

			-- A stale root detected by with_git_dir triggers a single retry in read_async.
			local outer, nested_path, init_nested = nested(true)
			backends.invalidate()
			local dir_probes = 0
			h.stub(util, "system_start", function(args, opts, cb)
				if vim.tbl_contains(args, "--absolute-git-dir") then
					dir_probes = dir_probes + 1
					if dir_probes == 1 then
						init_nested()
					end
				end
				return start(args, opts, cb)
			end)
			local r_tracked, r_err, r_repo = await(function(cb)
				backends.is_versioned_async(nested_path, cb)
			end)
			assert(
				r_tracked and r_repo and r_repo.root == outer.root .. "/inner" and dir_probes == 2,
				"is_versioned_async did not retry stale_root (" .. dir_probes .. "): " .. tostring(r_err)
			)
		end),
		h.case("test_core_discard_rechecks_ownership_after_index_preflight", function()
			local _, path, init = nested(true)
			h.defer(backends.invalidate)
			local tracked, err, repo = await(function(cb)
				backends.is_versioned_async(path, cb)
			end)
			assert(tracked, err)
			local util = require("lazyvcs.util")
			local start, changed = util.system_start, false
			h.stub(util, "system_start", function(args, opts, cb)
				if args[2] == "ls-files" and not changed then
					return start(args, opts, function(...)
						changed = true
						init()
						h.write_bytes(path, "local edit")
						cb(...)
					end)
				end
				return start(args, opts, cb)
			end)
			local restored, why = await(function(cb)
				backends.revert_file_async(path, cb, { confirmed_repo = repo, force_resolve = true })
			end)
			assert(changed and not restored and why:find("changed"), "discard used the parent Git index")
			assert(h.read_bytes(path) == "local edit", "discard overwrote the nested edit")
		end),
		h.case("test_core_discard_uses_the_verified_nested_git_root", function()
			local f, path = nested()
			h.defer(backends.invalidate)
			h.write_file(path, "local edit")
			local restored, err = await(function(cb)
				backends.revert_file_async(path, cb, { root = f.root })
			end)
			assert(restored, err)
			assert(vim.fn.readfile(path)[1] == "inner base", "discard used the cached outer index")
		end),
		h.case("test_core_concurrent_hunk_checks_in_one_directory_are_independent", function()
			local f = h.make_git_transfer_fixture()
			h.defer(backends.invalidate)
			local first = assert(backends.load_base(f.file1)).base_identity
			local second = assert(backends.load_base(f.file2)).base_identity
			for _, cancel in ipairs({ false, true }) do
				local a, b
				backends.validate_editable_base_async(f.file1, first, function(valid, err)
					a = { valid, err }
				end)
				local task = backends.validate_editable_base_async(f.file2, second, function(valid, err)
					b = { valid, err }
				end)
				if cancel then
					assert(task:kill())
				else
					backends.invalidate(f.file1)
				end
				ctx.wait_for_vcs(f.root, function()
					return a and (cancel or b)
				end, "concurrent hunk checks did not finish")
				assert(a[1], a[2])
				if cancel then
					assert(not b, "cancelled check delivered a result")
				else
					assert(b[1], b[2])
				end
			end
		end),
		h.case("test_core_pending_writes_wait_for_the_newest_repository_check", function()
			local outer = h.tempdir()
			local inner = outer .. "/inner"
			vim.fn.mkdir(inner, "p")
			local probes, reads, writes = {}, {}, {}
			h.defer(backends.invalidate)
			h.stub(require("lazyvcs.backends.git"), "probe_async", function(_, done)
				probes[#probes + 1] = done
			end)
			for i = 1, 3 do
				backends.resolve_async(inner, function(_, root)
					writes[i] = root or false
				end, { require_complete = true, force_resolve = true })
				backends.resolve_async(inner, function(_, root)
					reads[i] = root
				end, { revalidate = true })
				ctx.wait_for(function()
					return #probes == i
				end, "git probe did not start", 15000)
			end
			probes[2]({ root = inner })
			probes[1]({ root = outer })
			ctx.wait_for(function()
				return reads[1] and reads[2]
			end, "new confirmation blocked earlier readers", 15000)
			assert(reads[1] == outer and reads[2] == inner)
			assert(not next(writes), "a superseded check authorized a write")
			probes[3]({ root = inner })
			ctx.wait_for(function()
				return writes[1] ~= nil and writes[2] ~= nil and writes[3] ~= nil
			end, "the newest check did not release all writers", 15000)
			h.eq(writes, { inner, inner, inner })
		end),
		h.case("test_svn_untracked_file_cannot_validate_a_git_hunk_at_the_same_root", function()
			local f = h.make_svn_fixture()
			h.git_init(f.root)
			local path = f.root .. "/new.txt"
			h.write_file(path, "new file")
			h.defer(backends.invalidate)
			local base = assert(backends.load_base(path))
			assert(base.base_identity.untracked)
			assert(vim.uv.fs_rename(f.root .. "/.git", f.root .. "/.held-git"))
			local valid, err = await(function(cb)
				backends.validate_editable_base_async(path, base.base_identity, cb)
			end)
			assert(valid == false and err and err:find("base changed", 1, true), err or "SVN accepted a Git hunk")
			local svn = assert(await(function(cb)
				backends.load_diff_target_async({
					vcs = "svn",
					root = f.root .. "/.",
					relpath = "new.txt",
					section = "untracked",
				}, cb)
			end))
			assert(await(function(cb)
				backends.validate_editable_base_async(path, svn.base_identity, cb)
			end))
		end),
		h.case("test_svn_revalidation_keeps_nested_git_after_transient_probe_failure", function()
			local f = h.make_svn_fixture()
			local inner = vim.fs.normalize(f.root .. "/inner")
			vim.fn.mkdir(inner, "p")
			h.exec({ "git", "init" }, inner)
			local path = inner .. "/file.txt"
			h.write_file(path, "nested")
			backends.invalidate()
			local function resolve(opts)
				return await(function(cb)
					backends.resolve_async(path, cb, opts)
				end)
			end
			assert(select(2, resolve()) == inner)
			local git, svn = require("lazyvcs.backends.git"), require("lazyvcs.backends.svn")
			local probe, svn_probe = git.probe_async, svn.probe_async
			h.keep(git, "probe_async")
			h.keep(svn, "probe_async")
			local function fail(reason)
				return function(_, cb)
					local task = require("lazyvcs.backends.task").new(cb)
					vim.schedule(function()
						task:finish(nil, reason)
					end)
					return task
				end
			end
			for _, reason in ipairs({
				"Timed out after 30000ms",
				"spawn failed: EAGAIN",
				"fatal: cannot change to '/repo': Permission denied",
			}) do
				git.probe_async = fail(reason)
				local backend, root = resolve({ revalidate = true })
				assert(backend == git and root == inner, "transient Git probe replaced nested ownership")
				assert(select(2, backends.resolve_cached(path)) == inner)
			end
			svn.probe_async = fail("Timed out after 30000ms")
			assert(select(2, resolve({ revalidate = true })) == inner, "transient failures erased positive cache")
			git.probe_async = fail("fatal: not a git repository")
			assert(
				resolve({ revalidate = true }) == nil,
				"another backend's timeout kept a definitively rejected Git owner"
			)
			assert(backends.resolve_cached(path) == nil, "rejected Git owner remained cached")
			git.probe_async = probe
			assert(select(2, resolve({ revalidate = true })) == inner)
			svn.probe_async = svn_probe
			git.probe_async = fail("fatal: not a git repository")
			assert(select(2, resolve({ revalidate = true })) == f.root, "definitive failure kept stale nested owner")
			git.probe_async = fail("fatal: not a git repository")
			svn.probe_async = fail("E155007: not a working copy")
			assert(resolve({ revalidate = true }) == nil, "definitive failures retained a stale repository")
			git.probe_async = probe
			svn.probe_async = fail("Timed out after 30000ms")
			local outer, nested_path = nested()
			backends.invalidate(nested_path)
			assert(select(
				2,
				await(function(cb)
					backends.resolve_async(nested_path, cb)
				end)
			) == outer.root .. "/inner")
			assert(vim.uv.fs_rename(outer.root .. "/inner/.git", outer.root .. "/inner/.held-git"))
			assert(select(
				2,
				await(function(cb)
					backends.resolve_async(nested_path, cb, { revalidate = true })
				end)
			) == outer.root, "successful root change was hidden by another backend's timeout")
		end),
		h.case("test_svn_repository_failure_does_not_classify_path_words", function()
			for _, name in ipairs({ "timeout-service", "cancel-service", "truncated-service" }) do
				for _, asynchronous in ipairs({ true, false }) do
					local f, parent = h.make_svn_fixture(), h.tempdir()
					vim.fn.mkdir(parent .. "/srv", "p")
					local root = vim.fs.normalize(parent .. "/srv/" .. name)
					assert(vim.uv.fs_rename(f.root, root))
					local path = root .. "/sample.txt"
					local function load()
						if not asynchronous then
							return backends.load_base(path)
						end
						return await(function(cb)
							backends.load_base_async(path, cb)
						end)
					end
					backends.invalidate()
					assert(load())
					vim.fn.delete(root .. "/.svn", "rf")
					assert(load() == nil)
					assert(backends.resolve_cached(path) == nil, "path word blocked invalidation: /srv/" .. name)
				end
			end
		end),
		h.case("test_live_diff_refresh_redetects_nested_repository", function()
			h.setup()
			local f, path, init = nested(true)
			vim.cmd.edit(vim.fn.fnameescape(path))
			require("lazyvcs").open()
			ctx.wait_for(function()
				return require("lazyvcs.state").current() ~= nil
			end, "diff did not open", 15000)
			assert(require("lazyvcs.state").current().root == f.root)
			init()
			vim.cmd("LazyVCS diff refresh")
			ctx.wait_for(function()
				local s = require("lazyvcs.state").current()
				return s and not s.refresh_job
			end, "diff refresh did not complete", 15000)
			local s = assert(require("lazyvcs.state").current())
			assert(s.root == f.root .. "/inner", "explicit refresh kept outer repository")
			assert(s.base_lines[1] == "inner base")
			local function cache_outer()
				assert(vim.uv.fs_rename(f.root .. "/inner/.git", f.root .. "/inner/.held-git"))
				backends.invalidate(path)
				assert(select(
					2,
					await(function(cb)
						backends.resolve_async(path, cb)
					end)
				) == f.root)
				assert(vim.uv.fs_rename(f.root .. "/inner/.held-git", f.root .. "/inner/.git"))
			end
			cache_outer()
			vim.cmd("LazyVCS signs refresh")
			ctx.wait_for(function()
				return select(2, backends.resolve_cached(path)) == f.root .. "/inner"
			end, "signs refresh retained outer ownership", 15000)
			cache_outer()
			require("lazyvcs").source_control_open({ path = f.root .. "/inner" })
			vim.cmd("LazyVCS sidebar refresh")
			ctx.wait_for(function()
				return select(2, backends.resolve_cached(path)) == f.root .. "/inner"
			end, "sidebar refresh retained outer ownership", 15000)
			require("lazyvcs.source_control.native").close()
		end),
		h.case("test_core_resolution_revalidates_bufenter_without_cursor_probes", function()
			require("lazyvcs").setup({
				use_gitsigns = false,
				signs = { enabled = true },
				blame = { mode = "inline", persist = false },
			})
			local now = vim.uv.now()
			h.stub(vim.uv, "now", function()
				return now
			end)
			local f, path, init = nested(true)
			init()
			h.write_file(path, "one\ntwo\nthree\nfour\nfive\nsix")
			h.exec({ "git", "add", "." }, f.root .. "/inner")
			-- Exercise BufEnter independently of the initial signs read.
			vim.cmd("noautocmd edit " .. vim.fn.fnameescape(path))
			local resolve, checks = backends.resolve_async, 0
			h.stub(backends, "resolve_async", function(p, cb, opts)
				if p == path and opts and opts.revalidate then
					checks = checks + 1
				end
				return resolve(p, cb, opts)
			end)
			now = now + 4999
			vim.api.nvim_exec_autocmds("BufEnter", { buffer = 0 })
			assert(checks == 0, "BufEnter revalidated too early")
			now = now + 1
			assert(select(2, backends.resolve_cached(path)) == f.root, "positive cache expired on elapsed time")
			vim.api.nvim_exec_autocmds("BufEnter", { buffer = 0 })
			assert(checks == 1, "BufEnter did not revalidate at five seconds")
			ctx.wait_for(function()
				return select(2, backends.resolve_cached(path)) == f.root .. "/inner"
			end, "BufEnter kept stale repository ownership", 15000)
			local blame, signs = require("lazyvcs.blame"), require("lazyvcs.signs")
			blame.blame()
			assert(blame._test_inline_enabled(), "inline blame was not enabled")
			signs.refresh(0, true)
			ctx.wait_for(function()
				local view = blame._test_inline_state().views[vim.api.nvim_get_current_buf()]
				local state = signs._test_state().buffers[vim.api.nvim_get_current_buf()]
				return view and view.entries and state and state.loaded
			end, "inline blame and native signs did not load", 15000)
			local util = require("lazyvcs.util")
			local start, count = util.system_start, 0
			---@diagnostic disable-next-line: duplicate-set-field
			util.system_start = function(...)
				count = count + 1
				return start(...)
			end
			local ok, err = pcall(function()
				for line = 2, 6 do
					vim.api.nvim_win_set_cursor(0, { line, 0 })
					backends.resolve_cached(path)
					await(function(cb)
						backends.resolve_async(path, cb)
					end)
					vim.api.nvim_exec_autocmds("CursorMoved", { buffer = 0 })
				end
				local config = require("lazyvcs.config").get()
				vim.wait(math.max(config.blame.delay_ms, config.signs.debounce_ms) + 200, function()
					return false
				end, 10)
			end)
			util.system_start = start
			assert(ok, err)
			assert(count == 0, "cached cursor path started a process")
		end),
		h.case("test_core_failed_repository_read_invalidates_resolution", function()
			local f = h.make_git_fixture()
			backends.invalidate()
			assert(await(function(cb)
				backends.load_base_async(f.file, cb)
			end))
			vim.fn.delete(f.root .. "/.git", "rf")
			local value = await(function(cb)
				backends.load_base_async(f.file, cb)
			end)
			assert(value == nil)
			assert(backends.resolve_cached(f.file) == nil, "deleted repository remained cached")
			f = h.make_git_fixture()
			assert(await(function(cb)
				backends.load_base_async(f.file, cb)
			end))
			local git, util = require("lazyvcs.backends.git"), require("lazyvcs.util")
			local load, calls, failure = git.load_base_async, 0, "fatal: not a git repository"
			h.keep(git, "load_base_async")
			---@diagnostic disable-next-line: duplicate-set-field
			git.load_base_async = function(path, cb, opts)
				calls = calls + 1
				if calls > 1 then
					return load(path, cb, opts)
				end
				vim.schedule(util.safe_callback(function()
					cb(nil, failure)
				end))
				return {}
			end
			assert(await(function(cb)
				backends.load_base_async(f.file, cb)
			end))
			assert(calls == 2, "repository read did not retry exactly once")
			for _, reason in ipairs({ "Cancelled", "Timed out after 1ms", "Command output was truncated" }) do
				calls, failure = 0, reason
				assert(await(function(cb)
					backends.load_base_async(f.file, cb)
				end) == nil)
				assert(
					calls == 1 and backends.resolve_cached(f.file),
					"bounded command failure invalidated or retried resolution"
				)
			end
		end),
		h.case("test_svn_resolution_finds_working_copy_above_unversioned_directory", function()
			local f = h.make_svn_fixture()
			vim.fn.mkdir(f.root .. "/new/deep", "p")
			local path = f.root .. "/new/deep/file.txt"
			h.write_file(path, "new")
			local svn = require("lazyvcs.backends.svn")
			assert(svn.root(path) == f.root, "unversioned descendant hid working copy")
			local info = await(function(cb)
				svn.probe_async(path, cb)
			end)
			assert(info and info.root == f.root)
			backends.invalidate()
			local backend, root = await(function(cb)
				backends.resolve_async(f.root .. "/new/deep", cb)
			end)
			assert(backend and backend.name == "svn" and root == f.root)
			h.setup({ source_control = { remote_refresh = "manual" } })
			local native = require("lazyvcs.source_control.native")
			local ok, failure = pcall(function()
				require("lazyvcs").source_control_open({ path = f.root .. "/new/deep" })
				local state = assert(native._state())
				ctx.wait_for(function()
					return not state.lazyvcs_discovering and state.lazyvcs_repo_specs ~= nil
				end, "unversioned-directory sidebar discovery", 15000)
				assert(
					state.lazyvcs_repo_specs[1] and state.lazyvcs_repo_specs[1].root == f.root,
					"sidebar missed enclosing SVN working copy"
				)
			end)
			pcall(native.close)
			assert(ok, failure)
			local inner = f.root .. "/new/deep/inner"
			h.exec({ "svn", "checkout", h.file_url(f.repo), inner }, f.root)
			assert(svn.root(inner .. "/sample.txt") == inner, "ancestor search skipped nested working copy")
			assert(await(function(cb)
				svn.probe_async(inner .. "/sample.txt", cb)
			end).root == inner)
			local process, util = require("lazyvcs.backends.process"), require("lazyvcs.util")
			local probe, calls = process.bytes, 0
			---@diagnostic disable-next-line: duplicate-set-field
			process.bytes = function(args, _, cb)
				assert(args[3] == "--xml" and args[#args] == ".")
				calls = calls + 1
				vim.schedule(util.safe_callback(function()
					cb(nil, "permission denied", { code = 1 })
				end))
				return {}
			end
			ok, failure = pcall(function()
				local missing = await(function(cb)
					svn.probe_async(path, cb)
				end)
				assert(missing == nil and calls == 1, "SVN ancestor probing masked an unrelated error")
			end)
			process.bytes = probe
			assert(ok, failure)
			local called = false
			local task = svn.probe_async(path, function()
				called = true
			end)
			task:kill()
			vim.wait(100, function()
				return false
			end, 10)
			assert(not called, "cancelled SVN root probe delivered a result")
		end),
	}
end
