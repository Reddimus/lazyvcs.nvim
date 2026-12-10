-- Git blame: porcelain attribution for whole files, line ranges and unsaved
-- buffers, plus the parsers that turn it into per-line metadata.
local util = require("lazyvcs.util")
local process = require("lazyvcs.backends.process")
local Task = require("lazyvcs.backends.task")
local executable = require("lazyvcs.backends.executable")
local M = {}

local ASYNC_TIMEOUT_MS = executable.TIMEOUT_MS

-- lazyvcs.backends.git re-exports these functions. Call backend functions
-- through it so a wrapper installed on the backend table still applies.
local function git()
	return require("lazyvcs.backends.git")
end

local function is_tracked(root, relpath)
	local _, err = util.system({ "git", "ls-files", "--error-unmatch", "--", relpath }, { cwd = root })
	return err == nil
end

local function short_revision(revision)
	if not revision or revision == "" then
		return "-"
	end
	return revision:sub(1, 8)
end

function M.blame_lines(path)
	local root, err = git().root(path)
	if not root then
		return nil, err or "Not a Git working tree"
	end

	local relpath, path_err = util.relpath(root, path)
	if not relpath then
		return nil, path_err
	end
	if not is_tracked(root, relpath) then
		return nil, "File is not tracked by Git"
	end

	return util.system_lines(
		{ "git", "blame", "--encoding=UTF-8", "--porcelain", "--", relpath },
		{ cwd = root, output_limit_bytes = 32 * 1024 * 1024 }
	)
end

