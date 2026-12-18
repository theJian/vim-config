local api = vim.api
local jobs = require 'better_git.jobs'
local M = {}
local trailers = {
	ack = 'Acked-by',
	review = 'Reviewed-by',
	signoff = 'Signed-off-by',
	test = 'Tested-by',
	cc = 'Cc',
	reported = 'Reported-by',
	suggested = 'Suggested-by',
}
local todo_names = {
	['move-line-up'] = 'Move up',
	['move-line-down'] = 'Move down',
	pick = 'pick',
	reword = 'reword',
	edit = 'edit',
	squash = 'squash',
	squish = 'fixup -c',
	fixup = 'fixup',
	alter = 'fixup -C',
	drop = 'drop',
	['kill-line'] = 'Toggle comment',
	exec = 'exec',
	['break'] = 'break',
	insert = 'insert',
	label = 'label',
	reset = 'reset',
	merge = 'merge',
	['merge-toggle-editmsg'] = 'Toggle merge message',
	['show-commit'] = 'Show revision',
	['show-or-scroll-up'] = 'Preview down',
	['show-or-scroll-down'] = 'Preview up',
	undo = 'Undo',
	['backward-line'] = 'Previous line',
}
M.names = {
	'forward-line',
	'diff-while-committing',
	'with-editor-finish',
	'with-editor-cancel',
	'git-commit-save-message',
	'git-commit-prev-message',
	'git-commit-next-message',
	'git-commit-insert-pseudo-header',
}
for name in pairs(trailers) do
	table.insert(M.names, 'git-commit-' .. name)
end
for name in pairs(todo_names) do
	table.insert(M.names, 'git-rebase-' .. name)
end
local histories = {}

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
	local mark = (comment and comment ~= '' and comment ~= 'auto') and comment or '#'
	for number, line in ipairs(lines) do
		local text = vim.trim(line)
		if text ~= '' and not vim.startswith(text, mark) then
			local word, arg = text:match '^(%S+)%s*(.*)$'
			local verb = verbs[word] or word
			assert(allowed[verb], 'Unknown instruction at line ' .. number)
			assert(verb == 'noop' or verb == 'break' or arg ~= '', 'Missing operand at line ' .. number)
		end
	end
end

local function comment_mark(comment)
	return (comment and comment ~= '' and comment ~= 'auto') and comment or '#'
end

---Record non-comment commit message lines in the per-repo history ring, avoiding duplicates with the latest entry.
---@param repo table Repository metadata with `root`.
---@param lines string[] Buffer lines.
---@param comment? string Comment prefix string.
function M.record_message(repo, lines, comment)
	local mark = comment_mark(comment)
	local cleaned = {}
	for _, line in ipairs(lines) do
		if not vim.startswith(line, mark) then
			table.insert(cleaned, line)
		end
	end
	while #cleaned > 0 and vim.trim(cleaned[1]) == '' do
		table.remove(cleaned, 1)
	end
	while #cleaned > 0 and vim.trim(cleaned[#cleaned]) == '' do
		table.remove(cleaned)
	end
	if #cleaned == 0 then
		return
	end
	local history = histories[repo.root] or {}
	histories[repo.root] = history
	if history[1] and vim.deep_equal(history[1], cleaned) then
		return
	end
	table.insert(history, 1, cleaned)
	if #history > 30 then
		table.remove(history)
	end
end

local commit_verbs = {
	p = true,
	pick = true,
	r = true,
	reword = true,
	e = true,
	edit = true,
	s = true,
	squash = true,
	f = true,
	fixup = true,
	d = true,
	drop = true,
}

