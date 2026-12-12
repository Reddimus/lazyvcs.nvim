local absent_rail = require("absent_rail_helpers")
return function()
	local api, util, rail = vim.api, absent_rail.util, absent_rail.rail
	local preferences, capture = absent_rail.preferences, absent_rail.capture
	local cases = {}
	local function add(name, fn)
		cases[#cases + 1] = absent_rail.case("test_core_absent_rail_initial_" .. name, fn, "vsplit")
	end
	for _, mode in ipairs({
		"normal",
		"release",
		"close",
		"rebind",
		"same_session",
		"new_session",
		"takeover",
		"copy",
		"latest",
	}) do
		add(mode, function(fixture)
			local win, other = fixture.win, fixture.other
			local s, target = {}, nil
			target = (mode == "new_session" or mode == "takeover") and {} or s
			local original = preferences("ORIGINAL")
			util.set_win_options(win, original)
			local other_before = capture(other)
			local armed, fired, first, replacement, after, clone = mode ~= "normal", 0, nil, nil, nil, nil
			fixture.on("OptionSet", function(event)
				if not armed or api.nvim_get_current_win() ~= win then
					return
				end
				armed, fired, first = false, fired + 1, event.match
				fixture.own(s)
				if mode == "release" then
					rail.release(s)
				elseif mode == "close" then
					api.nvim_win_close(win, true)
				elseif mode == "rebind" then
					api.nvim_win_set_buf(win, api.nvim_create_buf(false, true))
					util.set_win_options(win, preferences("UNRELATED"))
					after = capture(win)
				elseif mode == "same_session" or mode == "new_session" or mode == "takeover" then
					if mode ~= "takeover" then
						rail.release(s)
					end
					util.set_win_options(win, preferences("REPLACEMENT"))
					rail.apply(target, win, true)
					replacement = target.rail
					fixture.own(target)
				elseif mode == "copy" then
					clone = fixture.open_clone()
					after = capture(clone)
				elseif mode == "latest" then
					util.set_win_option(win, "number", false)
					util.set_win_option(win, "signcolumn", "yes:2")
				end
			end)
			rail.apply(s, win, false)
			assert(mode == "normal" or fired == 1, "native initial write callback did not run")
			if mode == "normal" then
				fixture.own(s)
				assert(s.rail and fired == 0)
				rail.release(s)
				assert(vim.deep_equal(capture(win), original))
			elseif mode == "release" then
				assert(fired == 1 and not s.rail)
				rail.release(s)
				assert(vim.deep_equal(capture(win), original), "retired initial apply left collapsed options")
			elseif mode == "close" then
				assert(fired == 1 and not api.nvim_win_is_valid(win) and not s.rail)
			elseif mode == "rebind" then
				assert(fired == 1 and not s.rail, "initial apply retained a departed buffer")
				assert(vim.deep_equal(capture(win), after), "old apply altered the replacement buffer")
			elseif mode == "same_session" or mode == "new_session" or mode == "takeover" then
				assert(replacement and target.rail == replacement and replacement.stacked)
				clone = fixture.open_clone(win)
				assert(vim.deep_equal(capture(clone), preferences("REPLACEMENT")), "old apply replaced copy ownership")
				rail.release(target)
				assert(vim.deep_equal(capture(win), preferences("REPLACEMENT")))
			elseif mode == "copy" then
				assert(fired == 1 and first == "statuscolumn", "copy provenance was not the first write")
				assert(vim.deep_equal(after, original), "native first-write copy inherited collapsed options")
				rail.release(s)
				assert(vim.deep_equal(capture(win), original))
			elseif mode == "latest" then
				assert(fired == 1 and not s.rail.before.number and s.rail.before.signcolumn == "yes:2")
				original.number, original.signcolumn = false, "yes:2"
				rail.release(s)
				assert(vim.deep_equal(capture(win), original), "initial apply lost a later field's preference")
			end
			assert(vim.deep_equal(capture(other), other_before), "initial apply changed an unrelated window")
		end)
	end
	for _, new_session in ipairs({ false, true }) do
		add("mismatched_cleanup_" .. (new_session and "new_session" or "same_session"), function(fixture)
			local win, other = fixture.win, fixture.other
			local s = {}
			local target = new_session and {} or s
			util.set_win_options(win, preferences("ORIGINAL"))
			rail.apply(s, win, false)
			fixture.own(s)
			local armed, replacement = true, nil
			fixture.on("OptionSet", function()
				if armed and api.nvim_get_current_win() == win then
					armed = false
					rail.release(s)
					util.set_win_options(other, preferences("REPLACEMENT"))
					rail.apply(target, other, false)
					replacement = target.rail
					fixture.own(target)
				end
			end)
			rail.apply(s, other, true)
			assert(replacement and target.rail == replacement and not replacement.stacked, "cleanup replacement lost")
			rail.release(target)
			assert(vim.deep_equal(capture(other), preferences("REPLACEMENT")))
			assert(vim.deep_equal(capture(win), preferences("ORIGINAL")))
		end)
	end
	add("one_owner_per_window", function(fixture)
		local win = fixture.win
		local previous, current = {}, {}
		local original = preferences("ORIGINAL")
		util.set_win_options(win, original)
		rail.apply(previous, win, false)
		fixture.own(previous)
		rail.apply(current, win, true)
		fixture.own(current)
		assert(not previous.rail and current.rail, "one window retained two rail owners")
		rail.release(current)
		assert(vim.deep_equal(capture(win), original), "new owner adopted another rail's collapsed options")
	end)
	return cases
end
