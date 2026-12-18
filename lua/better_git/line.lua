local api = vim.api
local jobs = require 'better_git.jobs'
local status = require 'better_git.status'
local M = {}
local echoes = {}

local function blame(repo, path, number, revision, contents, allow_failure)
	if revision == ':index' then
		contents = jobs.git(repo, { 'show', ':' .. path }).stdout
		revision = nil
	end
	local args = { 'blame', '--line-porcelain', '-L', number .. ',' .. number }
	if contents then
		vim.list_extend(args, { '--contents', '-' })
	elseif revision then
		table.insert(args, revision)
	end
	vim.list_extend(args, { '--', path })
	local res = jobs.git(repo, args, { stdin = contents, allow_failure = allow_failure })
	if res.code ~= 0 then
		return nil
	end
	local raw = res.stdout
	local oid, original = raw:match '^(%x+) (%d+)'
	if not oid then
		if allow_failure then
			return nil
		end
		error('No blame attribution at this line', 0)
	end
	local author = raw:match '\nauthor ([^\n]*)' or ''
	local summary = raw:match '\nsummary ([^\n]*)' or ''
	local timestamp = tonumber(raw:match '\nauthor%-time (%d+)')
	local date = timestamp and os.date('%Y-%m-%d', timestamp) or ''
	local filename = raw:match '\nfilename ([^\n]*)'
	filename = filename and jobs.unquote(filename) or nil
	return oid, author, summary, date, tonumber(original), filename
end

function M.echo(repo, path)
	local buf = api.nvim_get_current_buf()
	if echoes[buf] then
		api.nvim_del_augroup_by_id(echoes[buf])
		echoes[buf] = nil
		return
	end
	local name = api.nvim_buf_get_name(buf)
	local target = repo.root .. '/' .. path
	assert(
		vim.bo[buf].buftype == '' and (name == target or status.canonical(name) == status.canonical(target)),
		'Visit the working file first'
	)
	local group = api.nvim_create_augroup('BetterGitBlame' .. buf, { clear = true })
	echoes[buf] = group
	local generation = 0
	local function refresh()
		generation = generation + 1
		local request = generation
		vim.defer_fn(function()
			if request ~= generation or echoes[buf] ~= group or api.nvim_get_current_buf() ~= buf then
				return
			end
			local pos = api.nvim_win_get_cursor(0)[1]
			local tick = api.nvim_buf_get_changedtick(buf)
			jobs.start(function()
				local contents
				if vim.bo[buf].modified then
					contents = table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
						.. (vim.bo[buf].endofline and '\n' or '')
				end
				local oid, author, subject, date = blame(repo, path, pos, nil, contents, true)
				if
					request == generation
					and echoes[buf] == group
					and api.nvim_get_current_buf() == buf
					and api.nvim_buf_get_changedtick(buf) == tick
					and api.nvim_win_get_cursor(0)[1] == pos
				then
					local text
					if not oid or oid:match '^0+$' then
						text = 'Not Committed Yet'
					else
						text = jobs.display(
							oid:sub(1, 10) .. '  ' .. (author or '') .. '  ' .. (date or '') .. '  ' .. (subject or '')
						)
					end
					api.nvim_echo({ { text } }, false, {})
				end
			end)
		end, 90)
	end
	api.nvim_create_autocmd(
		{ 'CursorMoved', 'BufEnter', 'BufWritePost' },
		{ buffer = buf, group = group, callback = refresh }
	)
	api.nvim_create_autocmd('BufWipeout', {
		buffer = buf,
		group = group,
		once = true,
		callback = function()
			echoes[buf] = nil
			api.nvim_del_augroup_by_id(group)
		end,
	})
	refresh()
end

function M.trace(v, path, number, revision)
	local first, last = number, number
	if vim.bo.buftype == '' or v.title == 'Blob' then
		local ok, node = pcall(vim.treesitter.get_node)
		while ok and node do
			local kind = node:type()
			if kind:find('function', 1, true) or kind:find('method', 1, true) then
				local start, _, finish, col = node:range()
				first, last = start + 1, math.max(start + 1, finish + (col > 0 and 1 or 0))
				break
			end
			node = node:parent()
		end
	end
	local range = jobs.input('Definition (first,last or :function): ', first .. ',' .. last)
	if not range then
		return
	end
	assert(range:match '^%d+,%d+$' or range:match '^:[^:\n]+$', 'Enter a line range or :function')
	return require('better_git.inspect').log(
		v.repo,
		{ '-L', range .. ':' .. path, revision ~= ':index' and revision or 'HEAD' }
	)
end

function M.edit(v, path, number, revision)
	local oid, _, _, _, original, filename = blame(v.repo, path, number, revision)
	assert(not oid:match '^0+$', 'The selected line has uncommitted changes')
	local reachable = jobs.git(v.repo, { 'merge-base', '--is-ancestor', oid, 'HEAD' }, { allow_failure = true })
	if reachable.code == 0 then
		if not require('better_git.rewrite').run(v.repo, oid, 'edit') then
			return
		end
	else
		if
			jobs.choose('Check out ' .. oid .. ' detached?', { 'Cancel', 'Check out' }) ~= 'Check out'
			or not status.saved(v.repo)
		then
			return
		end
		jobs.git(v.repo, { 'switch', '--detach', oid }, { write = true })
	end
	local target_path = filename or path
	local target_line = original or number
	local full = v.repo.root .. '/' .. target_path
	if vim.fn.filereadable(full) == 1 then
		vim.cmd.edit(vim.fn.fnameescape(full))
		api.nvim_win_set_cursor(0, { math.max(1, math.min(target_line, api.nvim_buf_line_count(0))), 0 })
	end
end
return M
