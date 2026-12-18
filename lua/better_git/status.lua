local api = vim.api
local jobs = require 'better_git.jobs'
local patch = require 'better_git.patch'
local snapshot = require 'ffi.git_snapshot'
local view = require 'better_git.view'
local M = {}
local config = require 'better_git.config'

function M.discover(dir)
	return coroutine.yield(function(done)
		snapshot(dir, done)
	end)
end

local function id(e)
	return e.layer .. '\0' .. e.old .. '\0' .. e.path
end
local function entries(repo, layer)
	return vim.tbl_filter(function(e)
		return e.layer == layer
	end, repo.entries)
end
local function revision(e)
	return e and (e.layer == 'Recent commits' or e.layer == 'Incoming' or e.layer == 'Outgoing' or e.layer == 'Stashes')
end
local function expandable(e)
	return e and (e.layer == 'Staged' or e.layer == 'Unstaged' or e.layer == 'Untracked')
end

---Canonicalize a filesystem path, resolving an existing ancestor when the leaf does not exist yet.
---@param path? string
---@return string
function M.canonical(path)
	if not path or path == '' then
		return ''
	end
	local real = vim.uv.fs_realpath(path)
	if real then
		return real
	end
	local dir = vim.fs.dirname(path)
	local real_dir = dir and vim.uv.fs_realpath(dir)
	return real_dir and vim.fs.joinpath(real_dir, vim.fs.basename(path)) or path
end

local function render(v)
	local r = v.repo
	local rows = {}
	local function add(text, opts)
		table.insert(rows, vim.tbl_extend('force', { text = text }, opts or {}))
	end
	add((r.bare and 'Bare repo  ' or 'Worktree   ') .. jobs.display(r.root), { hl = 'Title' })
	add('Head       ' .. jobs.display(r.branch) .. '  ' .. (r.oid == '' and '(no commits yet)' or r.oid:sub(1, 10)))
	add('Upstream   ' .. (r.upstream ~= '' and jobs.display(r.upstream) .. '  ' .. r.divergence or '(none)'))
	if r.push then
		add('Push to    ' .. jobs.display(r.push))
	end
	if r.operation ~= 'Clean' then
		add('Operation  ' .. r.operation .. '   <CR> actions', { operation = true, hl = 'DiagnosticWarn' })
		if r.progress then
			add('           ' .. jobs.display(r.progress))
		end
	end
	if v.error then
		add('Stale: ' .. jobs.display(v.error) .. '   gr retry', { hl = 'DiagnosticError' })
	end
	local dirty = false
	for _, layer in ipairs(v.layer and { v.layer } or config.sections) do
		local group = entries(r, layer)
		if #group > 0 then
			dirty = dirty or (not revision(group[1]))
			add ''
			add(
				(v.fold[layer] and '> ' or 'v ') .. layer .. ' (' .. #group .. ')',
				{ layer = layer, id = layer, hl = 'Title' }
			)
			if not v.fold[layer] then
				for _, e in ipairs(group) do
					local key = id(e)
					local name = jobs.display(e.path)
					if e.old ~= e.path and not revision(e) then
						name = jobs.display(e.old) .. ' -> ' .. name
					end
					local text
					if expandable(e) then
						text = ('  %s %s  %s'):format(v.open[key] and 'v' or '>', e.code, name)
					else
						text = ('    %s  %s'):format(revision(e) and e.old:sub(1, 10) or e.code, name)
					end
					add(text, { entry = e, id = key, parent = layer })
					local diff = v.diffs[key]
					if v.open[key] and diff then
						if #diff.hunks == 0 then
							add('      ' .. patch.describe_empty(e, diff.raw), { entry = e, parent = key })
						end
						for h, hunk in ipairs(diff.hunks) do
							local hid = key .. '\0' .. hunk.title
							add(
								'    ' .. (v.fold[hid] and '> ' or 'v ') .. hunk.title,
								{ id = hid, parent = key, entry = e, hunk = h, hl = 'DiffText' }
							)
							if not v.fold[hid] then
								for n, line in ipairs(hunk.lines) do
									add('      ' .. jobs.display(line), {
										id = hid .. '\0' .. n,
										parent = hid,
										entry = e,
										hunk = h,
										n = n,
										hl = line:match '^%+' and 'DiffAdd' or line:match '^%-' and 'DiffDelete',
									})
								end
							end
						end
					end
				end
			end
		end
	end
	if not dirty then
		add(
			v.layer and ('No ' .. v.layer:lower() .. ' changes') or r.bare and 'Bare repository' or 'Working tree clean',
			{ hl = 'Comment' }
		)
	end
	add ''
	add('<Tab> expand   s stage   u unstage   c commit   ? actions   q back', { hl = 'Comment' })
	view.render(v, rows)
