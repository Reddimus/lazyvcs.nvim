-- Collects the targets a repository can switch to: Git branches and tags, or
-- SVN trunk, branches, and tags when the working copy uses the standard layout.
local util = require("lazyvcs.util")
local Task = require("lazyvcs.backends.task")
local svn_xml = require("lazyvcs.backends.xml")
local svn_url = require("lazyvcs.backends.svn_url")

local M = {}

local FIELD_SEP = "\0"
local SWITCH_TIMEOUT_MS = 30000
M.TIMEOUT_MS = SWITCH_TIMEOUT_MS

local function git_ref_kind(refname)
	if refname:match("^refs/heads/") then
		return "local_branch"
	end
	if refname:match("^refs/remotes/") then
		return "remote_branch"
	end
	if refname:match("^refs/tags/") then
		return "tag"
	end
	return "ref"
end

local function parse_git_ref_records(raw)
	local refs = {}
	for _, record in ipairs(util.split_lines(raw or "")) do
		local fields = vim.split(record, FIELD_SEP, { plain = true, trimempty = false })
		if #fields >= 12 then
			local refname = fields[1]
			local short = fields[2]
			local symbolic_head = refname:match("^refs/remotes/.+/HEAD$") and fields[12] ~= ""
			if short ~= "" and not symbolic_head then
				refs[#refs + 1] = {
					refname = refname,
					short = short,
					branch_name = refname:match("^refs/heads/(.+)$"),
					symref = fields[12],
					upstream_ref = fields[11],
					ref_kind = git_ref_kind(refname),
					short_hash = fields[3],
					relative_date = fields[4],
					iso_date = fields[5],
					author = fields[6],
					subject = fields[7],
					upstream = fields[8],
					track = fields[9],
					current = fields[10] == "*",
				}
			end
		end
	end
	return refs
end

local function git_command_items()
	return {
		{
			kind = "command",
			action = "git_create_branch",
			label = "Create new branch...",
			description = "from current HEAD",
			detail = "Create and switch to a new local branch",
			group = "commands",
			order = 1,
		},
		{
			kind = "command",
			action = "git_create_branch_from",
			label = "Create new branch from...",
			description = "choose a starting ref",
			detail = "Select a branch or tag, then create a new branch from it",
			group = "commands",
			order = 2,
		},
		{
			kind = "command",
			action = "git_checkout_detached",
			label = "Checkout detached...",
			description = "switch without a branch",
			detail = "Choose a branch or tag and check it out detached",
			group = "commands",
			order = 3,
		},
	}
end

