-- Git hunk staging for the signs engine. A hunk is staged by patching the index
-- blob its signs were diffed against with `git apply --cached`, so the staged
-- text is what the buffer shows (saved or not) and the worktree is untouched.
-- Unstaging restores HEAD's lines for the staged hunk at the cursor.
local backends = require("lazyvcs.backends")
local compare_text = require("lazyvcs.compare_text")
local compat = require("lazyvcs.compat")
local config = require("lazyvcs.config")
local diff = require("lazyvcs.diff")
local confirm = require("lazyvcs.source_control.confirm")
local util = require("lazyvcs.util")
local M = {}

local BOM = "\239\187\191"
local running = {}

local function git(selection, args, opts, callback)
	return require("lazyvcs.backends.process").start(
		args,
		vim.tbl_extend("force", { cwd = selection.canonical, text = false, git_selection = selection }, opts or {}),
		util.safe_callback(callback)
	)
end

-- Blobs above signs.max_file_bytes cannot have signs, but HEAD's may be larger.
local function blob_limit()
	return math.max(4 * 1024 * 1024, config.get().signs.max_file_bytes + 1)
end

local function warn(prefix, err)
	util.notify(prefix .. (tostring(err or "unknown error"):gsub("%s*[\r\n]+%s*", "; ")), vim.log.levels.WARN)
end

-- Git's C-style quoting, for names with control, quote or non-ASCII bytes.
local function quote_path(name)
	if not name:find('[%c"\\\128-\255]') then
		return name
	end
	local escapes = {
		["\a"] = "\\a",
		["\b"] = "\\b",
		["\t"] = "\\t",
		["\n"] = "\\n",
		["\v"] = "\\v",
		["\f"] = "\\f",
		["\r"] = "\\r",
		['"'] = '\\"',
		["\\"] = "\\\\",
	}
	return '"'
		.. name:gsub('[%c"\\\128-\255]', function(char)
			return escapes[char] or string.format("\\%03o", char:byte())
		end)
		.. '"'
end

