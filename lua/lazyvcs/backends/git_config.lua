-- Lightweight inspection of a repository's local Git config when `git` itself
-- is unavailable, to tell whether its default worktree might be redirected.
local M = {}

local function plain_git_config(data)
	if data:sub(1, 3) == "\239\187\191" then
		data = data:sub(4)
	end
	if data:find("%z") then
		return false
	end
	local pos, len, section = 1, #data, nil
	while pos <= len do
		pos = data:match("^%s*()", pos)
		if pos > len then
			return true
		end
		local ch = data:sub(pos, pos)
		if ch == "#" or ch == ";" then
			pos = (data:find("\n", pos + 1, true) or len) + 1
		elseif ch == "[" then
			local name, next_pos = data:match("^%[([A-Za-z0-9%-]+)()", pos)
			if not name then
				return false
			end
			name = name:lower()
			if name == "include" or name == "includeif" then
				return false
			end
			pos = next_pos
			local sep = data:sub(pos, pos)
			local has_sub = false
			if sep == "]" then
				pos = pos + 1
			elseif sep == "." then
				local end_pos = data:match("^%.[A-Za-z0-9%.%-]+%]()", pos)
				if not end_pos then
					return false
				end
				pos, has_sub = end_pos, true
			elseif sep == " " or sep == "\t" then
				pos = data:match("^[ \t]+()", pos)
				if data:sub(pos, pos) ~= '"' then
					return false
				end
				pos = pos + 1
				local closed = false
				while pos <= len do
					local sc = data:sub(pos, pos)
					if sc == "\\" then
						local nxt = data:sub(pos + 1, pos + 1)
						if nxt == "" or nxt == "\n" or nxt == "\r" then
							return false
						end
						pos = pos + 2
					elseif sc == '"' then
						pos, closed = pos + 1, true
						break
					elseif sc == "\n" or sc == "\r" then
						return false
					else
						pos = pos + 1
					end
				end
				if not closed or data:sub(pos, pos) ~= "]" then
					return false
				end
				pos, has_sub = pos + 1, true
			else
				return false
			end
			section = has_sub and "" or name
		else
			if not section then
				return false
			end
			local key, next_pos = data:match("^([A-Za-z][A-Za-z0-9%-]*)()", pos)
			if not key then
				return false
			end
			key = key:lower()
			if (section == "core" and key == "worktree") or (section == "extensions" and key == "worktreeconfig") then
				return false
			end
			pos = data:match("^[ \t]*()", next_pos)
			local c = data:sub(pos, pos)
			if c == "" then
				return true
			elseif c == "\n" or c == "\r" then
				pos = pos + 1
			elseif c == "#" or c == ";" then
				pos = (data:find("\n", pos + 1, true) or len) + 1
			elseif c == "=" then
				pos = pos + 1
				local quoted = false
				while pos <= len do
					local vc = data:sub(pos, pos)
					if vc == "\\" then
						local nxt = data:sub(pos + 1, pos + 1)
						if nxt == "\r" and data:sub(pos + 2, pos + 2) == "\n" then
							pos = pos + 3
						elseif nxt == "\n" or nxt == "\\" or nxt == '"' or nxt == "n" or nxt == "t" or nxt == "b" then
							pos = pos + 2
						else
							return false
						end
					elseif vc == '"' then
						quoted = not quoted
						pos = pos + 1
					elseif not quoted and (vc == "#" or vc == ";") then
						pos = (data:find("\n", pos + 1, true) or len) + 1
						break
					elseif vc == "\n" then
						if quoted then
							return false
						end
						pos = pos + 1
						break
					else
						pos = pos + 1
					end
				end
				if quoted then
					return false
				end
			else
				return false
			end
		end
	end
	return true
end

-- With Git unavailable, only a plain checkout can establish that its
-- worktree is outside a nested SVN working copy. Leave pointer files,
-- shared configuration and possible redirects to Git.
function M.default_worktree(root, read, task)
	local dir = root .. "/.git"
	local admin = read(vim.uv.fs_lstat, dir)
	if not admin or admin.type ~= "directory" then
		return false
	end
	for _, name in ipairs({ "commondir", "config.worktree" }) do
		local entry, err = read(vim.uv.fs_lstat, dir .. "/" .. name)
		if entry or not (err and err:match("^ENOENT")) then
			return false
		end
	end
	local path, limit = dir .. "/config", 65536
	local stat = read(vim.uv.fs_lstat, path)
	if not stat or stat.type ~= "file" or stat.size > limit then
		return false
	end
	local function config(file, cb)
		if cb then
			require("lazyvcs.fs").read_file_async(task, file, limit, function(bytes, err)
				cb(err, bytes)
			end)
			return
		end
		local flags = vim.fn.has("win32") == 1 and "r" or vim.uv.constants.O_RDONLY + vim.uv.constants.O_NONBLOCK
		local fd = vim.uv.fs_open(file, flags, 0)
		if fd then
			local bytes = vim.uv.fs_read(fd, limit + 1, 0)
			vim.uv.fs_close(fd)
			return bytes
		end
	end
	local data, err = read(config, path)
	if err or not data or #data ~= stat.size then
		return false
	end
	return plain_git_config(data)
end

return M
