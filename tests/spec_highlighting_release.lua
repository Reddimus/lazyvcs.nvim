-- A window highlight namespace belongs to the window, so a buffer switch keeps it.
-- Release must restore a pooled namespace even when the window shows another buffer.
return function(ctx)
	local api, h = vim.api, ctx.helpers
	local cases = {}
	local function add(name, fn)
		cases[#cases + 1] = {
			name,
			function()
				local global_ns, hidden = api.nvim_get_hl_ns({}), vim.o.hidden
				local buffers = {}
				for _, buf in ipairs(api.nvim_list_bufs()) do
					buffers[buf] = true
				end
				-- Setting a window namespace, even back to -1, changes how Neovim 0.11
				-- treats that window. Use a tab of its own and close it, so later specs
				-- never reuse a window this one touched.
				local home = api.nvim_get_current_tabpage()
				vim.cmd("tabnew")
				local ok, err = xpcall(fn, debug.traceback)
				api.nvim_set_hl_ns(global_ns)
				vim.o.hidden = true
				h.cleanup()
				for _, win in ipairs(api.nvim_list_wins()) do
					pcall(require("lazyvcs.highlighting").release, win)
				end
				if api.nvim_tabpage_is_valid(home) then
					api.nvim_set_current_tabpage(home)
				end
				vim.cmd("silent! tabonly!")
				vim.cmd("silent! only!")
				for _, buf in ipairs(api.nvim_list_bufs()) do
					if not buffers[buf] then
						pcall(api.nvim_buf_delete, buf, { force = true })
					end
				end
				vim.o.hidden = hidden
				assert(ok, err)
			end,
		}
	end
	local function pool_name(win)
		local ns = api.nvim_get_hl_ns({ winid = win })
		for name, id in pairs(api.nvim_get_namespaces()) do
			if id == ns then
				return name:match("^lazyvcs%-diff%-highlighting%-%d+$")
			end
		end
	end
	local function describe(win)
		return pool_name(win) or tostring(api.nvim_get_hl_ns({ winid = win }))
	end
	-- A named namespace is an explicit theme, so Diff highlighting uses its pool.
	local function theme(name)
		local ns = api.nvim_create_namespace(name)
		api.nvim_set_hl(ns, "Comment", { fg = 0x00ff00 })
		return ns
	end
	local function scratch(text)
		local buf = api.nvim_create_buf(true, false)
		api.nvim_buf_set_lines(buf, 0, -1, false, { text })
		return buf
	end

	add("test_core_highlighting_release_after_buffer_switch_restores_window_namespace", function()
		local guard = require("lazyvcs.highlighting")
		vim.o.hidden = true
		local win = api.nvim_get_current_win()
		local global, explicit = theme("lazyvcs-test-release-global"), theme("lazyvcs-test-release-window")
		local function applied(owner)
			api.nvim_set_hl_ns(owner == "global" and global or 0)
			api.nvim_win_set_hl_ns(win, owner == "window" and explicit or -1)
			local previous = api.nvim_get_hl_ns({ winid = win })
			local source, target = scratch("source"), scratch("target")
			api.nvim_win_set_buf(win, source)
			guard.apply(win, "syntax", "new")
			assert(pool_name(win), owner .. ": explicit theme did not use a pooled namespace")
			return previous, target
		end
		for _, owner in ipairs({ "global", "window" }) do
			-- With autocmds, BufWinEnter releases the departed state. Without them,
			-- nothing observes the switch before the caller's release.
			for _, prefix in ipairs({ "", "noautocmd " }) do
				local label = owner .. "/" .. (prefix == "" and "autocmd" or "noautocmd")
				local previous, target = applied(owner)
				vim.cmd(prefix .. "buffer " .. target)
				guard.release(win)
				assert(
					api.nvim_get_hl_ns({ winid = win }) == previous,
					label .. ": window kept namespace " .. describe(win) .. ", expected " .. previous
				)
			end
		end
		-- A namespace set after the switch belongs to its new owner.
		local _, target = applied("global")
		vim.cmd("noautocmd buffer " .. target)
		local external = theme("lazyvcs-test-release-external")
		api.nvim_win_set_hl_ns(win, external)
		guard.release(win)
		assert(
			api.nvim_get_hl_ns({ winid = win }) == external,
			"release replaced a later namespace owner with " .. describe(win)
		)
	end)

	add("test_live_diff_close_after_transfer_restores_window_namespace", function()
		local state = require("lazyvcs.state")
		h.setup({ debounce_ms = 10 })
		vim.o.hidden = true
		local global = theme("lazyvcs-test-release-live")
		-- The control transfer releases on BufWinLeave while the source is still shown.
		for _, shared in ipairs({ false, true }) do
			local label = shared and "source kept visible" or "control"
			local f = h.make_git_transfer_fixture()
			api.nvim_set_hl_ns(global)
			vim.cmd.edit(vim.fn.fnameescape(f.file1))
			local win, source = api.nvim_get_current_win(), api.nvim_get_current_buf()
			require("lazyvcs.util").editor_window(win)
			api.nvim_win_set_hl_ns(win, -1)
			vim.cmd("LazyVCS diff open")
			ctx.wait_for(function()
				return state.get(source) ~= nil
			end, label .. ": live diff did not open", 15000)
			local s = assert(state.get(source))
			assert(s.editable_win == win and pool_name(win), label .. ": live diff did not use a pooled namespace")
			if shared then
				-- A second view of the source suppresses BufWinLeave in the diff window.
				local tab = api.nvim_get_current_tabpage()
				vim.cmd("tabnew " .. vim.fn.fnameescape(f.file1))
				api.nvim_set_current_tabpage(tab)
				api.nvim_set_current_win(win)
			end
			vim.cmd.edit(vim.fn.fnameescape(f.file2))
			local target = api.nvim_get_current_buf()
			ctx.wait_for(function()
				local live = state.for_window(win)
				return live ~= nil and live ~= s and live.editable_bufnr == target and live.phase == "active"
			end, label .. ": transfer did not settle", 15000)
			vim.cmd("LazyVCS diff close")
			assert(
				api.nvim_get_hl_ns({ winid = win }) == -1,
				label .. ": closed diff window kept namespace " .. describe(win)
			)
			h.cleanup()
			vim.cmd("silent! tabonly!")
			vim.cmd("silent! only!")
		end
	end)

	add("test_core_highlighting_apply_after_noautocmd_buffer_switch_reapplies", function()
		local guard = require("lazyvcs.highlighting")
		vim.o.hidden = true
		local win = api.nvim_get_current_win()
		local global = theme("lazyvcs-test-reapply-global")
		api.nvim_set_hl_ns(global)
		api.nvim_win_set_hl_ns(win, -1)
		local first, second = scratch("first"), scratch("second")
		api.nvim_win_set_buf(win, first)
		guard.apply(win, "syntax", "old")
		assert(pool_name(win), "pooled apply did not install a pooled namespace")
		vim.cmd("noautocmd buffer " .. second)
		guard.apply(win, "syntax", "new")
		assert(pool_name(win), "reapply after :noautocmd buffer dropped pooled namespace")
		guard.release(win)
		assert(api.nvim_get_hl_ns({ winid = win }) == -1, "release did not restore namespace after pooled reapply")

		vim.cmd("tabnew")
		local native_win = api.nvim_get_current_win()
		api.nvim_set_hl_ns(0)
		local third, fourth = scratch("third"), scratch("fourth")
		api.nvim_win_set_buf(native_win, third)
		guard.apply(native_win, "syntax", "old")
		assert(
			tostring(vim.wo[native_win].winhighlight):find("LazyVcsOverlayRemoved", 1, true),
			"native apply did not install old-pane overlay"
		)
		vim.cmd("noautocmd buffer " .. fourth)
		guard.apply(native_win, "syntax", "new")
		local live = tostring(vim.wo[native_win].winhighlight)
		assert(
			live:find("LazyVcsOverlayFiller", 1, true) and not live:find("LazyVcsOverlayRemoved", 1, true),
			"native reapply after :noautocmd buffer did not apply new-pane overlay: " .. live
		)
		guard.release(native_win)
		assert(
			not tostring(vim.wo[native_win].winhighlight):find("LazyVcs", 1, true),
			"release left private winhighlight after native reapply: " .. tostring(vim.wo[native_win].winhighlight)
		)
	end)

	add("test_core_highlighting_optionset_buffer_switch_during_apply_releases_state", function()
		local guard = require("lazyvcs.highlighting")
		vim.o.hidden = true
		local win = api.nvim_get_current_win()
		api.nvim_set_hl_ns(0)
		local first, second = scratch("first"), scratch("second")
		api.nvim_win_set_buf(win, first)
		local switched = false
		local group = api.nvim_create_augroup("lazyvcs_test_optionset_switch", { clear = true })
		h.defer(function()
			pcall(api.nvim_del_augroup_by_id, group)
		end)
		api.nvim_create_autocmd("OptionSet", {
			group = group,
			pattern = "winhighlight",
			nested = true,
			callback = function()
				if not switched and tostring(vim.v.option_new):find("LazyVcsOverlayFiller", 1, true) then
					switched = true
					pcall(api.nvim_del_augroup_by_id, group)
					api.nvim_win_set_buf(win, second)
				end
			end,
		})
		guard.apply(win, "syntax", "old")
		assert(switched, "OptionSet winhighlight did not fire during initial overlay apply")
		assert(api.nvim_win_get_buf(win) == second, "OptionSet autocmd did not switch window buffer")
		assert(
			not tostring(vim.wo[win].winhighlight):find("LazyVcs", 1, true),
			"aborted apply leaked private winhighlight onto switched buffer: " .. tostring(vim.wo[win].winhighlight)
		)
		-- Returning to the first buffer must not revive leaked highlighting or filler state.
		api.nvim_win_set_buf(win, first)
		vim.wait(30, function()
			return false
		end)
		assert(
			not tostring(vim.wo[win].winhighlight):find("LazyVcs", 1, true),
			"returning to first buffer revived leaked winhighlight: " .. tostring(vim.wo[win].winhighlight)
		)
		assert(
			not api.nvim_get_option_value("fillchars", { win = win, scope = "local" }):find("diff:╱", 1, true),
			"returning to first buffer revived leaked fillchars"
		)
		-- Reapplying cleanly after the aborted initial apply succeeds and releases cleanly.
		guard.apply(win, "syntax", "new")
		assert(
			tostring(vim.wo[win].winhighlight):find("LazyVcsOverlayFiller", 1, true),
			"subsequent apply after aborted initial apply failed"
		)
		guard.release(win)
		assert(
			not tostring(vim.wo[win].winhighlight):find("LazyVcs", 1, true),
			"release after subsequent apply left private winhighlight"
		)

		-- Native-to-pooled transition: OptionSet switching buffer via :noautocmd must release state.
		vim.cmd("tabnew")
		local transition_win = api.nvim_get_current_win()
		api.nvim_set_hl_ns(0)
		local third, fourth = scratch("third"), scratch("fourth")
		api.nvim_win_set_buf(transition_win, third)
		guard.apply(transition_win, "syntax", "old")
		local global = theme("lazyvcs-test-optionset-transition")
		api.nvim_set_hl_ns(global)
		local transition_switched = false
		local transition_group = api.nvim_create_augroup("lazyvcs_test_optionset_transition", { clear = true })
		h.defer(function()
			pcall(api.nvim_del_augroup_by_id, transition_group)
		end)
		api.nvim_create_autocmd("OptionSet", {
			group = transition_group,
			pattern = "winhighlight",
			callback = function()
				if not transition_switched then
					transition_switched = true
					pcall(api.nvim_del_augroup_by_id, transition_group)
					vim.cmd("noautocmd buffer " .. fourth)
				end
			end,
		})
		guard.refresh(transition_win)
		assert(transition_switched, "OptionSet winhighlight did not fire during native-to-pooled transition")
		assert(api.nvim_win_get_buf(transition_win) == fourth, "transition OptionSet did not switch window buffer")
		assert(not pool_name(transition_win), "aborted transition installed pooled namespace on switched buffer")
		api.nvim_win_set_buf(transition_win, third)
		vim.wait(30, function()
			return false
		end)
		assert(not pool_name(transition_win), "returning to third buffer revived leaked transition state")
	end)

	return cases
end
