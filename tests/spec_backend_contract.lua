-- Both backends implement the contract that lazyvcs.backends dispatches to.
-- CONTRACT mirrors the function fields of lazyvcs.Backend in
-- lua/lazyvcs/backends/types.lua; the second case fails when the two drift.
local CONTRACT = {
	"probe",
	"probe_async",
	"root",
	"load",
	"load_async",
	"load_base",
	"load_base_async",
	"is_versioned_async",
	"validate_editable_base_async",
	"resolve_diff_target",
	"load_diff_target_async",
	"parse_status",
	"changed_files",
	"changed_files_async",
	"revert_file",
	"revert_file_async",
	"blame_lines",
	"blame_lines_async",
	"parse_blame_entries",
	"parse_blame_metadata",
	"line_revision",
	"line_revision_async",
	"revision_log",
	"revision_log_async",
}

return function()
	return {
		{
			"test_backend_contract_both_backends_export_every_function",
			function()
				for _, vcs in ipairs({ "git", "svn" }) do
					local backend = require("lazyvcs.backends." .. vcs)
					assert(backend.name == vcs, vcs .. " backend reports name " .. tostring(backend.name))
					local missing = {}
					for _, name in ipairs(CONTRACT) do
						if type(backend[name]) ~= "function" then
							missing[#missing + 1] = name
						end
					end
					assert(#missing == 0, vcs .. " backend lacks " .. table.concat(missing, ", "))
				end
			end,
		},
		{
			"test_backend_contract_matches_type_annotations",
			function()
				local path = assert(vim.api.nvim_get_runtime_file("lua/lazyvcs/backends/types.lua", false)[1])
				local text = table.concat(vim.fn.readfile(path), "\n")
				local class =
					assert(text:match("\n%-%-%-@class lazyvcs%.Backend\n(.-)\n\n"), "lazyvcs.Backend not found")
				-- Every field but `name` is a function, however its type is written.
				local declared = {}
				for name in class:gmatch("%-%-%-@field ([%w_]+)") do
					if name ~= "name" then
						declared[#declared + 1] = name
					end
				end
				assert(vim.deep_equal(declared, CONTRACT), "types.lua declares " .. table.concat(declared, ", "))
			end,
		},
	}
end
