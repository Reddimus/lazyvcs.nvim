-- Collects patch output for a path: from the working copy that owns it, or else
-- from repositories found under it (up to source_control.scan_depth). Keeps at
-- most 16 MiB and marks where it was cut.
local util = require("lazyvcs.util")
local backends = require("lazyvcs.backends")
local Task = require("lazyvcs.backends.task")
local M = {}
local LIMIT = 16 * 1024 * 1024
local MARKER = "# lazyvcs: output truncated at 16 MiB\n"

-- `test` carries the text and output limit that specs set on lazyvcs.patch.
function M.collect(path, opts, done, test)
	local task = Task.new(util.safe_callback(done))
	-- Inject raw output through the real completion/index/fill path in specs.
	if test.text then
		vim.schedule(function()
			task:finish(test.text, nil, { { root = path, vcs = "git" } })
		end)
		return task
	end
	local parts, size, truncated, roots = {}, 0, false, {}
	local cap = test.limit or LIMIT
	local function finish(err)
		local text = table.concat(parts)
		if text ~= "" and text:sub(-1) ~= "\n" then
			text = text .. "\n"
		end
		if truncated then
			text = text .. MARKER
		end
		if err then
			task:finish(nil, err, roots)
		else
			task:finish(text, nil, roots)
		end
	end
	local function checked(fn)
		return function(...)
			if not task:is_active() then
				return
			end
			local ok, result = pcall(fn, ...)
			if not ok then
				finish(tostring(result))
				return false
			end
			return result
		end
	end
	local function append(text, overflow)
		local remaining = cap - size
		if #text > remaining or overflow then
			-- Retain the complete byte prefix. The final marker is outside the
			-- content budget and always starts on its own line.
			parts[#parts + 1] = text:sub(1, remaining)
			size, truncated = cap, true
			return false
		end
		parts[#parts + 1], size = text, size + #text
		return true
	end
	local function repositories(repos, multiple)
		table.sort(repos, function(a, b)
			return a.root < b.root
		end)
		if #repos == 0 then
			return finish("No Git or SVN working copy under " .. path)
		end
		roots = repos
		local number = 0
		local next_repo
		next_repo = checked(function()
			number = number + 1
			local repo = repos[number]
			if not repo or truncated then
				return finish()
			end
			local header_root = repo.root
			if multiple and header_root:find("%c") then
				header_root = vim.json.encode(header_root)
			end
			---@type string?
			local pending_header = multiple and ("# Repository: " .. header_root .. "\n") or nil
			task:add(backends.patch_repository_async(
				repo,
				multiple and repo.root or path,
				{
					include_untracked = opts.include_untracked,
					remaining = function()
						return math.max(0, cap - size)
					end,
					append = checked(function(text, overflow)
						-- Clean repositories do not turn an empty patch into nonempty output.
						if text ~= "" and pending_header then
							local header = pending_header
							pending_header = nil
							if not append(header) then
								return false
							end
						end
						return append(text, overflow)
					end),
				},
				checked(function(ok, err)
					if not ok then
						return finish(err)
					end
					next_repo()
				end)
			))
		end)
		next_repo()
	end
	task:add(backends.resolve_async(
		path,
		checked(function(backend, root)
			if backend then
				return repositories({ { root = root, vcs = backend.name } }, false)
			end
			task:add(
				require("lazyvcs.source_control.model").discover_async(
					path,
					require("lazyvcs.config").get().source_control.scan_depth,
					checked(function(repos, err, problems)
						if not repos then
							return finish(err)
						end
						if problems and problems.incomplete and #problems.incomplete > 0 then
							return finish(
								"Repository discovery incomplete: "
									.. problems.incomplete[1]
									.. "; resolve the error or narrow the patch path"
							)
						end
						repositories(repos, true)
					end)
				)
			)
		end),
		{ revalidate = true }
	))
	return task
end

return M
