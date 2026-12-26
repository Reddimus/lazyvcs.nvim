-- `:LazyVCS` subcommands and completion. lazyvcs.bootstrap registers the command
-- and loads this module on first use; handlers load feature modules as they run.
local M = {}

local function sidebar()
	return require("lazyvcs")
end

-- A handler that loads `module` and runs its `name` function without arguments.
local function call(module, name)
	return function()
		return require(module)[name]()
	end
end

local function marker(action)
	return {
		complete = { "complete" },
		run = function(args)
			if #args > 1 or (args[1] and args[1] ~= "complete") then
				local usage = "Expected: conflicts " .. action .. " [complete]"
				return require("lazyvcs.util").notify(usage, vim.log.levels.ERROR)
			end
			return require("lazyvcs.conflict_markers").navigate(action, args[1] == "complete")
		end,
	}
end

-- Paths passed to `:LazyVCS sidebar` or `:LazyVCS patch` expand `~` and
-- environment variables. Filesystem data and Lua API paths use
-- `util.normalize_literal_path` instead.
local function path_arg(args, expand)
	local path = args[1]
	return (path and path ~= "") and (expand and require("lazyvcs.util").expand_user_path(path) or path) or nil
end

local function clear_profile(args)
	if #args > 0 then
		return require("lazyvcs.util").notify(
			"Unknown argument for 'profile clear': " .. table.concat(args, " "),
			vim.log.levels.ERROR
		)
	end
	require("lazyvcs.source_control.jobs").clear_history()
	return require("lazyvcs.util").notify("Cleared source-control job history")
end

