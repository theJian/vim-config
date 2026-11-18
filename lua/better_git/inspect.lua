local api = vim.api
local jobs = require 'better_git.jobs'
local view = require 'better_git.view'
local M = {}

function M.log(repo, argv)
	local v = view.open(repo, 'Log')
	local rows, offset = {}, 0
	local function more()
		local count
		if not argv or #argv == 0 then
			local fields = vim.split(
				require('better_git.revision').read(repo, 'log', repo.oid, '', offset),
				'\0',
				{ plain = true }
			)
			count = (#fields - 1) / 3
			for i = 1, #fields - 1, 3 do
				local oid, author, subject = fields[i], fields[i + 1], fields[i + 2]
				table.insert(
					rows,
					{
						text = jobs.display(oid:sub(1, 10) .. '  ' .. subject .. '  (' .. author .. ')'),
						oid = oid,
						id = oid,
					}
				)
			end
		else
			local args = { 'log', '--decorate=short', '--format=%H%x00%h %d %s', '-n100', '--skip=' .. offset }
			vim.list_extend(args, argv)
			local lines = jobs.lines(jobs.git(repo, args).stdout)
			count = #lines
			for _, line in ipairs(lines) do
				local oid, label = line:match '^(%x+)%z(.*)$'
				if oid then
					table.insert(rows, { text = jobs.display(label), id = oid, oid = oid })
				end
			end
		end
		offset = offset + count
		local visible = vim.list_slice(rows)
		if count == 100 then
			table.insert(visible, { text = 'Load 100 more commits', more = true, hl = 'Title' })
		end
		view.render(v, visible)
	end
	for k, p in pairs { ['<CR>'] = false, o = 'split', O = 'tab' } do
		view.bind(v, k, function()
			local row = view.row(v)
			if not row then
				return
			end
			if row.more then
				return more()
			end
			require('better_git.revision').open(repo, row.oid, p or nil)
		end)
	end
	view.bind(v, 'yy', function()
		local r = view.row(v)
		if r and r.oid then
			vim.fn.setreg('"', r.oid)
		end
	end)
	more()
end

function M.refs(repo)
	local raw = jobs.git(repo, { 'for-each-ref', '--format=%(refname)%00%(objectname:short) %(upstream:track)' }).stdout
	local v = view.open(repo, 'References')
	local rows = {}
	for _, line in ipairs(jobs.lines(raw)) do
		local ref, label = line:match '^(.-)%z(.*)$'
		if ref then
			table.insert(rows, { text = jobs.display(ref .. '  ' .. label), ref = ref })
		end
	end
	view.render(v, rows)
	view.bind(v, '<CR>', function()
		local r = view.row(v)
		if r then
			M.log(repo, { r.ref })
		end
	end)
end

function M.process(repo)
	local v = view.open(repo, 'Processes')
	local function refresh()
		local rows = {}
		for _, item in ipairs(jobs.history(repo)) do
			table.insert(
				rows,
				{ text = ('%s  %s'):format(item.state, jobs.display(item.command)), item = item, hl = 'Title' }
			)
			for _, line in ipairs(jobs.lines(item.output or '')) do
				table.insert(rows, { text = '  ' .. jobs.display(line), item = item })
			end
		end
		view.render(v, rows)
	end
	view.bind(v, 'gr', refresh)
	view.bind(v, 'x', function()
		local row = view.row(v)
		if
			row
			and row.item.job
			and jobs.choose('Cancel Git process?', { 'Keep running', 'Cancel process' }) == 'Cancel process'
		then
			row.item.job:kill(15)
		end
	end)
	api.nvim_create_autocmd('User', {
		pattern = 'BetterGitChanged',
		callback = function()
			if not api.nvim_buf_is_valid(v.buf) then
				return true
			end
			refresh()
		end,
	})
	refresh()
end

function M.conflict(repo, path)
	-- Read all index stages before switching windows.
	local sides = {}
	for i, name in ipairs { 'Base', 'Ours', 'Theirs' } do
		local r = jobs.git(repo, { 'show', ':' .. i .. ':' .. path }, { allow_failure = true })
		sides[i] =
			{ name = name .. ' (stage ' .. i .. ')', data = r.code == 0 and r.stdout or '', absent = r.code ~= 0 }
	end
	vim.cmd.tabnew()
	local result = api.nvim_get_current_win()
	vim.cmd.edit(vim.fn.fnameescape(repo.root .. '/' .. path))
	vim.cmd.diffthis()
	local function side(i, place)
		local s = sides[i]
		local v = view.text(repo, s.name, s.data, place)
		vim.wo.winbar = s.name .. (s.absent and ' [deleted]' or ' [read-only]')
		vim.cmd.diffthis()
		return v
	end
	side(2, 'split')
	side(3, 'vsplit')
	api.nvim_set_current_win(result)
	vim.wo.winbar = 'Result   :write to save   :BetterGit to stage'
end

function M.compare(repo, path, left, right)
	local function content(rev)
		if rev == 'WORKTREE' then
			return table.concat(vim.fn.readfile(repo.root .. '/' .. path, 'b'), '\n')
		end
		local at = rev == 'INDEX' and ':' or rev .. ':'
		return jobs.git(repo, { 'show', at .. path }).stdout
	end
	local a, b = content(left), content(right)
	view.text(repo, 'Old', a, 'split')
	vim.wo.winbar = jobs.display(left):gsub('%%', '%%%%')
	vim.cmd.diffthis()
	view.text(repo, 'New', b, 'vsplit')
	vim.wo.winbar = jobs.display(right):gsub('%%', '%%%%')
	vim.cmd.diffthis()
end

return M
