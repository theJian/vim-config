local api = vim.api
local jobs = require 'better_git.jobs'
local view = require 'better_git.view'
local M = {}
M.names = {
	'log-refresh',
	'log-double-commit-limit',
	'log-half-commit-limit',
	'log-toggle-commit-limit',
	'log-move-to-parent',
	'log-move-to-revision',
	'toggle-margin',
	'toggle-margin-details',
	'cycle-margin-style',
	'margin-settings',
	'log-set-default-arguments',
	'log-save-default-arguments',
	'log-select-pick',
	'log-select-quit',
	'log-bury-buffer',
}
local log_defaults = {}

function M.log(repo, argv)
	local v = view.open(repo, 'Log')
	local rows, offset = {}, 0
	local defaults = log_defaults[repo.root] or require('better_git.config').options(repo.root, 'Log view')
	local limit = defaults.limit or require('better_git.config').page_size
	local margin = defaults.margin ~= false
	local style = defaults.style or 'author'
	local page_start = 1
	local function redraw(has_more)
		local visible = vim.list_slice(rows)
		for _, r in ipairs(visible) do
			r.text = jobs.display(r.label .. (margin and '    ' .. (style == 'author' and r.author or r.date) or ''))
		end
		if has_more then
			table.insert(visible, { text = 'Load ' .. limit .. ' more commits', more = true, hl = 'Title' })
		end
		view.render(v, visible)
	end
	local function more()
		local count
		page_start = #rows + 1
		if not argv or #argv == 0 then
			local fields = vim.split(
				require('better_git.revision').read(repo, 'log', repo.oid, '', offset),
				'\0',
				{ plain = true }
			)
			count = math.min(limit, (#fields - 1) / 3)
			for i = 1, count * 3, 3 do
				local oid, author, subject = fields[i], fields[i + 1], fields[i + 2]
				table.insert(
					rows,
					{ label = oid:sub(1, 10) .. '  ' .. subject, author = author, date = '', oid = oid, id = oid }
				)
			end
		else
			local args = { 'log', '--decorate=short', '--format=%H%x00%h %d %s', '-n' .. limit, '--skip=' .. offset }
			vim.list_extend(args, argv)
			local lines = jobs.lines(jobs.git(repo, args).stdout)
			count = #lines
			for _, line in ipairs(lines) do
				local oid, label = line:match '^(%x+)%z(.*)$'
				if oid then
					table.insert(rows, { label = label, author = '', date = '', id = oid, oid = oid })
				end
			end
		end
		offset = offset + count
		if count > 0 then
			local args = { 'log', '--no-walk=unsorted', '--format=%H%x00%an%x00%as%x00%D' }
			for i = page_start, #rows do
				table.insert(args, rows[i].oid)
			end
			local meta = jobs.lines(jobs.git(repo, args).stdout)
			local by_id = {}
			for _, line in ipairs(meta) do
				local f = vim.split(line, '\0', { plain = true })
				by_id[f[1]] = f
			end
			for i = page_start, #rows do
				local r = rows[i]
				local f = by_id[r.oid]
				if f then
					r.author, r.date = f[2], f[3]
					if (not argv or #argv == 0) and f[4] ~= '' then
						r.label = r.label .. ' (' .. f[4] .. ')'
					end
				end
			end
		end
		redraw(count == limit)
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
	v.log = function(name)
		local has_more = v.rows[#v.rows] and v.rows[#v.rows].more
		if name == 'log-bury-buffer' or name == 'log-select-quit' then
			return v.back()
		elseif name == 'log-select-pick' then
			local r = view.row(v)
			if r and r.oid then
				vim.fn.setreg('"', r.oid)
				return v.back()
			end
		elseif name == 'log-move-to-parent' or name == 'log-move-to-revision' then
			local r = view.row(v)
			local oid
			if name == 'log-move-to-parent' then
				assert(r and r.oid, 'Select a commit')
				oid = vim.trim(jobs.git(repo, { 'rev-parse', r.oid .. '^' }).stdout)
			else
				local rev = jobs.input 'Revision: '
				if not rev then
					return
				end
				oid =
					vim.trim(jobs.git(repo, { 'rev-parse', '--verify', '--end-of-options', rev .. '^{commit}' }).stdout)
			end
			while true do
				for i, item in ipairs(rows) do
					if item.oid == oid then
						api.nvim_win_set_cursor(0, { i, 0 })
						return
					end
				end
				if not (v.rows[#v.rows] and v.rows[#v.rows].more) then
					error('Revision outside this log', 0)
				end
				more()
			end
		elseif name == 'toggle-margin' or name == 'toggle-margin-details' then
			margin = not margin
			return redraw(has_more)
		elseif name == 'cycle-margin-style' then
			style = style == 'date' and 'author' or 'date'
			return redraw(has_more)
		elseif name == 'margin-settings' then
			local chosen = jobs.choose('Log margin', { 'Hidden', 'Author', 'Date' })
			if chosen then
				margin = chosen ~= 'Hidden'
				style = chosen:lower()
				redraw(has_more)
			end
			return
		elseif name == 'log-save-default-arguments' or name == 'log-set-default-arguments' then
			log_defaults[repo.root] = { limit = limit, margin = margin, style = style }
			if name == 'log-save-default-arguments' then
				require('better_git.config').persist(repo.root, 'Log view', log_defaults[repo.root])
			end
			return
		elseif name == 'log-double-commit-limit' then
			limit = math.min(100, limit * 2)
		elseif name == 'log-half-commit-limit' then
			limit = math.max(1, math.floor(limit / 2))
		elseif name == 'log-toggle-commit-limit' then
			limit = limit == 100 and 25 or 100
		end
		offset, rows = 0, {}
		if not argv or #argv == 0 then
			repo.oid = vim.trim(jobs.git(repo, { 'rev-parse', 'HEAD' }).stdout)
		end
		more()
	end
	view.bind(v, 'gr', function()
		v.log 'log-refresh'
	end)
	view.bind(v, 'm', function()
		v.log 'toggle-margin'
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

function M.worktrees(repo)
	local fields = vim.split(jobs.git(repo, { 'worktree', 'list', '--porcelain', '-z' }).stdout, '\0', { plain = true })
	local rows, item = {}, {}
	for _, field in ipairs(fields) do
		if field == '' then
			if item.worktree then
				table.insert(rows, {
					text = jobs.display(
						item.worktree
							.. '  '
							.. (item.branch or item.HEAD or 'bare')
							.. (item.locked and '  [locked]' or '')
					),
					id = item.worktree,
					path = item.worktree,
				})
			end
			item = {}
		else
			local key, val = field:match '^(%S+)%s?(.*)$'
			item[key] = val
		end
	end
	local v = view.open(repo, 'Worktrees')
	view.render(v, rows)
	view.bind(v, '<CR>', function()
		local row = view.row(v)
		if row then
			require('better_git').open(row.path)
		end
	end)
end

function M.modules(repo)
	local raw = jobs.git(repo, { 'ls-files', '--stage', '-z' }).stdout
	local rows = {}
	for _, field in ipairs(vim.split(raw, '\0', { plain = true })) do
		local oid, path = field:match '^160000 (%x+) 0\t(.*)$'
		if oid then
			local root = repo.root .. '/' .. path
			local initialized = vim.uv.fs_stat(root .. '/.git') ~= nil
			local label = 'uninitialized'
			if initialized then
				local module = require('better_git.status').discover(root)
				if module then
					local dirty = false
					for _, e in ipairs(module.entries) do
						if e.code ~= '*' then
							dirty = true
							break
						end
					end
					label = (module.oid == oid and 'recorded' or module.oid:sub(1, 10))
						.. (dirty and ' [modified]' or '')
				end
			end
			table.insert(
				rows,
				{
					text = jobs.display(path .. '  ' .. oid:sub(1, 10) .. '  ' .. label),
					path = root,
					initialized = initialized,
				}
			)
		end
	end
	local v = view.open(repo, 'Submodules')
	view.render(v, rows)
	view.bind(v, '<CR>', function()
		local row = view.row(v)
		if not row then
			return
		end
		assert(row.initialized, 'Initialize and update the submodule first')
		require('better_git').open(row.path)
	end)
end

function M.stashes(repo)
	local raw = jobs.git(repo, { 'stash', 'list', '--format=%H%x00%gd %s' }).stdout
	local rows = {}
	for _, line in ipairs(jobs.lines(raw)) do
		local oid, label = line:match '^(%x+)%z(.*)$'
		if oid then
			table.insert(rows, { text = jobs.display(label), oid = oid, id = oid })
		end
	end
	local v = view.open(repo, 'Stashes')
	view.render(v, rows)
	view.bind(v, '<CR>', function()
		local row = view.row(v)
		if row then
			require('better_git.revision').open(repo, row.oid)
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
	view.bind(v, 'yy', function()
		local r = view.row(v)
		if r then
			vim.fn.setreg('"', r.item.command)
		end
	end)
	view.bind(v, 'r', function()
		local r = view.row(v)
		if not r or not r.item.replay or not r.item.args or r.item.job then
			return
		end
		local input = jobs.input('Review Git arguments (JSON): ', vim.json.encode(r.item.args))
		if not input then
			return
		end
		local args = vim.json.decode(input)
		assert(vim.islist(args) and #args > 0, 'Expected a Git argument list')
		for _, arg in ipairs(args) do
			assert(type(arg) == 'string', 'Expected string operands')
		end
		if
			jobs.choose('Run in ' .. r.item.root .. ': ' .. jobs.redact(table.concat(args, ' ')), { 'Cancel', 'Run' })
			~= 'Run'
		then
			return
		end
		local actual, err = require('better_git.status').discover(r.item.root)
		assert(actual, err)
		if require('better_git.status').saved(actual) then
			jobs.git(actual, args, { write = true, editor = true, replay = true })
		end
	end)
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
	local sides = {}
	local labels = repo.operation:match 'Rebase' and { 'Base', 'Onto', 'Replayed commit' }
		or { 'Base', 'Ours', 'Theirs' }
	for i, name in ipairs(labels) do
		local r = jobs.git(repo, { 'show', ':' .. i .. ':' .. path }, { allow_failure = true })
		sides[i] = { name = name .. ' (stage ' .. i .. ')', data = r.stdout, absent = r.code ~= 0 }
	end
	local origin = api.nvim_get_current_win()
	vim.cmd.tabnew()
	local tab, result = api.nvim_get_current_tabpage(), api.nvim_get_current_win()
	vim.cmd.edit(vim.fn.fnameescape(repo.root .. '/' .. path))
	local buf = api.nvim_get_current_buf()
	vim.cmd.diffthis()
	local function side(i, place)
		local s = sides[i]
		view.source(repo, s.name, s.data, place)
		vim.wo.winbar = s.name .. (s.absent and ' [deleted]' or ' [read-only]')
		vim.cmd.diffthis()
	end
	side(2, 'split')
	side(3, 'vsplit')
	api.nvim_set_current_win(result)
	vim.wo.winbar = 'Result   :write save   :BetterGitResolve actions'
	local function back()
		if api.nvim_tabpage_is_valid(tab) then
			api.nvim_set_current_tabpage(tab)
			vim.cmd.tabclose()
		end
		if api.nvim_win_is_valid(origin) then
			api.nvim_set_current_win(origin)
		end
	end
	api.nvim_buf_create_user_command(buf, 'BetterGitResolve', function()
		jobs.start(function()
			local choices = {
				'Show merge base',
				'Take stage 2: ' .. labels[2],
				'Take stage 3: ' .. labels[3],
				'Stage result',
				'Resolve as deleted',
				'Return to status',
			}
			local choice = jobs.choose(jobs.display(path), choices)
			if not choice then
				return
			end
			if choice == choices[1] then
				side(1, 'split')
			elseif choice == choices[6] then
				back()
			elseif choice == choices[4] then
				if vim.bo[buf].modified then
					api.nvim_buf_call(buf, function()
						vim.cmd.write()
					end)
				end
				jobs.git(repo, { 'add', '-A', '--', path }, { write = true })
				back()
			else
				local stage = choice == choices[2] and 2 or 3
				local remove = choice == choices[5] or sides[stage].absent
				local label = remove and 'Resolve as deleted' or 'Replace worktree with ' .. labels[stage]
				if jobs.choose(label .. ': ' .. jobs.display(path), { 'Cancel', label }) ~= label then
					return
				end
				if not require('better_git.status').saved(repo, { path }) then
					return
				end
				local args = remove and { 'rm', '--', path }
					or { 'checkout', stage == 2 and '--ours' or '--theirs', '--', path }
				jobs.git(repo, args, { write = true })
				if remove then
					back()
				else
					api.nvim_buf_call(buf, function()
						vim.cmd.edit { bang = true }
					end)
				end
			end
		end)
	end, { force = true })
	local tabnr = api.nvim_tabpage_get_number(tab)
	api.nvim_create_autocmd('TabClosed', {
		pattern = tostring(tabnr),
		once = true,
		callback = function()
			if api.nvim_buf_is_valid(buf) then
				pcall(api.nvim_buf_del_user_command, buf, 'BetterGitResolve')
			end
		end,
	})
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
	view.source(repo, 'Old', a, 'split')
	vim.wo.winbar = jobs.display(left):gsub('%%', '%%%%')
	vim.cmd.diffthis()
	view.source(repo, 'New', b, 'vsplit')
	vim.wo.winbar = jobs.display(right):gsub('%%', '%%%%')
	vim.cmd.diffthis()
end

return M
