local api = vim.api
local M = {}
local known = {}

local function dir_here()
	local v = require('better_git.view').buffers[api.nvim_get_current_buf()]
	if v then
		return v.repo.root
	end
	local name = api.nvim_buf_get_name(0)
	if vim.bo.buftype == '' and name ~= '' then
		return vim.fs.dirname(name)
	end
	return vim.fn.getcwd()
end

local function create_repo(clone, variant)
	local jobs = require 'better_git.jobs'
	local cwd = vim.fn.getcwd()
	local source = clone and jobs.input 'Clone URL or path: '
	if clone and (not source or source == '') then
		return
	end
	local dir = jobs.input('Destination directory: ', clone and '' or cwd)
	if not dir or dir == '' then
		return
	end
	dir = vim.fn.fnamemodify(dir, ':p')
	local args = { clone and 'clone' or 'init' }
	if clone then
		local flags = {}
		if variant == 'bare' or variant == 'mirror' or variant == 'sparse' then
			flags = { '--' .. variant }
		elseif variant == 'shallow' then
			flags = { '--depth=1' }
		elseif variant == 'shallow-since' or variant == 'shallow-exclude' then
			local value = jobs.input(variant .. ': ')
			if not value then
				return
			end
			flags = { '--' .. variant .. '=' .. value }
		end
		while not variant do
			local choices = { 'Clone now', 'Bare repository', 'Recurse into submodules', 'Set depth', 'Set branch' }
			local opt = jobs.choose('Clone options ' .. table.concat(flags, ' '), choices)
			if not opt then
				return
			end
			if opt == choices[1] then
				break
			end
			if opt == choices[4] or opt == choices[5] then
				local value = jobs.input(opt .. ': ')
				if not value then
					return
				end
				if opt == choices[4] then
					assert(value:match '^[1-9]%d*$', 'Enter a positive depth')
				end
				local prefix = opt == choices[4] and '--depth=' or '--branch='
				local idx
				for i, flag in ipairs(flags) do
					if vim.startswith(flag, prefix) then
						idx = i
						break
					end
				end
				if value == '' then
					if idx then
						table.remove(flags, idx)
					end
				elseif idx then
					flags[idx] = prefix .. value
				else
					table.insert(flags, prefix .. value)
				end
			else
				local flag = opt == choices[2] and '--bare' or '--recurse-submodules'
				local at = vim.fn.index(flags, flag)
				if at >= 0 then
					table.remove(flags, at + 1)
				else
					table.insert(flags, flag)
				end
			end
		end
		vim.list_extend(args, flags)
		vim.list_extend(args, { '--', source, dir })
	else
		vim.list_extend(args, { '--', dir })
	end
	jobs.git({ root = cwd, common = dir }, args, { write = true })
	return M.open(dir)
end

function M.repositories()
	return require('better_git.repositories').open(known)
end

local creation_actions = {
	init = true,
	clone = true,
	['clone-regular'] = true,
	['clone-bare'] = true,
	['clone-mirror'] = true,
	['clone-shallow'] = true,
	['clone-sparse'] = true,
	['clone-shallow-since'] = true,
	['clone-shallow-exclude'] = true,
}
M.creation_actions = creation_actions

function M.create(name)
	assert(creation_actions[name], 'Unknown repository creation action')
	return create_repo(name ~= 'init', name:match '^clone%-(.+)$')
end

function M.open(dir, placement)
	local status = require 'better_git.status'
	local jobs = require 'better_git.jobs'
	local origin = api.nvim_get_current_win()
	local repo, err = status.discover(vim.fn.fnamemodify(dir, ':p'))
	if not api.nvim_win_is_valid(origin) or api.nvim_get_current_win() ~= origin then
		return
	end
	if not repo then
		if not err:lower():match 'could not find repository' and not err:lower():match 'repository not found' then
			error(err, 0)
		end
		local choice = jobs.choose(jobs.display(dir) .. ': No repository', { 'Cancel', 'Browse', 'Init', 'Clone' })
		if choice == 'Browse' then
			M.repositories()
		elseif choice == 'Init' or choice == 'Clone' then
			create_repo(choice == 'Clone')
		end
		return
	end
	known[repo.root] = true
	local v = require('better_git.view').buffers[api.nvim_get_current_buf()]
	if not placement and v and v.title == 'Status' and v.repo.root == repo.root then
		status.refresh(v, repo)
		return v
	end
	local place = placement or require('better_git.config').placement
	return status.open(repo, place ~= 'current' and place or nil)
end

