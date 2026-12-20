local api = vim.api
local highlights = require 'better_git.highlights'
local jobs = require 'better_git.jobs'
local native = require 'ffi.git_read'
local patch = require 'better_git.patch'
local patch_builder = require 'better_git.patch_builder'
local view = require 'better_git.view'
local word_diff = require 'better_git.word_diff'
local M = {}

function M.read(repo, kind, rev, path, offset)
	local raw, err = coroutine.yield(function(done)
		native(repo.root, kind, rev, path or '', offset or 0, done)
	end)
	return assert(raw, err)
end

local function changed(repo, revisions)
	local args = { 'diff-tree', '--root', '--no-commit-id', '-r', '-M', '-z', '--name-status' }
	vim.list_extend(args, revisions)
	local fields = vim.split(jobs.git(repo, args).stdout, '\0', { plain = true, trimempty = true })
	local files, i = {}, 1
	while fields[i] do
		local code, old = fields[i], fields[i + 1]
		i = i + 2
		local path = old
		if code:match '^[RC]' then
			path, i = fields[i], i + 1
		end
		table.insert(files, { code = code, old = old, path = path })
	end
	return files
end

local function follow_entries(repo, args)
	local raw = jobs.git(repo, args).stdout
	local entries = {}
	for block in raw:gmatch '\x1e([^\x1e]+)' do
		local oid, file = block:match '^(%x+)%z\n?(.-)%z'
		if oid then
			table.insert(entries, { oid = oid, path = file })
		end
	end
	return entries
end

function M.blob(repo, rev, path, placement, line)
	local raw = M.read(repo, 'blob', rev, path)
	local v = view.source(repo, 'Blob', raw, placement, { path = path })
	v.path, v.rev = path, rev
	view.set_winbar(v.buf, 0, jobs.display(rev .. ':' .. path):gsub('%%', '%%%%'))
	api.nvim_win_set_cursor(0, { math.max(1, math.min(line or 1, api.nvim_buf_line_count(0))), 0 })
	view.bind(v, '?', function()
		require('better_git.commands').menu(v, require('better_git.commands').families.File)
	end)
	view.bind(v, 'p', function()
		local line_no = api.nvim_win_get_cursor(0)[1]
		local target
		if rev == ':index' then
			local entries = follow_entries(
				repo,
				{ 'log', '-n', '1', '--follow', '--name-only', '-z', '--format=%x1e%H', 'HEAD', '--', path }
			)
			target = entries[1]
		else
			local rev_oid = vim.trim(jobs.git(repo, { 'rev-parse', '--verify', rev .. '^{commit}' }).stdout)
			local entries = follow_entries(
				repo,
				{ 'log', '-n', '2', '--follow', '--name-only', '-z', '--format=%x1e%H', rev_oid, '--', path }
			)
			if entries[1] and entries[1].oid == rev_oid then
				target = entries[2]
			else
				target = entries[1]
			end
		end
		assert(target, 'No earlier commit for this path')
		local prev_path = target.path ~= '' and target.path or path
		local prev_view = M.blob(repo, target.oid, prev_path, nil, line_no)
		prev_view.next_blob = { rev = rev, path = path }
	end)
	view.bind(v, 'n', function()
		if rev == ':index' then
			error('Already at index', 0)
		end
		local line_no = api.nvim_win_get_cursor(0)[1]
		local rev_oid = vim.trim(jobs.git(repo, { 'rev-parse', '--verify', rev .. '^{commit}' }).stdout)
		local log = jobs.git(
			repo,
			{ 'log', '--follow', '--ancestry-path', '--reverse', '--format=%H', rev_oid .. '..HEAD', '--', path }
		)
		local next_oid = jobs.lines(log.stdout)[1]
		local next_path = path
		if next_oid then
			for _, file in ipairs(changed(repo, { next_oid })) do
				if file.code:match '^[RC]' and file.old == path then
					next_path = file.path
					break
				end
			end
		elseif v.next_blob and v.next_blob.rev ~= ':index' then
			next_oid, next_path = v.next_blob.rev, v.next_blob.path
		end
		assert(next_oid, 'No later commit for this path')
		M.blob(repo, next_oid, next_path, nil, line_no)
	end)
	view.bind(v, 'w', function()
		local pos = api.nvim_win_get_cursor(0)[1]
		vim.cmd.edit(vim.fn.fnameescape(repo.root .. '/' .. path))
		api.nvim_win_set_cursor(0, { math.min(pos, api.nvim_buf_line_count(0)), 0 })
	end)
	return v
