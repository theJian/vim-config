local api = vim.api
local jobs = require 'better_git.jobs'
local view = require 'better_git.view'
local M = {}
M.names = {
	'diff-refresh',
	'diff-more-context',
	'diff-less-context',
	'diff-default-context',
	'diff-flip-revs',
	'diff-switch-range-type',
	'diff-toggle-file-filter',
	'diff-toggle-refine-hunk',
	'diff-toggle-fontify-hunk',
	'jump-to-diffstat-or-diff',
	'diff-save-default-arguments',
	'diff-set-default-arguments',
}
local defaults = {}

function M.open(repo, args)
	local v = view.open(repo, 'Diff')
	local options = vim.deepcopy(defaults[repo.root] or require('better_git.config').options(repo.root, 'Diff view'))
	local context = options.context or 3
	local reverse, word = false, options.word
	local paths, use_filter = {}, false
	local base = {}
	for _, arg in ipairs(vim.list_slice(args, 2)) do
		if use_filter then
			table.insert(paths, arg)
		elseif arg == '--' then
			use_filter = true
		elseif vim.startswith(arg, '--unified=') then
			local size = arg:match '^%-%-unified=(%d+)$'
			assert(size, 'Enter a nonnegative number of context lines')
			context = tonumber(size)
		elseif arg == '--word-diff' or arg == '--word-diff=plain' then
			word = true
		else
			table.insert(base, arg)
		end
	end
	local patch_start, generation = nil, 0
	local function refresh()
		generation = generation + 1
		local request = generation
		local argv = { 'diff', '--no-color', '--no-ext-diff', '--stat', '--patch' }
		vim.list_extend(argv, base)
		table.insert(argv, '--unified=' .. context)
		if reverse then
			table.insert(argv, '-R')
		end
		if word then
			table.insert(argv, '--word-diff=plain')
		end
		if use_filter and #paths > 0 then
			table.insert(argv, '--')
			vim.list_extend(argv, paths)
		end
		local output = jobs.git(repo, argv).stdout
		if request ~= generation or not api.nvim_buf_is_valid(v.buf) then
			return
		end
		local rows = { { text = jobs.display(table.concat(argv, ' ')), hl = 'Title' } }
		patch_start = nil
		for _, line in ipairs(jobs.lines(output)) do
			if not patch_start and vim.startswith(line, 'diff --git ') then
				patch_start = #rows + 1
			end
			table.insert(rows, {
				text = jobs.display(line),
				hl = line:match '^%+' and 'DiffAdd'
					or line:match '^%-' and 'DiffDelete'
					or line:match '^@@' and 'Title',
			})
		end
		view.render(v, rows)
	end
	v.diff = function(name)
		if name == 'diff-more-context' then
			context = context + 3
		elseif name == 'diff-less-context' then
			context = math.max(0, context - 3)
		elseif name == 'diff-default-context' then
			context = 3
		elseif name == 'diff-flip-revs' then
			reverse = not reverse
		elseif name == 'diff-switch-range-type' then
			local found = false
			for i, arg in ipairs(base) do
				local a, b = arg:match '^(.-)%.%.%.(.-)$'
				if a then
					base[i] = a .. '..' .. b
					found = true
					break
				end
				a, b = arg:match '^(.-)%.%.(.-)$'
				if a then
					base[i] = a .. '...' .. b
					found = true
					break
				end
			end
			assert(found, 'Open a revision range diff')
		elseif name == 'diff-toggle-refine-hunk' then
			word = not word
		elseif name == 'diff-toggle-fontify-hunk' then
			vim.bo[v.buf].syntax = vim.bo[v.buf].syntax == 'diff' and '' or 'diff'
			return
		elseif name == 'diff-toggle-file-filter' then
			if #paths == 0 then
				local file = jobs.input 'Filter by repository path: '
				if not file or file == '' then
					return
				end
				paths = { file }
			end
			use_filter = not use_filter
		elseif name == 'jump-to-diffstat-or-diff' then
			if patch_start then
				api.nvim_win_set_cursor(0, { api.nvim_win_get_cursor(0)[1] >= patch_start and 2 or patch_start, 0 })
			end
			return
		elseif name == 'diff-save-default-arguments' or name == 'diff-set-default-arguments' then
			defaults[repo.root] = { context = context, word = word }
			if name == 'diff-save-default-arguments' then
				require('better_git.config').persist(repo.root, 'Diff view', defaults[repo.root])
			end
			return
		end
		refresh()
	end
	for key, name in pairs {
		gr = 'diff-refresh',
		['+'] = 'diff-more-context',
		['-'] = 'diff-less-context',
		['0'] = 'diff-default-context',
		w = 'diff-toggle-refine-hunk',
		f = 'diff-toggle-file-filter',
	} do
		view.bind(v, key, function()
			v.diff(name)
		end)
	end
	refresh()
	return v
end
return M
