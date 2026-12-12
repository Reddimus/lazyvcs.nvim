local M = {}

local integrations = {
	{
		key = "gitsigns",
		label = "gitsigns.nvim",
		module = "gitsigns",
		feature = "Git signs, navigation and large-file previews; live resets stay native",
		fallback = "native signs, navigation and previews",
	},
	{
		key = "snacks",
		label = "snacks.nvim",
		module = "snacks.picker.select",
		feature = "Git/SVN file, action, switch and repository pickers",
		fallback = "vim.ui.select",
	},
	{
		key = "fzf_lua",
		label = "fzf-lua",
		module = "fzf-lua",
		feature = "Git/SVN file, action, switch and repository picker fallback",
		fallback = "vim.ui.select",
	},
	{
		key = "copilotchat",
		label = "CopilotChat.nvim",
		module = "CopilotChat",
		feature = "AI commit-message generation",
		fallback = "manual commit-message editing",
	},
	{
		key = "claude",
		label = "Claude CLI",
		executable = "claude",
		feature = "AI commit-message generation",
		fallback = "manual commit-message editing",
	},
	{
		key = "codex",
		label = "Codex CLI",
		executable = "codex",
		feature = "AI commit-message generation",
		fallback = "manual commit-message editing",
	},
	{
		key = "gemini",
		label = "Gemini CLI",
		executable = "gemini",
		feature = "AI commit-message generation",
		fallback = "manual commit-message editing",
	},
	{
		key = "copilot_cli",
		label = "GitHub Copilot CLI",
		executable = "copilot",
		feature = "AI commit-message generation",
		fallback = "manual commit-message editing",
	},
}

local function has_module(name)
	return package.loaded[name] ~= nil or pcall(require, name)
end

function M.gitsigns_attached(gitsigns, bufnr)
	if type(gitsigns.get_hunks) ~= "function" then
		return false
	end
	local loaded = package.loaded["gitsigns.cache"]
	if type(loaded) == "table" and type(loaded.cache) == "table" then
		return loaded.cache[bufnr] ~= nil
	end
	local ok, hunks = pcall(gitsigns.get_hunks, bufnr)
	return ok and type(hunks) == "table"
end

function M.status(checker)
	checker = checker or has_module
	local items = {}
	local enhanced = false
	for _, item in ipairs(integrations) do
		local available
		if item.executable then
			if checker == has_module then
				available = vim.fn.executable(item.executable) == 1
			else
				available = checker(item.executable, item)
			end
		else
			available = checker(item.module, item)
		end
		enhanced = enhanced or available
		items[#items + 1] = vim.tbl_extend("force", item, {
			available = available,
		})
	end
	return {
		mode = enhanced and "enhanced" or "vanilla",
		items = items,
	}
end

return M