end

local sig_labels = {
	G = { 'Good', 'BetterGitAhead' },
	B = { 'Bad', 'DiagnosticError' },
	U = { 'Untrusted', 'BetterGitAhead' },
	X = { 'Expired', 'DiagnosticWarn' },
	Y = { 'Expired key', 'DiagnosticWarn' },
	R = { 'Revoked key', 'DiagnosticError' },
	E = { 'Cannot verify', 'DiagnosticError' },
}

local function diffstat(repo, revisions)
	local args = { 'diff-tree', '--root', '--no-commit-id', '-r', '-M', '-z', '--numstat' }
	vim.list_extend(args, revisions)
	local raw = jobs.git(repo, args).stdout
	local fields = vim.split(raw, '\0', { plain = true })
	if fields[#fields] == '' then
		table.remove(fields)
	end
	local stats, total_add, total_del, i = {}, 0, 0, 1
	while fields[i] do
		local added, deleted, file_path = fields[i]:match '^(%S+)\t(%S+)\t(.*)$'
		if added then
			if file_path == '' then
				file_path = fields[i + 2] or ''
				i = i + 3
			else
				i = i + 1
			end
			if added ~= '-' and deleted ~= '-' then
				local a, d = tonumber(added) or 0, tonumber(deleted) or 0
				total_add = total_add + a
				total_del = total_del + d
				stats[file_path] = { added = a, deleted = d }
			else
				stats[file_path] = { binary = true }
			end
		else
			i = i + 1
		end
	end
	return stats, total_add, total_del
end

function M.open(repo, rev, placement)
	local commit = {}
	local v
	local function load_commit(target_rev)
		local meta = vim.split(M.read(repo, 'commit', target_rev), '\0', { plain = true })
		local oid = meta[1]
		local parents = vim.split(meta[5], ' ', { plain = true, trimempty = true })
		local extra_raw = jobs.git(
			repo,
			{ 'log', '-1', '--format=%cn%x00%ce%x00%ct%x00%D%x00%G?%x00%GS%x00%N', '--end-of-options', oid },
			{ allow_failure = true }
		).stdout
		extra_raw = extra_raw:gsub('\n$', '')
		local extra = vim.split(extra_raw, '\0', { plain = true })
		local refs_deco = extra[4] or ''
		local remotes = {}
		if refs_deco:find('/', 1, true) then
			for _, remote in ipairs(jobs.lines(jobs.git(repo, { 'remote' }, { allow_failure = true }).stdout)) do
				remotes[remote] = true
			end
		end
		commit.meta = meta
		commit.oid = oid
		commit.parents = parents
		commit.parent = parents[1]
		commit.c_name = extra[1] or ''
		commit.c_email = extra[2] or ''
		commit.c_time = extra[3] or ''
		commit.refs_deco = refs_deco
		commit.sig_code = extra[5] or ''
		commit.sig_signer = extra[6] or ''
		commit.notes_raw = (extra[7] or ''):gsub('\n+$', '')
		commit.remotes = remotes
		if v then
			v.rev = oid
		end
	end
	load_commit(rev)
	v = view.open(repo, 'Revision', placement)
	v.rev = commit.oid
	local files, stats, total_add, total_del = {}, {}, 0, 0
	local files_folded, hunk_folded, depth_level = false, {}, 2
	local function revisions()
		return commit.parent and { commit.parent, commit.oid } or { commit.oid }
	end
	local function raw(file)
		local args = {
			'diff-tree',
			'-r',
			'--no-commit-id',
			'--root',
			'--patch',
			'--binary',
			'--full-index',
			'--no-ext-diff',
			'--no-textconv',
			'--no-color',
			'-M',
		}
		vim.list_extend(args, revisions())
		vim.list_extend(args, { '--', file.path })
		if file.path ~= file.old then
			table.insert(args, file.old)
		end
		return jobs.git(repo, args).stdout
	end
	local function ensure_loaded(file)
		if not file.raw then
			file.raw = raw(file)
			local _, hunks = patch.parse(file.raw)
			file.hunks = hunks
		end
	end
	local function hunk_key(file, h)
		return file.path .. '\0' .. h.title
	end
	local function draw()
		local rows = {}
		local function add_kv(key, value, spans)
			local text = key .. '  ' .. value
			local row_spans = { { 0, #key, 'BetterGitHeaderKey' } }
			if spans then
				for _, s in ipairs(spans) do
					table.insert(row_spans, { #key + 2 + s[1], #key + 2 + s[2], s[3] })
				end
			end
			table.insert(rows, { text = text, spans = row_spans })
		end
		local oid, meta, parents = commit.oid, commit.meta, commit.parents
		add_kv('Commit', oid, { { 0, #oid, 'BetterGitHash' } })
		if commit.refs_deco ~= '' then
			local refs_disp = jobs.display(commit.refs_deco)
			local deco_spans = {}
			highlights.add_decoration_spans(deco_spans, refs_disp, 0, commit.remotes)
			add_kv('Refs', refs_disp, deco_spans)
		end
		local author_name = jobs.display(meta[2])
		local author_val = author_name .. ' <' .. jobs.display(meta[3]) .. '>'
		add_kv('Author', author_val, { { 0, #author_name, 'BetterGitAuthor' } })
		local author_date = os.date('%Y-%m-%d %H:%M', tonumber(meta[4]))
		add_kv('AuthorDate', author_date, { { 0, #author_date, 'BetterGitDate' } })
		if
			commit.c_name ~= ''
			and (commit.c_name ~= meta[2] or commit.c_email ~= meta[3] or commit.c_time ~= meta[4])
		then
			local cname_disp = jobs.display(commit.c_name)
			add_kv('Committer', cname_disp .. ' <' .. jobs.display(commit.c_email) .. '>', {
				{ 0, #cname_disp, 'BetterGitAuthor' },
			})
			local committer_date = os.date('%Y-%m-%d %H:%M', tonumber(commit.c_time))
			add_kv('CommitDate', committer_date, { { 0, #committer_date, 'BetterGitDate' } })
		end
		if #parents > 0 then
			local p_str = table.concat(parents, ' ')
			local p_spans, pos = {}, 1
			for _, p in ipairs(parents) do
				table.insert(p_spans, { pos - 1, pos - 1 + #p, 'BetterGitHash' })
				pos = pos + #p + 1
			end
			add_kv('Parent', p_str, p_spans)
		else
			add_kv('Parent', '(root commit)', { { 0, 13, 'Comment' } })
		end
		if commit.sig_code ~= '' and commit.sig_code ~= 'N' then
			local info = sig_labels[commit.sig_code] or { commit.sig_code, 'Comment' }
			local sig_val = info[1]
				.. (commit.sig_signer ~= '' and (' (' .. jobs.display(commit.sig_signer) .. ')') or '')
			add_kv('Signature', sig_val, { { 0, #sig_val, info[2] } })
		end
		table.insert(rows, { text = '' })
		for _, line in ipairs(jobs.lines(meta[6])) do
			table.insert(rows, { text = jobs.display(line) })
		end
		if commit.notes_raw ~= '' then
			table.insert(rows, { text = '' })
			table.insert(rows, { text = 'Notes', spans = { { 0, 5, 'BetterGitSectionHeading' } } })
			for _, line in ipairs(jobs.lines(commit.notes_raw)) do
				table.insert(rows, { text = '  ' .. jobs.display(line) })
			end
		end
		table.insert(rows, { text = '' })
		local fprefix = files_folded and '> ' or 'v '
		local ftitle = ('Files (%d)'):format(#files)
		local fheader = fprefix .. ftitle
		local fspans = { { 0, #fheader, 'BetterGitSectionHeading' } }
		if #files > 0 then
			local add_str = '+' .. total_add
			local del_str = '-' .. total_del
			local add_off = #fheader + 2
			fheader = fheader .. '  ' .. add_str .. ' ' .. del_str
			table.insert(fspans, { add_off, add_off + #add_str, 'BetterGitFileAdded' })
			table.insert(fspans, { add_off + #add_str + 1, #fheader, 'BetterGitFileDeleted' })
		end
		table.insert(rows, { text = fheader, files_header = true, id = 'Files', spans = fspans })
		if not files_folded then
			for _, file in ipairs(files) do
				local renamed = file.code:match '^[RC]' and file.old ~= file.path
				local old_disp = renamed and jobs.display(file.old) or nil
				local new_disp = jobs.display(file.path)
				local label = renamed and (old_disp .. ' -> ' .. new_disp) or new_disp
				local f_spans = { { 4, 4 + #file.code, highlights.file_badge(file.code) } }
				if renamed then
					local arrow = 4 + #file.code + 2 + #old_disp
					table.insert(f_spans, { arrow, arrow + 4, 'Comment' })
				end
				local fstat = stats[file.path]
				local virt
				if fstat and not fstat.binary then
					virt = {
						{ '+' .. fstat.added, 'BetterGitFileAdded' },
						{ ' ', 'Normal' },
						{ '-' .. fstat.deleted, 'BetterGitFileDeleted' },
					}
				elseif fstat and fstat.binary then
					virt = { { 'binary', 'Comment' } }
				end
				table.insert(rows, {
					text = ('  %s %s  %s'):format(file.open and 'v' or '>', file.code, label),
					file = file,
					id = file.path,
					spans = f_spans,
					virt_text = virt,
					virt_text_pos = virt and 'right_align' or nil,
					extra_virt_text = patch_builder.has_file(repo, commit.oid, file.path)
							and { { ' [PATCH]', 'BetterGitTag' } }
						or nil,
				})
				if file.open then
					if #file.hunks == 0 then
						table.insert(
							rows,
							{ text = '    ' .. patch.describe_empty(file, file.raw), file = file, hl = 'Comment' }
						)
					end
					for i, h in ipairs(file.hunks) do
						local hk = hunk_key(file, h)
						local hf = hunk_folded[hk] == true
						table.insert(rows, {
							text = '    ' .. (hf and '> ' or 'v ') .. h.title,
							file = file,
							h = i,
							id = hk,
							hl = 'BetterGitHunkHeader',
							extra_virt_text = patch_builder.has_hunk(repo, commit.oid, file.path, i)
									and { { ' [PATCH]', 'BetterGitTag' } }
								or nil,
						})
						if not hf then
							local dlines = {}
							for j, l in ipairs(h.lines) do
								dlines[j] = jobs.display(l)
							end
							local refine = word_diff.refine_hunk(dlines, 6, true)
							for j, dl in ipairs(dlines) do
								local mark = dl:sub(1, 1)
								table.insert(rows, {
									text = '      ' .. dl,
									file = file,
									h = i,
									n = j,
									id = hk .. '\0' .. j,
									hl = mark == '+' and 'BetterGitDiffAdd'
										or mark == '-' and 'BetterGitDiffDelete'
										or 'BetterGitDiffContext',
									spans = refine[j],
									extra_virt_text = patch_builder.has_line(repo, commit.oid, file.path, i, j)
											and { { ' [PATCH]', 'BetterGitTag' } }
										or nil,
								})
							end
						end
					end
				end
			end
		end
		view.render(v, rows)
	end
	local function set_depth(level)
		depth_level = level
		files_folded = level == 1
		if level >= 2 then
			for _, file in ipairs(files) do
				file.open = level >= 3
				if file.open then
					ensure_loaded(file)
					for _, h in ipairs(file.hunks) do
						hunk_folded[hunk_key(file, h)] = level == 3
					end
				end
			end
		end
		draw()
	end
	local function refresh()
		local revs = revisions()
		files = changed(repo, revs)
		stats, total_add, total_del = diffstat(repo, revs)
		hunk_folded = {}
		draw()
	end
	local function selection(reverse, visual, copy)
		local row = view.row(v)
		local first, last
		if visual then
			local a, b = vim.fn.line 'v', vim.fn.line '.'
			if a > b then
				a, b = b, a
			end
			row = v.rows[a]
			local tail = v.rows[b]
			assert(
				row and tail and row.file == tail.file and row.h == tail.h and row.n and tail.n,
				'Select lines inside one hunk'
			)
			first, last = row.n, tail.n
			vim.cmd.normal { vim.keycode '<Esc>', bang = true }
		end
		if not row or not row.file then
			return
		end
		local file = row.file
		local text = file.raw or raw(file)
		if row.h then
			text = patch.select(text, row.h, first, last, reverse)
		end
		if copy then
			return vim.fn.setreg('"', text)
		end
		local label = reverse and 'Reverse' or 'Apply'
		if jobs.choose(label .. ' in working file ' .. jobs.display(file.path), { 'Cancel', label }) ~= label then
			return
		end
		if not require('better_git.status').saved(repo, { file.path, file.old }) then
			return
		end
		local args = { 'apply', '--whitespace=nowarn' }
		if reverse then
			table.insert(args, '--reverse')
		end
		jobs.git(repo, args, { write = true, stdin = text })
	end
	require('better_git.commands').bind(v)
	for key, action in pairs { a = 'apply', R = 'reverse', Y = 'copy' } do
		for _, mode in ipairs { 'n', 'x' } do
			view.bind(v, key, function()
				selection(action == 'reverse', mode == 'x', action == 'copy')
			end, mode)
		end
	end
	view.bind(v, '<Tab>', function()
		local row = view.row(v)
		if not row then
			return
		end
		if row.files_header then
			files_folded = not files_folded
			return draw()
		end
		if not row.file then
			return
		end
		if row.h then
			local hk = hunk_key(row.file, row.file.hunks[row.h])
			hunk_folded[hk] = not hunk_folded[hk]
			return draw()
		end
		local file = row.file
		file.open = not file.open
		if file.open then
			ensure_loaded(file)
		end
		draw()
	end)
	for i = 1, 4 do
		view.bind(v, tostring(i), function()
			set_depth(i)
		end)
	end
	view.bind(v, '<S-Tab>', function()
		set_depth((depth_level or 2) % 4 + 1)
	end)
	v.location = function()
		local r = view.row(v)
		if not r or not r.file then
			return
		end
		local h = r.h and r.file.hunks[r.h]
		local old = r.file.code == 'D' or (r.n and h.lines[r.n]:sub(1, 1) == '-')
		local line = h and (old and h.old or h.new) or 1
		if r.n then
			for i = 1, r.n - 1 do
				local mark = h.lines[i]:sub(1, 1)
				if mark == ' ' or mark == (old and '-' or '+') then
					line = line + 1
				end
			end
		end
		return old and r.file.old or r.file.path, line, old and commit.parent or commit.oid, r.file.path
	end
	local function visit(place, worktree)
		local path, line, revision, new_path = v.location()
		if not path then
			return
		end
		if worktree then
			local path = repo.root .. '/' .. new_path
			assert(vim.fn.filereadable(path) == 1, 'File is absent from the worktree')
			vim.cmd[place == 'tab' and 'tabedit' or place or 'edit'](vim.fn.fnameescape(path))
			api.nvim_win_set_cursor(0, { math.max(1, math.min(line, api.nvim_buf_line_count(0))), 0 })
		else
			M.blob(repo, revision, path, place, line)
		end
	end
	v.visit_worktree = function(place)
		return visit(place, true)
	end
	for key, place in pairs { ['<CR>'] = false, o = 'split', O = 'tab' } do
		view.bind(v, key, function()
			visit(place or nil)
		end)
	end
	view.bind(v, 'p', function()
		if #commit.parents == 0 then
			return
		end
		local picked = jobs.choose('Compare with parent', commit.parents)
		if picked then
			commit.parent = picked
			refresh()
		end
	end)
	view.bind(v, 'yy', function()
		view.copy_revision(repo, commit.oid)
	end)
	for _, mode in ipairs { 'n', 'x' } do
		view.bind(v, 'm', function()
			if mode == 'x' then
				local a, b = vim.fn.line 'v', vim.fn.line '.'
				if a > b then
					a, b = b, a
				end
				local row, tail = v.rows[a], v.rows[b]
				assert(
					row and tail and row.file == tail.file and row.h == tail.h and row.n and tail.n,
					'Select lines inside one hunk'
				)
				vim.cmd.normal { vim.keycode '<Esc>', bang = true }
				ensure_loaded(row.file)
				patch_builder.toggle_lines(repo, commit.oid, row.file, row.h, row.n, tail.n)
				return
			end
			local row = view.row(v)
			if not row or not row.file then
				return
			end
			ensure_loaded(row.file)
			if row.h then
				patch_builder.toggle_hunk(repo, commit.oid, row.file, row.h)
			else
				patch_builder.toggle_file(repo, commit.oid, row.file)
			end
		end, mode)
		view.bind(v, '<C-p>', function()
			if mode == 'x' then
				vim.cmd.normal { vim.keycode '<Esc>', bang = true }
			end
			patch_builder.menu(repo, commit.oid, function(new_rev)
				load_commit(new_rev)
				refresh()
			end)
		end, mode)
	end
	local patch_au = api.nvim_create_autocmd('User', {
		pattern = 'BetterGitPatchChanged',
		callback = function(ev)
			if (not ev.data or ev.data.common == repo.common) and api.nvim_buf_is_valid(v.buf) then
				draw()
			end
		end,
	})
	api.nvim_create_autocmd('BufWipeout', {
		buffer = v.buf,
		once = true,
		callback = function()
			api.nvim_del_autocmd(patch_au)
		end,
	})
	refresh()
	return v
end
return M
