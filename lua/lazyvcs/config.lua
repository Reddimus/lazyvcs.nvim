local M = {}

-- A constructor instead of a table copied with vim.deepcopy(): at startup,
-- LuaJIT spends more time tracing that recursive copy than the copy takes.
local function defaults()
	return {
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
			stage_hunk = "<leader>va",
			unstage_hunk = "<leader>vu",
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
end

-- setup() without options skips validation: the defaults are already valid.
local options

function M.setup(opts)
	if opts == nil or (type(opts) == "table" and next(opts) == nil) then
		options = defaults()
	else
		options = require("lazyvcs.config_validate").resolve(defaults(), opts)
	end
	return options
end

function M.get()
	if not options then
		options = defaults()
	end
	return options
end

return M
