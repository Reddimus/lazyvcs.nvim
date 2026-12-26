-- These tests stub vim.uv file functions, whose Neovim 0.13 types are overloaded.
---@diagnostic disable: return-type-mismatch, need-check-nil
return function(ctx)
	local h, uv = ctx.helpers, vim.uv
	local function link(target, path, directory)
		local ok, err =
			uv.fs_symlink(target, path, vim.fn.has("win32") == 1 and directory and { junction = true } or nil)
		if not ok and vim.fn.has("win32") == 1 then
			error({ lazyvcs_skip = "administrative symlink unavailable: " .. tostring(err) }, 0)
		end
		assert(ok, err)
	end
	local function paths(f, comparison)
		local rows, err, finished
		local function done(value, why)
			rows, err, finished = value, why, true
		end
		if comparison then
			require("lazyvcs.backends.compare_svn").list(
				{ root = f.root, vcs = "svn", url = h.file_url(f.repo), revision = "1" },
				true,
				done
			)
		else
			require("lazyvcs.backends").changed_files_async(f.file, done)
		end
		ctx.wait_for(function()
			return finished
		end, "nested-owner discovery did not finish", 15000)
		assert(rows, err)
		local result = {}
		for _, row in ipairs(rows) do
			result[row.relpath or row.path] = true
		end
		return result
	end
	local function excludes_nested(f)
		for _, comparison in ipairs({ false, true }) do
			local found = paths(f, comparison)
			assert(not found["nested/child.txt"], "outer SVN discovery entered a nested repository")
			assert(found["sample.txt"], "parent change disappeared")
		end
	end
	local cases = {}
	for _, kind in ipairs({ "directory", "file", "link_directory", "link_file" }) do
		cases[#cases + 1] = h.case("test_svn_nested_git_admin_marker_" .. kind, function()
			local f = h.make_svn_fixture()
			local nested = f.root .. "/nested"
			if kind == "directory" then
				h.exec({ "git", "init", nested }, f.root)
			elseif kind == "link_directory" then
				local admin = h.tempdir() .. "/admin"
				h.exec({ "git", "init", "--separate-git-dir", admin, nested }, f.root)
				assert(uv.fs_unlink(nested .. "/.git"))
				link(admin, nested .. "/.git", true)
			else
				local seed = h.make_git_fixture()
				h.exec({ "git", "worktree", "add", "--detach", nested, "HEAD" }, seed.root)
				if kind == "link_file" then
					local pointer = h.tempdir() .. "/git-pointer"
					assert(uv.fs_rename(nested .. "/.git", pointer))
					link(pointer, nested .. "/.git", false)
				end
			end
			h.write_file(nested .. "/child.txt", "nested Git content\n")
			local native = vim.trim(h.exec({ "git", "rev-parse", "--show-toplevel" }, nested))
			local util = require("lazyvcs.util")
			assert(util.canonical_path(native) == util.canonical_path(nested), "fixture is not a native Git owner")
			excludes_nested(f)
		end)
	end
	cases[#cases + 1] = h.case("test_svn_nested_admin_dangling_and_wrong_kind_links_keep_ordinary_files", function()
		for _, marker in ipairs({ ".git", ".svn" }) do
			local f = h.make_svn_fixture()
			local nested = f.root .. "/ordinary"
			vim.fn.mkdir(nested, "p")
			h.write_file(nested .. "/child.txt", "ordinary content\n")
			local target = h.tempdir() .. "/target"
			if marker == ".svn" then
				h.write_file(target, "not a directory working copy\n")
			end
			link(target, nested .. "/" .. marker, false)
			assert(paths(f, false)["ordinary/child.txt"], "inert administrative link hid ordinary content")
		end
	end)
	cases[#cases + 1] = h.case("test_svn_nested_admin_lookup_does_not_follow_ordinary_directory_links", function()
		local f = h.make_svn_fixture()
		local outside = h.tempdir()
		h.write_file(outside .. "/foreign.txt", "foreign content\n")
		link(outside, f.root .. "/linked", true)
		local found = paths(f, false)
		assert(found.linked and not found["linked/foreign.txt"], "ordinary directory symlink was traversed")
	end)
	cases[#cases + 1] = h.case("test_svn_nested_admin_lookup_cancel_ignores_late_stat", function()
		local f = h.make_svn_fixture()
		local nested = f.root .. "/ordinary"
		vim.fn.mkdir(nested, "p")
		h.write_file(nested .. "/child.txt", "ordinary content\n")
		local stat, scan = uv.fs_stat, uv.fs_scandir
		local held, scans, completed = nil, 0, false
		uv.fs_stat = function(path, callback)
			if path == nested .. "/.git" and callback then
				held = callback
				return {}
			end
			return stat(path, callback)
		end
		uv.fs_scandir = function(path, callback)
			if path == nested then
				scans = scans + 1
			end
			return scan(path, callback)
		end
		local task = require("lazyvcs.backends.comparison").task()
		h.defer(function()
			uv.fs_stat, uv.fs_scandir = stat, scan
			task:kill()
		end)
		require("lazyvcs.backends.svn_untracked").expand(task, { root = f.root }, {
			{ path = nested, wc_item = "unversioned" },
		}, function()
			completed = true
		end)
		ctx.wait_for(function()
			return held
		end, "administrative marker stat did not start", 15000)
		task:kill()
		assert(held)(nil, { type = "directory" })
		vim.wait(30, function()
			return false
		end, 5)
		assert(not completed and scans == 0, "canceled administrative lookup continued discovery")
	end)

	local fs, file_paths = require("lazyvcs.file_io"), require("lazyvcs.backends.patch_path")
	local function lstat_entry(path)
		local failure, entry = h.await(function(callback)
			fs.fs_lstat(path, callback)
		end)
		return entry, failure
	end
	local function svn_git_fixture()
		local f = h.make_svn_fixture()
		vim.fn.mkdir(f.root .. "/sub", "p")
		h.exec({ "svn", "add", "sub" }, f.root)
		h.exec({ "svn", "commit", "-m", "Add sub directory" }, f.root)
		h.exec({ "git", "init", f.root .. "/sub" }, f.root)
		h.exec({ "git", "config", "user.name", "test" }, f.root .. "/sub")
		h.exec({ "git", "config", "user.email", "test@example.com" }, f.root .. "/sub")
		h.write_file(f.root .. "/sub/ordinary.txt", "OUTER_ORDINARY\n")
		return f
	end
	local function collect_patch(root, opts)
		require("lazyvcs.backends").invalidate()
		local out = {}
		out.task = require("lazyvcs").patch(vim.tbl_extend("force", {
			path = root,
			on_done = function(text, err)
				out.text, out.err, out.done = text, err, true
			end,
		}, opts or {}))
		return out
	end
	local function finish_patch(out)
		ctx.wait_for(function()
			return out.done
		end, "SVN patch administration alias check did not settle", 15000)
		return assert(out.text, out.err)
	end
	local function expand_svn(f, entries, opts)
		local common = require("lazyvcs.backends.comparison")
		return h.await(function(done)
			require("lazyvcs.backends.svn_untracked").expand(
				common.task(),
				{ root = f.root, vcs = "svn" },
				entries,
				done,
				opts
			)
		end, "svn_untracked.expand did not settle", 15000)
	end
	local function controlled_svn_alias()
		local f, realpath = svn_git_fixture(), uv.fs_realpath
		h.skip_if(
			uv.fs_stat(f.root .. "/sub/.GIT"),
			"controlled distinct-directory alias seam requires a case-sensitive fixture"
		)
		vim.fn.mkdir(f.root .. "/sub/.GIT/objects/aa", "p")
		h.write_file(f.root .. "/sub/.GIT/objects/aa/secret", "OWNED_GIT_ADMIN_NONCE\n")
		h.stub(uv, "fs_realpath", function(path, ...)
			return realpath(path == f.root .. "/sub/.git" and f.root .. "/sub/.GIT" or path, ...)
		end)
		return f
	end
	cases[#cases + 1] = h.case("test_svn_admin_alias_controlled_same_identity_excludes", function()
		local f = controlled_svn_alias()
		-- Seed entry check (svn status reports sub/.GIT and sub/ordinary.txt).
		local entries = require("lazyvcs.backends.xml").parse_status(h.exec({ "svn", "status", "--xml" }, f.root))
		local found, expand_err = expand_svn(f, entries)
		assert(found, expand_err)
		assert(vim.tbl_contains(found, "sub/ordinary.txt"), "ordinary file lost: " .. vim.inspect(found))
		for _, item in ipairs(found) do
			assert(not item:find(".GIT", 1, true), "controlled .GIT alias leaked into expand: " .. item)
		end

		-- selected_path targeting inside .GIT must return empty without walking.
		local selected_found, selected_err =
			expand_svn(f, entries, { selected_path = f.root .. "/sub/.GIT/objects/aa/secret" })
		assert(selected_found and #selected_found == 0, tostring(selected_err or vim.inspect(selected_found)))

		-- :LazyVCS patch omits .GIT/ files while keeping ordinary untracked files.
		local text = finish_patch(collect_patch(f.root))
		assert(text:find("+OUTER_ORDINARY", 1, true), "ordinary file lost from SVN patch")
		assert(not text:find("OWNED_GIT_ADMIN_NONCE", 1, true), ".GIT admin bytes leaked into SVN patch")
		assert(not text:find(".GIT/", 1, true), ".GIT path leaked into SVN patch")

		-- Unversioned directory scan() (both scandir and toward) also omits mixed-case .GIT alias children.
		local unver = f.root .. "/unver"
		vim.fn.mkdir(unver .. "/.GIT", "p")
		h.write_file(unver .. "/.GIT/head.txt", "NESTED_ADMIN_SECRET\n")
		h.write_file(unver .. "/keep.txt", "KEEP_UNVER\n")
		local prev_realpath = uv.fs_realpath
		h.stub(uv, "fs_realpath", function(path, ...)
			if path == unver .. "/.git" then
				return prev_realpath(unver .. "/.GIT", ...)
			end
			return prev_realpath(path, ...)
		end)
		local scanned, scan_err = expand_svn(f, { { path = "unver", wc_item = "unversioned" } })
		assert(scanned, scan_err)
		assert(vim.tbl_contains(scanned, "unver/keep.txt"), "ordinary child lost in scan")
		for _, item in ipairs(scanned) do
			assert(not item:find(".GIT", 1, true), "scandir leaked .GIT alias: " .. item)
		end
	end)
	cases[#cases + 1] = h.case("test_svn_admin_alias_distinct_uppercase_names_remain_ordinary", function()
		local f = svn_git_fixture()
		h.skip_if(
			uv.fs_stat(f.root .. "/sub/.GIT") or uv.fs_stat(f.root .. "/sub/.SVN"),
			"distinct uppercase ordinary names require a case-sensitive fixture"
		)
		vim.fn.mkdir(f.root .. "/sub/.GIT", "p")
		vim.fn.mkdir(f.root .. "/sub/.SVN", "p")
		h.write_file(f.root .. "/sub/.GIT/ordinary", "UPPER_GIT_ORDINARY\n")
		h.write_file(f.root .. "/sub/.SVN/ordinary", "UPPER_SVN_ORDINARY\n")
		assert(
			not file_paths.same(assert(lstat_entry(f.root .. "/sub/.git")), assert(lstat_entry(f.root .. "/sub/.GIT")))
		)
		local entries = require("lazyvcs.backends.xml").parse_status(h.exec({ "svn", "status", "--xml" }, f.root))
		local found, expand_err = expand_svn(f, entries)
		assert(found, expand_err)
		assert(
			vim.tbl_contains(found, "sub/.GIT/ordinary") and vim.tbl_contains(found, "sub/.SVN/ordinary"),
			"distinct uppercase directories dropped from expand: " .. vim.inspect(found)
		)
		for _, item in ipairs(found) do
			assert(not item:find("/.git/", 1, true), "lowercase .git leaked: " .. item)
		end
		local text = finish_patch(collect_patch(f.root))
		assert(
			text:find("+UPPER_GIT_ORDINARY", 1, true) and text:find("+UPPER_SVN_ORDINARY", 1, true),
			"distinct uppercase directories dropped from SVN patch"
		)
		assert(not text:find("/.git/", 1, true), "lowercase .git leaked into SVN patch")
	end)
	cases[#cases + 1] = h.case("test_svn_admin_alias_native_case_insensitive_administration", function()
		local f = svn_git_fixture()
		h.write_file(f.root .. "/sub/committed.txt", "OWNED_GIT_ADMIN_NONCE\n")
		h.exec({ "git", "add", "committed.txt" }, f.root .. "/sub")
		h.exec({ "git", "commit", "-m", "Seed git admin" }, f.root .. "/sub")
		assert(uv.fs_unlink(f.root .. "/sub/committed.txt"))
		assert(uv.fs_rename(f.root .. "/sub/.git", f.root .. "/sub/admin-temporary"))
		assert(uv.fs_rename(f.root .. "/sub/admin-temporary", f.root .. "/sub/.GIT"))
		local upper = assert(lstat_entry(f.root .. "/sub/.GIT"))
		local lower, err = lstat_entry(f.root .. "/sub/.git")
		if not lower and tostring(err):match("^ENOENT:") then
			assert(uv.fs_rename(f.root .. "/sub/.GIT", f.root .. "/sub/.git"))
			error({ lazyvcs_skip = "native filesystem does not alias .GIT and .git" }, 0)
		end
		assert(lower and file_paths.same(lower, upper), err or "administration alias identity is unverifiable")
		local status_xml = h.exec({ "svn", "status", "--xml" }, f.root)
		assert(status_xml:find(".GIT", 1, true), "native SVN did not expose the .GIT alias fixture")
		local entries = require("lazyvcs.backends.xml").parse_status(status_xml)
		local found, expand_err = expand_svn(f, entries)
		assert(found, expand_err)
		assert(vim.tbl_contains(found, "sub/ordinary.txt"), "ordinary file lost")
		for _, item in ipairs(found) do
			assert(not item:find(".GIT", 1, true), "native .GIT alias leaked into expand: " .. item)
		end
		local text = finish_patch(collect_patch(f.root))
		assert(text:find("+OUTER_ORDINARY", 1, true), "ordinary file lost from SVN patch")
		assert(not text:find(".GIT/", 1, true), "native .GIT alias leaked into SVN patch")
	end)
	cases[#cases + 1] = h.case("test_svn_admin_alias_identity_error_and_cancel", function()
		local f = controlled_svn_alias()
		local original_lstat = fs.fs_lstat
		h.scoped(function()
			h.stub(fs, "fs_lstat", function(path, cb)
				if path == f.root .. "/sub/.GIT" then
					return original_lstat(path, function(_, entry)
						cb("EACCES: owned fixture denied", entry)
					end)
				end
				return original_lstat(path, cb)
			end)
			local out = collect_patch(f.root)
			ctx.wait_for(function()
				return out.done
			end, "SVN patch alias error did not settle", 15000)
			assert(not out.text and out.err, "unverified SVN administration alias published a patch")
		end)()

		local held, completed = nil, false
		h.scoped(function()
			h.stub(fs, "fs_lstat", function(path, cb)
				if path == f.root .. "/sub/.GIT" then
					return original_lstat(path, function(err, entry)
						held = function()
							cb(err, entry)
						end
					end)
				end
				return original_lstat(path, cb)
			end)
			local task = require("lazyvcs.backends.comparison").task()
			h.defer(function()
				task:kill()
			end)
			require("lazyvcs.backends.svn_untracked").expand(task, { root = f.root, vcs = "svn" }, {
				{ path = "sub/.GIT", wc_item = "unversioned" },
			}, function()
				completed = true
			end)
			ctx.wait_for(function()
				return held ~= nil or completed
			end, "SVN alias identity check did not start", 15000)
			assert(held, "SVN alias identity check did not pause")
			task:kill()
			held()
			vim.wait(30, function()
				return completed
			end, 5)
			assert(not completed and not task:is_active(), "canceled SVN alias lookup delivered late result")
		end)()
	end)
	cases[#cases + 1] = h.case("test_svn_admin_alias_dangling_and_loop_symlinks_do_not_fail", function()
		local f = h.make_svn_fixture()
		h.skip_if(uv.fs_stat(f.root .. "/.SVN"), "dangling/loop .SVN links require a case-sensitive filesystem")
		h.write_file(f.root .. "/ordinary.txt", "OUTER_ORDINARY\n")
		local linked, err = uv.fs_symlink(f.root .. "/missing-target", f.root .. "/.SVN")
		h.skip_if(not linked, "symlink creation unavailable: " .. tostring(err))
		local patch_text = finish_patch(collect_patch(f.root))
		assert(patch_text:find("+OUTER_ORDINARY", 1, true), "ordinary file lost with dangling .SVN link")
		assert(not patch_text:find(".SVN", 1, true), "dangling .SVN link was exported as file content")

		assert(uv.fs_unlink(f.root .. "/.SVN"))
		assert(uv.fs_symlink(".SVN", f.root .. "/.SVN"))
		local task = require("lazyvcs.backends.comparison").task()
		h.defer(function()
			task:kill()
		end)
		local found, expand_err = h.await(function(done)
			require("lazyvcs.backends.svn_untracked").expand(task, { root = f.root, vcs = "svn" }, {
				{ path = ".SVN", wc_item = "unversioned" },
				{ path = "ordinary.txt", wc_item = "unversioned" },
			}, done)
		end, "SVN expand with .SVN symlink loop did not settle", 15000)
		assert(found and not expand_err, tostring(expand_err))
		assert(vim.tbl_contains(found, "ordinary.txt"))
		assert(vim.tbl_contains(found, ".SVN"))
		local loop_patch = finish_patch(collect_patch(f.root))
		assert(loop_patch:find("+OUTER_ORDINARY", 1, true), "ordinary file lost with .SVN symlink loop")
	end)
	return cases
end
