-- Highlight definitions for diff panes: lazyvcs's default groups, a theme's
-- links resolved to concrete values, and the namespaces that hold them.
local api = vim.api
local M = {}
local pool = {}
local max_overlay_bytes = 256 * 1024
local hidden = "LazyVcsSemanticHidden"
local derived = {}
local aliases = { LazyVcsDiffFiller = "LazyVcsOverlayFiller", LazyVcsDiffRemoved = "LazyVcsOverlayRemoved" }

local function defaults(refresh)
	local definitions = {
		LazyVcsDiffFiller = { link = "NonText" },
		LazyVcsDiffRemoved = api.nvim_get_hl(0, { name = "DiffDelete", link = false }),
	}
	for name, value in pairs(definitions) do
		local current = api.nvim_get_hl(0, { name = name, create = false })
		-- :highlight clear may drop the default flag without changing the colors.
		current.default = nil
		if refresh and derived[name] and vim.deep_equal(current, derived[name]) then
			api.nvim_set_hl(0, name, {})
		end
		value.default = true
		---@diagnostic disable-next-line: param-type-mismatch
		api.nvim_set_hl(0, name, value)
		if not next(current) or (derived[name] and vim.deep_equal(current, derived[name])) then
			derived[name] = api.nvim_get_hl(0, { name = name })
			derived[name].default = nil
		else
			derived[name] = nil
		end
	end
	for public, alias in pairs(aliases) do
		local current = api.nvim_get_hl(0, { name = alias, create = false })
		if (current.link or ""):lower() ~= public:lower() then
			-- Registered defaults survive :highlight clear. These names are private;
			-- reassert a cleared or replaced link without rewriting an unchanged one.
			api.nvim_set_hl(0, alias, { link = public, default = true, force = true })
		end
	end
end

local function semantic(name)
	return name:match("^@lsp%.type%.") or name:match("^@lsp%.mod%.") or name:match("^@lsp%.typemod%.")
end

local function write_pooled_highlight(ns, name, definition)
	local value = vim.deepcopy(definition)
	value.default = nil
	api.nvim_set_hl(ns, name, value)
end

local function define(slot, name, value)
	if slot.native then
		if slot.suppressed[name] then
			return false
		end
		local bytes = #name + #hidden + 2
		if slot.bytes + bytes <= max_overlay_bytes and slot.count < 4096 then
			slot.suppressed[name] = true
			slot.bytes, slot.count = slot.bytes + bytes, slot.count + 1
			return true
		end
		return false
	else
		write_pooled_highlight(slot.ns, name, value)
		slot.names[name] = true
		return true
	end
end

local function suppress(slot, token, ft)
	local added = false
	local function empty(name)
		for _, qualified in ipairs({ name, name .. "." .. ft }) do
			if not slot.suppressed[qualified] and define(slot, qualified, {}) then
				added = true
				if not slot.native then
					slot.suppressed[qualified] = true
				end
			end
		end
	end
	empty("@lsp.type." .. token.type)
	for modifier in pairs(token.modifiers or {}) do
		empty("@lsp.mod." .. modifier)
		empty("@lsp.typemod." .. token.type .. "." .. modifier)
	end
	return added
end

local function lookup(graph, name, folded)
	local value = graph[name]
	if not value then
		if not folded then
			folded = {}
			for key, definition in pairs(graph) do
				folded[key:lower()] = definition
			end
		end
		value = folded[name:lower()]
	end
	return value, folded
end

local function resolver(theme, global)
	local resolved, resolving = {}, {}
	local theme_folded, global_folded
	local function inherited(name)
		local key = name:lower()
		if resolved[key] then
			return resolved[key]
		end
		if resolving[key] then
			return {}
		end
		resolving[key] = true
		-- A differently cased source definition still precedes a global one.
		-- These indexes are local to this graph snapshot and built only on misses.
		local value
		value, theme_folded = lookup(theme, name, theme_folded)
		if not value then
			value, global_folded = lookup(global, name, global_folded)
		end
		if not value and name:sub(1, 1) == "@" and name:find("%.") then
			value = inherited((name:gsub("%.[^.]+$", "")))
		elseif value and value.link then
			if value.link:lower() == key then
				value, global_folded = lookup(global, name, global_folded)
				value = vim.deepcopy(value or {})
				value.link = nil
			else
				value = inherited(value.link)
			end
		end
		value = vim.deepcopy(value or {})
		value.default = nil
		resolved[key], resolving[key] = value, nil
		return resolved[key]
	end
	return inherited
end

local global_links
local function supports_global_links()
	if global_links == nil then
		local ns = api.nvim_create_namespace("lazyvcs-highlight-capability")
		global_links = pcall(api.nvim_set_hl, ns, "LazyVcsGlobalLinkProbe", { link_global = "Normal" })
	end
	return global_links
end

-- Public highlight definitions omit the distinction between local and global links.
local function requires_source_namespace(theme, global)
	if not supports_global_links() then
		return false
	end
	local local_value, global_value = resolver(theme, global), resolver({}, global)
	local checked = {}
	local function ambiguous(name)
		if checked[name] then
			return false
		end
		checked[name] = true
		local value = theme[name] or global[name]
		if value and value.link and value.link ~= name then
			return not vim.deep_equal(local_value(value.link), global_value(value.link)) or ambiguous(value.link)
		end
		return false
	end
	for name in pairs(theme) do
		if ambiguous(name) then
			return true
		end
	end
	return false
end

local function acquire()
	local slot
	for _, candidate in ipairs(pool) do
		if not candidate.busy then
			slot = candidate
			break
		end
	end
	if not slot then
		slot = { ns = api.nvim_create_namespace("lazyvcs-diff-highlighting-" .. (#pool + 1)), names = {} }
		pool[#pool + 1] = slot
	end
	slot.busy = true
	return slot
end

M.hidden, M.derived, M.aliases = hidden, derived, aliases
M.defaults, M.semantic, M.write_pooled_highlight = defaults, semantic, write_pooled_highlight
M.define, M.suppress, M.lookup, M.resolver = define, suppress, lookup, resolver
M.requires_source_namespace, M.acquire = requires_source_namespace, acquire
return M