local function execute(opts)
	assert(vim.fn.has 'nvim-0.12' == 1, 'Better Git requires Neovim 0.12')
	local jobs = require 'better_git.jobs'
	local commands = require 'better_git.commands'
	local action = opts.fargs[1] or 'status'
	if action == 'browse' then
		table.remove(opts.fargs, 1)
		return require('better_git.browse').open(opts)
	end
	assert(opts.range == 0 and not opts.bang, 'Only BetterGit browse accepts a range or !')
	local placement = opts.smods.tab >= 0 and 'tab'
		or (opts.smods.vertical and 'vsplit' or (opts.smods.horizontal and 'split'))
	jobs.start(function()
		if action == 'repositories' then
			return M.repositories()
		end
		local named = action == 'do' and opts.fargs[2] or action
		if named == 'pop-revision-stack' then
			return require('better_git.view').pop_revision()
		end
		if creation_actions[named] then
			return M.create(named)
		end
		if named == 'list-repositories' then
			return M.repositories()
		end
		local start = dir_here()
		if action == 'status' then
			return M.open(opts.fargs[2] or start, placement or nil)
		end
		local cur_buf = api.nvim_get_current_buf()
		local view = require('better_git.view').buffers[cur_buf]
			or (package.loaded['better_git.blame'] and require('better_git.blame').for_buf(cur_buf))
		if not view then
			local buf, win = api.nvim_get_current_buf(), api.nvim_get_current_win()
			local repo, err = require('better_git.status').discover(start)
			if api.nvim_get_current_win() ~= win or api.nvim_get_current_buf() ~= buf then
				return
			end
			assert(repo, err)
			view = { repo = repo, line = api.nvim_win_get_cursor(0)[1] }
			local canonical = require('better_git.status').canonical
			local name = api.nvim_buf_get_name(0)
			local real = canonical(name)
			local real_root = canonical(repo.root)
			if vim.startswith(name, repo.root .. '/') then
				view.path = name:sub(#repo.root + 2)
			elseif vim.startswith(real, real_root .. '/') then
				view.path = real:sub(#real_root + 2)
			end
		end
		if action == 'file' then
			return commands.menu(view, commands.families.File)
		end
		if action == 'dispatch' then
			return commands.menu(view)
		end
		if action == 'do' then
			return commands.run(view, assert(opts.fargs[2], 'Choose an action'))
		end
		error('Unknown Better Git command: ' .. action, 0)
	end)
end

function M.setup(opts)
	opts = opts or {}
	if next(opts) then
		require('better_git.config').configure(opts)
	end
	require('better_git.highlights').setup()
	require('better_git.objects').setup()
	api.nvim_create_user_command('BetterGit', execute, {
		nargs = '*',
		range = true,
		bang = true,
		complete = function(lead, line)
			if line:match 'BetterGit!?%s+browse%s+' then
				return require('better_git.browse').complete(lead)
			end
			if line:match 'BetterGit%s+status%s+' then
				return vim.fn.getcompletion(lead, 'dir')
			end
			local names = line:match 'BetterGit%s+do%s+' and require('better_git.commands').names()
				or { 'status', 'dispatch', 'file', 'do', 'repositories', 'init', 'clone', 'browse' }
			return vim.tbl_filter(function(name)
				return vim.startswith(name, lead)
			end, names)
		end,
	})
	for _, key in ipairs { 'status', 'file', 'dispatch' } do
		vim.keymap.set(
			'n',
			'<Plug>(better-git-' .. key .. ')',
			'<Cmd>BetterGit ' .. key .. '<CR>',
			{ silent = true, desc = 'BetterGit ' .. key }
		)
	end
	vim.keymap.set(
		'n',
		'<Plug>(better-git-blame)',
		'<Cmd>BetterGit do blame<CR>',
		{ silent = true, desc = 'Git blame' }
	)
	vim.keymap.set('n', '<Plug>(better-git-diff)', function()
		local buf = api.nvim_get_current_buf()
		local v = require('better_git.view').buffers[buf]
		if v then
			require('better_git.jobs').start(function()
				require('better_git.commands').run(v, 'diff-dwim')
			end)
		else
			vim.cmd 'BetterGit do ediff-show-unstaged'
		end
	end, { silent = true, desc = 'Git diff' })
	vim.keymap.set(
		'n',
		'<Plug>(better-git-browse)',
		'<Cmd>BetterGit browse<CR>',
		{ silent = true, desc = 'Browse on remote' }
	)
	vim.keymap.set(
		'x',
		'<Plug>(better-git-browse)',
		':BetterGit browse<CR>',
		{ silent = true, desc = 'Browse selection on remote' }
	)
	local group = api.nvim_create_augroup('BetterGit', { clear = true })
	local function refresh(ev)
		local views = package.loaded['better_git.view']
		if not views then
			return
		end
		for _, v in pairs(views.buffers) do
			if
				v.status
				and not v.pending
				and #vim.fn.win_findbuf(v.buf) > 0
				and (ev.event ~= 'User' or not ev.data or ev.data.common == v.repo.common)
			then
				v.pending = true
				vim.defer_fn(function()
					v.pending = nil
					if api.nvim_buf_is_valid(v.buf) and #vim.fn.win_findbuf(v.buf) > 0 then
						require('better_git.jobs').start(function()
							require('better_git.status').refresh(v)
						end)
					end
				end, 50)
			end
		end
	end
	api.nvim_create_autocmd({ 'FocusGained', 'BufWritePost' }, { group = group, callback = refresh })
	api.nvim_create_autocmd('BufEnter', { group = group, pattern = 'better-git://*/Status', callback = refresh })
	api.nvim_create_autocmd('User', { group = group, pattern = 'BetterGitChanged', callback = refresh })
end

return M
