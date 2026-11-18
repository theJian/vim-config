local api = vim.api
local catalog = require 'better_git.catalog'
local inspect = require 'better_git.inspect'
local jobs = require 'better_git.jobs'
local status = require 'better_git.status'
local views = require 'better_git.view'
local M = { actions = {}, families = {} }
local options = {}

local function actions(family)
	return vim.list_slice(family, 3)
end
for _, f in ipairs(catalog) do
	M.families[f[2]] = f
	for _, a in ipairs(actions(f)) do
		assert(not M.actions[a[2]], a[2])
		M.actions[a[2]] = { family = f, action = a }
	end
end

local function ref(repo, label, kind)
	local args = { 'for-each-ref', '--format=%(refname)' }
	if kind == 'branch' then
		table.insert(args, 'refs/heads')
	elseif kind == 'tag' then
		table.insert(args, 'refs/tags')
	end
	local items = jobs.lines(jobs.git(repo, args).stdout)
	table.insert(items, 1, 'Enter ' .. label .. '...')
	if not kind then
		table.insert(items, 2, 'HEAD')
	end
	local value = jobs.choose('Choose ' .. label, items)
	if value == items[1] then
		return jobs.input(label .. ': ')
	end
	if value and kind == 'branch' then
		return value:gsub('^refs/heads/', '')
	end
	if value and kind == 'tag' then
		return value:gsub('^refs/tags/', '')
	end
	return value
end

local function worktree(repo)
	local items = {}
	for _, field in
		ipairs(vim.split(jobs.git(repo, { 'worktree', 'list', '--porcelain', '-z' }).stdout, '\0', { plain = true }))
	do
		if field:sub(1, 9) == 'worktree ' then
			table.insert(items, field:sub(10))
		end
	end
	return jobs.choose('Worktree', items, jobs.display)
end

