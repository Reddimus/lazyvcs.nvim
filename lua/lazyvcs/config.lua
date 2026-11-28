local M = {}

local defaults = {
	debounce_ms = 120,
	diff_highlighting = "syntax",
	diff_style = { enabled = true, filler = "auto", removed = true },
	base_window = {
		width = 0.5,
		collapse_absent = true,
		-- Keep the two panes' cursors on corresponding lines. `:diffthis` already
		-- sets 'cursorbind'; lazyvcs re-asserts it so a later ftplugin or
		-- colorscheme cannot silently unbind the pair.
		cursor_sync = true,
		-- "auto" pads wrapped lines with virtual rows to align stationary panes. "off"
		-- keeps native scrollbind.
		align_wrapped = "off",
	},
	use_gitsigns = true,
	set_winbar = true,
	session_keymaps = true,
	patch = { include_untracked = true },
	compare = {
		editable = true,
		collapse_absent = true,
		max_cached_files = 32,
		keymaps = { files = "<leader>vf", edit = "<leader>ve", help = "<leader>v?" },
	},
	keymaps = {
		close = "q",
		next_hunk = "]v",
		prev_hunk = "[v",
		next_file = "]b",
		prev_file = "[b",
		revert_hunk = "<leader>vr",
	},
	signs = {
		enabled = true,
		debounce_ms = 120,
		sign_priority = 6,
		max_file_bytes = 1024 * 1024,
		text = {
			add = "┃",
			change = "┃",
			delete = "_",
			topdelete = "‾",
			changedelete = "~",
		},
	},
	blame = {
		mode = "inline",
		persist = true,
		delay_ms = 150,
		loading_delay_ms = 750,
		loading_text = "Blame loading...",
		uncommitted_text = "Uncommitted line",
		format = "{author}, {date} - {revision_label}",
		max_width = 80,
		split_min_width = 20,
		split_max_width = 37,
	},
	source_control = {
		enabled = true,
		ui = "auto",
		scan_depth = 3,
		width = 38,
		auto_expand_width = false,
		auto_expand_max_width_ratio = 0.5,
		show_clean = false,
		confirm_mutations = true,
		remote_refresh = "manual",
		remote_refresh_interval_ms = 60000,
		sync_button_behavior = "picker",
		always_show_repositories = false,
		selection_mode = "multiple",
		repositories_sort = "discovery_time",
		changes_view_mode = "list",
		changes_sort = "path",
		compact_folders = true,
		show_action_button = true,
		show_input_action_button = true,
		remote_error_notifications = "summary",
		background = {
			git_workers = 4,
			svn_workers = 1,
			status_timeout_ms = 30000,
			remote_timeout_ms = 30000,
			switch_timeout_ms = 30000,
			mutation_timeout_ms = 120000,
			history_limit = 100,
		},
	},
	ai = {
		commit_message = {
			provider = "copilotchat",
			provider_order = { "copilotchat", "claude", "codex", "gemini", "copilot_cli" },
			instructions = "",
			timeout_ms = 30000,
			max_context_chars = 12000,
			context = "staged_first",
			generate_key = "gm",
			insert_generate_key = "<C-g>",
			confirm_privacy = true,
		},
	},
}

local options = vim.deepcopy(defaults)

local function finite_number(name, value)
	vim.validate(name, value, "number")
	if value ~= value or value == math.huge or value == -math.huge then
		error("lazyvcs " .. name .. " must be a finite number")
	end
end

local function optional_keymap(name, value)
	if value ~= false and type(value) ~= "string" then
		error("lazyvcs " .. name .. " must be a string or false")
	end
	if type(value) == "string" and vim.trim(value) == "" then
		error("lazyvcs " .. name .. " must not be empty")
	end
end

local function warn_unknown_options(provided, known, prefix)
	if type(provided) ~= "table" or type(known) ~= "table" then
		return
	end
	for key, value in pairs(provided) do
		local path = prefix == "" and tostring(key) or (prefix .. "." .. tostring(key))
		if known[key] == nil then
			vim.notify_once("lazyvcs: unknown option '" .. path .. "'", vim.log.levels.WARN)
		elseif
			type(value) == "table"
			and type(known[key]) == "table"
			and not vim.islist(value)
			and not vim.islist(known[key])
		then
			warn_unknown_options(value, known[key], path)
		end
	end
