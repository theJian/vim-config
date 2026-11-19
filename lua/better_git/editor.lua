local api = vim.api
local M, sessions = {}, {}
local drafts = {}
local client = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h') .. '/editor_client.lua'

function M.session(repo, log, sequence, accept_sequence)
	local key = tostring(vim.uv.hrtime())
	local session = { repo = repo, log = log, sequence = sequence, accept_sequence = accept_sequence }
	local jobs = require 'better_git.jobs'
	local config = jobs.git(repo, { 'config', '--get', 'core.commentString' }, { allow_failure = true })
	if config.code ~= 0 then
		config = jobs.git(repo, { 'config', '--get', 'core.commentChar' }, { allow_failure = true })
	end
	if config.code == 0 then
		session.comment = vim.trim(config.stdout)
	end
	sessions[key] = session
	local server = vim.v.servername
	if server == '' then
		server = vim.fn.serverstart()
	end
	local cmd = vim.fn.shellescape(vim.v.progpath) .. ' --headless -u NONE -i NONE -l ' .. vim.fn.shellescape(client)
	return {
		env = {
			BETTER_GIT_JOB = key,
			BETTER_GIT_SERVER = server,
			GIT_EDITOR = cmd,
			GIT_SEQUENCE_EDITOR = cmd,
			GIT_TERMINAL_PROMPT = '0',
		},
		close = function(code)
			if session.message then
				drafts[repo.root] = code ~= 0 and session.message or nil
			end
			sessions[key] = nil
			if session.abort then
				session.abort()
			end
		end,
	}
end

function M.open(key, path, channel)
	local session = assert(sessions[key], 'Expired Git editor request')
	assert(not session.abort, 'Editor already active')
	path = assert(vim.uv.fs_realpath(path), 'Missing Git editor file')
	local todo = vim.fs.basename(path) == 'git-rebase-todo'
	local lines = vim.fn.readfile(path)
	if todo and session.sequence then
		lines = session.sequence(lines)
		session.sequence = nil
		if session.accept_sequence then
			assert(vim.fn.writefile(lines, path) == 0, 'Cannot write Git rebase todo')
			vim.rpcnotify(channel, 'nvim_set_var', 'better_git_editor_exit', 0)
			return
		end
	end
	local origin = api.nvim_get_current_win()
	local buf = api.nvim_create_buf(false, true)
	vim.cmd 'botright split'
	local win = api.nvim_get_current_win()
	api.nvim_win_set_buf(win, buf)
	api.nvim_buf_set_name(buf, 'better-git-editor://' .. key .. '/' .. vim.fs.basename(path))
	vim.bo[buf].buftype = 'acwrite'
	vim.bo[buf].bufhidden = 'hide'
	vim.bo[buf].filetype = todo and 'gitrebase' or 'gitcommit'
	api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	vim.bo[buf].modified = false
	local compose = require 'better_git.compose'
	local action
	if todo then
		action = compose.todo(buf, session)
	else
		action = compose.message(session, buf, drafts[session.repo.root])
	end
	local bar = 'Git editor   ? actions   <C-c><C-c> finish   <C-c><C-k> abort'
	vim.wo[win].winbar = bar
	local function save()
		assert(vim.fn.writefile(api.nvim_buf_get_lines(buf, 0, -1, false), path) == 0, 'Cannot save Git draft')
		vim.bo[buf].modified = false
	end
	local function release(code)
		if not session.abort then
			return
		end
		session.abort = nil
		session.log.state = 'running'
		require('better_git.jobs').process_changed(session.repo)
		pcall(vim.rpcnotify, channel, 'nvim_set_var', 'better_git_editor_exit', code)
	end
	local function finish(code)
		if code == 0 then
			local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
			if todo then
				compose.validate(lines, session.comment)
			else
				session.message = lines
			end
			save()
		end
		if session.preview and api.nvim_buf_is_valid(session.preview) then
			for _, previewwin in ipairs(vim.fn.win_findbuf(session.preview)) do
				if #api.nvim_list_wins() > 1 then
					api.nvim_win_close(previewwin, true)
				end
			end
			api.nvim_buf_delete(session.preview, { force = true })
			session.preview = nil
		end
		release(code)
		if api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == buf then
			api.nvim_win_close(win, true)
		end
		if api.nvim_buf_is_valid(buf) and #vim.fn.win_findbuf(buf) == 0 then
			api.nvim_buf_delete(buf, { force = true })
		end
		if api.nvim_win_is_valid(origin) then
			api.nvim_set_current_win(origin)
		end
	end
	local views = require('better_git.view').buffers
	views[buf] = {
		repo = session.repo,
		buf = buf,
		title = todo and 'Sequence editor' or 'Commit editor',
		editor = function(name)
			if name == 'with-editor-finish' then
				return finish(0)
			end
			if name == 'with-editor-cancel' then
				return finish(1)
			end
			return action(name)
		end,
	}
	session.abort = function()
		finish(1)
	end
	session.log.state = 'waiting for editor'
	require('better_git.jobs').process_changed(session.repo)
	api.nvim_create_autocmd('BufWriteCmd', { buffer = buf, callback = save })
	api.nvim_create_autocmd('BufHidden', {
		buffer = buf,
		callback = function()
			vim.schedule(function()
				if not session.abort or not api.nvim_buf_is_valid(buf) or #vim.fn.win_findbuf(buf) > 0 then
					return
				end
				require('better_git.jobs').start(function()
					local resume = vim.bo[buf].modified
						and require('better_git.jobs').choose(
								'Unfinished Git editor',
								{ 'Resume editing', 'Abort Git operation' }
							)
							~= 'Abort Git operation'
					if not session.abort then
						return
					end
					if resume then
						vim.cmd 'botright split'
						win = api.nvim_get_current_win()
						api.nvim_win_set_buf(win, buf)
						vim.wo[win].winbar = bar
					else
						finish(1)
					end
				end)
			end)
		end,
	})
	api.nvim_create_autocmd('BufWipeout', {
		buffer = buf,
		once = true,
		callback = function()
			views[buf] = nil
			release(1)
		end,
	})
	for _, mode in ipairs { 'n', 'i' } do
		vim.keymap.set(mode, '<C-c><C-c>', function()
			finish(0)
		end, { buffer = buf })
		vim.keymap.set(mode, '<C-c><C-k>', function()
			finish(1)
		end, { buffer = buf })
	end
	return true
end

return M