local function parse_commit_line(line, comment)
	local mark = comment_mark(comment)
	local stripped = vim.startswith(line, mark) and line:sub(#mark + 1):gsub('^%s+', '') or line
	local verb, rest = stripped:match '^(%S+)%s+(.*)$'
	if not verb or not commit_verbs[verb] then
		return nil
	end
	if verb == 'f' or verb == 'fixup' then
		rest = rest:gsub('^%-[cC]%s+', '', 1)
	end
	local id, subject = rest:match '^(%x+)%f[%s%z](.*)$'
	return id, subject
end

function M.todo(buf, session)
	local function menu(choice)
		local labels = vim.tbl_values(todo_names)
		table.sort(labels)
		local row = api.nvim_win_get_cursor(0)[1]
		choice = choice or jobs.choose('Edit sequence', labels)
		if not choice then
			return
		end
		local line = api.nvim_buf_get_lines(buf, row - 1, row, false)[1]
		if choice == 'Show revision' or choice:match '^Preview' then
			local oid = parse_commit_line(line, session.comment)
				or line:match '^%S+%s+%-%a%s+(%x+)'
				or line:match '^%S+%s+(%x+)'
			assert(oid, 'Choose a commit instruction')
			local origin = api.nvim_get_current_win()
			if
				session.preview_oid == oid
				and session.preview
				and #vim.fn.win_findbuf(session.preview) > 0
				and choice:match '^Preview'
			then
				api.nvim_win_call(vim.fn.win_findbuf(session.preview)[1], function()
					vim.cmd.normal { vim.keycode(choice == 'Preview down' and '<C-d>' or '<C-u>'), bang = true }
				end)
			else
				local v = require('better_git.revision').open(session.repo, oid, 'split')
				session.preview, session.preview_oid = v.buf, oid
			end
			if choice ~= 'Show revision' then
				api.nvim_set_current_win(origin)
			end
		elseif choice == 'Undo' then
			vim.cmd.undo()
		elseif choice == 'Previous line' or choice == 'Next line' then
			vim.cmd.normal { choice == 'Next line' and 'j' or 'k', bang = true }
		elseif choice == 'Toggle comment' then
			local mark = comment_mark(session.comment)
			line = vim.startswith(line, mark) and line:sub(#mark + 1):gsub('^ ', '') or mark .. ' ' .. line
			api.nvim_buf_set_lines(buf, row - 1, row, false, { line })
		elseif choice == 'Toggle merge message' then
			assert(line:match '^merge %-([Cc]) ', 'Choose a merge instruction with a message')
			api.nvim_buf_set_lines(
				buf,
				row - 1,
				row,
				false,
				{ (line:gsub('^merge %-(%a)', function(c)
					return c == 'C' and 'merge -c' or 'merge -C'
				end)) }
			)
		elseif choice == 'insert' or choice == 'label' or choice == 'reset' or choice == 'merge' then
			local arg = jobs.input(choice == 'insert' and 'Commit: ' or 'Label: ')
			if arg and arg ~= '' then
				if choice == 'insert' then
					local oid = vim.trim(
						jobs.git(session.repo, { 'rev-parse', '--verify', '--end-of-options', arg .. '^{commit}' }).stdout
					)
					arg, choice = oid, 'pick'
				end
				api.nvim_buf_set_lines(buf, row, row, false, { choice .. ' ' .. arg })
			end
		elseif choice == 'Move up' or choice == 'Move down' then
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
			local id, subject = parse_commit_line(line, session.comment)
			assert(id, 'Select a commit instruction')
			api.nvim_buf_set_lines(buf, row - 1, row, false, { choice .. ' ' .. id .. subject })
		end
	end
	vim.keymap.set('n', '?', function()
		jobs.start(menu)
	end, { buffer = buf })
	for lhs, action in pairs {
		p = 'pick',
		r = 'reword',
		e = 'edit',
		s = 'squash',
		f = 'fixup',
		F = 'fixup -c',
		A = 'fixup -C',
		d = 'drop',
		x = 'exec',
		b = 'break',
		c = 'Toggle comment',
		K = 'Move up',
		J = 'Move down',
		['<M-k>'] = 'Move up',
		['<M-j>'] = 'Move down',
		['<CR>'] = 'Show revision',
		['<Space>'] = 'Preview down',
		u = 'Undo',
	} do
		vim.keymap.set('n', lhs, function()
			jobs.start(function()
				menu(action)
			end)
		end, { buffer = buf, silent = true, nowait = true })
	end
	return function(name)
		if name == 'forward-line' then
			return menu 'Next line'
		end
		return menu(assert(todo_names[name:gsub('^git%-rebase%-', '')], 'Unavailable in sequence editor'))
	end
end

local function insert_trailer(session, buf, trailer)
	if not trailer or trailer == '' then
		return
	end
	local mark = comment_mark(session.comment)
	local cfg_key = #mark == 1 and 'core.commentChar' or 'core.commentString'
	local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
	local input = table.concat(lines, '\n') .. '\n'
	local out = jobs.git(
		session.repo,
		{ '-c', cfg_key .. '=' .. mark, 'interpret-trailers', '--trailer', trailer },
		{ stdin = input }
	).stdout
	api.nvim_buf_set_lines(buf, 0, -1, false, jobs.lines(out))
end

function M.message(session, buf, previous)
	local history = histories[session.repo.root] or {}
	histories[session.repo.root] = history
	local cursor = 0
	local function menu(choice)
		local items = { 'Preview staged changes', 'Insert previous message', 'Add trailer', 'Sign off' }
		if previous then
			table.insert(items, 1, 'Recover last draft')
		end
		choice = choice or jobs.choose('Commit message', items)
		if choice == 'Recover last draft' then
			api.nvim_buf_set_lines(buf, 0, -1, false, previous)
		elseif choice == 'Preview staged changes' then
			local diff = jobs.git(session.repo, { 'diff', '--cached', '--no-color', '--no-ext-diff' }).stdout
			local v = require('better_git.view').text(session.repo, 'Staged preview', diff, 'split')
			session.preview = v.buf
			api.nvim_set_current_win(assert(vim.fn.win_findbuf(buf)[1], 'Commit editor closed'))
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
			insert_trailer(session, buf, trailer)
		end
	end
	vim.keymap.set('n', '?', function()
		jobs.start(menu)
	end, { buffer = buf })
	return function(name)
		if name == 'diff-while-committing' then
			return menu 'Preview staged changes'
		end
		if name == 'git-commit-save-message' then
			M.record_message(session.repo, api.nvim_buf_get_lines(buf, 0, -1, false), session.comment)
			cursor = 0
		elseif name == 'git-commit-prev-message' or name == 'git-commit-next-message' then
			if #history == 0 then
				return menu 'Insert previous message'
			end
			cursor = 1 + ((cursor - 1 + (name == 'git-commit-prev-message' and 1 or -1)) % #history)
			api.nvim_buf_set_lines(buf, 0, -1, false, history[cursor])
		elseif name == 'git-commit-insert-pseudo-header' then
			return menu 'Add trailer'
		else
			local tag = assert(trailers[name:gsub('^git%-commit%-', '')], 'Unavailable in commit editor')
			local default = jobs.git(session.repo, { 'var', 'GIT_COMMITTER_IDENT' }).stdout:match '^(.- <.->)'
			local identity = jobs.input(tag .. ': ', default)
			if identity and identity ~= '' then
				insert_trailer(session, buf, tag .. ': ' .. identity)
			end
		end
	end
end
return M