function M.blame_lines_async(path, on_done, opts)
	opts = vim.tbl_extend("force", {}, opts or {})
	local cwd = util.dir_of(path)
	local task = Task.new(on_done)
	if executable.missing(task, "git") then
		return task
	end

	task:add(process.root({ "git", "rev-parse", "--show-toplevel" }, {
		cwd = cwd,
		root = opts.root,
		timeout = opts.timeout_ms or ASYNC_TIMEOUT_MS,
	}, function(result, err, extra)
		if not task:is_active() then
			return
		end
		if err then
			return task:finish(nil, err, extra)
		end

		local root = result
		local relpath, path_err = util.relpath(root, path)
		if not relpath then
			return task:finish(nil, path_err)
		end
		task:add(
			process.start(
				{ "git", "ls-files", "--error-unmatch", "--", relpath },
				{ cwd = root, timeout = opts.timeout_ms or ASYNC_TIMEOUT_MS },
				function(_, tracked_err, raw)
					if not task:is_active() then
						return
					end
					if tracked_err then
						if raw and raw.code == 1 then
							return task:finish(nil, nil, root)
						end
						return task:finish(nil, tracked_err)
					end
					task:add(
						require("lazyvcs.backends.git_blame_policy").load(
							root,
							relpath,
							opts,
							function(policy, policy_err)
								if not task:is_active() then
									return
								end
								if not policy then
									return task:finish(nil, policy_err)
								end
								local format = require("lazyvcs.backends.blame_format")
								local function blame()
									local blame_args = { "git", "blame", "--encoding=UTF-8", "--porcelain" }
									if
										opts.line_start
										and opts.line_end
										and not format.full_file(opts)
										and not policy.validate
									then
										vim.list_extend(blame_args, { "-L", opts.line_start .. "," .. opts.line_end })
									end
									local blame_opts = {
										output_limit_bytes = 32 * 1024 * 1024,
										cwd = root,
										timeout = opts.timeout_ms or ASYNC_TIMEOUT_MS,
									}
									if opts.contents ~= nil then
										vim.list_extend(blame_args, { "--contents", "-" })
										blame_opts.stdin = type(opts.contents) == "table"
												and util.join_lines(opts.contents)
											or tostring(opts.contents)
									end
									vim.list_extend(blame_args, { "--", relpath })
									task:add(process.lines(blame_args, blame_opts, function(lines, blame_err)
										if not lines then
											if
												type(blame_err) == "string"
												and (
													blame_err:match("no such path .- in HEAD")
													or blame_err:match("no such ref: HEAD")
												)
											then
												local function uncommitted(data, read_err)
													if not data then
														return task:finish(nil, read_err)
													end
													local rows = {}
													for number, line in
														ipairs(opts.text and opts.text.lines or util.split_lines(data))
													do
														if
															not (opts.line_start and opts.line_end)
															or (number >= opts.line_start and number <= opts.line_end)
														then
															rows[#rows + 1] = string.rep("0", 40)
																.. " "
																.. number
																.. " "
																.. number
																.. " 1"
															rows[#rows + 1] = "author Not Committed Yet"
															rows[#rows + 1] = "\t" .. line
														end
													end
													task:finish(rows, nil, root)
												end
												if opts.contents ~= nil then
													return uncommitted(blame_opts.stdin)
												end
												return require("lazyvcs.backends.comparison").read_file(
													task,
													path,
													uncommitted
												)
											end
											return task:finish(nil, blame_err)
										end
										local selected, format_err = format.select(lines, opts, policy)
										task:finish(selected, format_err, root)
									end))
								end
								if policy.validate and not opts.text then
									local function captured(bytes, read_err)
										if not task:is_active() then
											return
										end
										if not bytes then
											return task:finish(nil, read_err)
										end
										local profile = opts.profile or { fileencoding = "utf-8", fileformat = "unix" }
										local decoded, decode_err = require("lazyvcs.compare_text").decode(
											bytes,
											profile,
											format.decode_limit()
										)
										if not decoded then
											return task:finish(nil, decode_err)
										end
										opts.text, opts.contents = decoded, bytes
										blame()
									end
									if opts.contents ~= nil then
										captured(
											type(opts.contents) == "table" and util.join_lines(opts.contents)
												or opts.contents
										)
									else
										require("lazyvcs.fs").read_file_async(
											task,
											path,
											format.decode_limit(),
											captured,
											{ label = "Blame" }
										)
									end
								else
									blame()
								end
							end
						)
					)
				end
			)
		)
	end))

	return task
end

function M.parse_blame_entries(lines)
	local out = {}
	local current
	local cache = {}
	local name = git().name
	for _, line in ipairs(lines or {}) do
		local revision = line:match("^(%x+)%s+%d+%s+%d+")
		if revision and #revision ~= 40 and #revision ~= 64 then
			revision = nil
		end
		if revision then
			current = vim.tbl_extend("force", cache[revision] or {}, {
				revision = short_revision(revision),
				full_revision = revision,
				backend = name,
				uncommitted = revision:match("^0+$") and true or nil,
			})
			current.author, current.date, current.summary =
				current.author or "-", current.date or "-", current.summary or ""
		elseif current and line:sub(1, 1) == "\t" then
			cache[current.full_revision] = vim.deepcopy(current)
			if current.uncommitted then
				current.revision = "-"
				current.full_revision = nil
			end
			out[#out + 1] = current
			current = nil
		elseif current then
			local key, value = line:match("^(%S+)%s+(.+)$")
			if key == "author" then
				current.author = value
			elseif key == "author-mail" or key == "author-tz" or key == "filename" or key == "previous" then
				current[key:gsub("-", "_")] = value
			elseif key == "author-time" then
				local timestamp = tonumber(value)
				current.author_time = timestamp
				current.date = timestamp and os.date("%Y-%m-%d", timestamp) or "-"
			elseif key == "summary" then
				current.summary = value
			end
		end
	end
	return out
end

function M.parse_blame_metadata(lines, uncommitted_text)
	local out = {}
	for _, entry in ipairs(git().parse_blame_entries(lines)) do
		if entry.uncommitted then
			out[#out + 1] = uncommitted_text or "Uncommitted line"
		else
			out[#out + 1] = string.format("%8s %15s %s", entry.revision, entry.author, entry.date)
		end
	end
	return out
end

function M.line_revision(path, line_number)
	local lines, err = git().blame_lines(path)
	if not lines then
		return nil, err
	end
	local entry = git().parse_blame_entries(lines)[line_number]
	if not entry then
		return nil, "No blame information for this line"
	end
	if entry.uncommitted then
		return nil, "No committed Git revision for this line"
	end
	return entry.full_revision or entry.revision
end

function M.line_revision_async(path, line_number, on_done, opts)
	opts = vim.tbl_extend("force", {}, opts or {}, { line_start = line_number, line_end = line_number })
	local task = Task.new(on_done)
	task:add(git().blame_lines_async(path, function(lines, err, extra)
		if not lines then
			return task:finish(nil, err, extra)
		end
		local entry = git().parse_blame_entries(lines)[1]
		if not entry then
			return task:finish(nil, "No blame information for this line")
		end
		if entry.uncommitted then
			return task:finish(nil, "No committed Git revision for this line")
		end
		task:finish(entry.full_revision or entry.revision)
	end, opts))
	return task
end

return M