end

local function load_diff(v, e, generation)
	local key = id(e)
	local raw = patch.read(v.repo, e)
	if v.generation ~= generation then
		return
	end
	local _, hunks = patch.parse(raw)
	v.diffs[key] = { raw = raw, hunks = hunks }
end

function M.refresh(v, snapshot_repo)
	v.generation = v.generation + 1
	local generation = v.generation
	local repo, err = snapshot_repo, nil
	if not repo then
		repo, err = M.discover(v.repo.root)
	end
	if v.generation ~= generation or not api.nvim_buf_is_valid(v.buf) then
		return
	end
	if not repo then
		v.error = err
		render(v)
		return
	end
	if repo.operation ~= 'Clean' then
		local function first(file)
			local p = repo.gitdir .. '/' .. file
			if vim.fn.filereadable(p) == 1 then
				return vim.fn.readfile(p, '', 1)[1]
			end
		end
		local n = first 'rebase-merge/msgnum' or first 'rebase-apply/next'
		local total = first 'rebase-merge/end' or first 'rebase-apply/last'
		local oid = first 'rebase-merge/stopped-sha'
			or first 'REVERT_HEAD'
			or first 'CHERRY_PICK_HEAD'
			or first 'MERGE_HEAD'
		repo.progress = (n and total and n .. '/' .. total .. '  ' or '') .. (oid or '')
	end
	local function extra(layer, args)
		local output = jobs.git(repo, args, { allow_failure = true })
		if output.code == 0 then
			for _, line in ipairs(jobs.lines(output.stdout)) do
				local oid, subject = line:match '^(%x+) (.*)$'
				if oid then
					table.insert(repo.entries, { layer = layer, old = oid, path = subject, code = '*' })
				end
			end
		end
	end
	extra('Stashes', { 'stash', 'list', '-n50', '--format=%H %gd %s' })
	if repo.upstream ~= '' then
		extra('Incoming', { 'log', '-n50', '--format=%H %s', 'HEAD..@{upstream}' })
		extra('Outgoing', { 'log', '-n50', '--format=%H %s', '@{upstream}..HEAD' })
	end
	local push = jobs.git(
		repo,
		{ 'rev-parse', '--abbrev-ref', '--symbolic-full-name', '@{push}' },
		{ allow_failure = true }
	)
	if push.code == 0 then
		repo.push = vim.trim(push.stdout)
	end
	if v.generation ~= generation or not api.nvim_buf_is_valid(v.buf) then
		return
	end
	local next_view = { repo = repo, generation = generation, diffs = {} }
	for _, e in ipairs(repo.entries) do
		if v.generation ~= generation or not api.nvim_buf_is_valid(v.buf) then
			return
		end
		if v.open[id(e)] and not v.fold[e.layer] then
			load_diff(next_view, e, generation)
		end
	end
	if v.generation == generation then
		v.repo, v.error, v.diffs = repo, nil, next_view.diffs
		render(v)
	end
end

local function toggle(v, row)
	if not row then
		return
	end
	if row.layer then
		v.fold[row.layer] = not v.fold[row.layer]
		if not v.fold[row.layer] then
			for _, e in ipairs(entries(v.repo, row.layer)) do
				if v.open[id(e)] and not v.diffs[id(e)] then
					load_diff(v, e, v.generation)
				end
			end
		end
	elseif row.hunk then
		local key = row.layer or id(row.entry) .. '\0' .. v.diffs[id(row.entry)].hunks[row.hunk].title
		v.fold[key] = not v.fold[key]
	elseif expandable(row.entry) then
		local key = id(row.entry)
		v.open[key] = not v.open[key]
		if v.open[key] and not v.diffs[key] then
			load_diff(v, row.entry, v.generation)
		end
	end
	render(v)
end

local function confirm(prompt)
	return jobs.choose(prompt, { 'Cancel', 'Confirm' }) == 'Confirm'
end

