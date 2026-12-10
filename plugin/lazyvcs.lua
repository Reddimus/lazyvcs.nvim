if vim.g.loaded_lazyvcs then
	return
end

vim.g.loaded_lazyvcs = 1

local bootstrap = require("lazyvcs.bootstrap")
bootstrap.commands()
bootstrap.snapshots()
