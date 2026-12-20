local api = vim.api
local M, sessions = {}, {}
local drafts = {}
local client = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h') .. '/editor_client.lua'

local function infer_comment(lines)
	local markers = { '#', ';', '%', '!', '@', '$', '^', '*' }
	local standard = {
		'Please enter the commit message',
		'Lines starting with',
		'Rebase ',
		'Commands:',
		'These lines can be re-ordered',
		'On branch ',
		'HEAD detached',
		'Changes to be committed:',
		'Changes not staged for commit:',
		'Untracked files:',
		'Write a message for tag:',
		'Conflicts:',
		'Your branch ',
		'no changes added to commit',
		'It looks like you may be committing',
		'You are currently ',
	}
	for i = #lines, 1, -1 do
		local line = lines[i]
		for _, m in ipairs(markers) do
			if vim.startswith(line, m .. ' ') then
				local rest = line:sub(3)
				for _, phrase in ipairs(standard) do
					if vim.startswith(rest, phrase) then
						return m
					end
				end
			end
		end
	end
	for i = #lines, 1, -1 do
		local line = lines[i]
		if line ~= '' then
			for _, m in ipairs(markers) do
				if line == m or vim.startswith(line, m .. ' ') then
					return m
				end
			end
			break
		end
	end
	return '#'
end

function M.session(repo, log, sequence, accept_sequence)
	local key = tostring(vim.uv.hrtime())
	local session = { repo = repo, log = log, sequence = sequence, accept_sequence = accept_sequence }
	local jobs = require 'better_git.jobs'
	local config = jobs.git(repo, { 'config', '--get', 'core.commentString' }, { allow_failure = true })
	local comment = config.code == 0 and vim.trim(config.stdout) or ''
	if comment == '' then
		config = jobs.git(repo, { 'config', '--get', 'core.commentChar' }, { allow_failure = true })
		comment = config.code == 0 and vim.trim(config.stdout) or ''
		if comment == 'auto' then
			comment = ''
		end
	end
	if comment ~= '' then
		session.comment = comment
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
			if session.is_commit and session.message then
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
	local name = vim.fs.basename(path)
	local todo = name == 'git-rebase-todo'
	local is_commit = name == 'COMMIT_EDITMSG' or name == 'MERGE_MSG' or name == 'SQUASH_MSG'
	session.is_commit = is_commit
	local lines = vim.fn.readfile(path)
	if todo and session.sequence then
		local ok, result = pcall(session.sequence, lines)
		session.sequence = nil
		if not ok then
			vim.rpcnotify(channel, 'nvim_set_var', 'better_git_editor_exit', 1)
			error(result, 0)
		end
		lines = result
		if session.accept_sequence then
			assert(vim.fn.writefile(lines, path) == 0, 'Cannot write Git rebase todo')
			vim.rpcnotify(channel, 'nvim_set_var', 'better_git_editor_exit', 0)
			return
		end
	end
	if not session.comment or session.comment == '' then
		session.comment = infer_comment(lines)
	end
	local origin = api.nvim_get_current_win()
	local buf = api.nvim_create_buf(false, true)
	vim.cmd 'botright split'
	local win = api.nvim_get_current_win()
	api.nvim_win_set_buf(win, buf)
	api.nvim_buf_set_name(buf, 'better-git-editor://' .. key .. '/' .. name)
	vim.bo[buf].buftype = 'acwrite'
	vim.bo[buf].bufhidden = 'hide'
	vim.bo[buf].filetype = todo and 'gitrebase' or is_commit and 'gitcommit' or 'git'
	api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	vim.bo[buf].modified = false
	local compose = require 'better_git.compose'
	local view = require 'better_git.view'
	local bar = 'Git editor   ? actions   <C-c><C-c> finish   <C-c><C-k> abort'
	view.set_winbar(buf, win, bar)
	local wrote, recorded = false, false
	local function record_commit(buf_lines)
		if is_commit and not recorded then
			recorded = true
			compose.record_message(session.repo, buf_lines, session.comment)
		end
	end
	local function save()
		assert(vim.fn.writefile(api.nvim_buf_get_lines(buf, 0, -1, false), path) == 0, 'Cannot save Git draft')
		vim.bo[buf].modified = false
		wrote = true
	end
	local function reopen()
		vim.cmd 'botright split'
		win = api.nvim_get_current_win()
		api.nvim_win_set_buf(win, buf)
		view.set_winbar(buf, win, bar)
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
			local current = api.nvim_buf_get_lines(buf, 0, -1, false)
			if todo then
				compose.validate(current, session.comment)
			elseif is_commit then
				session.message = current
			end
			save()
			record_commit(current)
		elseif is_commit and api.nvim_buf_is_valid(buf) then
			record_commit(api.nvim_buf_get_lines(buf, 0, -1, false))
		end
		if vim.fn.mode():sub(1, 1) == 'i' then
			vim.cmd.stopinsert()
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
	local action
	if todo then
		action = compose.todo(buf, session)
	elseif is_commit then
		action = compose.message(session, buf, drafts[session.repo.root])
	else
		vim.keymap.set('n', '?', function()
			require('better_git.jobs').start(function()
				local choice = require('better_git.jobs').choose('Git editor', { 'Finish', 'Abort Git operation' })
				if choice == 'Finish' then
					local ok, err = pcall(finish, 0)
					if not ok then
						vim.notify(tostring(err), vim.log.levels.ERROR)
					end
				elseif choice == 'Abort Git operation' then
					finish(1)
				end
			end)
		end, { buffer = buf })
		action = function()
			error('Unavailable in this editor', 0)
		end
	end
	local views = view.buffers
	views[buf] = {
		repo = session.repo,
		buf = buf,
		title = todo and 'Sequence editor' or is_commit and 'Commit editor' or 'Git editor',
		editor = function(name_action)
			if name_action == 'with-editor-finish' then
				return finish(0)
			end
			if name_action == 'with-editor-cancel' then
				return finish(1)
			end
			return action(name_action)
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
				if vim.bo[buf].modified then
					require('better_git.jobs').start(function()
						local choice = require('better_git.jobs').choose(
							'Unfinished Git editor',
							{ 'Resume editing', 'Finish', 'Abort Git operation' }
						)
						if not session.abort then
							return
						end
						if choice == 'Finish' then
							local ok, err = pcall(finish, 0)
							if not ok then
								vim.notify(tostring(err), vim.log.levels.ERROR)
								reopen()
							end
						elseif choice == 'Abort Git operation' then
							finish(1)
						else
							reopen()
						end
					end)
				elseif wrote then
					local ok, err = pcall(finish, 0)
					if not ok then
						vim.notify(tostring(err), vim.log.levels.ERROR)
						reopen()
					end
				else
					finish(1)
				end
			end)
		end,
	})
	api.nvim_create_autocmd('BufWipeout', {
		buffer = buf,
		once = true,
		callback = function()
			if is_commit and api.nvim_buf_is_valid(buf) then
				record_commit(api.nvim_buf_get_lines(buf, 0, -1, false))
			end
			views[buf] = nil
			release(1)
		end,
	})
	for _, mode in ipairs { 'n', 'i' } do
		vim.keymap.set(mode, '<C-c><C-c>', function()
			local ok, err = pcall(finish, 0)
			if not ok then
				vim.notify(tostring(err), vim.log.levels.ERROR)
			end
		end, { buffer = buf })
		vim.keymap.set(mode, '<C-c><C-k>', function()
			finish(1)
		end, { buffer = buf })
	end
	return true
end

return M