function M.git_picker_items(context, opts)
	opts = opts or {}
	local items = {}
	if opts.include_commands ~= false then
		vim.list_extend(items, git_command_items())
	end

	local groups = {
		local_branch = "local_branches",
		remote_branch = "remote_branches",
		tag = "tags",
	}
	local order = {
		commands = 1,
		local_branches = 10,
		remote_branches = 20,
		tags = 30,
	}

	for _, ref in ipairs(context.refs) do
		if not opts.allowed or opts.allowed[ref.ref_kind] then
			local item = vim.tbl_extend("force", ref, {
				kind = ref.ref_kind,
				label = ref.short,
				description = ref.relative_date,
				detail = string.format("%s  %s  %s", ref.short_hash, ref.author, ref.subject),
				group = groups[ref.ref_kind] or "refs",
				order = order[groups[ref.ref_kind] or "refs"] or 10,
				seq = #items + 1,
			})
			items[#items + 1] = item
		end
	end

	table.sort(items, function(a, b)
		if (a.order or 99) ~= (b.order or 99) then
			return (a.order or 99) < (b.order or 99)
		end
		return (a.seq or 0) < (b.seq or 0)
	end)

	return items
end

local parse_svn_info_xml = svn_xml.parse_info
local parse_svn_list_xml = svn_xml.parse_list

local function svn_date_label(iso_date)
	if not iso_date or iso_date == "" then
		return ""
	end
	return iso_date:sub(1, 10)
end

local function detect_svn_layout(url, repository_root)
	local unknown = { standard = false, current_url = url }
	if not repository_root or repository_root == "" or url:sub(1, #repository_root + 1) ~= repository_root .. "/" then
		return unknown
	end
	url = url:sub(#repository_root + 1)
	local candidates = {}
	local base, suffix = url:match("^(.-)/trunk/(.*)$")
	if not base then
		base = url:match("^(.-)/trunk/?$")
		suffix = ""
	end
	if base then
		candidates[#candidates + 1] = {
			layout_root = base,
			target_kind = "trunk",
			target_name = "trunk",
			suffix = suffix or "",
		}
	end

	local branch_base, branch_name, branch_suffix = url:match("^(.-)/branches/([^/]+)/(.*)$")
	if not branch_base then
		branch_base, branch_name = url:match("^(.-)/branches/([^/]+)/?$")
		branch_suffix = ""
	end
	if branch_base then
		candidates[#candidates + 1] = {
			layout_root = branch_base,
			target_kind = "branch",
			target_name = branch_name,
			suffix = branch_suffix or "",
		}
	end

	local tag_base, tag_name, tag_suffix = url:match("^(.-)/tags/([^/]+)/(.*)$")
	if not tag_base then
		tag_base, tag_name = url:match("^(.-)/tags/([^/]+)/?$")
		tag_suffix = ""
	end
	if tag_base then
		candidates[#candidates + 1] = {
			layout_root = tag_base,
			target_kind = "tag",
			target_name = tag_name,
			suffix = tag_suffix or "",
		}
	end

	table.sort(candidates, function(a, b)
		return #a.layout_root < #b.layout_root
	end)
	if candidates[1] then
		candidates[1].target_name = candidates[1].target_name:gsub("%%(%x%x)", function(byte)
			return string.char(tonumber(byte, 16))
		end)
		candidates[1].standard = true
		candidates[1].layout_root = repository_root .. candidates[1].layout_root
		return candidates[1]
	end

	return unknown
end

local function build_svn_target_url(layout, target_kind, target_name)
	local root = layout.layout_root
	local suffix = layout.suffix ~= "" and ("/" .. layout.suffix) or ""
	if target_kind == "trunk" then
		return root .. "/trunk" .. suffix
	end
	if target_kind == "branch" then
		return string.format("%s/branches/%s%s", root, svn_url.encode_segment(target_name), suffix)
	end
	return string.format("%s/tags/%s%s", root, svn_url.encode_segment(target_name), suffix)
end

local function add_svn_target(items, layout, target_kind, entry, current)
	local label
	local kind
	if target_kind == "trunk" then
		label = "trunk"
		kind = "svn_trunk"
	else
		label = entry.name
		kind = target_kind == "branch" and "svn_branch" or "svn_tag"
	end
	items[#items + 1] = {
		kind = kind,
		target_kind = target_kind,
		target_name = entry and entry.name or "trunk",
		label = label,
		description = entry and svn_date_label(entry.date) or "",
		detail = entry and string.format("r%s  %s", entry.revision, entry.author) or "",
		current = current,
		target_url = build_svn_target_url(layout, target_kind, entry and entry.name or "trunk"),
		group = target_kind == "trunk" and "trunk" or (target_kind == "branch" and "branches" or "tags"),
		order = target_kind == "trunk" and 2 or (target_kind == "branch" and 3 or 4),
		seq = #items + 1,
	}
end

function M.collect_async(repo, run_command, on_done, opts)
	opts = opts or {}
	local task = Task.new(on_done, { cancel_id = opts.cancel_id })
	local function run(args, command_opts, callback)
		command_opts = vim.tbl_extend("keep", command_opts or {}, {
			timeout_ms = opts.timeout_ms or SWITCH_TIMEOUT_MS,
		})
		local handle = run_command(args, command_opts, function(...)
			if not task.cancelled and not task.done then
				callback(...)
			end
		end)
		task:add(handle)
		return handle
	end
	local function finish(...)
		return task:finish(...)
	end

	if repo.vcs == "git" then
		run({ "git", "branch", "--show-current" }, { kind = "switch" }, function(branch_result, branch_err, branch_raw)
			if not branch_result then
				return finish(nil, branch_err, branch_raw)
			end
			local branch = util.trim(branch_result.stdout or "")
			local function with_head(head)
				run({
					"git",
					"for-each-ref",
					"--sort=-committerdate",
					"--format=%(refname)"
						.. "%00%(refname:short)"
						.. "%00%(objectname:short)"
						.. "%00%(committerdate:relative)"
						.. "%00%(committerdate:iso8601-strict)"
						.. "%00%(authorname)"
						.. "%00%(subject)"
						.. "%00%(upstream:short)"
						.. "%00%(upstream:track)"
						.. "%00%(HEAD)"
						.. "%00%(upstream)"
						.. "%00%(symref)",
					"refs/heads",
					"refs/remotes",
					"refs/tags",
				}, { kind = "switch" }, function(result, err, raw)
					if not result then
						return finish(nil, err, raw)
					end
					if result.stdout_truncated then
						return finish(nil, "Switch targets exceeded the output limit; use Git directly to select a ref")
					end
					local refs = parse_git_ref_records(result.stdout)
					local locals_by_name = {}
					local locals_by_upstream = {}
					for _, ref in ipairs(refs) do
						if ref.ref_kind == "local_branch" then
							locals_by_name[ref.branch_name] = ref
							if ref.upstream_ref and ref.upstream_ref ~= "" then
								if ref.current or not locals_by_upstream[ref.upstream_ref] then
									locals_by_upstream[ref.upstream_ref] = ref
								end
							end
						end
					end
					finish({
						repo = repo,
						vcs = "git",
						head = head,
						refs = refs,
						locals_by_name = locals_by_name,
						locals_by_upstream = locals_by_upstream,
						items = nil,
					})
				end)
			end
			if branch ~= "" then
				return with_head({
					current_branch = branch,
					detached = false,
					head = branch,
				})
			end
			run(
				{ "git", "rev-parse", "--short", "HEAD" },
				{ kind = "switch" },
				function(short_result, short_err, short_raw)
					if not short_result and short_raw and (short_raw.cancelled or short_raw.timed_out) then
						return finish(nil, short_err, short_raw)
					end
					local short = util.trim(short_result and short_result.stdout or "")
					with_head({
						current_branch = nil,
						detached = short_result ~= nil,
						unborn = short_result == nil,
						head = short ~= "" and short or "HEAD",
						error = short_result and nil or short_err,
					})
				end
			)
		end)
		return task
	end

	run(
		{ "svn", "info", "--xml", util.svn_target(repo.root) },
		{ kind = "switch" },
		function(info_result, info_err, info_raw)
			if not info_result then
				return finish(nil, info_err, info_raw)
			end
			local info = parse_svn_info_xml(info_result.stdout)
			if not info or not info.url then
				return finish(nil, "Unable to parse svn info for " .. repo.name)
			end
			local layout = detect_svn_layout(info.url, info.root)
			local context = {
				repo = repo,
				vcs = "svn",
				info = info,
				layout = layout,
				current_target = layout.standard
						and (layout.target_kind == "trunk" and "trunk" or (layout.target_kind == "branch" and ("branches/" .. layout.target_name) or ("tags/" .. layout.target_name)))
					or nil,
			}
			local items = {
				{
					kind = "command",
					action = "svn_switch_url",
					label = "Switch URL...",
					description = layout.standard and "manual target" or info.url,
					detail = "Enter a repository URL and switch this working copy to it",
					group = "commands",
					order = 1,
				},
			}
			if not layout.standard then
				context.items = items
				return finish(context)
			end

			local root = layout.layout_root
			-- Distinct name: a local `finish` here would shadow the outer `finish`
			-- above and make the call below recurse into itself.
			local function finish_sorted()
				table.sort(items, function(a, b)
					if (a.order or 99) ~= (b.order or 99) then
						return (a.order or 99) < (b.order or 99)
					end
					return (a.seq or 0) < (b.seq or 0)
				end)
				context.items = items
				finish(context)
			end

			local function is_svn_missing(err)
				err = tostring(err or "")
				return err:match("W160013") ~= nil
					or err:match("E160013") ~= nil
					or err:match("E200009") ~= nil
					or err:match("W155010") ~= nil
					or err:match("non%-existent") ~= nil
					or err:match("not found") ~= nil
			end
			local function svn_list_error(res, err, label)
				if res and res.stdout_truncated then
					return "SVN " .. label .. " listing exceeded the output limit"
				end
				if not res and err and not is_svn_missing(err) then
					return err
				end
			end

			run(
				{ "svn", "info", "--xml", util.svn_target(root .. "/trunk") },
				{ kind = "switch" },
				function(trunk_info, trunk_err, trunk_raw)
					if trunk_raw and trunk_raw.cancelled then
						return finish(nil, trunk_err, trunk_raw)
					end
					if not trunk_info and trunk_err and not is_svn_missing(trunk_err) then
						return finish(nil, trunk_err, trunk_raw)
					end
					if trunk_info then
						local trunk_meta = parse_svn_info_xml(trunk_info.stdout) or {}
						add_svn_target(items, layout, "trunk", {
							name = "trunk",
							revision = trunk_meta.revision or "",
							author = "",
							date = "",
						}, layout.target_kind == "trunk")
					end
					run(
						{ "svn", "ls", "--xml", util.svn_target(root .. "/branches") },
						{ kind = "switch" },
						function(branches, branches_err, branches_raw)
							if branches_raw and branches_raw.cancelled then
								return finish(nil, branches_err, branches_raw)
							end
							local list_err = svn_list_error(branches, branches_err, "branches")
							if list_err then
								return finish(nil, list_err, branches_raw)
							end
							if branches then
								for _, entry in ipairs(parse_svn_list_xml(branches.stdout)) do
									add_svn_target(
										items,
										layout,
										"branch",
										entry,
										layout.target_kind == "branch" and layout.target_name == entry.name
									)
								end
							end
							run(
								{ "svn", "ls", "--xml", util.svn_target(root .. "/tags") },
								{ kind = "switch" },
								function(tags, tags_err, tags_raw)
									if tags_raw and tags_raw.cancelled then
										return finish(nil, tags_err, tags_raw)
									end
									local tags_list_err = svn_list_error(tags, tags_err, "tags")
									if tags_list_err then
										return finish(nil, tags_list_err, tags_raw)
									end
									if tags then
										for _, entry in ipairs(parse_svn_list_xml(tags.stdout)) do
											add_svn_target(
												items,
												layout,
												"tag",
												entry,
												layout.target_kind == "tag" and layout.target_name == entry.name
											)
										end
									end
									finish_sorted()
								end
							)
						end
					)
				end
			)
		end
	)
	return task
end

return M
