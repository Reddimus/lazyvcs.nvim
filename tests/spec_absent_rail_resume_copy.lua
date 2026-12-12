local absent_rail = require("absent_rail_helpers")
return function()
	local api, util, rail = vim.api, absent_rail.util, absent_rail.rail
	local preferences, capture = absent_rail.preferences, absent_rail.capture
	local cases = {}
	for _, mode in ipairs({ "initial", "resume_first", "resume_middle", "resume_preferences", "resume_release" }) do
		cases[#cases + 1] = absent_rail.case("test_core_absent_rail_copy_" .. mode, function(fixture)
			local win, other = fixture.win, fixture.other
			local original = preferences("ORIGINAL")
			local expected = vim.deepcopy(original)
			local s, clone, writes = {}, nil, 0
			fixture.own(s)
			local armed, resumed = mode == "initial", false
			util.set_win_options(win, original)
			local other_before = capture(other)
			fixture.on("OptionSet", function()
				if not armed or api.nvim_get_current_win() ~= win then
					return
				end
				writes = writes + 1
				if mode == "resume_middle" and writes == 1 then
					return
				end
				armed = false
				clone = fixture.open_clone(nil, 20, 3)
				if mode == "resume_preferences" then
					api.nvim_win_call(clone, function()
						vim.cmd("setlocal signcolumn=yes:2 statuscolumn=LATEST")
					end)
					expected.signcolumn, expected.statuscolumn = "yes:2", "LATEST"
				elseif mode == "resume_release" then
					rail.release(s)
				end
			end)
			rail.apply(s, win, false)
			if mode ~= "initial" then
				fixture.on("BufLeave", function()
					if not resumed and api.nvim_get_current_win() == win then
						assert(s.rail and s.rail.suspended, "natural BufLeave did not suspend rail")
						resumed, armed = true, true
						rail.apply(s, win, false)
					end
				end)
				api.nvim_set_current_win(other)
			end
			assert(clone, "native setter copy did not run")
			assert(vim.deep_equal(capture(clone), expected), "native copy retained collapsed options before release")
			rail.release(s)
			assert(vim.deep_equal(capture(clone), expected), "release changed native copy preferences")
			assert(vim.deep_equal(capture(win), original), "resume/copy lost original source options")
			assert(vim.deep_equal(capture(other), other_before), "resume/copy changed unrelated window")
		end)
	end
	return cases
end
