local api = vim.api
local jobs = require 'better_git.jobs'
local patch = require 'better_git.patch'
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

local function parse_stat_path(line)
	local bar = line:find(' | ', 1, true)
	if not bar then
		return nil
	end
	local spec = vim.trim(line:sub(1, bar - 1))
	local pre, mid, post = spec:match '^(.-)%{(.-)%}(.*)$'
	if pre and mid then
		local _, new_mid = mid:match '^(.-) => (.*)$'
		if new_mid then
			return ((pre .. new_mid .. post):gsub('//+', '/'):gsub('^/', ''))
		end
	end
	local _, new_name = spec:match '^(.-) => (.*)$'
	return new_name or spec
end

local function unquote_diff_path(raw)
	if raw:sub(1, 1) == '"' then
		return jobs.unquote(raw)
	end
	return (raw:gsub('\t$', ''))
end

local function strip_prefix(path, prefix)
	if vim.startswith(path, prefix) then
		return path:sub(#prefix + 1)
	end
	return path
end

local function split_diff_tokens(rest)
	local tokens, i, n = {}, 1, #rest
	while i <= n and #tokens < 2 do
		if rest:sub(i, i) == '"' then
			local j = i + 1
			while j <= n do
				local c = rest:sub(j, j)
				if c == '\\' then
					j = j + 2
				elseif c == '"' then
					break
				else
					j = j + 1
				end
			end
			table.insert(tokens, rest:sub(i, j))
			i = j + 2
		else
			local sp = rest:find(' ', i, true)
			if sp then
				table.insert(tokens, rest:sub(i, sp - 1))
				i = sp + 1
			else
				table.insert(tokens, rest:sub(i))
				i = n + 1
			end
		end
	end
	return tokens
end

local function parse_diff_header_paths(line)
	local rest = line:sub(12)
	if rest:sub(1, 1) ~= '"' and vim.startswith(rest, 'a/') and (#rest - 5) % 2 == 0 then
		local len = (#rest - 5) / 2
		local cand = rest:sub(3, 2 + len)
		if rest == ('a/' .. cand .. ' b/' .. cand) then
			return cand, cand
		end
	end
	local tokens = split_diff_tokens(rest)
	if #tokens == 2 then
		return strip_prefix(unquote_diff_path(tokens[1]), 'a/'), strip_prefix(unquote_diff_path(tokens[2]), 'b/')
	end
	local a_p, b_p = rest:match '^a/(.-) b/(.+)$'
	if a_p then
		return a_p, b_p
	end
	return rest, rest
end

local function file_key(file)
	if file.old ~= file.path then
		return file.old .. '\0' .. file.path
	end
	return file.path
end

local function parse_diff_output(output)
	local stat_lines, files = {}, {}
	local in_patch, cur_file, cur_hunk = false, nil, nil
	local function finish_file()
		if cur_file then
			cur_file.raw = table.concat(cur_file.raw_lines, '\n') .. '\n'
			cur_file.raw_lines = nil
		end
	end
	for _, line in ipairs(jobs.lines(output)) do
		if not in_patch and vim.startswith(line, 'diff --git ') then
			in_patch = true
		end
		if not in_patch then
			local dline = jobs.display(line)
			table.insert(stat_lines, {
				text = dline,
				file_path = parse_stat_path(line),
				spans = diffstat_spans(dline),
			})
		elseif vim.startswith(line, 'diff --git ') then
			finish_file()
			local old_p, new_p = parse_diff_header_paths(line)
			cur_file = {
				diff_line = line,
				old = old_p,
				path = new_p,
				code = 'M',
				meta = {},
				hunks = {},
				binary = false,
				raw_lines = { line },
			}
			cur_hunk = nil
			table.insert(files, cur_file)
		elseif cur_file then
			table.insert(cur_file.raw_lines, line)
			if line:match '^@@' then
				local old_s, new_s = line:match '^@@ %-(%d+),?%d* %+(%d+),?%d* @@'
				cur_hunk = { title = line, old = tonumber(old_s) or 1, new = tonumber(new_s) or 1, lines = {} }
				table.insert(cur_file.hunks, cur_hunk)
			elseif not cur_hunk then
				table.insert(cur_file.meta, line)
				local r_from = line:match '^rename from (.+)$'
				local r_to = line:match '^rename to (.+)$'
				local c_from = line:match '^copy from (.+)$'
				local c_to = line:match '^copy to (.+)$'
				local minus = line:match '^%-%-%- (.+)$'
				local plus = line:match '^%+%+%+ (.+)$'
				if r_from then
					cur_file.code, cur_file.old = 'R', unquote_diff_path(r_from)
				elseif r_to then
					cur_file.code, cur_file.path = 'R', unquote_diff_path(r_to)
				elseif c_from then
					cur_file.code, cur_file.old = 'C', unquote_diff_path(c_from)
				elseif c_to then
					cur_file.code, cur_file.path = 'C', unquote_diff_path(c_to)
				elseif minus then
					if minus == '/dev/null' then
						cur_file.code = 'A'
					elseif cur_file.code ~= 'R' and cur_file.code ~= 'C' then
						cur_file.old = strip_prefix(unquote_diff_path(minus), 'a/')
					end
				elseif plus then
					if plus == '/dev/null' then
						cur_file.code = 'D'
					elseif cur_file.code ~= 'R' and cur_file.code ~= 'C' then
						cur_file.path = strip_prefix(unquote_diff_path(plus), 'b/')
					end
				elseif vim.startswith(line, 'Binary files ') or line == 'GIT binary patch' then
					cur_file.binary = true
				end
			else
				table.insert(cur_hunk.lines, line)
			end
		end
	end
	finish_file()
	return stat_lines, files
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
		elseif arg == '-R' or arg == '--reverse' then
			reverse = not reverse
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
		elseif vim.startswith(arg, '--word-diff') or arg == '--color-words' then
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
	local stat_start, patch_start, generation = nil, nil, 0
	local stat_lines, files = {}, {}
	local cmd_label = ''
	local stat_folded, folded_files, folded_hunks = false, {}, {}

	local function diff_state()
		local has_cached, has_ws, has_merge_base = false, false, false
		local revs = {}
		for _, arg in ipairs(base) do
			if arg == '--cached' or arg == '--staged' then
				has_cached = true
			elseif arg == '--merge-base' then
				has_merge_base = true
			elseif
				arg == '-w'
				or arg == '--ignore-all-space'
				or arg == '-b'
				or arg == '--ignore-space-change'
				or arg == '--ignore-space-at-eol'
				or arg == '--ignore-blank-lines'
			then
				has_ws = true
			elseif arg:sub(1, 1) ~= '-' then
				table.insert(revs, arg)
			end
		end
		local kind = (reverse or #revs > 0) and 'other' or (has_cached and 'staged' or 'unstaged')
		return kind, has_cached, has_ws, has_merge_base, revs
	end

	local function draw()
		local rows = { { text = cmd_label, hl = 'BetterGitSectionHeading' } }
		stat_start, patch_start = nil, nil
		if #stat_lines > 0 then
			stat_start = #rows + 1
			table.insert(rows, {
				text = (stat_folded and '> ' or 'v ') .. 'Diffstat',
				diffstat = true,
				diffstat_header = true,
				id = 'Diffstat',
				hl = 'BetterGitSectionHeading',
			})
			if not stat_folded then
				for si, sl in ipairs(stat_lines) do
					table.insert(rows, {
						text = sl.text,
						diffstat = true,
						file_path = sl.file_path,
						spans = sl.spans,
						parent = 'Diffstat',
						id = 'stat\0' .. si .. '\0' .. (sl.file_path or sl.text),
					})
				end
			end
		end
		for fi, file in ipairs(files) do
			if not patch_start then
				patch_start = #rows + 1
			end
			local fk = file_key(file)
			local f_folded = folded_files[fk] == true
			file.folded = f_folded
			table.insert(rows, {
				text = (f_folded and '> ' or 'v ') .. jobs.display(file.diff_line),
				file_idx = fi,
				file = file,
				id = 'file\0' .. fk,
				hl = 'BetterGitSectionHeading',
			})
			if not f_folded then
				for mi, mline in ipairs(file.meta) do
					table.insert(rows, {
						text = jobs.display(mline),
						file_idx = fi,
						file = file,
						meta = true,
						parent = 'file\0' .. fk,
						id = 'meta\0' .. fk .. '\0' .. mi,
						hl = is_patch_meta(mline) and 'Comment' or nil,
					})
				end
				for hi, hunk in ipairs(file.hunks) do
					local hk = fk .. '\0' .. hunk.title
					local h_folded = folded_hunks[hk] == true
					table.insert(rows, {
						text = (h_folded and '> ' or 'v ') .. jobs.display(hunk.title),
						file_idx = fi,
						file = file,
						hunk_idx = hi,
						hunk = hunk,
						hunk_key = hk,
						parent = 'file\0' .. fk,
						id = 'hunk\0' .. hk,
						hl = 'BetterGitHunkHeader',
					})
					if not h_folded then
						if mode == 'word' then
							for li, line in ipairs(hunk.lines) do
								local dline = jobs.display(line)
								table.insert(rows, {
									text = dline,
									file_idx = fi,
									file = file,
									hunk_idx = hi,
									hunk = hunk,
									hunk_key = hk,
									n = li,
									parent = 'hunk\0' .. hk,
									id = 'line\0' .. hk .. '\0' .. li,
									spans = word_diff.parse_word_diff_line(dline),
								})
							end
						else
							local dlines = {}
							for li, line in ipairs(hunk.lines) do
								dlines[li] = jobs.display(line)
							end
							local refine_spans = word_diff.refine_hunk(dlines, 0, mode == 'inline')
							for li, dline in ipairs(dlines) do
								local mark = dline:sub(1, 1)
								table.insert(rows, {
									text = dline,
									file_idx = fi,
									file = file,
									hunk_idx = hi,
									hunk = hunk,
									hunk_key = hk,
									n = li,
									parent = 'hunk\0' .. hk,
									id = 'line\0' .. hk .. '\0' .. li,
									hl = mark == '+' and 'BetterGitDiffAdd'
										or mark == '-' and 'BetterGitDiffDelete'
										or mark == '\\' and 'Comment'
										or 'BetterGitDiffContext',
									spans = refine_spans[li],
								})
							end
						end
					end
				end
			end
		end
		view.render(v, rows)
	end

	local function refresh()
		generation = generation + 1
		local request = generation
		local argv = { 'diff', '--no-color', '--no-ext-diff', '--stat' }
		if not stat_only then
			vim.list_extend(argv, {
				'--patch',
				'--no-textconv',
				'--full-index',
				'--binary',
				'--no-indent-heuristic',
				'--src-prefix=a/',
				'--dst-prefix=b/',
			})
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
		cmd_label = jobs.display(table.concat(argv, ' '))
		stat_lines, files = parse_diff_output(output)
		draw()
	end

	local function diff_revisions()
		local _, has_cached, _, has_merge_base, revs = diff_state()
		local old_rev, new_rev
		if has_cached then
			old_rev, new_rev = revs[1] or 'HEAD', ':index'
		elseif #revs == 0 then
			old_rev, new_rev = ':index', nil
		elseif #revs == 1 then
			local a, b = revs[1]:match '^(.-)%.%.%.(.-)$'
			if a then
				a, b = a ~= '' and a or 'HEAD', b ~= '' and b or 'HEAD'
				local mb = jobs.git(repo, { 'merge-base', a, b }, { allow_failure = true })
				old_rev, new_rev = mb.code == 0 and vim.trim(mb.stdout) or a, b
			else
				a, b = revs[1]:match '^(.-)%.%.(.-)$'
				if a then
					old_rev, new_rev = a ~= '' and a or 'HEAD', b ~= '' and b or 'HEAD'
				else
					old_rev, new_rev = revs[1], nil
				end
			end
		else
			if has_merge_base then
				local mb = jobs.git(repo, { 'merge-base', revs[1], revs[2] }, { allow_failure = true })
				old_rev, new_rev = mb.code == 0 and vim.trim(mb.stdout) or revs[1], revs[2]
			else
				old_rev, new_rev = revs[1], revs[2]
			end
		end
		if reverse then
			old_rev, new_rev = new_rev, old_rev
		end
		return old_rev, new_rev
	end

	local function locate_row(row)
		if not row or not row.file then
			return nil
		end
		local file = row.file
		local h = row.hunk
		local old_side = file.code == 'D'
			or (
				row.n ~= nil
				and h ~= nil
				and mode ~= 'word'
				and h.lines[row.n] ~= nil
				and h.lines[row.n]:sub(1, 1) == '-'
			)
		local lineno = 1
		if h then
			lineno = old_side and h.old or h.new
			if row.n and mode ~= 'word' then
				for idx = 1, row.n - 1 do
					local mark = h.lines[idx] and h.lines[idx]:sub(1, 1)
					if mark == ' ' or mark == (old_side and '-' or '+') then
						lineno = lineno + 1
					end
				end
			end
		end
		local old_rev, new_rev = diff_revisions()
		return old_side and file.old or file.path,
			math.max(1, lineno),
			old_side and old_rev or new_rev,
			file.path,
			old_side
	end

	v.location = function()
		local path, lineno, rev, new_path = locate_row(view.row(v))
		return path, lineno, rev, new_path
	end

	local function open_worktree(path, lineno, place)
		local full = repo.root .. '/' .. path
		assert(vim.fn.filereadable(full) == 1, 'File is absent from the worktree')
		vim.cmd[place == 'tab' and 'tabedit' or place or 'edit'] { args = { vim.fn.fnameescape(full) } }
		api.nvim_win_set_cursor(0, { math.max(1, math.min(lineno, api.nvim_buf_line_count(0))), 0 })
	end

	local function visit(place, force_worktree)
		local row = view.row(v)
		if not row then
			return
		end
		if row.diffstat_header then
			stat_folded = not stat_folded
			return draw()
		end
		if row.diffstat and row.file_path then
			if not stat_only and not place then
				for idx, r in ipairs(v.rows) do
					if
						r.file
						and not r.hunk
						and not r.meta
						and (
							r.file.path == row.file_path
							or r.file.old == row.file_path
							or (
								vim.startswith(row.file_path, '...')
								and vim.endswith(r.file.path, row.file_path:sub(4))
							)
						)
					then
						api.nvim_win_set_cursor(0, { idx, 0 })
						return
					end
				end
			end
			if force_worktree or vim.fn.filereadable(repo.root .. '/' .. row.file_path) == 1 then
				return open_worktree(row.file_path, 1, place)
			end
			local old_rev, new_rev = diff_revisions()
			local rev = new_rev or old_rev
			if rev then
				return require('better_git.revision').blob(repo, rev, row.file_path, place, 1)
			end
			error('File is absent from the worktree', 0)
		end
		local path, lineno, rev, new_path, old_side = locate_row(row)
		if not path then
			return
		end
		if force_worktree then
			return open_worktree(new_path, lineno, place)
		end
		if old_side then
			if rev then
				return require('better_git.revision').blob(repo, rev, path, place, lineno)
			end
			return open_worktree(path, lineno, place)
		end
		if vim.fn.filereadable(repo.root .. '/' .. path) == 1 then
			return open_worktree(path, lineno, place)
		end
		if rev then
			return require('better_git.revision').blob(repo, rev, path, place, lineno)
		end
		error('File is absent from the worktree', 0)
	end

	v.visit_worktree = function(place)
		return visit(place, true)
	end

	local function mutate(action, visual)
		local first = api.nvim_win_get_cursor(0)[1]
		local last = first
		if visual then
			first, last = vim.fn.line 'v', vim.fn.line '.'
			if first > last then
				first, last = last, first
			end
			vim.cmd.normal { vim.keycode '<Esc>', bang = true }
		end
		local kind, _, has_ws = diff_state()
		assert(not stat_only, 'Switch to patch diff before modifying hunks')
		assert(mode ~= 'word', 'Disable word-diff (w) before partial or patch-based actions')
		assert(not has_ws, 'Disable ignore-whitespace before partial or patch-based actions')
		if action == 'stage' then
			assert(kind == 'unstaged', 'Stage is only available in unstaged diffs')
		elseif action == 'unstage' then
			assert(kind == 'staged', 'Unstage is only available in staged diffs')
		elseif action == 'discard' then
			assert(kind == 'unstaged' or kind == 'staged', 'Discard is only available in unstaged or staged diffs')
		end
		local row = v.rows[first]
		local endrow = v.rows[last]
		if not row or not row.file then
			return
		end
		local status = require 'better_git.status'
		local file = row.file
		if row.hunk then
			assert(endrow and endrow.file == file and endrow.hunk, 'Select hunks within one file')
			local reverse_patch = action ~= 'stage' and action ~= 'apply'
			local patch_text
			if endrow.hunk ~= row.hunk then
				assert(
					not row.n and (not endrow.n or endrow.n == #endrow.hunk.lines),
					'Select complete hunks or lines within one hunk'
				)
				local header, hunks = patch.parse(file.raw)
				for _, line in ipairs(header) do
					if
						line:match '^old mode'
						or line:match '^new mode'
						or line:match '^rename '
						or line:match '^copy '
					then
						error('Use a file action for mode changes and renames', 0)
					end
				end
				for hi = row.hunk_idx, endrow.hunk_idx do
					patch.select(file.raw, hi, nil, nil, reverse_patch)
					table.insert(header, hunks[hi].title)
					vim.list_extend(header, hunks[hi].lines)
				end
				patch_text = table.concat(header, '\n') .. '\n'
			else
				local partial = (first ~= last or visual) and row.n ~= nil
				assert(row.n or not endrow.n or endrow.n == #row.hunk.lines, 'Select changed lines inside the hunk')
				if partial then
					assert(row.n and endrow.n, 'Select changed lines inside one hunk')
				end
				patch_text = patch.select(
					file.raw,
					row.hunk_idx,
					partial and row.n or nil,
					partial and endrow.n or nil,
					reverse_patch
				)
			end
			if not status.saved(repo, patch.paths(file)) then
				return
			end
			if action == 'discard' or action == 'apply' or action == 'reverse' then
				local prompt = (action == 'apply' and 'Apply' or action == 'reverse' and 'Reverse' or 'Discard')
					.. ' selected change in '
					.. jobs.display(file.path)
					.. '?'
				local choice_ok = action == 'discard' and 'Confirm' or (action == 'apply' and 'Apply' or 'Reverse')
				if jobs.choose(prompt, { 'Cancel', choice_ok }) ~= choice_ok then
					return
				end
			end
			local entry = {
				layer = kind == 'staged' and 'Staged' or 'Unstaged',
				code = file.code,
				old = file.old,
				path = file.path,
			}
			jobs.transaction(repo, function()
				if kind == 'staged' or kind == 'unstaged' then
					assert(
						patch.read(repo, entry, { context = context }) == file.raw,
						'The diff changed. Refresh and select again.'
					)
				end
				if action == 'discard' and kind == 'staged' then
					patch.discard_staged(repo, patch_text, { context = context })
					return
				end
				local apply_args = { 'apply', '--whitespace=nowarn' }
				if context == 0 then
					table.insert(apply_args, '--unidiff-zero')
				end
				if reverse_patch then
					table.insert(apply_args, '--reverse')
				end
				if action == 'stage' or action == 'unstage' then
					table.insert(apply_args, '--cached')
				end
				jobs.git(repo, apply_args, { write = true, stdin = patch_text })
			end)
			refresh()
			return
		end
		local selected_files = {}
		if first == last then
			selected_files = { file }
		else
			local seen_files = {}
			for idx = first, last do
				local target = v.rows[idx]
				assert(target and target.file and not target.hunk, 'Select whole files')
				if not seen_files[target.file] then
					seen_files[target.file] = true
					table.insert(selected_files, target.file)
				end
			end
		end
		local file_paths, path_seen = {}, {}
		for _, fobj in ipairs(selected_files) do
			for _, p in ipairs(patch.paths(fobj)) do
				if not path_seen[p] then
					path_seen[p] = true
					table.insert(file_paths, p)
				end
			end
		end
		if not status.saved(repo, file_paths) then
			return
		end
		if action == 'discard' or action == 'apply' or action == 'reverse' then
			local label = action == 'apply' and 'Apply' or action == 'reverse' and 'Reverse' or 'Confirm'
			local verb = action == 'apply' and 'Apply' or action == 'reverse' and 'Reverse' or 'Discard'
			if
				jobs.choose(
					verb .. ' changes in ' .. jobs.display(table.concat(file_paths, ', ')) .. '?',
					{ 'Cancel', label }
				) ~= label
			then
				return
			end
		end
		jobs.transaction(repo, function()
			if action == 'apply' or action == 'reverse' then
				local parts = {}
				for _, fobj in ipairs(selected_files) do
					table.insert(parts, fobj.raw)
				end
				local apply_args = { 'apply', '--whitespace=nowarn' }
				if context == 0 then
					table.insert(apply_args, '--unidiff-zero')
				end
				if action == 'reverse' then
					table.insert(apply_args, '--reverse')
				end
				jobs.git(repo, apply_args, { write = true, stdin = table.concat(parts) })
			elseif action == 'stage' then
				local cmd = { 'add', '-A', '--' }
				vim.list_extend(cmd, file_paths)
				jobs.git(repo, cmd, { write = true })
			elseif action == 'unstage' then
				local has_head = jobs.git(repo, { 'rev-parse', '--verify', 'HEAD' }, { allow_failure = true }).code == 0
				local cmd = has_head and { 'restore', '--staged', '--' } or { 'rm', '--cached', '-f', '--' }
				vim.list_extend(cmd, file_paths)
				jobs.git(repo, cmd, { write = true })
			elseif kind == 'unstaged' then
				local cmd = { 'restore', '--worktree', '--' }
				vim.list_extend(cmd, file_paths)
				jobs.git(repo, cmd, { write = true })
			else
				for _, fobj in ipairs(selected_files) do
					local entry = { layer = 'Staged', code = fobj.code, old = fobj.old, path = fobj.path }
					assert(
						patch.read(repo, entry, { context = context }) == fobj.raw,
						'The diff changed. Refresh and select again.'
					)
					patch.discard_staged(repo, fobj.raw, { context = context })
				end
			end
		end)
		refresh()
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
			for idx, arg in ipairs(base) do
				local a, b = arg:match '^(.-)%.%.%.(.-)$'
				if a then
					base[idx] = a .. '..' .. b
					found = true
					break
				end
				a, b = arg:match '^(.-)%.%.(.-)$'
				if a then
					base[idx] = a .. '...' .. b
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
			local raw = jobs.input('Filter by path(s) (empty clears): ', #paths > 0 and jobs.join_args(paths) or '')
			if raw == nil then
				return
			end
			local parts, err = jobs.split_args(raw)
			assert(parts, err)
			for _, p in ipairs(parts) do
				assert(not p:find('\0', 1, true), 'Invalid Git pathspec')
			end
			paths = parts
			use_filter = #paths > 0
		elseif name == 'jump-to-diffstat-or-diff' then
			if patch_start then
				api.nvim_win_set_cursor(
					0,
					{ api.nvim_win_get_cursor(0)[1] >= patch_start and (stat_start or 2) or patch_start, 0 }
				)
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

	require('better_git.commands').bind(v)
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
	view.bind(v, '<Tab>', function()
		local row = view.row(v)
		if not row then
			return
		end
		if row.diffstat_header then
			stat_folded = not stat_folded
			return draw()
		end
		if row.hunk_key then
			folded_hunks[row.hunk_key] = not folded_hunks[row.hunk_key]
			return draw()
		end
		if row.file then
			local fk = file_key(row.file)
			folded_files[fk] = not folded_files[fk]
			return draw()
		end
	end)
	for key, step in pairs { [']s'] = 1, ['[s'] = -1, ['^'] = -1 } do
		view.bind(v, key, function()
			local current = api.nvim_win_get_cursor(0)[1]
			local row = v.rows[current] or {}
			if
				(row.n or row.meta or (row.diffstat and not row.diffstat_header))
				and key ~= '^'
			then
				while
					current > 1
					and (
						v.rows[current].n
						or v.rows[current].meta
						or (v.rows[current].diffstat and not v.rows[current].diffstat_header)
					)
				do
					current = current - 1
				end
				row = v.rows[current]
			end
			for idx = current + step, step == 1 and #v.rows or 1, step do
				local other = v.rows[idx]
				if
					other.id
					and not other.n
					and not other.meta
					and not (other.diffstat and not other.diffstat_header)
				then
					if key == '^' and other.id == row.parent or key ~= '^' and other.parent == row.parent then
						api.nvim_win_set_cursor(0, { idx, 0 })
						return
					end
					if other.parent == nil and row.parent ~= nil then
						break
					end
				end
			end
		end)
	end
	for key, place in pairs { ['<CR>'] = false, o = 'split', O = 'tab' } do
		view.bind(v, key, function()
			visit(place or nil)
		end)
	end
	for key, action in pairs { s = 'stage', u = 'unstage', x = 'discard', a = 'apply', R = 'reverse' } do
		view.bind(v, key, function()
			mutate(action)
		end)
		view.bind(v, key, function()
			mutate(action, true)
		end, 'x')
	end
	local listener = api.nvim_create_autocmd('User', {
		pattern = 'BetterGitChanged',
		callback = function(ev)
			if
				(not ev.data or ev.data.common == repo.common)
				and api.nvim_buf_is_valid(v.buf)
				and #vim.fn.win_findbuf(v.buf) > 0
			then
				jobs.start(refresh)
			end
		end,
	})
	api.nvim_create_autocmd('BufWipeout', {
		buffer = v.buf,
		once = true,
		callback = function()
			api.nvim_del_autocmd(listener)
		end,
	})
	refresh()
	return v
end
return M