function M.saved(repo, paths)
	local real_root = M.canonical(repo.root)
	local wanted = {}
	for _, path in ipairs(paths or {}) do
		wanted[repo.root .. '/' .. path] = true
		wanted[real_root .. '/' .. path] = true
		wanted[M.canonical(repo.root .. '/' .. path)] = true
	end
	for _, buf in ipairs(api.nvim_list_bufs()) do
		local name = api.nvim_buf_get_name(buf)
		local real = M.canonical(name)
		if
			vim.bo[buf].modified
			and (
				wanted[name]
				or wanted[real]
				or (not paths and (vim.startswith(name, repo.root .. '/') or vim.startswith(real, real_root .. '/')))
			)
		then
			if
				jobs.choose('Unsaved edits in ' .. jobs.display(name), { 'Cancel', 'Save and recheck' })
				~= 'Save and recheck'
			then
				return false
			end
			api.nvim_buf_call(buf, function()
				vim.cmd.write()
			end)
			vim.notify 'Saved. Review the refreshed changes before retrying.'
			return false
		end
	end
	return true
end

-- Freeze file identity and timestamps before a destructive prompt. A changed
-- file, swapped symlink or replaced index invalidates that choice.
local function stamp(path)
	local st = vim.uv.fs_lstat(path)
	if not st then
		return false
	end
	return { st.ino, st.mode, st.size, st.mtime.sec, st.mtime.nsec, st.ctime.sec, st.ctime.nsec }
end

local function fingerprint(repo, paths)
	local state = { index = stamp(repo.gitdir .. '/index') }
	for _, path in ipairs(paths) do
		state[path] = stamp(repo.root .. '/' .. path)
	end
	return state
end