local function show_profile(args)
	if #args > 0 then
		return require("lazyvcs.util").notify(
			"Unknown argument for 'profile show': " .. table.concat(args, " "),
			vim.log.levels.ERROR
		)
	end
	local jobs = require("lazyvcs.source_control.jobs")

	local lines = {}
	for _, item in ipairs(jobs.history()) do
		lines[#lines + 1] = string.format(
			"%6dms %-9s %-7s %s %s",
			item.duration_ms or 0,
			item.status or "",
			item.vcs or "",
			item.kind or "",
			require("lazyvcs.source_control.display").label(item.root or "")
		)
		if item.error and item.error ~= "" then
			for _, line in ipairs(require("lazyvcs.util").split_text_lines(item.error)) do
				lines[#lines + 1] = "  " .. line
			end
		end
	end
	if #lines == 0 then
		lines[1] = "No lazyvcs source-control jobs recorded."
	end
	require("lazyvcs.util").show_text("lazyvcs job profile", lines)
end

-- Each entry is either a leaf (`run`) or a group of verbs (`verbs` + `default`).
---@type table<string, table>
local spec = {
	patch = {
		desc = "Read the working directory patch",
		complete = "dir",
		run = function(args, opts)
			return sidebar().patch({ path = path_arg(args, true), smods = opts.smods })
		end,
	},
	compare = {
		desc = "Total saved comparison",
		default = "open",
		verbs = {
			next = { run = call("lazyvcs", "compare_next") },
			prev = { run = call("lazyvcs", "compare_prev") },
			open = {
				run = function(a)
					require("lazyvcs.compare").open({ base = path_arg(a) })
				end,
			},
			base = { run = call("lazyvcs.compare", "base") },
			refresh = { run = call("lazyvcs.compare", "refresh") },
			close = { run = call("lazyvcs.compare", "close") },
		},
	},
	sidebar = {
		desc = "Source-control sidebar",
		default = "toggle",
		verbs = {
			open = {
				run = function(a)
					sidebar().source_control_open({ path = path_arg(a, true) })
				end,
				complete = "dir",
			},
			close = { run = call("lazyvcs", "source_control_close") },
			toggle = {
				run = function(a)
					sidebar().source_control_toggle({ path = path_arg(a, true) })
				end,
				complete = "dir",
			},
			refresh = { run = call("lazyvcs", "source_control_refresh") },
			cancel = {
				run = function(a)
					local count = sidebar().source_control_cancel(path_arg(a, true))
					require("lazyvcs.util").notify(
						count == 1 and "Cancelled one source-control job"
							or string.format("Cancelled %d source-control jobs", count),
						count > 0 and vim.log.levels.INFO or vim.log.levels.WARN
					)
				end,
				complete = "dir",
			},
		},
	},
	diff = {
		desc = "Live diff view",
		default = "toggle",
		verbs = {
			open = { run = call("lazyvcs.actions", "open") },
			close = { run = call("lazyvcs.actions", "close") },
			toggle = { run = call("lazyvcs.actions", "toggle") },
			refresh = { run = call("lazyvcs.actions", "refresh_current") },
		},
	},
	hunk = {
		desc = "Hunk navigation, revert, and Git staging",
		default = "next",
		verbs = {
			next = { run = call("lazyvcs.actions", "next_hunk") },
			prev = { run = call("lazyvcs.actions", "prev_hunk") },
			revert = { run = call("lazyvcs.actions", "revert_hunk") },
			stage = { run = call("lazyvcs.signs", "stage_hunk") },
			unstage = { run = call("lazyvcs.signs", "unstage_hunk") },
		},
	},
	blame = {
		desc = "Inline, split, and selected-line blame",
		default = "toggle",
		verbs = {
			selection = { run = call("lazyvcs.blame_selection", "open") },
			toggle = { run = call("lazyvcs.blame", "blame") },
			split = { run = call("lazyvcs.blame", "blame_split") },
			clear = { run = call("lazyvcs.blame", "blame_clear") },
			log = { run = call("lazyvcs.blame", "line_log") },
		},
	},
	signs = {
		desc = "Gutter signs",
		default = "refresh",
		verbs = {
			refresh = { run = call("lazyvcs.buffer_ops", "refresh") },
		},
	},
	profile = {
		desc = "Source-control job timings",
		default = "show",
		verbs = {
			show = { run = show_profile },
			clear = { run = clear_profile },
		},
	},
	files = {
		desc = "Browse changed files",
		run = call("lazyvcs.buffer_ops", "files"),
	},
	conflicts = {
		desc = "Browse conflicts or choose sides in the buffer",
		default = "files",
		verbs = {
			choose = {
				run = function(args)
					if #args > 0 then
						return require("lazyvcs.util").notify("Expected: conflicts choose", vim.log.levels.ERROR)
					end
					return require("lazyvcs.conflict_markers").preview(true)
				end,
			},
			files = { run = call("lazyvcs.buffer_ops", "conflicts") },
			list = marker("list"),
			next = marker("next"),
			prev = marker("prev"),
			preview = { run = call("lazyvcs.conflict_markers", "preview") },
		},
	},
	preview = {
		desc = "Preview the current buffer diff",
		run = call("lazyvcs.buffer_ops", "preview_diff"),
	},
	revert = {
		desc = "Revert the current buffer",
		run = call("lazyvcs.buffer_ops", "revert_buffer"),
	},
	health = {
		desc = "Run :checkhealth lazyvcs",
		run = function()
			vim.cmd.checkhealth("lazyvcs")
		end,
	},
}

-- Deterministic ordering for completion and error messages.
for _, action in ipairs(require("lazyvcs.compare_actions")) do
	if action.public and not spec.compare.verbs[action.name] then
		spec.compare.verbs[action.name] = {
			run = function()
				return sidebar().compare_action(action.name)
			end,
		}
	end
end

local function sorted_keys(tbl)
	local keys = vim.tbl_keys(tbl)
	table.sort(keys)
	return keys
end

local function fail(msg)
	require("lazyvcs.util").notify(msg, vim.log.levels.ERROR)
end

local function dispatch(opts)
	local args = opts.fargs
	if opts.range and opts.range > 0 then
		if args[1] == "blame" and (args[2] == nil or args[2] == "selection") then
			return require("lazyvcs.blame_selection").open(opts.line1, opts.line2)
		end
		if args[1] == "hunk" and (args[2] == "stage" or args[2] == "unstage") and #args == 2 then
			return require("lazyvcs.signs")[args[2] .. "_hunk"]({ opts.line1, opts.line2 })
		end
		return fail("A line range is supported only for LazyVCS blame selection and hunk stage or unstage")
	end

	-- Bare `:LazyVCS` toggles the sidebar, the most common entry point.
	if #args == 0 then
		return spec.sidebar.verbs.toggle.run({})
	end

	local name = args[1]
	local entry = spec[name]
	if not entry then
		return fail(
			string.format("Unknown subcommand '%s'. Expected one of: %s", name, table.concat(sorted_keys(spec), ", "))
		)
	end

	local rest = vim.list_slice(args, 2)

	if entry.run then
		return entry.run(rest, opts)
	end

	local verb = rest[1]
	if not verb then
		return entry.verbs[entry.default].run({})
	end

	local action = entry.verbs[verb]
	if not action then
		-- A path-taking group (`:LazyVCS sidebar ~/code`) treats an unrecognized
		-- first argument as a path for `open` rather than rejecting it.
		local default = entry.verbs[entry.default]
		if
			default.complete == "dir"
			and (
				verb:find("[/\\]")
				or verb:match("^[.~$]")
				or vim.fn.isdirectory(require("lazyvcs.util").expand_user_path(verb)) == 1
			)
		then
			return entry.verbs.open.run(rest)
		end
		return fail(
			string.format(
				"Unknown '%s' action '%s'. Expected one of: %s",
				name,
				verb,
				table.concat(sorted_keys(entry.verbs), ", ")
			)
		)
	end

	return action.run(vim.list_slice(rest, 2))
end

local ex_modifiers = {
	aboveleft = 3,
	belowright = 3,
	botright = 2,
	browse = 3,
	confirm = 4,
	hide = 3,
	horizontal = 3,
	keepalt = 5,
	keepjumps = 5,
	keepmarks = 5,
	keeppatterns = 5,
	leftabove = 5,
	lockmarks = 3,
	noautocmd = 3,
	noswapfile = 3,
	rightbelow = 6,
	sandbox = 3,
	silent = 3,
	tab = 3,
	topleft = 2,
	unsilent = 3,
	verbose = 4,
	vertical = 4,
}

local function is_ex_modifier(word)
	for name, minimum in pairs(ex_modifiers) do
		if #word >= minimum and vim.startswith(name, word) then
			return true
		end
	end
	return false
end

local function strip_ex_prefix(prefix)
	while true do
		local rest = prefix:gsub("^[%s%d.,;$%%+%-:]+", "")
		rest = rest:gsub("^'[%w<>%[%]'.^\"{}()]", "")
		if rest == prefix then
			local modifier, after = rest:match("^(%a+)!?%s+()")
			if not modifier or not is_ex_modifier(modifier) then
				return rest
			end
			rest = rest:sub(after)
		end
		prefix = rest
	end
end

local function invokes_lazyvcs(prefix)
	local command = strip_ex_prefix(prefix):match("^(L[%w_]*)%f[^%w_]")
	if not command or not vim.startswith("LazyVCS", command) then
		return false
	end
	if command == "LazyVCS" then
		return true
	end
	local exists = vim.fn.exists(":" .. command)
	return exists == 1 or (exists == 0 and vim.fn.exists(":LazyVCS") ~= 2)
end

local function split_command_tokens(text)
	local tokens, current, escaped = {}, {}, false
	local function flush()
		if #current > 0 then
			tokens[#tokens + 1] = table.concat(current)
			current = {}
		end
	end
	for index = 1, #text do
		local char = text:sub(index, index)
		if escaped then
			current[#current + 1] = char
			escaped = false
		elseif char == "\\" then
			current[#current + 1] = char
			escaped = true
		elseif char:match("%s") then
			flush()
		else
			current[#current + 1] = char
		end
	end
	local completing_new = not escaped and #current == 0 and #text > 0 and text:sub(-1):match("%s") ~= nil
	flush()
	return tokens, completing_new
end

local function complete(arg_lead, cmd_line, cursor_pos)
	cursor_pos = cursor_pos or #cmd_line
	local suffix = cmd_line:sub(cursor_pos + 1)
	if suffix ~= "" and arg_lead:sub(-#suffix) == suffix then
		arg_lead = arg_lead:sub(1, #arg_lead - #suffix)
	end
	cmd_line = cmd_line:sub(1, cursor_pos)
	-- Mask delimited search addresses and earlier commands without evaluating ranges.
	local masked, delimiter, escaped, segment, locked = {}, nil, false, 1, false
	for index = 1, #cmd_line do
		local char = cmd_line:sub(index, index)
		masked[index] = char
		if delimiter then
			masked[index] = " "
			if escaped then
				escaped = false
			elseif char == "\\" then
				escaped = true
			elseif char == delimiter then
				delimiter = nil
			end
		elseif char == '"' then
			delimiter = char
			masked[index] = " "
		elseif char == "/" or char == "?" then
			local prefix = strip_ex_prefix(table.concat(masked, "", segment, index - 1))
			if prefix == "" or prefix:match("^[gv]!?$") then
				for blank = index - #prefix, index - 1 do
					masked[blank] = " "
				end
				delimiter = char
				masked[index] = " "
			end
		elseif char == "|" and not locked and cmd_line:sub(index - 1, index - 1) ~= "\\" then
			if invokes_lazyvcs(table.concat(masked, "", segment, index - 1)) then
				locked = true
			else
				segment = index + 1
			end
		end
	end
	local searchable = table.concat(masked)
	local command_end
	for start, command, after in searchable:gmatch("()%f[%a](L%a*)()%f[%A]") do
		local previous = cmd_line:sub(start - 1, start - 1)
		if start >= segment and previous ~= "'" and previous ~= "`" and vim.startswith("LazyVCS", command) then
			command_end = after - 1
			break
		end
	end
	cmd_line = command_end and cmd_line:sub(command_end + 1) or ""
	-- Keep escaped spaces (`\ `) inside one token while preserving trailing unescaped whitespace.
	local typed, completing_new = split_command_tokens(cmd_line)
	local depth = #typed + (completing_new and 1 or 0)

	local function matching(candidates)
		return vim.tbl_filter(function(item)
			return item:find(arg_lead, 1, true) == 1
		end, candidates)
	end

	if depth <= 1 then
		return matching(sorted_keys(spec))
	end

	local entry = spec[typed[1]]
	if entry and entry.complete == "dir" then
		return depth == 2 and require("lazyvcs.command_path").complete(arg_lead) or {}
	end
	if not entry or not entry.verbs then
		return {}
	end

	if depth == 2 then
		local candidates = matching(sorted_keys(entry.verbs))
		local default = entry.default and entry.verbs[entry.default]
		if default and default.complete == "dir" then
			vim.list_extend(candidates, require("lazyvcs.command_path").complete(arg_lead))
		end
		return candidates
	end

	if depth == 3 then
		local action = entry.verbs[typed[2]]
		if action and action.complete == "dir" then
			return require("lazyvcs.command_path").complete(arg_lead)
		elseif action and type(action.complete) == "table" then
			return matching(action.complete)
		end
	end
	return {}
end

function M.setup()
	require("lazyvcs.bootstrap").commands()
end

M.dispatch = dispatch
M.complete = complete

-- Exposed for tests.
M._spec = spec
M._complete = complete

return M
