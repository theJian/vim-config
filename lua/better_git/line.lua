local api = vim.api
local jobs = require 'better_git.jobs'
local M = {}
local echoes = {}

local function blame(repo, path, number, revision, contents)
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
	local raw = jobs.git(repo, args, { stdin = contents }).stdout
	local oid = assert(raw:match '^(%x+) ', 'No blame attribution at this line')
	return oid, raw:match '\nauthor ([^\n]*)', raw:match '\nsummary ([^\n]*)'
end

function M.echo(repo, path)
	local buf = api.nvim_get_current_buf()
	if echoes[buf] then
		api.nvim_del_augroup_by_id(echoes[buf])
		echoes[buf] = nil
		return
	end
	assert(
		vim.bo[buf].buftype == '' and api.nvim_buf_get_name(buf) == repo.root .. '/' .. path,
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
				local oid, author, subject = blame(repo, path, pos, nil, contents)
				if
					request == generation
					and echoes[buf] == group
					and api.nvim_get_current_buf() == buf
					and api.nvim_buf_get_changedtick(buf) == tick
					and api.nvim_win_get_cursor(0)[1] == pos
				then
					api.nvim_echo({ { jobs.display(oid:sub(1, 10) .. '  ' .. author .. '  ' .. subject) } }, false, {})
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
	local oid = blame(v.repo, path, number, revision)
	assert(not oid:match '^0+$', 'The selected line has uncommitted changes')
	local reachable = jobs.git(v.repo, { 'merge-base', '--is-ancestor', oid, 'HEAD' }, { allow_failure = true })
	if reachable.code == 0 then
		if not require('better_git.rewrite').run(v.repo, oid, 'edit') then
			return
		end
	else
		if
			jobs.choose('Check out ' .. oid .. ' detached?', { 'Cancel', 'Check out' }) ~= 'Check out'
			or not require('better_git.status').saved(v.repo)
		then
			return
		end
		jobs.git(v.repo, { 'switch', '--detach', oid }, { write = true })
	end
	local filename = v.repo.root .. '/' .. path
	if vim.fn.filereadable(filename) == 1 then
		vim.cmd.edit(vim.fn.fnameescape(filename))
		api.nvim_win_set_cursor(0, { math.min(number, api.nvim_buf_line_count(0)), 0 })
	end
end
return M
