local api = vim.api
local config = require 'better_git.config'
local highlights = require 'better_git.highlights'
local jobs = require 'better_git.jobs'
local patch = require 'better_git.patch'
local snapshot = require 'ffi.git_snapshot'
local view = require 'better_git.view'
local word_diff = require 'better_git.word_diff'
local M = {}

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
	return e
		and (
			e.layer == 'Recent commits'
			or e.layer == 'Incoming'
			or e.layer == 'Outgoing'
			or e.layer == 'Unpulled from pushRemote'
			or e.layer == 'Unpushed to pushRemote'
			or e.layer == 'Stashes'
		)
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

local function section_label(r, layer)
	if layer == 'Unpulled from pushRemote' and r.push then
		return 'Unpulled from ' .. jobs.display(r.push)
	end
	if layer == 'Unpushed to pushRemote' and r.push then
		return 'Unpushed to ' .. jobs.display(r.push)
	end
	return layer
end

local function matches_filter(v, e)
	if not v.path_filter or v.path_filter == '' or revision(e) then
		return true
	end
	return e.path:find(v.path_filter, 1, true) ~= nil or e.old:find(v.path_filter, 1, true) ~= nil
end

local function build_dir_tree(group)
	local root = { dirs = {}, dir_map = {}, files = {}, all = {} }
	for _, e in ipairs(group) do
		table.insert(root.all, e)
		local parts = vim.split(e.path, '/', { plain = true })
		local node = root
		for i = 1, #parts - 1 do
			local seg = parts[i]
			local child = node.dir_map[seg]
			if not child then
				local dir_path = node.path and (node.path .. '/' .. seg) or seg
				child = { name = seg, path = dir_path, dirs = {}, dir_map = {}, files = {}, all = {} }
				node.dir_map[seg] = child
				table.insert(node.dirs, child)
			end
			table.insert(child.all, e)
			node = child
		end
		table.insert(node.files, e)
	end
	local function sort_node(n)
		table.sort(n.dirs, function(a, b)
			return a.name < b.name
		end)
		table.sort(n.files, function(a, b)
			return a.path < b.path
		end)
		for _, d in ipairs(n.dirs) do
			sort_node(d)
		end
	end
	sort_node(root)
	return root
end

