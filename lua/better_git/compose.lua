local api = vim.api
local jobs = require 'better_git.jobs'
local M = {}
local verbs = {
	p = 'pick',
	r = 'reword',
	e = 'edit',
	s = 'squash',
	f = 'fixup',
	d = 'drop',
	x = 'exec',
	b = 'break',
	l = 'label',
	t = 'reset',
	m = 'merge',
	u = 'update-ref',
}
local allowed = { noop = true }
for _, v in pairs(verbs) do
	allowed[v] = true
end

function M.validate(lines, comment)
	for number, line in ipairs(lines) do
		local text = vim.trim(line)
		if text ~= '' and not vim.startswith(text, comment or '#') then
			local word, arg = text:match '^(%S+)%s*(.*)$'
			local verb = verbs[word] or word
			assert(allowed[verb], 'Unknown instruction at line ' .. number)
			assert(verb == 'noop' or verb == 'break' or arg ~= '', 'Missing operand at line ' .. number)
		end
	end
end

function M.todo(buf)
	local function menu()
		local labels = { 'Move up', 'Move down', 'pick', 'reword', 'edit', 'squash', 'fixup', 'drop', 'exec', 'break' }
		local row = api.nvim_win_get_cursor(0)[1]
		local choice = jobs.choose('Edit sequence', labels)
		if not choice then
			return
		end
		local line = api.nvim_buf_get_lines(buf, row - 1, row, false)[1]
		if choice == 'Move up' or choice == 'Move down' then
			local dest = row + (choice == 'Move up' and -1 or 1)
			if dest < 1 or dest > api.nvim_buf_line_count(buf) then
				return
			end
			local other = api.nvim_buf_get_lines(buf, dest - 1, dest, false)[1]
			api.nvim_buf_set_lines(
				buf,
				math.min(row, dest) - 1,
				math.max(row, dest),
				false,
				dest < row and { line, other } or { other, line }
			)
			api.nvim_win_set_cursor(0, { dest, 0 })
		elseif choice == 'exec' or choice == 'break' then
			local op = choice
			if choice == 'exec' then
				local cmd = jobs.input 'Command for git rebase --exec: '
				if not cmd or cmd == '' then
					return
				end
				op = 'exec ' .. cmd
			end
			api.nvim_buf_set_lines(buf, row, row, false, { op })
		else
			local id, subject = line:match '^%S+%s+(%x+)(.*)$'
			assert(id, 'Select a commit instruction')
			api.nvim_buf_set_lines(buf, row - 1, row, false, { choice .. ' ' .. id .. subject })
		end
	end
	vim.keymap.set('n', '?', function()
		jobs.start(menu)
	end, { buffer = buf })
end

function M.message(session, buf, win, previous)
	local function menu()
		local items = { 'Preview staged changes', 'Insert previous message', 'Add trailer', 'Sign off' }
		if previous then
			table.insert(items, 1, 'Recover last draft')
		end
		local choice = jobs.choose('Commit message', items)
		if choice == 'Recover last draft' then
			api.nvim_buf_set_lines(buf, 0, -1, false, previous)
		elseif choice == 'Preview staged changes' then
			local diff = jobs.git(session.repo, { 'diff', '--cached', '--no-color', '--no-ext-diff' }).stdout
			local v = require('better_git.view').text(session.repo, 'Staged preview', diff, 'split')
			session.preview = v.buf
			api.nvim_set_current_win(win)
		elseif choice == 'Insert previous message' then
			local rows = jobs.lines(jobs.git(session.repo, { 'log', '-n30', '--format=%H %s' }).stdout)
			local selected = jobs.choose('Commit message history', rows)
			if not selected then
				return
			end
			local text = jobs.git(session.repo, { 'show', '-s', '--format=%B', selected:match '^%x+' }).stdout
			api.nvim_buf_set_lines(buf, 0, 0, false, jobs.lines(text))
		elseif choice then
			local trailer
			if choice == 'Sign off' then
				local ident = jobs.git(session.repo, { 'var', 'GIT_COMMITTER_IDENT' }).stdout:match '^(.- <.->)'
				trailer = 'Signed-off-by: ' .. assert(ident, 'Missing committer identity')
			else
				trailer = jobs.input 'Trailer (Name: value): '
			end
			if trailer then
				api.nvim_buf_set_lines(
					buf,
					api.nvim_win_get_cursor(win)[1],
					api.nvim_win_get_cursor(win)[1],
					false,
					{ '', trailer }
				)
			end
		end
	end
	vim.keymap.set('n', '?', function()
		jobs.start(menu)
	end, { buffer = buf })
end
return M