local function operand(v, key, values)
	local r = v.repo
	if key == 'revision' or key == 'base' or key == 'good' or key == 'bad' then
		return ref(r, key)
	elseif key == 'tag' or key == 'branch' then
		return ref(r, key, key)
	elseif key == 'stash' then
		local items = jobs.lines(jobs.git(r, { 'stash', 'list', '--format=%gd %s' }).stdout)
		local item = jobs.choose('Stash', items)
		return item and item:match '^%S+'
	elseif key == 'remote' then
		return jobs.choose('Remote', jobs.lines(jobs.git(r, { 'remote' }).stdout))
	elseif key == 'worktree' then
		return worktree(r)
	elseif key == 'pushkey' then
		return 'branch.' .. r.branch .. '.pushRemote'
	elseif key == 'path' then
		local row = v.buf == api.nvim_get_current_buf() and views.row(v)
		if v.path then
			return v.path
		end
		if row and row.entry and row.entry.code ~= '*' then
			return row.entry.path
		end
		local raw = jobs.git(r, { 'ls-files', '-co', '--exclude-standard', '-z' }).stdout
		return jobs.choose('Path', vim.split(raw, '\0', { plain = true, trimempty = true }), jobs.display)
	elseif key == 'remoteBranch' or key == 'pushspec' then
		local remote = values.remote
		local prefix = 'refs/remotes/' .. remote .. '/'
		local items = { 'Enter destination...', r.branch }
		for _, name in ipairs(jobs.lines(jobs.git(r, { 'for-each-ref', '--format=%(refname)', prefix }).stdout)) do
			local branch = name:sub(#prefix + 1)
			if branch ~= 'HEAD' and branch ~= r.branch then
				table.insert(items, branch)
			end
		end
		local dest = jobs.choose('Destination on ' .. remote .. ' (source ' .. r.branch .. ')', items)
		if dest == items[1] then
			dest = jobs.input 'Remote branch: '
		end
		if dest and key == 'pushspec' then
			return 'HEAD:refs/heads/' .. dest
		end
		return dest
	end
	return jobs.input(key .. ': ', key == 'range' and 'HEAD' or nil)
end

local function check_arg(value)
	assert(value ~= '' and value:sub(1, 1) ~= '-' and not value:find('\0', 1, true), 'Invalid Git operand')
	return value
end

local function approve(repo, args)
	return jobs.choose(jobs.display(repo.root) .. '  ' .. jobs.redact(table.concat(args, ' ')), { 'Cancel', 'Run' })
		== 'Run'
end

local function special(v, name)
	local repo = v.repo
	if name == 'process-log' then
		return inspect.process(repo)
	elseif name == 'show-refs' then
		return inspect.refs(repo)
	elseif name == 'worktree-open' or name == 'submodule-open' then
		local dir
		if name == 'worktree-open' then
			dir = worktree(repo)
		else
			local path = jobs.input 'Submodule path: '
			if path then
				dir = vim.fs.joinpath(repo.root, path)
			end
		end
		if dir then
			require('better_git').open(dir)
		end
	elseif name == 'list-repositories' then
		return require('better_git').repositories()
	elseif name == 'git-terminal' then
		vim.cmd.botright 'new'
		vim.fn.jobstart({ vim.o.shell }, { cwd = repo.root, term = true })
		vim.cmd.startinsert()
	elseif name == 'git-command' then
		local input = jobs.input('Git arguments (JSON array): ', '["status"]')
		if not input then
			return
		end
		local args = vim.json.decode(input)
		assert(vim.islist(args) and #args > 0, 'Expected an argument list')
		for _, a in ipairs(args) do
			assert(type(a) == 'string', 'Expected string arguments')
		end
		if approve(repo, args) and status.saved(repo) then
			local r = jobs.git(repo, args, { write = true, editor = true })
			views.text(repo, 'Output', r.stdout .. r.stderr)
		end
	elseif name == 'wip-snapshot' then
		local oid = vim.trim(jobs.git(repo, { 'stash', 'create', 'Better Git WIP' }).stdout)
		if oid == '' then
			return vim.notify 'No tracked edits to snapshot'
		end
		jobs.git(
			repo,
			{ 'update-ref', '--create-reflog', '-m', 'Better Git snapshot', 'refs/wip/better-git', oid },
			{ write = true }
		)
	elseif name == 'push-with-lease' then
		local remote = operand(v, 'remote', {})
		if not remote then
			return
		end
		local dest = operand(v, 'remoteBranch', { remote = remote })
		if not dest then
			return
		end
		check_arg(dest)
		local tracking = 'refs/remotes/' .. remote .. '/' .. dest
		local oid = vim.trim(jobs.git(repo, { 'rev-parse', '--verify', tracking }).stdout)
		local full = 'refs/heads/' .. dest
		local args = { 'push', '--force-with-lease=' .. full .. ':' .. oid, remote, 'HEAD:' .. full }
		if approve(repo, args) then
			jobs.git(repo, args, { write = true })
		end
	else
		local path = operand(v, 'path', {})
		if not path then
			return
		end
		if name == 'diff-side-by-side' then
			return inspect.compare(repo, path, 'INDEX', 'WORKTREE')
		end
		if name == 'file-visit-revision' then
			local rev = ref(repo, 'revision')
			if rev then
				views.text(repo, 'Blob', jobs.git(repo, { 'show', check_arg(rev) .. ':' .. path }).stdout)
			end
		else
			local raw = jobs.git(repo, { 'blame', '-l', '--', path }).stdout
			local blame = views.text(repo, 'Blame', raw)
			views.bind(blame, '<CR>', function()
				local oid = api.nvim_get_current_line():match '^%^?(%x+)'
				if oid then
					views.text(repo, 'Revision', jobs.git(repo, { 'show', oid }).stdout)
				end
			end)
		end
	end
end

function M.run(v, name)
	local entry = assert(M.actions[name], 'Unknown Better Git action: ' .. name)
	local a, f = entry.action, entry.family
	local mode = a[3]
	if mode == 'special' then
		return special(v, name)
	end
	local args, values = {}, {}
	for token in a[4]:gmatch '%S+' do
		if token:sub(1, 1) == '$' then
			local key = token:sub(2)
			local value = operand(v, key, values)
			if not value then
				return
			end
			values[key] = value
			-- A path following -- is always literal (including an initial dash).
			token = args[#args] == '--' and value or check_arg(value)
		end
		table.insert(args, token)
	end
	local selected = options[v.repo.root .. f[2]] or {}
	local pos = args[1] == 'stash' and 3 or 2
	if
		not (args[1] == 'stash' and args[2] ~= 'push')
		and not vim.tbl_contains({ '--abort', '--continue', '--skip', '--edit-todo' }, args[2] or '')
	then
		for _, opt in ipairs(f.options or {}) do
			if selected[opt[2]] then
				table.insert(args, pos, opt[2])
			end
		end
	end
	if mode == 'log' then
		return inspect.log(v.repo, args)
	end
	if mode == 'read' then
		return views.text(v.repo, name, jobs.git(v.repo, args).stdout)
	end
	if not status.saved(v.repo) then
		return
	end
	if (mode == 'confirm' or mode == 'rewrite' or mode == 'publish') and not approve(v.repo, args) then
		return
	end
	local res = jobs.git(v.repo, args, { write = true, editor = mode == 'editor' or mode == 'rewrite' })
	if res.stdout ~= '' then
		vim.notify(jobs.redact(vim.trim(res.stdout)):sub(1, 1000), vim.log.levels.INFO)
	end
end

function M.menu(v, family)
	local origin = api.nvim_get_current_win()
	vim.cmd 'botright 12new'
	local win = api.nvim_get_current_win()
	local buf = api.nvim_get_current_buf()
	vim.bo[buf].buftype, vim.bo[buf].bufhidden, vim.bo[buf].swapfile = 'nofile', 'wipe', false
	vim.bo[buf].filetype = 'bettergitmenu'
	local rows, handlers = {}, {}
	local function close()
		if api.nvim_win_is_valid(win) then
			api.nvim_win_close(win, true)
		end
		if api.nvim_win_is_valid(origin) then
			api.nvim_set_current_win(origin)
		end
	end
	local function add(key, label, fn)
		rows[#rows + 1] = string.format(' %-4s %s', key, label)
		handlers[#rows] = fn
		if key ~= '' then
			vim.keymap.set('n', key, function()
				jobs.start(fn)
			end, { buffer = buf, nowait = true })
		end
	end
	local function draw()
		rows, handlers = { (' %s   %s'):format(family and family[2] or 'Actions', jobs.display(v.repo.root)), '' }, {}
		if family then
			local scope = v.repo.root .. family[2]
			options[scope] = options[scope] or {}
			for _, opt in ipairs(family.options or {}) do
				add(opt[1], (options[scope][opt[2]] and '[x] ' or '[ ] ') .. opt[2], function()
					options[scope][opt[2]] = not options[scope][opt[2]]
					draw()
				end)
			end
			for _, a in ipairs(actions(family)) do
				add(a[1], a[2], function()
					close()
					M.run(v, a[2])
				end)
			end
		else
			for _, f in ipairs(catalog) do
				add(f[1], f[2], function()
					close()
					M.menu(v, f)
				end)
			end
		end
		vim.bo[buf].modifiable = true
		api.nvim_buf_set_lines(buf, 0, -1, false, rows)
		vim.bo[buf].modifiable = false
	end
	draw()
	api.nvim_win_set_cursor(win, { 3, 0 })
	vim.keymap.set('n', '<CR>', function()
		local fn = handlers[api.nvim_win_get_cursor(win)[1]]
		if fn then
			jobs.start(fn)
		end
	end, { buffer = buf })
	vim.keymap.set('n', '<Esc>', close, { buffer = buf })
	vim.keymap.set('n', 'q', close, { buffer = buf })
end

function M.bind(v)
	for _, f in ipairs(catalog) do
		if f[1] ~= '' then
			views.bind(v, f[1], function()
				M.menu(v, f)
			end)
		end
	end
	views.bind(v, '?', function()
		M.menu(v)
	end)
	views.bind(v, '$', function()
		inspect.process(v.repo)
	end)
end
return M