local function mutate(v, action, first, last, visual)
	assert(not v.error, 'Refresh stale status before editing')
	local row = v.rows[first]
	if not row or not (row.entry or row.layer) then
		return
	end
	local repo = v.repo
	local layer = row.layer or row.entry.layer
	local stage = action == 'stage'
	assert(
		(stage and vim.tbl_contains({ 'Unstaged', 'Untracked', 'Conflicts' }, layer))
			or ((action == 'unstage' or action == 'reverse' or action == 'apply') and layer == 'Staged')
			or (action == 'discard' and vim.tbl_contains({ 'Unstaged', 'Untracked', 'Staged' }, layer)),
		'Action unavailable in ' .. layer
	)
	if row.hunk then
		local endrow = v.rows[last]
		assert(endrow and endrow.entry == row.entry and endrow.hunk, 'Select hunks within one file')
		local diff = assert(v.diffs[id(row.entry)], 'Refresh the hunk')
		if not M.saved(repo, patch.paths(row.entry)) then
			return
		end
		if
			(action == 'discard' or action == 'reverse' or action == 'apply')
			and not confirm(action .. ' selected change in ' .. jobs.display(row.entry.path) .. '?')
		then
			return
		end
		assert(
			row.entry.code ~= 'T'
				and not diff.raw:match 'index [^\n]+ 160000'
				and not diff.raw:match 'mode 160000'
				and not diff.raw:match 'mode 120000'
				and not diff.raw:match 'index [^\n]+ 120000',
			'Select the whole symlink or gitlink'
		)
		if endrow.hunk ~= row.hunk then
			assert(
				not row.n and (not endrow.n or endrow.n == #diff.hunks[endrow.hunk].lines),
				'Select complete hunks or lines within one hunk'
			)
			return patch.apply(repo, row.entry, diff.raw, row.hunk, nil, nil, action, endrow.hunk)
		end
		local partial = (first ~= last or visual) and row.n ~= nil
		assert(row.n or not endrow.n or endrow.n == #diff.hunks[row.hunk].lines, 'Select changed lines inside the hunk')
		if partial then
			assert(row.n and endrow.n, 'Select changed lines inside one hunk')
		end
		return patch.apply(repo, row.entry, diff.raw, row.hunk, partial and row.n, partial and endrow.n, action)
	end
	local files = {}
	if row.layer then
		assert(first == last, 'Select sibling files within one section')
		files = entries(repo, layer)
	else
		for i = first, last do
			local target = v.rows[i]
			assert(
				target and target.entry and target.entry.layer == layer and not target.hunk,
				'Select whole sibling files'
			)
			table.insert(files, target.entry)
		end
	end
	local paths = {}
	for _, e in ipairs(files) do
		vim.list_extend(paths, patch.paths(e))
	end
	if not M.saved(repo, paths) then
		return
	end
	local before = fingerprint(repo, paths)
	if action == 'discard' or action == 'reverse' or action == 'apply' or row.layer then
		if
			not confirm(
				action
					.. ' '
					.. layer
					.. ' in '
					.. jobs.display(repo.root)
					.. ': '
					.. jobs.display(table.concat(paths, ', '))
			)
		then
			return
		end
	end
	assert(
		vim.deep_equal(before, fingerprint(repo, paths)),
		'Files changed during confirmation. Refresh and select again.'
	)
	local args
	if action == 'apply' or action == 'reverse' then
		local parts = {}
		for _, file in ipairs(files) do
			table.insert(parts, patch.read(repo, file))
		end
		local apply = { 'apply', '--whitespace=nowarn' }
		if action == 'reverse' then
			table.insert(apply, '--reverse')
		end
		return jobs.git(repo, apply, { stdin = table.concat(parts), write = true })
	elseif stage then
		args = { 'add', '-A' }
	elseif action == 'unstage' then
		args = repo.oid == '' and { 'rm', '--cached', '-f' } or { 'restore', '--staged' }
	elseif layer == 'Untracked' then
		local has_dir = false
		for _, path in ipairs(paths) do
			local st = vim.uv.fs_lstat(repo.root .. '/' .. path)
			assert(
				st and (st.type == 'file' or st.type == 'link' or st.type == 'directory'),
				'Choose valid untracked paths'
			)
			if st.type == 'directory' then
				has_dir = true
			end
		end
		args = has_dir and { 'clean', '-fd' } or { 'clean', '-f' }
	elseif layer == 'Unstaged' then
		args = { 'restore', '--worktree' }
	else
		return jobs.transaction(repo, function()
			local patches = {}
			for _, file in ipairs(files) do
				local raw = patch.read(repo, file)
				assert(raw ~= '', 'No staged patch for ' .. jobs.display(file.path))
				table.insert(patches, raw)
			end
			for _, raw in ipairs(patches) do
				patch.discard_staged(repo, raw)
			end
		end)
	end
	table.insert(args, '--')
	vim.list_extend(args, paths)
	jobs.git(repo, args, { write = true })
end

function M.action(v, action, visual)
	local first = api.nvim_win_get_cursor(0)[1]
	local last = first
	if visual then
		first, last = vim.fn.line 'v', vim.fn.line '.'
		if first > last then
			first, last = last, first
		end
		vim.cmd.normal { vim.keycode '<Esc>', bang = true }
	end
	return mutate(v, action, first, last, visual)
end

local function location(v)
	local row = view.row(v)
	local e = row and row.entry
	if not e or revision(e) then
		return
	end
	local old = row.n and v.diffs[id(e)].hunks[row.hunk].lines[row.n]:sub(1, 1) == '-' or e.code == 'D'
	local lineno = 1
	if row.hunk then
		local hunk = v.diffs[id(e)].hunks[row.hunk]
		lineno = old and hunk.old or hunk.new
		for i = 1, (row.n or 1) - 1 do
			local k = hunk.lines[i]:sub(1, 1)
			if k == ' ' or k == (old and '-' or '+') then
				lineno = lineno + 1
			end
		end
	end
	local path = old and e.old or e.path
	local blob = old and (e.layer == 'Staged' and 'HEAD' or ':index') or (e.layer == 'Staged' and ':index')
	return path, math.max(1, lineno), blob
end

local function visit(v, placement, worktree)
	local row = view.row(v)
	if not row then
		return
	end
	if row.operation then
		local families = {
			Merge = 'Merge',
			Revert = 'Revert',
			CherryPick = 'Cherry-pick',
			Bisect = 'Bisect',
			ApplyMailbox = 'Patches',
		}
		local family = families[v.repo.operation] or (v.repo.operation:match 'Rebase' and 'Rebase')
		local commands = require 'better_git.commands'
		return commands.menu(v, commands.families[family])
	end
	if not row.entry then
		return toggle(v, row)
	end
	local e = row.entry
	if revision(e) then
		return require('better_git.revision').open(v.repo, e.old, placement)
	end
	if e.layer == 'Conflicts' then
		return require('better_git.inspect').conflict(v.repo, e.path)
	end
	local path, lineno, blob = v.location()
	if worktree then
		path = e.path
		assert(vim.fn.filereadable(v.repo.root .. '/' .. path) == 1, 'File is absent from the worktree')
	end
	if blob and not worktree then
		return require('better_git.revision').blob(v.repo, blob, path, placement, lineno)
	else
		vim.cmd[placement == 'tab' and 'tabedit' or placement or 'edit'] {
			args = { vim.fn.fnameescape(v.repo.root .. '/' .. path) },
		}
	end
	api.nvim_win_set_cursor(0, { math.max(1, math.min(lineno, api.nvim_buf_line_count(0))), 0 })
end

function M.open(repo, placement, layer)
	local v = view.open(repo, layer and layer .. ' diff' or 'Status', placement)
	v.layer, v.status = layer, true
	v.fold = {}
	for _, name in ipairs(config.folded) do
		v.fold[name] = true
	end
	v.open, v.diffs, v.generation = {}, {}, 0
	v.location = function()
		return location(v)
	end
	v.visit_worktree = function(place)
		return visit(v, place, true)
	end
	local function bind(key, fn)
		view.bind(v, key, fn)
	end
	bind('<Tab>', function()
		toggle(v, view.row(v))
	end)
	for key, action in pairs { s = 'stage', u = 'unstage', x = 'discard', a = 'apply', R = 'reverse' } do
		bind(key, function()
			M.action(v, action)
		end)
		view.bind(v, key, function()
			M.action(v, action, true)
		end, 'x')
	end
	for key, place in pairs { ['<CR>'] = false, o = 'split', O = 'tab', ['<2-LeftMouse>'] = false } do
		bind(key, function()
			visit(v, place or nil)
		end)
	end
	for k, stage in pairs { S = true, U = false } do
		bind(k, function()
			if not M.saved(v.repo) then
				return
			end
			local paths, seen = {}, {}
			for _, e in ipairs(v.repo.entries) do
				local eligible = stage and (e.layer == 'Unstaged' or e.layer == 'Untracked')
					or not stage and e.layer == 'Staged'
				if eligible then
					for _, path in ipairs(patch.paths(e)) do
						if not seen[path] then
							table.insert(paths, path)
							seen[path] = true
						end
					end
				end
			end
			if #paths == 0 then
				return
			end
			local before = fingerprint(v.repo, paths)
			if
				not confirm(
					(stage and 'Stage ' or 'Unstage ') .. #paths .. ' paths in ' .. jobs.display(v.repo.root) .. '?'
				)
			then
				return
			end
			assert(vim.deep_equal(before, fingerprint(v.repo, paths)), 'Files changed during confirmation')
			local args = stage and { 'add', '-A' }
				or (v.repo.oid == '' and { 'rm', '--cached', '-f' } or { 'restore', '--staged' })
			-- Use stdin for path lists that exceed the platform argv limit.
			vim.list_extend(args, { '--pathspec-from-file=-', '--pathspec-file-nul' })
			jobs.git(v.repo, args, { write = true, stdin = table.concat(paths, '\0') .. '\0' })
		end)
	end
	local function diff_layer(layer)
		return layer == 'Unstaged' or layer == 'Staged' or layer == 'Untracked'
	end
	local function depth(level, layer_filter, file)
		local generation = v.generation
		for _, layer in ipairs(v.layer and { v.layer } or config.sections) do
			if not layer_filter or layer_filter(layer) then
				v.fold[layer] = level == 1
			end
		end
		for _, e in ipairs(v.repo.entries) do
			if diff_layer(e.layer) and (not layer_filter or layer_filter(e.layer)) and (not file or file == id(e)) then
				local key = id(e)
				v.open[key] = level >= 3
				if v.open[key] then
					if not v.diffs[key] then
						load_diff(v, e, generation)
						if generation ~= v.generation or not api.nvim_buf_is_valid(v.buf) then
							return
						end
					end
					for _, h in ipairs(v.diffs[key].hunks) do
						v.fold[key .. '\0' .. h.title] = level == 3
					end
				end
			end
		end
		if not layer_filter then
			v.depth = level
		end
		render(v)
	end
	v.section = function(name)
		local row = view.row(v)
		local layer = row and (row.layer or row.entry and row.entry.layer)
		if name == 'section-cycle-diffs' then
			v.diff_depth = (v.diff_depth or 2) % 4 + 1
			return depth(v.diff_depth, diff_layer)
		end
		assert(layer, 'Select a status section')
		local file = row.entry and id(row.entry)
		local diff = file and v.diffs[file]
		local hunk = row.hunk and diff and diff.hunks[row.hunk]
		local hid = hunk and file .. '\0' .. hunk.title
		if name == 'describe-section' or name == 'describe-section-briefly' then
			local details = { 'Worktree  ' .. jobs.display(v.repo.root), 'Section   ' .. layer }
			if row.entry then
				table.insert(
					details,
					'Value     ' .. jobs.display(revision(row.entry) and row.entry.old or row.entry.path)
				)
			end
			if hunk then
				table.insert(details, 'Hunk      ' .. jobs.display(hunk.title))
			end
			if name == 'describe-section' then
				return view.text(v.repo, 'Section', table.concat(details, '\n'), 'split')
			end
			return vim.notify(table.concat(details, '   '))
		end
		local within = function(candidate)
			return candidate == layer
		end
		local level = tonumber(name:match '^section%-show%-level%-(%d)$')
		if level then
			return depth(level, within)
		end
		local visible
		if hid then
			visible = not v.fold[hid]
		elseif file then
			visible = v.open[file]
		else
			visible = not v.fold[layer]
		end
		if name == 'section-show' or name == 'section-hide' then
			if (name == 'section-show') ~= (visible == true) then
				toggle(v, row)
			end
			return
		end
		if hid then
			if name == 'section-cycle' or name == 'section-toggle-children' then
				return toggle(v, row)
			end
			v.fold[hid] = name ~= 'section-show-children'
			return render(v)
		end
		local base = file and 2 or 1
		local child_level = base
		if visible then
			child_level = base + 1
			for _, r in ipairs(v.rows) do
				if r.entry and r.entry.layer == layer and (not file or file == id(r.entry)) then
					child_level = math.max(child_level, r.n and 4 or r.hunk and 3 or 2)
				end
			end
		end
		if name == 'section-cycle' then
			level = child_level == 4 and base or child_level + 1
		elseif name == 'section-show-headings' then
			level = 3
		elseif name == 'section-show-children' then
			level = 4
		elseif name == 'section-hide-children' then
			level = base + 1
		elseif name == 'section-toggle-children' then
			level = child_level > base + 1 and base + 1 or 4
		else
			error('Unknown section action: ' .. name)
		end
		return depth(level, within, file)
	end
	for i = 1, 4 do
		bind(tostring(i), function()
			depth(i)
		end)
	end
	bind('<S-Tab>', function()
		depth((v.depth or 2) % 4 + 1)
	end)
	bind('<LeftMouse>', function()
		local m = vim.fn.getmousepos()
		if not api.nvim_win_is_valid(m.winid) or api.nvim_win_get_buf(m.winid) ~= v.buf then
			return
		end
		local row = v.rows[m.line]
		if not row then
			return
		end
		api.nvim_set_current_win(m.winid)
		api.nvim_win_set_cursor(m.winid, { m.line, math.max(0, math.min(#row.text, m.column - 1)) })
		local marker = row.text:find '[>v]'
		if marker == m.column and (row.layer or row.entry) and not row.n then
			toggle(v, row)
		end
	end)
	bind('gr', function()
		M.refresh(v)
	end)
	bind('Y', function()
		local row = view.row(v)
		if not row or not row.entry then
			return
		end
		local e = row.entry
		if revision(e) then
			vim.fn.setreg('"', jobs.git(v.repo, { 'show', '--format=', '--binary', e.old }).stdout)
		else
			local raw = patch.read(v.repo, e)
			local data = row.hunk and patch.select(raw, row.hunk, nil, nil, false) or raw
			vim.fn.setreg('"', data)
		end
	end)
	bind('yy', function()
		local row = view.row(v)
		if row and row.entry then
			if revision(row.entry) then
				view.copy_revision(v.repo, row.entry.old)
			else
				vim.fn.setreg('"', row.entry.path)
			end
		end
	end)
	for key, step in pairs { [']s'] = 1, ['[s'] = -1, ['^'] = -1 } do
		bind(key, function()
			local current = api.nvim_win_get_cursor(0)[1]
			local row = v.rows[current] or {}
			-- A patch line belongs to its hunk for sibling navigation.
			if row.n and key ~= '^' then
				while current > 1 and v.rows[current].n do
					current = current - 1
				end
				row = v.rows[current]
			end
			for i = current + step, step == 1 and #v.rows or 1, step do
				local other = v.rows[i]
				if other.id and not other.n then
					if key == '^' and other.id == row.parent or key ~= '^' and other.parent == row.parent then
						api.nvim_win_set_cursor(0, { i, 0 })
						return
					end
					if other.parent == nil and row.parent ~= nil then
						break
					end
				end
			end
		end)
	end
	local commands = require 'better_git.commands'
	commands.bind(v)
	for key, name in pairs(config.keys) do
		if name == false then
			pcall(vim.keymap.del, 'n', key, { buffer = v.buf })
		else
			bind(key, function()
				commands.run(v, name)
			end)
		end
	end
	render(v)
	M.refresh(v, repo)
	return v
end

return M