end

local function normalize_width(width)
	if width <= 0 then
		error("lazyvcs base_window.width must be greater than 0")
	end

	return width
end

local function normalize(opts)
	vim.validate("diff_style", opts.diff_style, "table")
	vim.validate("diff_style.enabled", opts.diff_style.enabled, "boolean")
	vim.validate("diff_style.removed", opts.diff_style.removed, "boolean")
	local filler = opts.diff_style.filler
	if
		type(filler) ~= "string" or (filler ~= "auto" and (filler:find("[%c]") or vim.fn.strdisplaywidth(filler) ~= 1))
	then
		error('lazyvcs diff_style.filler must be "auto" or a single display cell')
	end
	if opts.diff_highlighting ~= "syntax" and opts.diff_highlighting ~= "editor" then
		error('lazyvcs diff_highlighting must be "syntax" or "editor"')
	end
	vim.validate("use_gitsigns", opts.use_gitsigns, "boolean")
	vim.validate("set_winbar", opts.set_winbar, "boolean")
	vim.validate("session_keymaps", opts.session_keymaps, "boolean")
	vim.validate("keymaps", opts.keymaps, "table")
	vim.validate("patch", opts.patch, "table")
	vim.validate("patch.include_untracked", opts.patch.include_untracked, "boolean")
	vim.validate("compare", opts.compare, "table")
	vim.validate("compare.editable", opts.compare.editable, "boolean")
	vim.validate("compare.collapse_absent", opts.compare.collapse_absent, "boolean")
	vim.validate("compare.keymaps", opts.compare.keymaps, "table")
	finite_number("compare.max_cached_files", opts.compare.max_cached_files)
	if
		opts.compare.max_cached_files < 0
		or opts.compare.max_cached_files ~= math.floor(opts.compare.max_cached_files)
	then
		error("lazyvcs compare.max_cached_files must be a nonnegative integer")
	end
	vim.validate("base_window", opts.base_window, "table")
	vim.validate("base_window.collapse_absent", opts.base_window.collapse_absent, "boolean")
	vim.validate("source_control", opts.source_control, "table")
	vim.validate("signs", opts.signs, "table")
	vim.validate("blame", opts.blame, "table")
	vim.validate("ai", opts.ai, "table")
	vim.validate("ai.commit_message", opts.ai.commit_message, "table")

	vim.validate("base_window.cursor_sync", opts.base_window.cursor_sync, "boolean")
	vim.validate("base_window.align_wrapped", opts.base_window.align_wrapped, "string")
	vim.validate("signs.enabled", opts.signs.enabled, "boolean")
	vim.validate("signs.text", opts.signs.text, "table")
	vim.validate("blame.mode", opts.blame.mode, "string")
	vim.validate("blame.persist", opts.blame.persist, "boolean")
	vim.validate("blame.loading_text", opts.blame.loading_text, "string")
	vim.validate("blame.uncommitted_text", opts.blame.uncommitted_text, "string")
	vim.validate("blame.format", opts.blame.format, "string")
	vim.validate("source_control.enabled", opts.source_control.enabled, "boolean")
	vim.validate("source_control.ui", opts.source_control.ui, "string")
	vim.validate("source_control.auto_expand_width", opts.source_control.auto_expand_width, "boolean")
	vim.validate("source_control.show_clean", opts.source_control.show_clean, "boolean")
	vim.validate("source_control.confirm_mutations", opts.source_control.confirm_mutations, "boolean")
	vim.validate("source_control.remote_refresh", opts.source_control.remote_refresh, "string")
	vim.validate("source_control.sync_button_behavior", opts.source_control.sync_button_behavior, "string")
	vim.validate("source_control.always_show_repositories", opts.source_control.always_show_repositories, "boolean")
	vim.validate("source_control.selection_mode", opts.source_control.selection_mode, "string")
	vim.validate("source_control.repositories_sort", opts.source_control.repositories_sort, "string")
	vim.validate("source_control.changes_view_mode", opts.source_control.changes_view_mode, "string")
	vim.validate("source_control.changes_sort", opts.source_control.changes_sort, "string")
	vim.validate("source_control.compact_folders", opts.source_control.compact_folders, "boolean")
	vim.validate("source_control.show_action_button", opts.source_control.show_action_button, "boolean")
	vim.validate("source_control.show_input_action_button", opts.source_control.show_input_action_button, "boolean")
	vim.validate("source_control.remote_error_notifications", opts.source_control.remote_error_notifications, "string")
	vim.validate("source_control.background", opts.source_control.background, "table")
	vim.validate("ai.commit_message.provider", opts.ai.commit_message.provider, "string")
	vim.validate("ai.commit_message.provider_order", opts.ai.commit_message.provider_order, "table")
	vim.validate("ai.commit_message.instructions", opts.ai.commit_message.instructions, "string")
	vim.validate("ai.commit_message.context", opts.ai.commit_message.context, "string")
	vim.validate("ai.commit_message.generate_key", opts.ai.commit_message.generate_key, "string")
	vim.validate("ai.commit_message.insert_generate_key", opts.ai.commit_message.insert_generate_key, "string")
	local function mapping_identity(key)
		return vim.api.nvim_replace_termcodes(key, true, true, true)
	end
	for _, name in ipairs({ "generate_key", "insert_generate_key" }) do
		local key = mapping_identity(opts.ai.commit_message[name])
		if
			key == mapping_identity("<CR>")
			or key == mapping_identity("<Esc>")
			or (name == "generate_key" and key == "q")
		then
			error("lazyvcs ai.commit_message." .. name .. " conflicts with a commit popup control")
		end
	end
	vim.validate("ai.commit_message.confirm_privacy", opts.ai.commit_message.confirm_privacy, "boolean")
	vim.validate("signs.text.add", opts.signs.text.add, "string")
	vim.validate("signs.text.change", opts.signs.text.change, "string")
	vim.validate("signs.text.delete", opts.signs.text.delete, "string")
	vim.validate("signs.text.topdelete", opts.signs.text.topdelete, "string")
	vim.validate("signs.text.changedelete", opts.signs.text.changedelete, "string")

	for name, glyph in pairs(opts.signs.text) do
		if
			glyph ~= ""
			and (
				vim.fn.strtrans(glyph) ~= glyph
				or vim.fn.strdisplaywidth(glyph) < 1
				or vim.fn.strdisplaywidth(glyph) > 2
			)
		then
			error("lazyvcs signs.text." .. name .. " must be empty or printable text occupying one or two cells")
		end
	end

	for name, value in pairs({
		["debounce_ms"] = opts.debounce_ms,
		["base_window.width"] = opts.base_window.width,
		["signs.debounce_ms"] = opts.signs.debounce_ms,
		["signs.sign_priority"] = opts.signs.sign_priority,
		["signs.max_file_bytes"] = opts.signs.max_file_bytes,
		["blame.delay_ms"] = opts.blame.delay_ms,
		["blame.loading_delay_ms"] = opts.blame.loading_delay_ms,
		["blame.max_width"] = opts.blame.max_width,
		["blame.split_min_width"] = opts.blame.split_min_width,
		["blame.split_max_width"] = opts.blame.split_max_width,
		["source_control.scan_depth"] = opts.source_control.scan_depth,
		["source_control.width"] = opts.source_control.width,
		["source_control.auto_expand_max_width_ratio"] = opts.source_control.auto_expand_max_width_ratio,
		["source_control.remote_refresh_interval_ms"] = opts.source_control.remote_refresh_interval_ms,
		["ai.commit_message.timeout_ms"] = opts.ai.commit_message.timeout_ms,
		["ai.commit_message.max_context_chars"] = opts.ai.commit_message.max_context_chars,
		["source_control.background.git_workers"] = opts.source_control.background.git_workers,
		["source_control.background.svn_workers"] = opts.source_control.background.svn_workers,
		["source_control.background.status_timeout_ms"] = opts.source_control.background.status_timeout_ms,
		["source_control.background.remote_timeout_ms"] = opts.source_control.background.remote_timeout_ms,
		["source_control.background.switch_timeout_ms"] = opts.source_control.background.switch_timeout_ms,
		["source_control.background.mutation_timeout_ms"] = opts.source_control.background.mutation_timeout_ms,
		["source_control.background.history_limit"] = opts.source_control.background.history_limit,
	}) do
		finite_number(name, value)
	end

	local active_keymaps = {}
	local reserved = {}
	local function effective(key)
		return vim.api.nvim_replace_termcodes(key, true, true, true)
	end
	for _, action in ipairs(require("lazyvcs.compare_actions")) do
		if action.key then
			reserved[effective(action.key)] = true
		end
	end
	reserved[effective("<2-LeftMouse>")] = true
	for name, value in pairs(opts.keymaps) do
		optional_keymap("keymaps." .. name, value)
		if value ~= false then
			local key = effective(value)
			if
				opts.session_keymaps
				and vim.tbl_contains({ "next_file", "prev_file", "next_hunk", "prev_hunk" }, name)
				and reserved[key]
			then
				error("lazyvcs keymaps." .. name .. " conflicts with a fixed Compare action (" .. value .. ")")
			end
			if active_keymaps[key] then
				error(string.format("lazyvcs keymaps.%s duplicates keymaps.%s (%s)", name, active_keymaps[key], value))
			end
			active_keymaps[key] = name
		end
	end
	local compare_keys = {}
	for _, name in ipairs({ "next_file", "prev_file", "next_hunk", "prev_hunk" }) do
		local key = opts.keymaps[name]
		if key then
			compare_keys[effective(key)] = "keymaps." .. name
		end
	end
	for name, value in pairs(opts.compare.keymaps) do
		optional_keymap("compare.keymaps." .. name, value)
		if value and opts.session_keymaps then
			local key = effective(value)
			if compare_keys[key] then
				error("lazyvcs compare.keymaps." .. name .. " duplicates " .. compare_keys[key])
			end
			compare_keys[key] = "compare.keymaps." .. name
		end
	end

	opts.debounce_ms = math.max(0, math.floor(opts.debounce_ms))
	opts.base_window.width = normalize_width(opts.base_window.width)
	if not vim.tbl_contains({ "auto", "off" }, opts.base_window.align_wrapped) then
		error("lazyvcs base_window.align_wrapped must be 'auto' or 'off'")
	end
	opts.signs.debounce_ms = math.max(0, math.floor(opts.signs.debounce_ms))
	opts.signs.sign_priority = math.min(65535, math.max(1, math.floor(opts.signs.sign_priority)))
	opts.signs.max_file_bytes = math.max(0, math.floor(opts.signs.max_file_bytes))
	if not vim.tbl_contains({ "inline", "split", "off" }, opts.blame.mode) then
		error("lazyvcs blame.mode must be 'inline', 'split', or 'off'")
	end
	opts.blame.delay_ms = math.max(0, math.floor(opts.blame.delay_ms))
	opts.blame.loading_delay_ms = math.max(0, math.floor(opts.blame.loading_delay_ms))
	opts.blame.max_width = math.max(10, math.floor(opts.blame.max_width))
	opts.blame.split_min_width = math.max(10, math.floor(opts.blame.split_min_width))
	opts.blame.split_max_width = math.max(opts.blame.split_min_width, math.floor(opts.blame.split_max_width))
	if not vim.tbl_contains({ "auto", "native" }, opts.source_control.ui) then
		error("lazyvcs source_control.ui must be 'auto' or 'native'")
	end
	opts.source_control.scan_depth = math.max(1, math.floor(opts.source_control.scan_depth))
	opts.source_control.width = math.max(20, math.floor(opts.source_control.width))
	opts.source_control.auto_expand_max_width_ratio =
		math.min(1, math.max(0.1, opts.source_control.auto_expand_max_width_ratio))
	opts.source_control.remote_refresh_interval_ms =
		math.max(0, math.floor(opts.source_control.remote_refresh_interval_ms))
	if not vim.tbl_contains({ "manual", "on_open" }, opts.source_control.remote_refresh) then
		error("lazyvcs source_control.remote_refresh must be 'manual' or 'on_open'")
	end
	if not vim.tbl_contains({ "single", "multiple" }, opts.source_control.selection_mode) then
		error("lazyvcs source_control.selection_mode must be 'single' or 'multiple'")
	end
	if not vim.tbl_contains({ "discovery_time", "name", "path" }, opts.source_control.repositories_sort) then
		error("lazyvcs source_control.repositories_sort must be 'discovery_time', 'name', or 'path'")
	end
	if not vim.tbl_contains({ "list", "tree" }, opts.source_control.changes_view_mode) then
		error("lazyvcs source_control.changes_view_mode must be 'list' or 'tree'")
	end
	if not vim.tbl_contains({ "path", "name", "status" }, opts.source_control.changes_sort) then
		error("lazyvcs source_control.changes_sort must be 'path', 'name', or 'status'")
	end
	if not vim.tbl_contains({ "picker", "direct" }, opts.source_control.sync_button_behavior) then
		error("lazyvcs source_control.sync_button_behavior must be 'picker' or 'direct'")
	end
	if not vim.tbl_contains({ "summary", "inline", "notify" }, opts.source_control.remote_error_notifications) then
		error("lazyvcs source_control.remote_error_notifications must be 'summary', 'inline', or 'notify'")
	end
	if
		not vim.tbl_contains(
			{ "auto", "copilotchat", "claude", "codex", "gemini", "copilot_cli", "off" },
			opts.ai.commit_message.provider
		)
	then
		error("lazyvcs ai.commit_message.provider must be 'auto', a supported provider, or 'off'")
	end
	if not vim.islist(opts.ai.commit_message.provider_order) or #opts.ai.commit_message.provider_order == 0 then
		error("lazyvcs ai.commit_message.provider_order must be a non-empty list")
	end
	if
		not vim.tbl_contains({ "staged_first", "staged", "unstaged", "all", "status" }, opts.ai.commit_message.context)
	then
		error("lazyvcs ai.commit_message.context must be 'staged_first', 'staged', 'unstaged', 'all', or 'status'")
	end
	if vim.trim(opts.ai.commit_message.generate_key) == "" then
		error("lazyvcs ai.commit_message.generate_key must not be empty")
	end
	if vim.trim(opts.ai.commit_message.insert_generate_key) == "" then
		error("lazyvcs ai.commit_message.insert_generate_key must not be empty")
	end
	local seen_providers = {}
	for _, provider in ipairs(opts.ai.commit_message.provider_order) do
		if not vim.tbl_contains({ "copilotchat", "claude", "codex", "gemini", "copilot_cli" }, provider) then
			error("lazyvcs ai.commit_message.provider_order contains an unsupported provider")
		end
		if seen_providers[provider] then
			error("lazyvcs ai.commit_message.provider_order contains duplicate provider '" .. provider .. "'")
		end
		seen_providers[provider] = true
	end
	opts.ai.commit_message.timeout_ms = math.max(0, math.floor(opts.ai.commit_message.timeout_ms))
	opts.ai.commit_message.max_context_chars = math.max(1000, math.floor(opts.ai.commit_message.max_context_chars))
	opts.source_control.background.git_workers = math.max(1, math.floor(opts.source_control.background.git_workers))
	opts.source_control.background.svn_workers = math.max(1, math.floor(opts.source_control.background.svn_workers))
	opts.source_control.background.status_timeout_ms =
		math.max(0, math.floor(opts.source_control.background.status_timeout_ms))
	opts.source_control.background.remote_timeout_ms =
		math.max(0, math.floor(opts.source_control.background.remote_timeout_ms))
	opts.source_control.background.switch_timeout_ms =
		math.max(0, math.floor(opts.source_control.background.switch_timeout_ms))
	if math.floor(opts.source_control.background.mutation_timeout_ms) <= 0 then
		error("lazyvcs source_control.background.mutation_timeout_ms must be greater than 0")
	end
	opts.source_control.background.mutation_timeout_ms = math.floor(opts.source_control.background.mutation_timeout_ms)
	opts.source_control.background.history_limit =
		math.min(10000, math.max(1, math.floor(opts.source_control.background.history_limit)))
	return opts
end

function M.setup(opts)
	warn_unknown_options(opts, defaults, "")
	local merged = vim.tbl_deep_extend("force", vim.deepcopy(defaults), opts or {})
	local commit_message = type(opts) == "table"
		and type(opts.ai) == "table"
		and type(opts.ai.commit_message) == "table"
		and opts.ai.commit_message
	if commit_message and commit_message.provider_order ~= nil then
		merged.ai.commit_message.provider_order = vim.deepcopy(commit_message.provider_order)
	end
	options = normalize(merged)
	return options
end

function M.get()
	return options
end

return M
