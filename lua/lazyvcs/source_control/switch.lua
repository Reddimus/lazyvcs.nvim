-- Switches a repository to another branch, tag, or SVN URL: the target picker,
-- its item formatting, and the Git and SVN switch commands.
local display = require("lazyvcs.source_control.display")
local util = require("lazyvcs.util")
local picker = require("lazyvcs.picker")
local targets = require("lazyvcs.source_control.switch_targets")

local M = {}

local SWITCH_TIMEOUT_MS = targets.TIMEOUT_MS
local git_picker_items = targets.git_picker_items
local format_picker_item

local function icon_for_kind(kind)
	local icons = {
		command = "+",
		local_branch = "",
		remote_branch = "󰘬",
		tag = "",
		svn_trunk = "󰘢",
		svn_branch = "󰘬",
		svn_tag = "",
		svn_url = "󰌘",
	}
	return icons[kind] or "•"
end

local function picker_search_text(item)
	local parts = {
		item.label,
		item.short,
		item.description,
		item.detail,
		item.group,
		item.kind,
	}
	return table.concat(
		vim.tbl_filter(function(part)
			return part and part ~= ""
		end, parts),
		" "
	)
end

local function snacks_branch_select(items, opts, on_choice)
	local ok, picker = pcall(require, "snacks.picker")
	if not ok or not picker or type(picker.pick) ~= "function" then
		return nil
	end

	local completed = false
	return picker.pick({
		source = "lazyvcs_git_switch",
		title = opts.prompt or "Select a branch or tag to checkout",
		finder = function()
			local finder_items = {}
			for index, item in ipairs(items) do
				local finder_item = setmetatable({
					idx = index,
					item = item,
					text = picker_search_text(item),
				}, { __index = item })
				finder_items[#finder_items + 1] = finder_item
			end
			return finder_items
		end,
		format = function(item)
			return format_picker_item(item.item or item, true)
		end,
		layout = {
			preset = "vscode",
			layout = {
				width = 0.55,
				min_width = 72,
				height = 0.35,
			},
		},
		matcher = {
			sort_empty = false,
			fuzzy = true,
			smartcase = true,
		},
		sort = {
			fields = { "score:desc", "idx" },
		},
		actions = {
			confirm = function(active_picker, item)
				if completed then
					return
				end
				completed = true
				active_picker:close()
				vim.schedule(util.safe_callback(function()
					on_choice(item and item.item or nil)
				end))
			end,
		},
		on_close = function()
			if completed then
				return
			end
			completed = true
			vim.schedule(util.safe_callback(function()
				on_choice(nil)
			end))
		end,
	})
end

local function default_select(items, opts, on_choice)
	local picker_opts = {
		prompt = opts.prompt,
		format_item = function(item, supports_chunks)
			if supports_chunks and opts.format_item then
				return opts.format_item(item, true)
			end
			if opts.format_item then
				return opts.format_item(item, false)
			end
			return tostring(item.label or item.text or item.name or "")
		end,
	}

	if opts.kind == "git_switch" and snacks_branch_select(items, picker_opts, on_choice) then
		return
	end

	return picker.select(items, {
		prompt = picker_opts.prompt,
		format_item = picker_opts.format_item,
		snacks = {
			layout = "select",
			matcher = { sort_empty = true },
		},
	}, on_choice)
end

local function default_input(opts, on_submit)
	return require("lazyvcs.source_control.input").open_text(opts, on_submit)
end

local function defaults(opts)
	opts = opts or {}
	opts.notify = opts.notify or util.notify
	opts.select = opts.select or default_select
	opts.input = opts.input or default_input
	opts.before_mutation = opts.before_mutation or function(...)
		local _ = { ... }
		return true
	end
	opts.after_mutation = opts.after_mutation or function(...)
		local _ = { ... }
	end
	opts.on_ready = opts.on_ready or function(...)
		local _ = { ... }
	end
	return opts
end

local function async_defaults(opts)
	opts = vim.tbl_extend("force", {}, opts or {})
	opts.run_mutation = opts.run_mutation
		or function(repo, _choice, args, mutation_opts)
			return util.system_start(
				args,
				{ cwd = mutation_opts.cwd or repo.root, preserve_on_shutdown = true },
				function(result, err, raw)
					if err then
						return mutation_opts.on_error(err, raw)
					end
					mutation_opts.on_success(result, raw)
				end
			)
		end
	return defaults(opts)
end

M.collect_async = targets.collect_async

local function group_label(item)
	local map = {
		commands = "",
		local_branches = "branches",
		remote_branches = "remote branches",
		tags = "tags",
		trunk = "trunk",
		branches = "branches",
	}
	return map[item.group] or item.group or ""
end

local function item_description(item)
	if item.kind == "remote_branch" and item.short_hash and item.short_hash ~= "" then
		return "Remote branch at " .. item.short_hash
	end
	if item.kind == "tag" and item.short_hash and item.short_hash ~= "" then
		return "Tag at " .. item.short_hash
	end
	if item.current then
		if item.kind == "svn_trunk" then
			return "Current trunk"
		end
		if item.kind == "svn_tag" then
			return "Current tag"
		end
		return "Current branch"
	end
	if item.kind == "local_branch" and item.short_hash and item.short_hash ~= "" then
		return item.short_hash
	end
	return item.description or ""
end

function format_picker_item(item, chunks)
	local icon = icon_for_kind(item.kind)
	local current = item.current and "✓ " or ""
	local label = item.label or ""
	local description = item_description(item)
	-- A picker column, so this is a cell budget: commit subjects routinely carry
	-- non-ASCII text and were overflowing the layout.
	local detail = util.truncate_display(item.subject or item.detail or "", 64)
	local category = group_label(item)

	if not chunks then
		local prefix = current .. icon
		local line = prefix .. " " .. label
		if description ~= "" then
			line = line .. "  " .. description
		end
		if detail ~= "" and detail ~= description then
			line = line .. "  " .. detail
		end
		if category ~= "" then
			line = line .. "  " .. category
		end
		return line
	end

	local ret = {
		{ current, item.current and "Special" or "Comment" },
		{ icon .. " ", "Identifier" },
		{ label, item.kind == "command" and "Function" or "String" },
	}
	if description ~= "" then
		ret[#ret + 1] = { "  " .. description, "Comment" }
	end
	if detail ~= "" and detail ~= description then
		ret[#ret + 1] = { "  " .. detail, "Comment" }
	end
	if category ~= "" then
		ret[#ret + 1] = {
			col = 0,
			virt_text = { { category, "Comment" } },
			virt_text_pos = "right_align",
			hl_mode = "combine",
		}
	end
	return ret
end

local function select_items(items, opts, on_choice)
	opts = defaults(opts)
	return opts.select(items, {
		prompt = opts.prompt,
		kind = opts.kind,
		format_item = format_picker_item,
	}, on_choice)
end

local function prompt_text(opts, title, prompt, default_value, on_submit)
	return opts.input({
		title = title,
		prompt = prompt,
		default_value = default_value,
	}, on_submit)
end

local function perform(repo, choice, opts, args)
	opts = defaults(opts)
	if opts.before_mutation(repo, choice) == false then
		return
	end

	return opts.run_mutation(repo, choice, args, {
		cwd = repo.root,
		on_success = function(result)
			opts.after_mutation(repo, choice, result)
		end,
		on_error = function(err)
			opts.notify(err, vim.log.levels.ERROR)
		end,
	})
end

-- A trimmed name for a new local branch, or nil when the picker went stale, the
-- name is empty, or the branch already exists.
local function new_branch_name(name, context, opts)
	if opts.is_stale and opts.is_stale() then
		return nil
	end
	name = util.trim(name or "")
	if name == "" then
		return nil
	end
	if context.locals_by_name[name] then
		opts.notify("Local branch already exists: " .. name, vim.log.levels.WARN)
		return nil
	end
	return name
end

local function git_checkout(repo, item, context, opts)
	if item.ref_kind == "local_branch" then
		if context.head.current_branch == item.branch_name then
			return opts.notify(item.short .. " is already checked out", vim.log.levels.INFO)
		end
		return perform(repo, item, opts, { "git", "switch", "--", item.branch_name })
	end

	if item.ref_kind == "remote_branch" then
		local existing = context.locals_by_upstream[item.refname]
		if existing then
			if context.head.current_branch == existing.branch_name then
				return opts.notify(existing.short .. " is already checked out", vim.log.levels.INFO)
			end
			return perform(repo, existing, opts, { "git", "switch", "--", existing.branch_name })
		end

		local tail = item.refname:match("^refs/remotes/[^/]+/(.+)$")
		local function finish(name)
			name = new_branch_name(name, context, opts)
			if name then
				perform(repo, item, opts, { "git", "switch", "--track", "-c", name, "--", item.refname })
			end
		end

		if context.locals_by_name[tail] then
			return prompt_text(
				opts,
				string.format(" Track Remote Branch: %s ", display.label(repo.name or "")),
				" ",
				tail,
				finish
			)
		end
		return finish(tail)
	end

	return perform(repo, item, opts, { "git", "switch", "--detach", "--", item.refname })
end

local function git_create_branch(repo, base_ref, context, opts)
	local repo_label = display.label(repo.name or "")
	local title = base_ref
			and string.format(" New Branch From %s: %s ", display.label(base_ref.short or ""), repo_label)
		or string.format(" New Branch: %s ", repo_label)
	return prompt_text(opts, title, " ", "", function(name)
		name = new_branch_name(name, context, opts)
		if not name then
			return
		end
		local args = { "git", "switch", "--no-track", "-c", name }
		if base_ref and base_ref.refname then
			args[#args + 1] = "--"
			args[#args + 1] = base_ref.refname
		end
		perform(repo, {
			kind = "command",
			action = "git_create_branch",
			label = name,
			preserves_worktree = base_ref == nil,
		}, opts, args)
	end)
end

local function pick_git_refs(context, opts, spec, on_choice)
	local items = git_picker_items(context, spec)
	return select_items(items, {
		prompt = spec.prompt,
		kind = "git_switch",
		select = opts.select,
	}, on_choice)
end

local function execute_git(repo, context, choice, opts)
	if choice.kind == "command" then
		if choice.action == "git_create_branch" then
			return git_create_branch(repo, nil, context, opts)
		end
		-- Pick a branch or tag, then continue while the picker is still current.
		local function pick_ref(prompt, use)
			return pick_git_refs(context, opts, {
				include_commands = false,
				allowed = { local_branch = true, remote_branch = true, tag = true },
				prompt = prompt,
			}, function(ref)
				if ref and not (opts.is_stale and opts.is_stale()) then
					use(ref)
				end
			end)
		end
		if choice.action == "git_create_branch_from" then
			return pick_ref("Create new branch from " .. repo.name, function(ref)
				git_create_branch(repo, ref, context, opts)
			end)
		end
		if choice.action == "git_checkout_detached" then
			return pick_ref("Checkout detached in " .. repo.name, function(ref)
				perform(repo, ref, opts, { "git", "switch", "--detach", "--", ref.refname })
			end)
		end
		return
	end

	return git_checkout(repo, choice, context, opts)
end

local function valid_svn_manual_url(url)
	return type(url) == "string"
		and url ~= ""
		and url:sub(1, 1) ~= "-"
		and not url:match("[%s%c]")
		and (url:match("^[A-Za-z][A-Za-z0-9+.-]*://") ~= nil or url:match("^%^/") ~= nil)
end

local function svn_manual_switch(repo, context, opts)
	return prompt_text(
		opts,
		string.format(" Switch SVN URL: %s ", display.label(repo.name or "")),
		"󰌘 ",
		context.info.url,
		function(url)
			if opts.is_stale and opts.is_stale() then
				return
			end
			url = util.trim(url or "")
			if url == "" or url == context.info.url then
				return
			end
			if not valid_svn_manual_url(url) then
				return opts.notify("Invalid SVN URL: " .. display.label(url), vim.log.levels.WARN)
			end

			perform(repo, {
				kind = "svn_url",
				label = url,
				target_url = url,
			}, opts, { "svn", "switch", "--", url, repo.root })
		end
	)
end

local function execute_svn(repo, context, choice, opts)
	if choice.kind == "command" then
		return svn_manual_switch(repo, context, opts)
	end

	local current_url = context.info.url
	if choice.current or choice.target_url == current_url then
		return opts.notify(choice.label .. " is already checked out", vim.log.levels.INFO)
	end
	return perform(
		repo,
		choice,
		opts,
		{ "svn", "switch", "--ignore-ancestry", "--", util.svn_target(choice.target_url), repo.root }
	)
end

function M.open_async(repo, opts, run_command)
	opts = async_defaults(opts)
	local finalized = false
	local function finalize()
		if finalized then
			return
		end
		finalized = true
		if opts.on_complete then
			opts.on_complete()
		end
	end
	local task = M.collect_async(repo, run_command, function(context, err, raw)
		finalize()
		-- Cancellation invokes callbacks synchronously and the SVN chain can continue. Recheck
		-- liveness before showing a picker or error during teardown.
		if opts.is_stale and opts.is_stale() then
			return
		end
		opts.on_ready(repo, err)
		if raw and raw.cancelled then
			return
		end
		if not context then
			opts.notify(err or ("Unable to load switch targets for " .. repo.name), vim.log.levels.ERROR)
			return
		end

		local items = context.vcs == "git" and git_picker_items(context) or context.items
		if not items or #items == 0 then
			opts.notify("No switch targets found for " .. repo.name, vim.log.levels.WARN)
			return
		end

		return select_items(items, {
			prompt = context.vcs == "git" and ("Checkout branch or tag for " .. repo.name)
				or ("Switch working copy for " .. repo.name),
			kind = context.vcs == "git" and "git_switch" or nil,
			select = opts.select,
		}, function(choice)
			if not choice then
				return
			end
			-- Re-check: the picker is interactive, so the sidebar can be torn
			-- down between it opening and a selection being made.
			if opts.is_stale and opts.is_stale() then
				return
			end
			if context.vcs == "git" then
				return execute_git(repo, context, choice, opts)
			end
			return execute_svn(repo, context, choice, opts)
		end)
	end, {
		timeout_ms = opts.timeout_ms or SWITCH_TIMEOUT_MS,
		cancel_id = opts.cancel_id,
	})
	task:on_cancel(finalize)
	return task
end

function M._test_git_picker_items(context, opts)
	return git_picker_items(context, opts)
end

function M._test_format_picker_item(item, chunks)
	return format_picker_item(item, chunks)
end

return M
