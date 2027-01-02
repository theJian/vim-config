-- Minimal headless IPC client invoked by Git as `GIT_EDITOR` / `GIT_SEQUENCE_EDITOR`.
-- Exchanges JSON request/response files in a private session directory with the
-- host Neovim instance so no nested Neovim TUI is ever spawned and no AF_UNIX
-- socket permissions are required.
local session_dir = arg[1]
local target_path = arg[2]

if not session_dir or session_dir == '' or not target_path or target_path == '' then
	io.stderr:write 'better_git editor client: missing session directory or target file argument\n'
	vim.cmd 'cquit 1'
	return
end

local req_tmp = session_dir .. '/req.json.tmp'
local req_path = session_dir .. '/req.json'
local resp_path = session_dir .. '/resp.json'

local function write_atomic(tmp, dest, content)
	local f = io.open(tmp, 'wb')
	if not f then
		return false
	end
	f:write(content)
	f:close()
	local ok = vim.uv.fs_rename(tmp, dest)
	return ok ~= nil
end

if not write_atomic(req_tmp, req_path, vim.json.encode { path = target_path } .. '\n') then
	io.stderr:write 'better_git editor client: failed to write request\n'
	vim.cmd 'cquit 1'
	return
end

local exit_code = 1
local got_reply = false

-- Wait up to ~24 hours for the host Neovim to finish or abort.
vim.wait(24 * 60 * 60 * 1000, function()
	if vim.uv.fs_stat(resp_path) then
		local f = io.open(resp_path, 'rb')
		if f then
			local raw = f:read '*a' or ''
			f:close()
			local ok, msg = pcall(vim.json.decode, raw)
			if ok and type(msg) == 'table' and msg.code == 0 then
				exit_code = 0
			end
		end
		got_reply = true
		return true
	end
	if not vim.uv.fs_stat(session_dir) then
		got_reply = true
		return true
	end
	return false
end, 20)

if got_reply and exit_code == 0 then
	vim.cmd 'qa!'
else
	vim.cmd 'cquit 1'
end