local function render(v)
	local r = v.repo
	local rows = {}
	local function add(text, opts)
		table.insert(rows, vim.tbl_extend('force', { text = text }, opts or {}))
	end
	local root_key = r.bare and 'Bare repo' or 'Worktree'
	local root_text = (r.bare and 'Bare repo  ' or 'Worktree   ') .. jobs.display(r.root)
	add(root_text, {
		spans = {
			{ 0, #root_key, 'BetterGitHeaderKey' },
			{ 11, #root_text, 'BetterGitSectionHeading' },
		},
	})
	local branch_disp = jobs.display(r.branch)
	local head_spans = {
		{ 0, 4, 'BetterGitHeaderKey' },
		{ 11, 11 + #branch_disp, 'BetterGitBranch' },
	}
	local head_tail
	if r.oid == '' then
		head_tail = '(no commits yet)'
		table.insert(head_spans, { 13 + #branch_disp, 13 + #branch_disp + #head_tail, 'Comment' })
	else
		local short = r.oid:sub(1, 10)
		local hs = 13 + #branch_disp
		table.insert(head_spans, { hs, hs + #short, 'BetterGitHash' })
		head_tail = short
		if r.head_summary and r.head_summary ~= '' then
			head_tail = head_tail .. '  ' .. jobs.display(r.head_summary)
		end
	end
	add('Head       ' .. branch_disp .. '  ' .. head_tail, { spans = head_spans })
	local up_spans = { { 0, 8, 'BetterGitHeaderKey' } }
	local up_text = 'Upstream   '
	if r.upstream ~= '' then
		local up_disp = jobs.display(r.upstream)
		table.insert(up_spans, { 11, 11 + #up_disp, 'BetterGitRemote' })
		up_text = up_text .. up_disp
		if r.divergence and r.divergence ~= '' then
			highlights.add_divergence_spans(up_spans, r.divergence, #up_text + 2)
			up_text = up_text .. '  ' .. r.divergence
		end
		if r.upstream_summary and r.upstream_summary ~= '' then
			up_text = up_text .. '  ' .. jobs.display(r.upstream_summary)
		end
	else
		table.insert(up_spans, { 11, 17, 'Comment' })
		up_text = up_text .. '(none)'
	end
	add(up_text, { spans = up_spans })
	if r.push then
		local push_disp = jobs.display(r.push)
		local push_spans = {
			{ 0, 7, 'BetterGitHeaderKey' },
			{ 11, 11 + #push_disp, 'BetterGitRemote' },
		}
		local push_text = 'Push to    ' .. push_disp
		if r.push_divergence and r.push_divergence ~= '' then
			highlights.add_divergence_spans(push_spans, r.push_divergence, #push_text + 2)
			push_text = push_text .. '  ' .. r.push_divergence
		end
		if r.push_summary and r.push_summary ~= '' then
			push_text = push_text .. '  ' .. jobs.display(r.push_summary)
		end
		add(push_text, { spans = push_spans })
	end
	if r.operation ~= 'Clean' then
		add('Operation  ' .. r.operation .. '   <CR> actions', {
			operation = true,
			hl = 'DiagnosticWarn',
			spans = { { 0, 9, 'BetterGitHeaderKey' } },
		})
		if r.progress then
			add('           ' .. jobs.display(r.progress))
		end
	end
	if v.error then
		add('Stale: ' .. jobs.display(v.error) .. '   gr retry', { hl = 'DiagnosticError' })
	end
	if (v.context and v.context ~= 3) or v.ignore_whitespace then
		local flags = {}
		if v.context and v.context ~= 3 then
			table.insert(flags, '-U' .. v.context)
		end
		if v.ignore_whitespace then
			table.insert(flags, '-w')
		end
		add('Diff       ' .. table.concat(flags, ' '), {
			hl = 'Comment',
			spans = { { 0, 4, 'BetterGitHeaderKey' } },
		})
	end
	if v.path_filter then
		add('Filter     ' .. jobs.display(v.path_filter), {
			hl = 'Comment',
			spans = { { 0, 6, 'BetterGitHeaderKey' } },
		})
	end
	local function add_entry_rows(e, indent, parent_id, short_name)
		local key = id(e)
		local name = jobs.display(short_name and vim.fs.basename(e.path) or e.path)
		local renamed = e.old ~= e.path and not revision(e)
		local old_disp
		if renamed then
			old_disp = jobs.display(e.old)
			name = old_disp .. ' -> ' .. name
		end
		local text
		local spans = {}
		if expandable(e) then
			text = ('%s%s %s  %s'):format(indent, v.open[key] and 'v' or '>', e.code, name)
			local badge_off = #indent + 2
			table.insert(spans, { badge_off, badge_off + #e.code, highlights.file_badge(e.code, e.layer) })
			if renamed then
				local arrow = badge_off + #e.code + 2 + #old_disp
				table.insert(spans, { arrow, arrow + 4, 'Comment' })
			end
		elseif revision(e) then
			local short = e.old:sub(1, 10)
			text = ('    %s  %s'):format(short, name)
			table.insert(spans, { 4, 4 + #short, 'BetterGitHash' })
			if e.layer == 'Stashes' then
				local ss, se = name:find '^stash@{%d+}'
				if ss then
					local base = 4 + #short + 2
					table.insert(spans, { base + ss - 1, base + se, 'BetterGitStash' })
				end
			end
		else
			text = ('%s  %s  %s'):format(indent, e.code, name)
			local badge_off = #indent + 2
			table.insert(spans, { badge_off, badge_off + #e.code, highlights.file_badge(e.code, e.layer) })
		end
		add(text, { entry = e, id = key, parent = parent_id, spans = spans })
		local diff = v.diffs[key]
		if v.open[key] and diff then
			local child_indent = indent .. '  '
			local line_indent = indent .. '    '
			if #diff.hunks == 0 then
				add(line_indent .. patch.describe_empty(e, diff.raw), {
					entry = e,
					parent = key,
					hl = 'Comment',
				})
			end
			for h, hunk in ipairs(diff.hunks) do
				local hid = key .. '\0' .. hunk.title
				add(child_indent .. (v.fold[hid] and '> ' or 'v ') .. hunk.title, {
					id = hid,
					parent = key,
					entry = e,
					hunk = h,
					hl = 'BetterGitHunkHeader',
				})
				if not v.fold[hid] then
					local dlines = {}
					for n, line in ipairs(hunk.lines) do
						dlines[n] = jobs.display(line)
					end
					local refine = word_diff.refine_hunk(dlines, #line_indent, v.refine ~= false)
					for n, dline in ipairs(dlines) do
						local mark = dline:sub(1, 1)
						add(line_indent .. dline, {
							id = hid .. '\0' .. n,
							parent = hid,
							entry = e,
							hunk = h,
							n = n,
							hl = mark == '+' and 'BetterGitDiffAdd'
								or mark == '-' and 'BetterGitDiffDelete'
								or 'BetterGitDiffContext',
							spans = refine[n],
						})
					end
				end
			end
		end
	end
	local dirty, raw_dirty = false, false
	for _, layer in ipairs(v.layer and { v.layer } or config.sections) do
		local raw_group = entries(r, layer)
		if #raw_group > 0 then
			local is_rev = revision(raw_group[1])
			raw_dirty = raw_dirty or (not is_rev)
			local group = raw_group
			if v.path_filter and not is_rev then
				group = {}
				for _, e in ipairs(raw_group) do
					if matches_filter(v, e) then
						table.insert(group, e)
					end
				end
			end
			if #group > 0 then
				dirty = dirty or (not is_rev)
				add ''
				local prefix = v.fold[layer] and '> ' or 'v '
				local label = section_label(r, layer)
				local count = (v.path_filter and not is_rev) and (' (' .. #group .. '/' .. #raw_group .. ')')
					or (' (' .. #group .. ')')
				local heading = prefix .. label .. count
				add(heading, {
					layer = layer,
					id = layer,
					spans = {
						{ 0, #prefix + #label, 'BetterGitSectionHeading' },
						{ #prefix + #label, #heading, 'Comment' },
					},
				})
				if not v.fold[layer] then
					if v.tree_mode and not is_rev then
						local function render_tree(node, depth, parent_id)
							local indent = string.rep('  ', depth)
							for _, d in ipairs(node.dirs) do
								local dkey = layer .. '\0dir\0' .. d.path
								local folded = v.dir_fold[dkey] == true
								local marker = folded and '> ' or 'v '
								local dname = jobs.display(d.name) .. '/'
								add(indent .. marker .. dname, {
									id = dkey,
									parent = parent_id,
									dir = d.path,
									dir_layer = layer,
									dir_key = dkey,
									dir_entries = d.all,
									spans = {
										{ #indent + #marker, #indent + #marker + #dname, 'BetterGitSectionHeading' },
									},
								})
								if not folded then
									render_tree(d, depth + 1, dkey)
								end
							end
							for _, e in ipairs(node.files) do
								add_entry_rows(e, indent, parent_id, true)
							end
						end
						render_tree(build_dir_tree(group), 1, layer)
					else
						for _, e in ipairs(group) do
							add_entry_rows(e, '  ', layer, false)
						end
					end
				end
			end
		end
	end
	if not dirty then
		local empty_msg
		if v.path_filter and raw_dirty then
			empty_msg = 'No paths matching ' .. jobs.display(v.path_filter)
		else
			empty_msg = v.layer and ('No ' .. v.layer:lower() .. ' changes')
				or r.bare and 'Bare repository'
				or 'Working tree clean'
		end
		add(empty_msg, { hl = 'Comment' })
	end
	add ''
	add('<Tab> expand   s stage   u unstage   c commit   ? actions   q back', { hl = 'Comment' })
	view.render(v, rows)
end

local function diff_opts(v)
	return { context = v.context or 3, ignore_whitespace = v.ignore_whitespace == true }
end

local function load_diff(v, e, generation)
	local key = id(e)
	local raw = patch.read(v.repo, e, diff_opts(v))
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
	local function append_commits(layer, output)
		if output and output.code == 0 then
			for _, line in ipairs(jobs.lines(output.stdout)) do
				local oid, subject = line:match '^(%x+) (.*)$'
				if oid then
					table.insert(repo.entries, { layer = layer, old = oid, path = subject, code = '*' })
				end
			end
		end
	end
	if repo.oid ~= '' then
		for _, e in ipairs(repo.entries) do
			if e.layer == 'Recent commits' and e.old == repo.oid then
				repo.head_summary = e.path
				break
			end
		end
	end
	local wave1, idx1 = {}, {}
	local function queue1(key, args)
		table.insert(wave1, { args = args, opts = { allow_failure = true } })
		idx1[key] = #wave1
	end
	if repo.oid ~= '' and not repo.head_summary then
		queue1('head_log', { 'log', '-1', '--format=%s', 'HEAD' })
	end
	queue1('stashes', { 'stash', 'list', '-n50', '--format=%H%x00%gd%x00%gd %s' })
	if repo.upstream ~= '' then
		queue1('incoming', { 'log', '-n50', '--format=%H %s', 'HEAD..@{upstream}' })
		queue1('outgoing', { 'log', '-n50', '--format=%H %s', '@{upstream}..HEAD' })
		queue1('up_log', { 'log', '-1', '--format=%s', '@{upstream}' })
	end
	queue1('push', { 'rev-parse', '--abbrev-ref', '--symbolic-full-name', '@{push}' })
	local res1 = jobs.git_all(repo, wave1)
	if v.generation ~= generation or not api.nvim_buf_is_valid(v.buf) then
		return
	end
	if idx1.head_log then
		local head_log = res1[idx1.head_log]
		if head_log.code == 0 then
			repo.head_summary = vim.trim(head_log.stdout)
		end
	end
	local stashes = res1[idx1.stashes]
	if stashes.code == 0 then
		for _, line in ipairs(jobs.lines(stashes.stdout)) do
			local oid, selector, label = line:match '^(%x+)%z(.-)%z(.*)$'
			if oid then
				table.insert(repo.entries, {
					layer = 'Stashes',
					old = oid,
					path = label,
					code = '*',
					selector = selector,
				})
			end
		end
	end
	if repo.upstream ~= '' then
		append_commits('Incoming', res1[idx1.incoming])
		append_commits('Outgoing', res1[idx1.outgoing])
		local up_log = res1[idx1.up_log]
		if up_log.code == 0 then
			repo.upstream_summary = vim.trim(up_log.stdout)
		end
	end
	local push = res1[idx1.push]
	if push.code == 0 then
		repo.push = vim.trim(push.stdout)
		if repo.push ~= '' and repo.push ~= repo.upstream then
			local res2 = jobs.git_all(repo, {
				{ args = { 'log', '-n50', '--format=%H %s', 'HEAD..@{push}' }, opts = { allow_failure = true } },
				{ args = { 'log', '-n50', '--format=%H %s', '@{push}..HEAD' }, opts = { allow_failure = true } },
				{ args = { 'rev-list', '--left-right', '--count', 'HEAD...@{push}' }, opts = { allow_failure = true } },
				{ args = { 'log', '-1', '--format=%s', '@{push}' }, opts = { allow_failure = true } },
			})
			if v.generation ~= generation or not api.nvim_buf_is_valid(v.buf) then
				return
			end
			append_commits('Unpulled from pushRemote', res2[1])
			append_commits('Unpushed to pushRemote', res2[2])
			local counts = res2[3]
			if counts.code == 0 then
				local ahead, behind = vim.trim(counts.stdout):match '^(%d+)%s+(%d+)$'
				if ahead then
					repo.push_divergence = ('+%s -%s'):format(ahead, behind)
				end
			end
			local push_log = res2[4]
			if push_log.code == 0 then
				repo.push_summary = vim.trim(push_log.stdout)
			end
		end
	end
	if v.generation ~= generation or not api.nvim_buf_is_valid(v.buf) then
		return
	end
	local next_view = {
		repo = repo,
		generation = generation,
		diffs = {},
		context = v.context,
		ignore_whitespace = v.ignore_whitespace,
	}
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
	if row.dir_key then
		v.dir_fold[row.dir_key] = not v.dir_fold[row.dir_key]
	elseif row.layer then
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
	if not row or not (row.entry or row.layer or row.dir_entries) then
		return
	end
	local repo = v.repo
	if row.entry and row.entry.layer == 'Stashes' and (action == 'apply' or action == 'pop' or action == 'discard') then
		assert(not visual and first == last, 'Select a single stash')
		local selector = row.entry.selector or row.entry.path:match '^(stash@{%d+})'
		local oid = row.entry.old
		assert(selector and selector ~= '' and oid and oid ~= '', 'Invalid stash entry')
		if action == 'discard' then
			if not confirm('Drop ' .. selector .. ' (' .. jobs.display(row.entry.path) .. ')?') then
				return
			end
		elseif not M.saved(repo) then
			return
		end
		return jobs.transaction(repo, function()
			local check = jobs.git(repo, { 'rev-parse', '--verify', selector }, { allow_failure = true })
			assert(
				check.code == 0 and vim.trim(check.stdout) == oid,
				'The stash list changed. Refresh and select again.'
			)
			if action == 'apply' then
				jobs.git(repo, { 'stash', 'apply', '--index', oid }, { write = true })
			elseif action == 'pop' then
				jobs.git(repo, { 'stash', 'pop', '--index', selector }, { write = true })
			else
				jobs.git(repo, { 'stash', 'drop', selector }, { write = true })
			end
		end)
	end
	local layer = row.layer or row.dir_layer or row.entry.layer
	local stage = action == 'stage'
	assert(
		(stage and vim.tbl_contains({ 'Unstaged', 'Untracked', 'Conflicts' }, layer))
			or ((action == 'unstage' or action == 'reverse' or action == 'apply') and layer == 'Staged')
			or (action == 'discard' and vim.tbl_contains({ 'Unstaged', 'Untracked', 'Staged' }, layer)),
		'Action unavailable in ' .. layer
	)
	if
		v.ignore_whitespace
		and (row.hunk or action == 'apply' or action == 'reverse' or (action == 'discard' and layer == 'Staged'))
	then
		error('Disable ignore-whitespace (w) before partial or patch-based actions', 0)
	end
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
			return patch.apply(
				repo,
				row.entry,
				diff.raw,
				row.hunk,
				nil,
				nil,
				action,
				endrow.hunk,
				{ context = v.context }
			)
		end
		local partial = (first ~= last or visual) and row.n ~= nil
		assert(row.n or not endrow.n or endrow.n == #diff.hunks[row.hunk].lines, 'Select changed lines inside the hunk')
		if partial then
			assert(row.n and endrow.n, 'Select changed lines inside one hunk')
		end
		return patch.apply(
			repo,
			row.entry,
			diff.raw,
			row.hunk,
			partial and row.n,
			partial and endrow.n,
			action,
			nil,
			{ context = v.context }
		)
	end
	local files = {}
	if row.layer then
		assert(first == last, 'Select sibling files within one section')
		for _, e in ipairs(entries(repo, layer)) do
			if matches_filter(v, e) then
				table.insert(files, e)
			end
		end
	else
		local seen_entries = {}
		for i = first, last do
			local target = v.rows[i]
			if target and target.dir_entries then
				assert(target.dir_layer == layer, 'Select whole sibling files')
				for _, e in ipairs(target.dir_entries) do
					local k = id(e)
					if not seen_entries[k] then
						seen_entries[k] = true
						table.insert(files, e)
					end
				end
			else
				assert(
					target and target.entry and target.entry.layer == layer and not target.hunk,
					'Select whole sibling files'
				)
				local k = id(target.entry)
				if not seen_entries[k] then
					seen_entries[k] = true
					table.insert(files, target.entry)
				end
			end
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
			RevertSequence = 'Revert',
			CherryPick = 'Cherry-pick',
			CherryPickSequence = 'Cherry-pick',
			Bisect = 'Bisect',
			ApplyMailbox = 'Patches',
			ApplyMailboxOrRebase = 'Rebase',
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
	v.open, v.diffs, v.generation, v.refine = {}, {}, 0, true
	v.context, v.ignore_whitespace = 3, false
	v.tree_mode, v.dir_fold, v.path_filter = false, {}, nil
	local function reload_diffs()
		v.diffs = {}
		v.generation = v.generation + 1
		local generation = v.generation
		for _, e in ipairs(v.repo.entries) do
			if v.generation ~= generation or not api.nvim_buf_is_valid(v.buf) then
				return
			end
			if v.open[id(e)] and not v.fold[e.layer] then
				load_diff(v, e, generation)
			end
		end
		if v.generation == generation and api.nvim_buf_is_valid(v.buf) then
			render(v)
		end
	end
	v.toggle_refine = function()
		v.refine = not v.refine
		render(v)
	end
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
	for key, action in pairs { s = 'stage', u = 'unstage', x = 'discard', a = 'apply', p = 'pop', R = 'reverse' } do
		bind(key, function()
			M.action(v, action)
		end)
		view.bind(v, key, function()
			M.action(v, action, true)
		end, 'x')
	end
	bind('+', function()
		v.context = v.context + 3
		reload_diffs()
	end)
	bind('-', function()
		local next_ctx = math.max(0, v.context - 3)
		if next_ctx ~= v.context then
			v.context = next_ctx
			reload_diffs()
		end
	end)
	bind('0', function()
		if v.context ~= 3 then
			v.context = 3
			reload_diffs()
		end
	end)
	bind('w', function()
		v.ignore_whitespace = not v.ignore_whitespace
		reload_diffs()
	end)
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
				if eligible and matches_filter(v, e) then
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
		if v.tree_mode and level >= 2 and not file then
			for dkey in pairs(v.dir_fold) do
				local dlayer = dkey:match '^(.-)%zdir%z'
				if not layer_filter or (dlayer and layer_filter(dlayer)) then
					v.dir_fold[dkey] = false
				end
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
		if marker == m.column and (row.layer or row.entry or row.dir_key) and not row.n then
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
			local raw = patch.read(v.repo, e, diff_opts(v))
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
	bind('g/', function()
		local value = jobs.input('Filter paths (empty clears): ', v.path_filter or '')
		if value ~= nil then
			v.path_filter = value ~= '' and value or nil
			render(v)
		end
	end)
	bind('`', function()
		v.tree_mode = not v.tree_mode
		render(v)
	end)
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
