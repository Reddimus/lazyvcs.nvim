-- Starting Neovim should load only registration modules; features load on first use.
return function(ctx)
	local h = ctx.helpers
	local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
	-- The most setup({}) may load.
	local startup = { ["lazyvcs"] = true, ["lazyvcs.bootstrap"] = true, ["lazyvcs.config"] = true }
	local function run(...)
		local f = h.make_git_fixture()
		local child = { vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE" }
		vim.list_extend(child, { "-l", root .. "/tests/fixtures/startup_modules.lua", root, f.file, ... })
		return vim.json.decode(h.exec(child, f.root))
	end
	local function has(list, name)
		return vim.tbl_contains(list, name)
	end
	-- Each scenario reports ok when the feature still reaches its buffer.
	local function scenario(name)
		local f = h.make_git_fixture()
		local child = { vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE" }
		vim.list_extend(child, { "-l", root .. "/tests/fixtures/startup_events.lua", root, f.file, name })
		assert(vim.json.decode(h.exec(child, f.root)).ok, name .. " failed")
	end
	local cases = {}
	for name, title in pairs({
		earlier_callback = "test_core_startup_signs_reach_read_when_earlier_callback_loads_them",
		buf_enter = "test_core_startup_signs_reach_targeted_buf_enter",
		noautocmd_edit = "test_core_startup_cursor_move_sets_up_after_noautocmd_edit",
		snapshot_order = "test_core_startup_compare_keeps_snapshot_reader_order",
		lazy_load = "test_core_startup_resession_attaches_on_lazy_load",
		resession_loaded = "test_core_startup_resession_attaches_when_loaded",
	}) do
		cases[#cases + 1] = {
			title,
			function()
				scenario(name)
			end,
		}
	end
	table.sort(cases, function(a, b)
		return a[1] < b[1]
	end)
	return vim.list_extend({
		{
			"test_core_startup_loads_features_on_first_use",
			function()
				local report = run()
				assert(vim.deep_equal(report.plugin, { "lazyvcs.bootstrap" }), vim.inspect(report.plugin))
				for _, name in ipairs(report.setup) do
					assert(startup[name], "setup() loaded " .. name .. ": " .. vim.inspect(report.setup))
				end
				assert(
					has(report.completion, "sidebar") and has(report.completion, "blame"),
					vim.inspect(report.completion)
				)
				assert(
					vim.deep_equal(report.snapshot, { "Snapshot no longer available" }),
					vim.inspect(report.snapshot)
				)
				for _, name in ipairs({ "lazyvcs.signs", "lazyvcs.blame", "lazyvcs.backends" }) do
					assert(not has(report.before_file, name), name .. " loaded before a file opened")
					assert(has(report.file, name), name .. " did not load for the first file")
				end
				assert(report.signs, "signs did not attach to the first file")
			end,
		},
		{
			"test_core_startup_defaults_are_already_valid",
			function()
				-- setup({}) skips validation, so the defaults must pass it unchanged.
				local config = assert(loadfile(root .. "/lua/lazyvcs/config.lua"))()
				local checked = require("lazyvcs.config_validate").resolve(config.setup({}), {})
				assert(vim.deep_equal(checked, config.setup({})), "validation changed the defaults")
			end,
		},
		{
			"test_core_startup_git_only_machine_skips_subversion_backend",
			function()
				local report = run("without-svn")
				assert(report.signs, "Git signs did not attach")
				assert(not has(report.file, "lazyvcs.backends.svn"), vim.inspect(report.file))
				assert(not has(report.file, "lazyvcs.backends.xml"), vim.inspect(report.file))
			end,
		},
	}, cases)
end
