local helpers = require("helpers")
local api = vim.api
local util = require("lazyvcs.util")
local rail = require("lazyvcs.absent_rail")

local option_names =
	{ "number", "relativenumber", "signcolumn", "foldcolumn", "statuscolumn", "winfixwidth", "winfixheight" }
local absent_rail_helpers = { rail = rail, util = util }

function absent_rail_helpers.preferences(label)
	return {
		number = true,
		relativenumber = true,
		signcolumn = "yes:1",
		foldcolumn = "2",
		statuscolumn = label,
		winfixwidth = false,
		winfixheight = false,
	}
end

function absent_rail_helpers.capture(win)
	return util.capture_win_options(win, option_names)
end

function absent_rail_helpers.case(name, fn, split_cmd)
	return helpers.case(name, function()
		vim.cmd.tabnew()
		local tab, win = api.nvim_get_current_tabpage(), api.nvim_get_current_win()
		vim.cmd[split_cmd or "vnew"]()
		local other = api.nvim_get_current_win()
		api.nvim_set_current_win(win)
		helpers.defer(function()
			if api.nvim_tabpage_is_valid(tab) then
				api.nvim_set_current_tabpage(tab)
				vim.cmd.tabclose({ bang = true })
			end
		end)
		local hooks, owners = {}, {}
		local fixture = { win = win, other = other }
		function fixture.own(session)
			owners[#owners + 1] = { session = session, record = session.rail }
		end
		function fixture.on(event, callback)
			hooks[#hooks + 1] = api.nvim_create_autocmd(event, {
				pattern = event == "OptionSet" and option_names or nil,
				nested = true,
				callback = callback,
			})
		end
		function fixture.open_clone(target_win, width, height)
			local function open()
				return api.nvim_open_win(api.nvim_get_current_buf(), false, {
					relative = "editor",
					row = 1,
					col = 1,
					width = width or 16,
					height = height or 2,
				})
			end
			return target_win and api.nvim_win_call(target_win, open) or open()
		end
		helpers.defer(function()
			for _, hook in ipairs(hooks) do
				pcall(api.nvim_del_autocmd, hook)
			end
			for index = #owners, 1, -1 do
				local item = owners[index]
				item.session.rail = item.session.rail or item.record
				pcall(rail.release, item.session)
			end
		end)
		fn(fixture)
	end)
end

return absent_rail_helpers
