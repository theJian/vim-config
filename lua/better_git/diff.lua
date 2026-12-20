local api = vim.api
local jobs = require 'better_git.jobs'
local view = require 'better_git.view'
local word_diff = require 'better_git.word_diff'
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

local function diffstat_spans(dline)
	local bar = dline:find(' | ', 1, true)
	if bar then
		local gs, ge = dline:find('[+-]+$', bar + 3)
		if not gs then
			return nil
		end
		local spans, pos = {}, gs
		while pos <= ge do
			local ch = dline:sub(pos, pos)
			local run_end = pos
			while run_end < ge and dline:sub(run_end + 1, run_end + 1) == ch do
				run_end = run_end + 1
			end
			table.insert(spans, { pos - 1, run_end, ch == '+' and 'BetterGitFileAdded' or 'BetterGitFileDeleted' })
			pos = run_end + 1
		end
		return spans
	end
	if dline:match '^ %d+ files? changed' then
		local spans = {}
		local s1, e1 = dline:find '%d+ insertions?%(%+%)'
		if s1 then
			table.insert(spans, { s1 - 1, e1, 'BetterGitFileAdded' })
		end
		local s2, e2 = dline:find '%d+ deletions?%(%-%)'
		if s2 then
			table.insert(spans, { s2 - 1, e2, 'BetterGitFileDeleted' })
		end
		return #spans > 0 and spans or nil
	end
	return nil
end

local function is_patch_meta(line)
	return vim.startswith(line, 'index ')
		or vim.startswith(line, '--- ')
		or vim.startswith(line, '+++ ')
		or vim.startswith(line, 'old mode ')
		or vim.startswith(line, 'new mode ')
		or vim.startswith(line, 'new file mode ')
		or vim.startswith(line, 'deleted file mode ')
		or vim.startswith(line, 'rename from ')
		or vim.startswith(line, 'rename to ')
		or vim.startswith(line, 'copy from ')
		or vim.startswith(line, 'copy to ')
		or vim.startswith(line, 'similarity index ')
		or vim.startswith(line, 'dissimilarity index ')
		or vim.startswith(line, 'Binary files ')
		or line == 'GIT binary patch'
end

function M.open(repo, args)
	local v = view.open(repo, 'Diff')
	local options = vim.deepcopy(defaults[repo.root] or require('better_git.config').options(repo.root, 'Diff view'))
	local context = options.context or 3
	local reverse = false
	local mode = options.word and 'word' or (options.refine == false and 'plain' or 'inline')
	local paths, use_filter = {}, false
	local base, seen = {}, {}
	local stat_requested, patch_requested = false, false
	local i, slice = 1, vim.list_slice(args, 2)
	while i <= #slice do
		local arg = slice[i]
		if use_filter then
			table.insert(paths, arg)
		elseif arg == '--' then
			use_filter = true
		elseif arg == '--stat' then
			stat_requested = true
		elseif arg == '--patch' or arg == '-p' then
			patch_requested = true
		elseif vim.startswith(arg, '--unified=') then
			local size = arg:match '^%-%-unified=(%d+)$'
			assert(size, 'Enter a nonnegative number of context lines')
			context = tonumber(size)
		elseif arg:match '^%-U(%d+)$' then
			context = tonumber(arg:match '^%-U(%d+)$')
		elseif arg == '-U' and slice[i + 1] then
			local size = slice[i + 1]:match '^(%d+)$'
			assert(size, 'Enter a nonnegative number of context lines')
			context = tonumber(size)
			i = i + 1
		elseif arg == '--word-diff' or arg == '--word-diff=plain' then
			mode = 'word'
		else
			local canonical = arg == '-w' and '--ignore-all-space'
				or arg == '-b' and '--ignore-space-change'
				or arg == '-M' and '--find-renames'
				or arg == '-C' and '--find-copies'
				or arg
			if not seen[canonical] then
				seen[canonical] = true
				table.insert(base, arg)
			end
		end
		i = i + 1
	end
	local stat_only = stat_requested and not patch_requested
	local patch_start, generation = nil, 0
	local function refresh()
		generation = generation + 1
		local request = generation
		local argv = { 'diff', '--no-color', '--no-ext-diff', '--stat' }
		if not stat_only then
			table.insert(argv, '--patch')
		end
		vim.list_extend(argv, base)
		if not stat_only then
			table.insert(argv, '--unified=' .. context)
		end
		if reverse then
			table.insert(argv, '-R')
		end
		if not stat_only and mode == 'word' then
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
		local rows = { { text = jobs.display(table.concat(argv, ' ')), hl = 'BetterGitSectionHeading' } }
		patch_start = nil
		local in_hunk = false
		local hunk_lines = {}
		local function flush_hunk()
			if #hunk_lines == 0 then
				return
			end
			local refine_spans = word_diff.refine_hunk(hunk_lines, 0, mode == 'inline')
			for idx, dline in ipairs(hunk_lines) do
				local mark = dline:sub(1, 1)
				table.insert(rows, {
					text = dline,
					hl = mark == '+' and 'BetterGitDiffAdd'
						or mark == '-' and 'BetterGitDiffDelete'
						or mark == '\\' and 'Comment'
						or 'BetterGitDiffContext',
					spans = refine_spans[idx],
				})
			end
			hunk_lines = {}
		end
		for _, line in ipairs(jobs.lines(output)) do
			local dline = jobs.display(line)
			if not patch_start and vim.startswith(line, 'diff --git ') then
				patch_start = #rows + 1
			end
			if not patch_start then
				table.insert(rows, { text = dline, spans = diffstat_spans(dline) })
			elseif vim.startswith(line, 'diff --git ') then
				flush_hunk()
				in_hunk = false
				table.insert(rows, { text = dline, hl = 'BetterGitSectionHeading' })
			elseif line:match '^@@' then
				flush_hunk()
				in_hunk = true
				table.insert(rows, { text = dline, hl = 'BetterGitHunkHeader' })
			elseif not in_hunk or is_patch_meta(line) then
				flush_hunk()
				in_hunk = false
				table.insert(rows, { text = dline, hl = is_patch_meta(line) and 'Comment' or nil })
			elseif mode == 'word' then
				table.insert(rows, { text = dline, spans = word_diff.parse_word_diff_line(dline) })
			else
				table.insert(hunk_lines, dline)
			end
		end
		flush_hunk()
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
			if mode == 'inline' then
				mode = 'word'
			elseif mode == 'word' then
				mode = 'plain'
			else
				mode = 'inline'
			end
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
			defaults[repo.root] = { context = context, word = mode == 'word', refine = mode ~= 'plain' }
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
