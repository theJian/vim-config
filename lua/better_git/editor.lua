local api = vim.api
local M, sessions = {}, {}
local client = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h') .. '/editor_client.lua'

function M.session(repo, log)
	local key = tostring(vim.uv.hrtime())
	local session = { repo = repo, log = log }
	sessions[key] = session
	local server = vim.v.servername
	if server == '' then server = vim.fn.serverstart() end
	local cmd = vim.fn.shellescape(vim.v.progpath) .. ' --headless -u NONE -i NONE -l ' .. vim.fn.shellescape(client)
	return {
		env = { BETTER_GIT_JOB = key, BETTER_GIT_SERVER = server, GIT_EDITOR = cmd,
			GIT_SEQUENCE_EDITOR = cmd, GIT_TERMINAL_PROMPT = '0' },
		close = function()
			sessions[key] = nil
			if session.abort then session.abort() end
		end,
	}
end

function M.open(key, path, channel)
	local session = assert(sessions[key], 'Expired Git editor request')
	assert(not session.abort, 'Editor already active')
	path = assert(vim.uv.fs_realpath(path), 'Missing Git editor file')
	local origin = api.nvim_get_current_win()
	local buf = api.nvim_create_buf(false, true)
	vim.cmd('botright split')
	local win = api.nvim_get_current_win()
	api.nvim_win_set_buf(win, buf)
	api.nvim_buf_set_name(buf, 'better-git-editor://' .. key .. '/' .. vim.fs.basename(path))
	vim.bo[buf].buftype = 'acwrite'
	vim.bo[buf].bufhidden = 'wipe'
	vim.bo[buf].filetype = vim.fs.basename(path) == 'git-rebase-todo' and 'gitrebase' or 'gitcommit'
	api.nvim_buf_set_lines(buf, 0, -1, false, vim.fn.readfile(path))
	vim.bo[buf].modified = false
	vim.wo[win].winbar = 'Git editor   <C-c><C-c> finish   <C-c><C-k> abort'
	local function save()
		assert(vim.fn.writefile(api.nvim_buf_get_lines(buf, 0, -1, false), path) == 0, 'Cannot save Git draft')
		vim.bo[buf].modified = false
	end
	local function release(code)
		if not session.abort then return end
		session.abort = nil
		session.log.state = 'running'
		pcall(vim.rpcnotify, channel, 'nvim_set_var', 'better_git_editor_exit', code)
	end
	local function finish(code)
		if code == 0 then save() end
		release(code)
		if api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == buf then
			api.nvim_win_close(win, true)
		end
		if api.nvim_win_is_valid(origin) then api.nvim_set_current_win(origin) end
	end
	session.abort = function() finish(1) end
	session.log.state = 'waiting for editor'
	api.nvim_create_autocmd('BufWriteCmd', { buffer = buf, callback = save })
	api.nvim_create_autocmd('BufWipeout', { buffer = buf, once = true, callback = function() release(1) end })
	for _, mode in ipairs({ 'n', 'i' }) do
		vim.keymap.set(mode, '<C-c><C-c>', function() finish(0) end, { buffer = buf })
		vim.keymap.set(mode, '<C-c><C-k>', function() finish(1) end, { buffer = buf })
	end
	return true
end

return M

