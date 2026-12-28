-- Inspect the real entry point before MiniTest launches its own children,
-- which independently remove Git overrides. The full UI suite runs in CI.
vim.opt.runtimepath:prepend(assert(vim.env.MINI_TEST_PATH))
require("mini.test").run = function()
	for key in pairs(vim.fn.environ()) do
		assert(not vim.startswith(key:upper(), "GIT_"), "MiniTest inherited " .. key)
	end
	local dir = assert(vim.env.MINI_TEST_FIXTURE)
	local init = vim.system({ "git", "init", "--quiet" }, { cwd = dir }):wait()
	assert(init.code == 0 and (init.signal or 0) == 0, init.stderr)
	assert(vim.fn.filereadable(dir .. "/.git/HEAD") == 1, "Git initialized the wrong directory")
	io.stdout:write("MiniTest entry isolated\n")
end
