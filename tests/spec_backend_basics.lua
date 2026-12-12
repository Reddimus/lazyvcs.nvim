-- Backend loading, parsers, and path resolution for Git and SVN.
return function(ctx)
	local h, wait_for = ctx.helpers, ctx.wait_for
	local eq = h.eq
	local git, svn = require("lazyvcs.backends.git"), require("lazyvcs.backends.svn")
	local blame_lines = {
		"     7 alice        2026-04-01 12:34:56 +0000 (Wed, 01 Apr 2026) line one",
		"    12 bob          2026-04-02 12:34:56 +0000 (Wed, 01 Apr 2026) line two",
		"      -          -                                            -     local line",
	}

	-- Loads `fixture.file` through `backend` and checks its name, label, and base bytes.
	local function check_load(backend, fixture, name, label, bytes)
		local info = assert(backend.load(fixture.file))
		eq({ info.name, info.base_label, info.base_bytes }, { name, label, bytes })
		return info
	end

	return {
		h.case("test_svn_xml_parses_info_status_list_and_entities", function()
			local xml = require("lazyvcs.backends.xml")
			eq(xml.decode("A&amp;B &lt;x&gt; &quot;q&quot; &apos;s&apos; &#65; &#x42;"), "A&B <x> \"q\" 's' A B")
			local info = assert(xml.parse_info([[
				<info>
				  <entry kind="dir" path="proj&amp;ect" revision="12">
				    <url>https://example.test/svn/proj&amp;ect/trunk</url>
				    <repository><root>https://example.test/svn/proj&#101;ct</root></repository>
				  </entry>
				</info>
			]]))
			eq({ info.kind, info.path, info.revision }, { "dir", "proj&ect", "12" })
			eq(info.url, "https://example.test/svn/proj&ect/trunk")
			eq(info.root, "https://example.test/svn/project")
			eq(
				xml.parse_status([[
				<status><target path=".">
				  <entry path="src/a&amp;b.txt">
				    <wc-status item="modified" props="modified" revision="7" tree-conflicted="true" switched="true" copied="true"/>
				    <repos-status item="deleted" props="none"/>
				  </entry>
				</target></status>
			]]),
				{
					{
						path = "src/a&b.txt",
						wc_item = "modified",
						wc_props = "modified",
						repos_item = "deleted",
						repos_props = "none",
						revision = "7",
						tree_conflicted = true,
						switched = true,
						copied = true,
						file_external = false,
					},
				}
			)
			eq(
				xml.parse_list([[
				<lists><list path="https://example.test/svn/branches">
				  <entry kind="dir">
				    <name>release&amp;next/</name>
				    <commit revision="19">
				      <author>Ada &lt;ada@example.test&gt;</author>
				      <date>2026-07-27T12:00:00.000000Z</date>
				    </commit>
				  </entry>
				  <entry kind="file"><name>ignored.txt</name></entry>
				</list></lists>
			]]),
				{
					{
						name = "release&next",
						revision = "19",
						author = "Ada <ada@example.test>",
						date = "2026-07-27T12:00:00.000000Z",
					},
				}
			)
		end),
		h.case("test_git_backend", function()
			check_load(git, h.make_git_fixture(), "git", "INDEX", "one\ntwo\nthree\n")
		end),
		h.case("test_svn_backend", function()
			check_load(svn, h.make_svn_fixture(), "svn", "BASE", "one\ntwo\nthree\n")
		end),
		h.case("test_svn_backend_added_file_uses_empty_base", function()
			local fixture = h.make_svn_added_fixture()
			eq(check_load(svn, fixture, "svn", "EMPTY", "").tracked, true)
			local base = assert(svn.load_base(fixture.file))
			eq({ base.base_label, base.base_bytes }, { "EMPTY", "" })
			local result, err = h.await(function(done)
				svn.load_base_async(fixture.file, done)
			end, "SVN added file base should load asynchronously")
			eq(err, nil)
			eq({ result.base_label, result.base_bytes }, { "EMPTY", "" })
		end),
		h.case("test_svn_added_file_blame_uses_uncommitted_lines", function()
			local fixture = h.make_svn_added_fixture()
			local uncommitted = { "Uncommitted line", "Uncommitted line" }
			eq(svn.parse_blame_metadata(assert(svn.blame_lines(fixture.file))), uncommitted)
			local lines, err = h.await(function(done)
				svn.blame_lines_async(fixture.file, done)
			end, "SVN added file blame should load asynchronously")
			eq(err, nil)
			eq(svn.parse_blame_metadata(lines), uncommitted)
		end),
		h.case("test_svn_status_and_blame_parsers", function()
			local items = svn.parse_status(
				[[<status><target path=".">
<entry path="src/changed.lua"><wc-status item="modified" props="none"/></entry>
<entry path="src/added.lua"><wc-status item="added" props="none"/></entry>
<entry path="scratch.txt"><wc-status item="unversioned" props="none"/></entry>
</target></status>]],
				"/tmp/wc"
			)
			eq(#items, 3)
			eq({ items[1].status, items[1].label, items[1].path }, { "M", "modified", "src/changed.lua" })
			eq(items[1].absolute_path, "/tmp/wc/src/changed.lua")
			eq(items[3].label, "untracked")
			eq(
				svn.parse_blame_metadata(blame_lines),
				{ "     7           alice 2026-04-01", "    12             bob 2026-04-02", "Uncommitted line" }
			)
			eq(svn.parse_blame_entries(blame_lines), {
				{ revision = "7", full_revision = "7", author = "alice", date = "2026-04-01", backend = "svn" },
				{ revision = "12", full_revision = "12", author = "bob", date = "2026-04-02", backend = "svn" },
				{ revision = "-", full_revision = "-", author = "-", date = "-", backend = "svn", uncommitted = true },
			})
		end),
		h.case("test_git_blame_parser", function()
			local entries = git.parse_blame_entries({
				"0123456789abcdef0123456789abcdef01234567 1 1 1",
				"author Alice Example",
				"author-time 1775000000",
				"summary Add first line",
				"filename sample.txt",
				"\tline one",
				"0000000000000000000000000000000000000000 2 2 1",
				"author Not Committed Yet",
				"author-time 1775000100",
				"summary Not Committed Yet",
				"filename sample.txt",
				"\tlocal line",
			})
			eq(entries[1].revision, "01234567")
			eq(entries[1].full_revision, "0123456789abcdef0123456789abcdef01234567")
			eq(
				{ entries[1].author, entries[1].summary, entries[1].backend },
				{ "Alice Example", "Add first line", "git" }
			)
			eq({ entries[2].revision, entries[2].uncommitted }, { "-", true })
		end),
		h.case("test_svn_async_blame_cancels_active_child_process", function()
			h.require_svn("svn not installed — SVN tests skipped")
			local jobs, util = require("lazyvcs.source_control.jobs"), require("lazyvcs.util")
			local start = util.system_start
			local path = h.tempdir() .. "/cancel-blame.txt"
			h.write_file(path, "line\n")
			local handles, callbacks = {}, {}
			h.stub(util, "system_start", function(args, opts, on_exit)
				if opts.cwd ~= vim.fs.dirname(path) then
					return start(args, opts, on_exit)
				end
				local handle = {
					args = args,
					killed = false,
					kill = function(self)
						self.killed = true
					end,
				}
				handles[#handles + 1] = handle
				callbacks[#callbacks + 1] = on_exit
				return handle
			end)

			local completed = false
			local job = svn.blame_lines_async(path, function()
				completed = true
			end)
			wait_for(function()
				return callbacks[1] ~= nil
			end, "SVN discovery did not start", ctx.async_timeout_ms)
			assert(vim.tbl_contains(handles[1].args, "--xml") and handles[1].args[#handles[1].args] == ".")
			callbacks[1]({
				stdout = '<info><entry kind="dir"><wc-info><wcroot-abspath>'
					.. vim.fs.dirname(path):gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;")
					.. "</wcroot-abspath></wc-info></entry></info>",
				code = 0,
			})
			eq(#handles, 2)
			callbacks[2]({ stdout = "", code = 0 })
			eq(#handles, 3)
			callbacks[3]({
				stdout = '<info><entry kind="file" revision="1"><url>file:///fixture/sample.txt</url><wc-info><schedule>normal</schedule></wc-info></entry></info>',
				code = 0,
			})
			eq(#handles, 4)
			assert(vim.tbl_contains(handles[4].args, "blame"), "fixture did not reach svn blame")
			-- Other buffers share this single worker and can already be queued when
			-- cancellation completes. The mock must not capture their real processes.
			local other_done, other_started = false, false
			jobs.command({ root = h.tempdir(), vcs = "svn" }, "buffer", { "svn", "--version", "--quiet" }, {
				start = function(args, opts, done)
					other_started = true
					return start(args, opts, done)
				end,
			}, function(result, failure)
				assert(result and not failure, failure)
				other_done = true
			end)
			job:kill()
			assert(handles[4].killed, "active svn blame child process should be killed")
			assert(not other_started, "worker released before physical completion")
			callbacks[4]({
				stdout = "     1 alice        2026-04-01 12:34:56 +0000 (Wed, 01 Apr 2026) line\n",
				code = 0,
			})
			eq(completed, false)
			local released = false
			jobs.command({ root = vim.fs.dirname(path), vcs = "svn" }, "buffer", { "worker-probe" }, {
				start = function(_, _, done)
					released = true
					done({ code = 0, stdout = "", stderr = "" })
					return {}
				end,
			})
			wait_for(function()
				return released and other_done
			end, "cancelled svn blame kept its scheduler worker", ctx.async_timeout_ms)
		end),
		h.case("test_relpath_rejects_unverified_entries", function()
			local util = require("lazyvcs.util")
			local root = h.tempdir()
			eq(util.relpath(root, root .. "/a.txt"), "a.txt")
			eq(util.relpath(root, root .. "/sub/a.txt"), "sub/a.txt")
			local relative, err = util.relpath(root, root .. "-other/a.txt")
			eq(relative, nil)
			assert(err and not err:find("\n"), "membership failure should explain the refusal on one line")
			eq(util.relpath("", root .. "/a.txt"), nil)
			eq(util.relpath(root .. "/missing-root", root .. "/a.txt"), nil)
		end),
		h.case("test_svn_and_git_reads_distinguish_stale_roots_from_outside_entries", function()
			h.require_svn()
			local root, path = h.tempdir(), h.tempdir() .. "/sample.txt"
			for _, read in ipairs({ git.load_base_async, svn.load_base_async, git.blame_lines_async }) do
				local function load(cached)
					return h.await(function(done)
						read(path, done, { root = cached })
					end)
				end
				local value, err, extra = load(root .. "/missing")
				assert(not value and err and extra and extra.code == "stale_root")
				value, err, extra = load(root)
				assert(not value and err:find("outside root", 1, true) and not extra)
			end
		end),
		h.case("test_backend_resolves_directory_arguments", function()
			local fixture = h.make_git_fixture()
			local backends = require("lazyvcs.backends")
			backends.invalidate()
			-- Callers pass directories too (buffer_ops falls back to the cwd for non-file
			-- buffers). Resolving via dirname probed the PARENT, so a repo root reported
			-- "no working copy found".
			local backend, root = backends.resolve(fixture.root)
			assert(backend, "a repository root directory should resolve to a backend")
			eq(backend.name, "git")
			assert(root and root ~= "", "resolving a directory should yield a root")
			-- A file inside it must resolve to the same backend and root.
			local file_backend, file_root = backends.resolve(fixture.file)
			assert(file_backend, "a file inside a repository should resolve to a backend")
			eq({ file_backend.name, file_root }, { "git", root })
		end),
		h.case("test_git_status_decodes_quoted_paths", function()
			local items = assert(git.parse_status("?? café.txt\0 M a -> b.txt\0R  new.txt\0old.txt\0", "/repo"))
			eq(#items, 3)
			eq({ items[1].path, items[2].path, items[3].path }, { "café.txt", "a -> b.txt", "new.txt" })
		end),
	}
end