-- Lines with their terminators, as Git and xdiff split them. Plain finds keep
-- this linear: an unanchored pattern for the last line is quadratic in its length.
local function split_raw(bytes)
	local lines, start = {}, 1
	while true do
		local stop = bytes:find("\n", start, true)
		if not stop then
			break
		end
		lines[#lines + 1] = bytes:sub(start, stop)
		start = stop + 1
	end
	if start <= #bytes then
		lines[#lines + 1] = bytes:sub(start)
	end
	return lines
end

-- A line patch needs the decoded base to map one to one onto the blob's lines.
local function index_lines(bytes, base, profile)
	if profile.fileformat == "mac" then
		return nil, "Hunk staging does not support Mac line endings"
	end
	if bytes:find("\0", 1, true) then
		return nil, "Git stores this file as binary; stage it from the sidebar"
	end
	local bom = base.bom and bytes:sub(1, #BOM) == BOM and BOM or ""
	local lines = split_raw(bytes:sub(#bom + 1))
	if #lines ~= #base.lines or base.eof_marker then
		return nil, "The index lines do not match this buffer's lines; stage the file from the sidebar"
	end
	return lines, bom
end

local function patch_text(relpath, old, new)
	local hunks = compat.diff(old, new, { result_type = "unified", ctxlen = 3 })
	if type(hunks) ~= "string" or hunks == "" then
		return nil
	end
	local a, b = quote_path("a/" .. relpath), quote_path("b/" .. relpath)
	return string.format("diff --git %s %s\n--- %s\n+++ %s\n", a, b, a, b) .. hunks
end

-- Index blob bytes for the base the signs were computed from. Filtered bases
-- and checkout-expanded ident blobs differ from raw index bytes and cannot be patched.
local function read_index(path, snapshot, callback)
	local identity = snapshot.base_identity
	backends.validate_editable_base_async(
		path,
		identity,
		util.safe_callback(function(valid, err)
			if not valid then
				return callback(nil, err)
			end
			if identity.filter then
				return callback(nil, "Git filters this file; stage or unstage it from the sidebar")
			end
			git(
				snapshot.git_selection,
				{ "git", "cat-file", "blob", identity.oid },
				{ output_limit_bytes = blob_limit() },
				function(result, read_err)
					if not result or result.stdout_truncated then
						return callback(nil, read_err or "Index blob is too large")
					end
					-- Only a base Git filtered on checkout carries a hash; any other base
					-- was read from this very blob.
					if identity.content and vim.fn.sha256(vim.base64.encode(result.stdout)) ~= identity.content then
						return callback(nil, "Git expands keywords in this file; stage it from the sidebar")
					end
					callback(result.stdout)
				end
			)
		end),
		{ git_selection = snapshot.git_selection }
	)
end

-- HEAD's blob for relpath and its oid, or nil and why there is nothing to restore.
local function read_head(snapshot, callback)
	local selection, relpath = snapshot.git_selection, snapshot.base_identity.relpath
	git(selection, { "git", "symbolic-ref", "-q", "HEAD" }, nil, function(sym_result, sym_err, sym_raw)
		local sym_ref
		if sym_result then
			if sym_result.stdout_truncated or sym_result.stderr_truncated then
				return callback(nil, "HEAD reference output was truncated")
			end
			sym_ref = vim.trim(sym_result.stdout)
			if sym_ref == "" or sym_ref:find("[\r\n%z]") then
				return callback(nil, "HEAD has no commit to unstage to")
			end
		elseif
			sym_raw
			and sym_raw.code == 1
			and (sym_raw.signal or 0) == 0
			and not sym_raw.stdout_truncated
			and not sym_raw.stderr_truncated
		then
			sym_ref = "HEAD"
		else
			return callback(nil, sym_err)
		end
		local query = {
			"git",
			"-c",
			"core.warnAmbiguousRefs=false",
			"rev-parse",
			"--git-common-dir",
			"--revs-only",
			sym_ref .. "^{commit}",
			"--symbolic-full-name",
			sym_ref,
		}
		git(selection, query, nil, function(result, err)
			if not result then
				return callback(nil, err)
			end
			-- Only the directory may contain newlines. Detached HEAD has no branch.
			local output = vim.fn.has("win32") == 1 and result.stdout:gsub("\r\n", "\n") or result.stdout
			local common, revision, ref = output:match("^(.+)\n(%x+)\n([^\n]+)\n$")
			if not revision or ref ~= sym_ref then
				return callback(nil, "HEAD has no commit to unstage to")
			end
			if vim.fn.has("win32") == 1 then
				common = common:gsub("\\", "/")
			end
			if common:sub(1, 1) ~= "/" and not (vim.fn.has("win32") == 1 and common:match("^%a:/")) then
				local base = selection.canonical == "/" and "" or selection.canonical:gsub("/+$", "")
				common = base .. "/" .. common
			end
			local dir = selection.directory
			local seen_refs, refs = {}, {}
			local function add_ref(path)
				if not seen_refs[path] then
					seen_refs[path] = true
					refs[#refs + 1] = path
				end
			end
			local function ref_path(name)
				if name:match("^refs/bisect/") or name:match("^refs/worktree/") or name:match("^refs/rewritten/") then
					return dir .. "/" .. name
				end
				return common .. "/" .. name
			end
			add_ref(dir .. "/HEAD")
			add_ref(dir .. "/reftable/tables.list")
			if common ~= dir then
				add_ref(common .. "/reftable/tables.list")
			end
			local function load_blob()
				if ref ~= "HEAD" then
					add_ref(ref_path(ref))
					add_ref(common .. "/packed-refs")
				end
				if snapshot.refs and not vim.deep_equal(snapshot.refs, refs) then
					return callback(nil, "HEAD changed while confirmation was open")
				end
				snapshot.refs = refs
				local args = { "git", "--literal-pathspecs", "ls-tree", "-z", revision, "--", relpath }
				git(selection, args, nil, function(listing, list_err)
					if not listing then
						return callback(nil, list_err)
					end
					if listing.stdout == "" then
						return callback(nil, "This file is new in the index; unstage it with gu in the sidebar")
					end
					local mode, kind, oid, name = listing.stdout:match("^(%d+) (%S+) (%x+)\t([^%z]+)%z$")
					if name ~= relpath or kind ~= "blob" or (mode ~= "100644" and mode ~= "100755") then
						return callback(nil, "HEAD has no regular file at this path; unstage it from the sidebar")
					end
					git(
						selection,
						{ "git", "cat-file", "blob", oid },
						{ output_limit_bytes = blob_limit() },
						function(blob, read_err)
							if not blob or blob.stdout_truncated then
								return callback(nil, read_err or "HEAD blob is too large")
							end
							if blob.stdout:find("\0", 1, true) then
								return callback(nil, "Git stores this file as binary; unstage it from the sidebar")
							end
							callback(blob.stdout, nil, oid)
						end
					)
				end)
			end
			-- Watch every intermediate symbolic ref (both textual loose symrefs and
			-- core.preferSymlinkRefs OS symlinks) asynchronously under a deadline.
			local Task = require("lazyvcs.backends.task")
			local symref_task = Task.new(function(ok, sym_err)
				if not ok then
					return callback(nil, sym_err or "HEAD reference check timed out")
				end
				load_blob()
			end)
			local limit = require("lazyvcs.backends.executable").TIMEOUT_MS
			if limit and limit > 0 then
				symref_task:set_deadline(math.min(math.ceil(limit), 2147483646), "HEAD reference check timed out")
			end
			util.walk_async(symref_task, function(read)
				local path, visited = dir .. "/HEAD", {}
				for _ = 1, 16 do
					local lstat, lstat_err = read(vim.uv.fs_lstat, path)
					if not lstat then
						if lstat_err and not (lstat_err:match("^ENOENT") or lstat_err:match("^ENOTDIR")) then
							error(lstat_err, 0)
						end
						return true
					end
					local target
					if lstat.type == "link" then
						local link, rl_err = read(vim.uv.fs_readlink, path)
						if not link then
							if rl_err and not (rl_err:match("^ENOENT") or rl_err:match("^ENOTDIR")) then
								error(rl_err, 0)
							end
							return true
						end
						if link:sub(1, 5) == "refs/" then
							target = link
						end
					end
					if not target and (lstat.type == "file" or lstat.type == "link") then
						local bytes, rerr = read(function(file, cb)
							require("lazyvcs.fs").read_file_async(symref_task, file, 65536, function(raw, e)
								cb(e, raw)
							end)
						end, path)
						if rerr and not (rerr:match("^ENOENT") or rerr:match("^ENOTDIR")) then
							error(rerr, 0)
						end
						target = bytes and bytes:match("^ref:%s*([^\r\n]+)")
					elseif not target then
						return true
					end
					target = target and vim.trim(target)
					if
						not target
						or target == ""
						or target == "refs/heads/.invalid"
						or target:find("%z")
						or visited[target]
					then
						return true
					end
					visited[target] = true
					path = ref_path(target)
					add_ref(path)
				end
				return true
			end, function(ok)
				symref_task:finish(ok)
			end)
		end)
	end)
end

-- The index text with each selected hunk's lines taken from the buffer and
-- encoded the way the index stores them.
local function staged_text(bytes, snapshot, selected, profile)
	local base, current = snapshot.base_text, snapshot.current_text
	if current.eof_marker then
		return nil, "Hunk staging does not support end-of-file markers"
	end
	local lines, bom = index_lines(bytes, base, profile)
	if not lines then
		return nil, bom
	end
	local separator = "\n"
	if profile.fileformat == "dos" then
		-- A CRLF index keeps CRLF; LF covers autocrlf and eol attributes.
		for _, line in ipairs(lines) do
			if line:sub(-1) == "\n" then
				separator = line:sub(-2) == "\r\n" and "\r\n" or "\n"
				if separator == "\n" then
					break
				end
			end
		end
	end
	local encoding = snapshot.base_identity.base_encoding or profile.fileencoding
	local line_profile = { fileencoding = encoding, fileformat = "unix", bomb = false, binary = false }
	local records = #current.lines - ((not current.eol and current.lines[#current.lines] == "") and 1 or 0)
	local current_eol = current.eol or records < #current.lines
	local out, expected, eol, next_line = {}, {}, base.eol, 1
	local function keep(last)
		for i = next_line, last do
			out[#out + 1], expected[#expected + 1] = lines[i], base.lines[i]
			eol = i < #lines or base.eol
		end
	end
	local function has_lines_after(index, pos)
		for j = index + 1, #selected do
			local item = selected[j]
			local item_first = item.base_count > 0 and item.base_start or item.base_start + 1
			if item_first > pos or item.current_count > 0 then
				return true
			end
			pos = item_first + item.base_count
		end
		return pos <= #lines
	end
	for hunk_index, hunk in ipairs(selected) do
		local first = hunk.base_count > 0 and hunk.base_start or hunk.base_start + 1
		keep(first - 1)
		next_line = first + hunk.base_count
		if hunk.current_count > 0 then
			local last = math.min(hunk.current_start + hunk.current_count - 1, records)
			local tail_follows = has_lines_after(hunk_index, next_line)
			for i = hunk.current_start, last do
				local line = { lines = { current.lines[i] }, eol = false, empty = false }
				local encoded, err = compare_text.encode_file(line, line_profile, math.huge)
				if not encoded then
					return nil, err
				end
				eol = i < records or tail_follows or current_eol
				out[#out + 1], expected[#expected + 1] = encoded .. (eol and separator or ""), current.lines[i]
			end
		end
	end
	keep(#lines)
	local text = bom .. table.concat(out)
	-- Read the result back as the signs engine would: it must be the base with
	-- exactly these hunks from the buffer.
	local decode_profile = vim.tbl_extend("force", profile, { fileencoding = encoding })
	local decoded = compare_text.decode(text, decode_profile, math.huge)
	if not decoded or not vim.deep_equal(decoded.lines, expected) or (#expected > 0 and decoded.eol ~= eol) then
		return nil, "Could not build an exact patch for this hunk"
	end
	return text
end

-- Index rows shown at buffer `row`: a change's base rows, else the aligned row.
local function index_rows(hunks, row)
	local delta = 0
	for _, hunk in ipairs(hunks) do
		if hunk.current_count > 0 and row >= hunk.current_start and row < hunk.current_start + hunk.current_count then
			-- Added lines have no index rows: an empty range after base_start.
			local start = hunk.base_start + (hunk.base_count > 0 and 0 or 1)
			return start, start + hunk.base_count - 1
		end
		if row < hunk.current_start + (hunk.current_count == 0 and 1 or 0) then
			break
		end
		delta = delta + hunk.base_count - hunk.current_count
	end
	return row + delta, row + delta
end

-- Hunks shown between rows first and last; only the first one for the cursor.
local function overlapping(hunks, first, last, range)
	local selected = {}
	for _, hunk in ipairs(hunks) do
		if diff.hunk_anchor(hunk) <= last and diff.hunk_last_line(hunk) >= first then
			selected[#selected + 1] = hunk
			if not range then
				break
			end
		end
	end
	return selected
end

-- HEAD's lines back in place of each selected staged hunk.
local function unstaged_text(index, head, selected)
	local lines, head_lines, out, next_line = split_raw(index), split_raw(head), {}, 1
	for _, hunk in ipairs(selected) do
		local first = hunk.current_count > 0 and hunk.current_start or hunk.current_start + 1
		for i = next_line, first - 1 do
			out[#out + 1] = lines[i]
		end
		for i = hunk.base_start, hunk.base_start + hunk.base_count - 1 do
			out[#out + 1] = head_lines[i]
		end
		next_line = first + hunk.current_count
	end
	for i = next_line, #lines do
		out[#out + 1] = lines[i]
	end
	return table.concat(out)
end

local function prompt(verb, count, range)
	if count == 1 and not range then
		return verb .. " hunk under cursor?"
	end
	return string.format("%s %d hunk%s in the selection?", verb, count, count == 1 and "" or "s")
end

local function refresh_sidebar(root)
	local sidebar = package.loaded["lazyvcs.source_control.native"]
	if root and sidebar then
		util.safe_callback(sidebar.local_repository_changed)(root)
	end
end

-- Run a Git index mutation, invalidating matching bases like sidebar mutations.
-- Mutation scope lets an index write finish when the editor exits.
local function mutate(snapshot, path, kind, args, stdin, done)
	local root = snapshot.base_identity.root
	-- The confirmed patch is fixed by the time it enters the queue.
	-- Navigation is safe, but a new edit or save invalidates the input.
	local function start(argv, opts, on_exit)
		local context = snapshot.context
		if not util.buffer_content_is_unchanged(context) or (argv[2] == "add" and vim.bo[context.bufnr].modified) then
			return on_exit(nil, "The buffer changed before the index write")
		end
		return util.system_start(argv, opts, on_exit)
	end
	local signs = require("lazyvcs.signs")
	local change = signs.begin_base_change(root, { path })
	local actions = package.loaded["lazyvcs.actions"]
	local live = actions and actions.begin_base_change and actions.begin_base_change(root, { path }) or nil
	require("lazyvcs.source_control.jobs").command(
		{ root = root, vcs = "git" },
		kind,
		args,
		{
			scope = "mutation",
			timeout_ms = config.get().source_control.background.mutation_timeout_ms,
			start = function(argv, scheduled, on_exit)
				local selection = snapshot.git_selection
				return require("lazyvcs.backends.git_index").start_hunk(
					argv,
					vim.tbl_extend("force", scheduled, { stdin = stdin, git_selection = selection }),
					snapshot.probe,
					on_exit,
					start
				)
			end,
		},
		util.safe_callback(function(result, err)
			if live then
				util.safe_callback(actions.finish_base_change)(live)
			end
			util.safe_callback(signs.finish_base_change)(change)
			refresh_sidebar(root)
			-- Git 2.34 can skip the first file under a nested .git and exit
			-- successfully. Only verify a silent add against the selected index.
			local identity = snapshot.base_identity
			if result and args[2] == "add" and identity.untracked and result.stdout == "" then
				local list = { "git", "ls-files", "-z", "--", identity.relpath }
				return git(snapshot.git_selection, list, nil, function(entry, read_err)
					if not entry then
						return done(read_err or "Cannot verify the staged file")
					end
					if entry.stdout == "" then
						return done("File still untracked. Older Git can skip files in nested worktrees.")
					end
					done()
				end)
			end
			done(err)
		end)
	)
end

-- gitsigns.nvim 0.8 and later call back when staging finishes. Earlier
-- releases never do, so the live diff reloads after this delay instead.
local GITSIGNS_FALLBACK_MS = 5000

-- gitsigns stages the hunk its own signs show; a range stages those lines.
local function stage_with_gitsigns(context, range, stage_hunk)
	-- Confirm validates while its popup has focus; the source window is
	-- current again by the time the action runs.
	local function unchanged(focused)
		local valid = util.buffer_context_is_unchanged(context)
			and (not focused or vim.api.nvim_get_current_win() == context.winid)
		if not valid then
			util.notify("Hunk context changed while confirmation was open; nothing was staged", vim.log.levels.WARN)
		end
		return valid
	end
	return confirm.mutation({
		prompt = range and "Stage the selected lines?" or "Stage hunk under cursor?",
		before_confirm = function()
			return unchanged(false)
		end,
	}, function()
		if not unchanged(true) then
			return false
		end
		local _, root = backends.resolve_cached(context.path, { display_only = true })
		local actions = package.loaded["lazyvcs.actions"]
		local change = root
			and actions
			and actions.begin_base_change
			and actions.begin_base_change(root, { context.path })
		local timer, settled = vim.uv.new_timer(), false
		local function settle()
			if settled then
				return
			end
			settled = true
			util.close_timer(timer)
			if change then
				util.safe_callback(actions.finish_base_change)(change)
			end
			refresh_sidebar(root)
		end
		if timer then
			timer:start(GITSIGNS_FALLBACK_MS, 0, vim.schedule_wrap(settle))
		end
		local ok, err = pcall(stage_hunk, range, nil, function()
			vim.schedule(settle)
		end)
		if not ok then
			settle()
			warn("gitsigns.nvim could not stage the hunk: ", err)
			return false
		end
		return true
	end)
end

local APPLY = { "git", "apply", "--cached", "--whitespace=nowarn", "-" }

-- Stage the buffer hunks between `first` and `last` against the index.
local function stage(job, state, first, last)
	local snapshot = job.snapshot
	local selected = overlapping(state.hunks or {}, first, last, job.range)
	if #selected == 0 then
		return job.finish("No unstaged hunk " .. job.where)
	end
	if snapshot.base_text.empty then
		-- With no index lines to match, stage the saved file so Git applies its
		-- own line-ending and encoding conversion.
		if vim.bo[job.bufnr].modified then
			return job.finish("Write the buffer first: a file with no staged lines is staged whole")
		end
		return job.ask("Stage all of " .. snapshot.base_identity.relpath .. "?", function()
			backends.validate_editable_base_async(
				snapshot.context.path,
				snapshot.base_identity,
				job.guard(function(valid, err)
					if not valid then
						return job.finish(err, "Nothing was staged: ")
					end
					if not job.unchanged(false) then
						return
					end
					job.apply(nil, { "git", "add", "--verbose", "--", snapshot.base_identity.relpath })
				end),
				{ git_selection = snapshot.git_selection }
			)
		end)
	end
	job.ask(prompt("Stage", #selected, job.range), function()
		read_index(
			snapshot.context.path,
			snapshot,
			job.guard(function(bytes, err)
				if not bytes then
					return job.finish(err, "Nothing was staged: ")
				end
				if not job.unchanged(false) then
					return
				end
				local text, build_err = staged_text(bytes, snapshot, selected, snapshot.profile)
				local patch = text and patch_text(snapshot.base_identity.relpath, bytes, text)
				if not patch then
					return job.finish(build_err or "The hunk matches the index", "Nothing was staged: ")
				end
				job.apply(patch, APPLY)
			end)
		)
	end)
end

-- Unstage the staged hunks shown between buffer rows `first` and `last`.
local function unstage(job, _, first, last)
	local snapshot = job.snapshot
	local identity = snapshot.base_identity
	if identity.untracked then
		return job.finish("Git does not track this file, so nothing is staged")
	end
	-- Map rows with the staged-hunk diff's line model. The signs' hunks follow
	-- 'diffopt', whose iblank and iwhite filters would shift the rows.
	local rows = diff.compute_text_hunks(snapshot.base_text, snapshot.current_text, { result_type = "indices" })
	local index_first = index_rows(rows, first)
	local _, index_last = index_rows(rows, last)
	read_index(
		snapshot.context.path,
		snapshot,
		job.guard(function(bytes, err)
			local lines, line_err = nil, err
			if bytes then
				lines, line_err = index_lines(bytes, snapshot.base_text, snapshot.profile)
			end
			if not lines then
				return job.finish(line_err, "Nothing was unstaged: ")
			end
			read_head(
				snapshot,
				job.guard(function(head, head_err, head_oid)
					if not head then
						return job.finish(head_err, "Nothing was unstaged: ")
					end
					local staged = {}
					local raw = compat.diff(head, bytes, { result_type = "indices" })
					for _, item in ipairs(type(raw) == "table" and raw or {}) do
						staged[#staged + 1] = {
							base_start = item[1],
							base_count = item[2],
							current_start = item[3],
							current_count = item[4],
						}
					end
					local selected = index_first <= index_last
							and overlapping(staged, index_first, index_last, job.range)
						or {}
					if #selected == 0 then
						return job.finish("No staged hunk " .. job.where)
					end
					if not job.unchanged(true) then
						return
					end
					local patch = assert(patch_text(identity.relpath, bytes, unstaged_text(bytes, head, selected)))
					job.ask(prompt("Unstage", #selected, job.range), function()
						-- A commit during the prompt would turn this patch into a staged revert.
						read_index(
							snapshot.context.path,
							snapshot,
							job.guard(function(again, index_err)
								if not again then
									return job.finish(index_err, "Nothing was unstaged: ")
								end
								if not job.unchanged(false) then
									return
								end
								read_head(
									snapshot,
									job.guard(function(_, recheck_err, oid)
										if oid ~= head_oid then
											return job.finish(
												recheck_err or "HEAD changed while confirmation was open",
												"Nothing was unstaged: "
											)
										end
										if not job.unchanged(false) then
											return
										end
										job.apply(patch, APPLY)
									end)
								)
							end)
						)
					end)
				end)
			)
		end)
	)
end

function M.run(context, operation, range, deps)
	local bufnr = context.bufnr
	if operation == "stage" and deps.gitsigns_stage then
		return stage_with_gitsigns(context, range, deps.gitsigns_stage)
	end
	if running[bufnr] then
		util.notify("Hunk staging is already running for this buffer", vim.log.levels.WARN)
		return false
	end
	local first, last = context.cursor[1], context.cursor[1]
	if range then
		first, last = math.min(range[1], range[2]), math.max(range[1], range[2])
	end
	return deps.with_current_state(context, function(state, release)
		if running[bufnr] then
			release()
			util.notify("Hunk staging is already running for this buffer", vim.log.levels.WARN)
			return false
		end
		local token = {}
		running[bufnr] = token
		local job = { bufnr = bufnr, range = range, where = range and "in the selection" or "at the cursor" }
		local finished = false
		function job.finish(err, prefix)
			if finished then
				return
			end
			finished = true
			if running[bufnr] == token then
				running[bufnr] = nil
			end
			release()
			if err then
				warn(prefix or "", err)
			end
		end
		-- Callbacks always settle the job, so a failure never keeps the hold.
		function job.guard(callback)
			return function(...)
				local ok, err = pcall(callback, ...)
				if not ok then
					job.finish(err, "Hunk " .. operation .. " failed: ")
				end
			end
		end
		local generation = state.base_generation
		local function unchanged(focused)
			if
				not deps.owns(state)
				or state.base_generation ~= generation
				or (focused and vim.api.nvim_get_current_win() ~= context.winid)
				or not util.buffer_context_is_unchanged(context)
			then
				job.finish("The buffer or its index base changed; nothing was " .. operation .. "d")
				return false
			end
			return true
		end
		job.unchanged = unchanged
		job.snapshot = {
			context = context,
			base_text = state.base_text,
			current_text = state.current_text,
			base_identity = state.base_identity,
			profile = compare_text.profile(bufnr),
		}
		local snapshot = job.snapshot
		if not (snapshot.base_identity and snapshot.base_text and snapshot.current_text and snapshot.profile) then
			return job.finish("No Git index base for this buffer")
		end
		-- Two Git directories can expose identical blobs at the same root.
		-- Bind the confirmation and the queued mutation to one index.
		local directory = require("lazyvcs.backends.git_index").directory_async
		local root = snapshot.base_identity.root
		-- Verify the directory before checking the index and HEAD. Another
		-- client can stage or commit while the directory lookup is running.
		function job.ask(text, on_confirm)
			confirm.mutation({
				prompt = text,
				before_confirm = function()
					return unchanged(false)
				end,
			}, function()
				if not unchanged(true) then
					return
				end
				directory(
					root,
					snapshot.base_identity.relpath,
					nil,
					job.guard(function(dir, err, probe)
						if
							dir ~= snapshot.git_selection.directory
							or not vim.deep_equal(
								probe and probe.metadata and probe.metadata.config and probe.metadata.config[dir],
								snapshot.git_dir_stamp
							)
							or (
								snapshot.git_common_stamp ~= nil
								and not vim.deep_equal(
									probe and probe.metadata and probe.metadata.commondir,
									snapshot.git_common_stamp
								)
							)
						then
							return job.finish(
								err or "Git repository changed since confirmation",
								"Nothing was " .. operation .. "d: "
							)
						end
						if unchanged(false) then
							snapshot.probe = probe
							on_confirm()
						end
					end),
					{
						at_root = deps.git_dir ~= nil,
						track_index = true,
						refs = snapshot.refs,
						saved = snapshot.saved,
						watched_paths = snapshot.watched_paths,
					}
				)
			end, job.finish)
		end
		function job.apply(stdin, args)
			if unchanged(false) then
				mutate(snapshot, context.path, "git_" .. operation .. "_hunk", args, stdin, function(why)
					job.finish(why, "Could not " .. operation .. ": ")
				end)
			end
		end
		local from_disk = operation == "stage" and snapshot.base_text.empty and not vim.bo[bufnr].modified
		directory(
			root,
			snapshot.base_identity.relpath,
			nil,
			job.guard(function(dir, err, probe)
				local parent_mismatch = false
				if deps.git_dir and probe and probe.watched_paths then
					local actual_parent = probe.watched_paths[1]
						and type(probe.watched_paths[1].real) == "string"
						and util.normalize_literal_path(probe.watched_paths[1].real)
					if actual_parent then
						local expected_parent = util.normalize_literal_path(
							vim.fs.dirname(vim.fs.joinpath(root, snapshot.base_identity.relpath))
						)
						parent_mismatch = actual_parent ~= expected_parent
							and not (vim.fn.has("win32") == 1 and actual_parent:lower() == expected_parent:lower())
					end
				end
				if
					not dir
					or parent_mismatch
					or (
						deps.git_dir
						and (
							dir ~= deps.git_dir
							or (deps.git_dir_stamp and not vim.deep_equal(probe and probe.dir_stamp, deps.git_dir_stamp))
							or (
								deps.git_common_stamp ~= nil
								and not vim.deep_equal(probe and probe.common_stamp, deps.git_common_stamp)
							)
						)
					)
				then
					return job.finish(err or "Git repository changed; reopen the comparison")
				end
				if unchanged(true) then
					snapshot.saved = probe.saved
					snapshot.watched_paths = probe.watched_paths
					snapshot.git_dir_stamp = probe.dir_stamp
					snapshot.git_common_stamp = probe.common_stamp
					snapshot.git_selection = { directory = dir, canonical = root }
					local prepare = operation == "stage" and stage or unstage
					prepare(job, state, first, last)
				end
			end),
			{
				at_root = deps.git_dir ~= nil,
				capture_dir = true,
				capture_file = from_disk and context.path or nil,
				capture_path = context.path,
			}
		)
		return true
	end, true)
end

return M
