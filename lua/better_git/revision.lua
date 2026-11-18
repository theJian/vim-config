local api = vim.api
local jobs = require 'better_git.jobs'
local native = require 'ffi.git_read'
local patch = require 'better_git.patch'
local view = require 'better_git.view'
local M = {}

function M.read(repo, kind, rev, path, offset)
	local raw, err = coroutine.yield(function(done)
		native(repo.root, kind, rev, path or '', offset or 0, done)
	end)
	return assert(raw, err)
end

function M.blob(repo, rev, path, placement, line)
	local raw = M.read(repo, 'blob', rev, path)
	local v = view.source(repo, 'Blob', raw, placement)
	v.path, v.rev = path, rev
	vim.wo.winbar = jobs.display(rev .. ':' .. path):gsub('%%', '%%%%')
	api.nvim_win_set_cursor(0, { math.max(1, math.min(line or 1, api.nvim_buf_line_count(0))), 0 })
	view.bind(v, '?', function()
		require('better_git.commands').menu(v, require('better_git.commands').families.File)
	end)
	view.bind(v, 'p', function()
		M.blob(repo, rev == ':index' and 'HEAD' or rev .. '^', path, nil, api.nvim_win_get_cursor(0)[1])
	end)
	view.bind(v, 'n', function()
		local log =
			jobs.git(repo, { 'log', '--ancestry-path', '--reverse', '--format=%H', rev .. '..HEAD', '--', path })
		local next_oid = jobs.lines(log.stdout)[1]
		assert(next_oid, 'No later commit for this path')
		M.blob(repo, next_oid, path, nil, api.nvim_win_get_cursor(0)[1])
	end)
	view.bind(v, 'w', function()
		local pos = api.nvim_win_get_cursor(0)[1]
		vim.cmd.edit(vim.fn.fnameescape(repo.root .. '/' .. path))
		api.nvim_win_set_cursor(0, { math.min(pos, api.nvim_buf_line_count(0)), 0 })
	end)
	return v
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

function M.open(repo, rev, placement)
	local meta = vim.split(M.read(repo, 'commit', rev), '\0', { plain = true })
	local oid, parents = meta[1], vim.split(meta[5], ' ', { plain = true, trimempty = true })
	local parent = parents[1]
	local v = view.open(repo, 'Revision', placement)
	v.rev = oid
	local files
	local function revisions()
		return parent and { parent, oid } or { oid }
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
	local function draw()
		local rows = {
			{ text = 'Commit  ' .. oid, hl = 'Title' },
			{ text = 'Author  ' .. jobs.display(meta[2] .. ' <' .. meta[3] .. '>') },
			{ text = 'Date    ' .. os.date('%Y-%m-%d %H:%M', tonumber(meta[4])) },
			{ text = 'Parent  ' .. (parent or '(root commit)') },
			{ text = '' },
		}
		for _, line in ipairs(jobs.lines(meta[6])) do
			table.insert(rows, { text = jobs.display(line) })
		end
		table.insert(rows, { text = ('Files (%d)'):format(#files), hl = 'Title' })
		for _, file in ipairs(files) do
			table.insert(rows, {
				text = ('  %s %s  %s'):format(file.open and 'v' or '>', file.code, jobs.display(file.path)),
				file = file,
				id = file.path,
			})
			if file.open then
				for i, h in ipairs(file.hunks) do
					table.insert(rows, { text = '    ' .. h.title, file = file, h = i, hl = 'Title' })
					for j, l in ipairs(h.lines) do
						table.insert(rows, {
							text = '      ' .. jobs.display(l),
							file = file,
							h = i,
							n = j,
							hl = l:match '^%+' and 'DiffAdd' or l:match '^%-' and 'DiffDelete',
						})
					end
				end
			end
		end
		view.render(v, rows)
	end
	local function refresh()
		files = changed(repo, revisions())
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
	for key, action in pairs { a = 'apply', R = 'reverse', Y = 'copy' } do
		for _, mode in ipairs { 'n', 'x' } do
			view.bind(v, key, function()
				selection(action == 'reverse', mode == 'x', action == 'copy')
			end, mode)
		end
	end
	view.bind(v, '<Tab>', function()
		local row = view.row(v)
		if not row or not row.file then
			return
		end
		local file = row.file
		file.open = not file.open
		if file.open and not file.raw then
			file.raw = raw(file)
			local _, hunks = patch.parse(file.raw)
			file.hunks = hunks
		end
		draw()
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
		return old and r.file.old or r.file.path, line, old and parent or oid, r.file.path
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
		if #parents == 0 then
			return
		end
		local picked = jobs.choose('Compare with parent', parents)
		if picked then
			parent = picked
			refresh()
		end
	end)
	view.bind(v, 'yy', function()
		view.copy_revision(repo, oid)
	end)
	refresh()
	return v
end
return M
