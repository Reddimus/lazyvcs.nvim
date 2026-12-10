return function(ctx)
	local h, wait = ctx.helpers, ctx.wait_for
	local pruning = require("commit_file_helpers")
	local files = require("lazyvcs.source_control.commit_files")
	local function dir()
		local path = vim.fn.stdpath("cache") .. "/lazyvcs/commit"
		vim.fn.mkdir(path, "p")
		return path
	end
	return {
		h.case("test_source_control_commit_scan_ignores_unrelated_exhaustion", function()
			local restore = pruning.scope(h, "Linux")
			h.defer(function()
				restore()
			end)
			local path = dir() .. "/unrelated-handle.txt"
			h.write_file(path, "stale")
			local old = os.time() - vim.uv.uptime() - 86410
			assert(vim.uv.fs_utime(path, old, old))
			local unrelated = assert(vim.uv.fs_scandir(h.tempdir()))
			pruning.scan(function()
				files.prune()
				assert(not vim.uv.fs_scandir_next(unrelated))
			end, wait)
			assert(not vim.uv.fs_stat(path), "barrier finished before its scan removed the file")
		end),
		h.case("test_source_control_commit_scan_rejects_skipped_prune", function()
			for _, platform in ipairs({ "Linux", "Darwin" }) do
				local restore = pruning.scope(h, platform)
				local next_entry = vim.uv.fs_scandir_next
				local finished = false
				rawset(vim.uv, "fs_scandir_next", function(entries)
					local name, kind = next_entry(entries)
					finished = finished or not name
					return name, kind
				end)
				local ok, err = xpcall(function()
					dir()
					-- Linux has not opened scandir yet; Darwin already has.
					files.prune()
					local accepted, failure = pcall(pruning.scan, files.prune, wait)
					-- Drain the earlier scan even if the negative assertion fails.
					wait(function()
						return finished
					end, "earlier prune did not finish", 5000)
					assert(not accepted, "skipped prune passed vacuously")
					assert(tostring(failure):find("pruning did not start a fresh scan", 1, true), failure)
					-- The caller can retry once the conflicting scan has finished.
					pruning.scan(files.prune, wait)
				end, debug.traceback)
				vim.uv.fs_scandir_next = next_entry
				restore()
				assert(ok, err)
			end
		end),
		h.case("test_source_control_commit_prune_finishes_async_entry_before_next", function()
			local restore = pruning.scope(h, "Darwin")
			local originals, pending, calls = {}, 0, 0
			local next_entry = vim.uv.fs_scandir_next
			local file
			h.defer(function()
				for name, original in pairs(originals) do
					rawset(vim.uv, name, original)
				end
				vim.uv.fs_scandir_next = next_entry
				restore()
				if file then
					files.release(file)
				end
			end)
			file = assert(files.create("expired message"))
			local old = os.time() - vim.uv.uptime() - 86410
			assert(vim.uv.fs_utime(file.path, old, old))
			for _, name in ipairs({ "fs_lstat", "fs_open", "fs_fstat", "fs_read", "fs_close", "fs_unlink" }) do
				local original = vim.uv[name]
				originals[name] = original
				rawset(vim.uv, name, function(...)
					local args = { ... }
					local cb = args[#args]
					if type(cb) == "function" then
						pending, calls = pending + 1, calls + 1
						args[#args] = function(...)
							pending = pending - 1
							cb(...)
						end
					end
					return original(unpack(args))
				end)
			end
			rawset(vim.uv, "fs_scandir_next", function(entries)
				assert(pending == 0, "prune advanced with an entry's async work pending")
				return next_entry(entries)
			end)
			pruning.scan(files.prune, wait)
			assert(calls > 0 and pending == 0, "async entry checks were vacuous")
			assert(not vim.uv.fs_stat(file.path), "entry work did not finish")
			assert(not vim.uv.fs_stat(file.path .. ".owner"), "sidecar removal did not finish")
		end),
	}
end
