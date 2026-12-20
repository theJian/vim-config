local api = vim.api
local jobs = require 'better_git.jobs'
local patch = require 'better_git.patch'
local rewrite = require 'better_git.rewrite'
local status = require 'better_git.status'
local view = require 'better_git.view'
local M = {}

local states = {}

local function emit_changed(repo)
	api.nvim_exec_autocmds('User', { pattern = 'BetterGitPatchChanged', data = { common = repo.common } })
end

local function has_any(state)
	return state ~= nil and #state.order > 0
end

local function ensure_state(repo, rev)
	local s = states[repo.common]
	if s and has_any(s) and s.rev ~= rev then
		local msg = ('Replace existing custom patch from %s with changes from %s?'):format(
			s.rev:sub(1, 10),
			rev:sub(1, 10)
		)
		if jobs.choose(msg, { 'Cancel', 'Replace' }) ~= 'Replace' then
			return nil
		end
		s = nil
	end
	if not s then
		s = { rev = rev, files = {}, order = {} }
		states[repo.common] = s
	end
	return s
end

local function ensure_file(state, file)
	local f = state.files[file.path]
	if not f then
		f = {
			path = file.path,
			old = file.old,
			raw = file.raw,
			hunks = file.hunks or {},
			whole_file = false,
			hunk_lines = {},
		}
		state.files[file.path] = f
		table.insert(state.order, file.path)
	end
	return f
end

local function prune_file(repo, state, path)
	local f = state.files[path]
	if f and not f.whole_file and next(f.hunk_lines) == nil then
		state.files[path] = nil
		for i, p in ipairs(state.order) do
			if p == path then
				table.remove(state.order, i)
				break
			end
		end
	end
	if #state.order == 0 then
		states[repo.common] = nil
	end
end

local function changed_line_indices(hunk)
	local out = {}
	for i, line in ipairs(hunk.lines) do
		local mark = line:sub(1, 1)
		if mark == '+' or mark == '-' then
			table.insert(out, i)
		end
	end
	return out
end

local function is_hunk_full(file_hunk, set)
	if not set then
		return false
	end
	for _, i in ipairs(changed_line_indices(file_hunk)) do
		if not set[i] then
			return false
		end
	end
	return #changed_line_indices(file_hunk) > 0
end

local function is_file_full(f)
	if f.whole_file then
		return true
	end
	if #f.hunks == 0 then
		return false
	end
	for hi, h in ipairs(f.hunks) do
		if not is_hunk_full(h, f.hunk_lines[hi]) then
			return false
		end
	end
	return true
end

---Clear the active custom patch builder state for `repo`.
---@param repo table
function M.clear(repo)
	states[repo.common] = nil
	emit_changed(repo)
end

---Return true when `repo` has at least one marked item in the custom patch builder.
---@param repo table
---@return boolean
function M.has_patch(repo)
	return has_any(states[repo.common])
end

local function get_file(repo, rev, path)
	local s = states[repo.common]
	if not s or s.rev ~= rev then
		return nil
	end
	return s.files[path]
end

---Return true when `path` in commit `rev` has marked changes in the patch builder.
---@param repo table
---@param rev string
---@param path string
---@return boolean
function M.has_file(repo, rev, path)
	return get_file(repo, rev, path) ~= nil
end

---Return true when hunk `hunk_idx` of `path` in `rev` has marked changes.
---@param repo table
---@param rev string
---@param path string
---@param hunk_idx integer
---@return boolean
function M.has_hunk(repo, rev, path, hunk_idx)
	local f = get_file(repo, rev, path)
	return f ~= nil and f.hunk_lines[hunk_idx] ~= nil
end

---Return true when hunk line `line_idx` of `path` hunk `hunk_idx` in `rev` is marked.
---@param repo table
---@param rev string
---@param path string
---@param hunk_idx integer
---@param line_idx integer
---@return boolean
function M.has_line(repo, rev, path, hunk_idx, line_idx)
	local f = get_file(repo, rev, path)
	local set = f and f.hunk_lines[hunk_idx]
	return set ~= nil and set[line_idx] == true
end

---Return the list of file paths referenced by the active custom patch.
---@param repo table
---@return string[]
function M.paths(repo)
	local s = states[repo.common]
	if not s then
		return {}
	end
	local out, seen = {}, {}
	for _, path in ipairs(s.order) do
		local f = s.files[path]
		if f then
			for _, p in ipairs(patch.paths(f)) do
				if not seen[p] then
					seen[p] = true
					table.insert(out, p)
				end
			end
		end
	end
	return out
end

---Toggle all hunks (or whole-file patch) of `file` for commit `rev`.
---@param repo table
---@param rev string
---@param file table
function M.toggle_file(repo, rev, file)
	local state = ensure_state(repo, rev)
	if not state then
		return
	end
	local f = ensure_file(state, file)
	if #f.hunks == 0 then
		f.whole_file = not f.whole_file
	elseif is_file_full(f) then
		f.hunk_lines = {}
	else
		for hi, h in ipairs(f.hunks) do
			local set = {}
			for _, li in ipairs(changed_line_indices(h)) do
				set[li] = true
			end
			if next(set) then
				f.hunk_lines[hi] = set
			end
		end
	end
	prune_file(repo, state, file.path)
	emit_changed(repo)
end

---Toggle one hunk of `file` for commit `rev`.
---@param repo table
---@param rev string
---@param file table
---@param hunk_idx integer
function M.toggle_hunk(repo, rev, file, hunk_idx)
	local state = ensure_state(repo, rev)
	if not state then
		return
	end
	local f = ensure_file(state, file)
	if f.hunk_lines[hunk_idx] then
		f.hunk_lines[hunk_idx] = nil
	else
		local hunk = assert(f.hunks[hunk_idx], 'Hunk no longer present')
		local set = {}
		for _, li in ipairs(changed_line_indices(hunk)) do
			set[li] = true
		end
		if next(set) then
			f.hunk_lines[hunk_idx] = set
		end
	end
	prune_file(repo, state, file.path)
	emit_changed(repo)
end

---Toggle changed lines `[first, last]` inside `hunk_idx` of `file` for commit `rev`.
---@param repo table
---@param rev string
---@param file table
---@param hunk_idx integer
---@param first integer
---@param last integer
function M.toggle_lines(repo, rev, file, hunk_idx, first, last)
	patch.select(file.raw, hunk_idx, first, last, false)
	local state = ensure_state(repo, rev)
	if not state then
		return
	end
	local f = ensure_file(state, file)
	local hunk = assert(f.hunks[hunk_idx], 'Hunk no longer present')
	local set = f.hunk_lines[hunk_idx] or {}
	local range_indices = {}
	local all_marked = true
	for i = first, last do
		local line = hunk.lines[i]
		local mark = line and line:sub(1, 1)
		if mark == '+' or mark == '-' then
			table.insert(range_indices, i)
			if not set[i] then
				all_marked = false
			end
		end
	end
	if all_marked then
		for _, i in ipairs(range_indices) do
			set[i] = nil
		end
	else
		for _, i in ipairs(range_indices) do
			set[i] = true
		end
	end
	f.hunk_lines[hunk_idx] = next(set) and set or nil
	prune_file(repo, state, file.path)
	emit_changed(repo)
end

local function count_hunk_lines(lines)
	local old_count, new_count = 0, 0
	for _, line in ipairs(lines) do
		local mark = line:sub(1, 1)
		if mark ~= '\\' then
			if mark ~= '+' then
				old_count = old_count + 1
			end
			if mark ~= '-' then
				new_count = new_count + 1
			end
		end
	end
	return old_count, new_count
end

local function build_file_patch(f, reverse)
	if is_file_full(f) then
		return f.raw
	end
	local out_lines, header_written = {}, false
	local cum_delta = 0
	for hi = 1, #f.hunks do
		local set = f.hunk_lines[hi]
		if set then
			local arg
			if not is_hunk_full(f.hunks[hi], set) then
				arg = set
			end
			local piece = patch.select(f.raw, hi, arg, nil, reverse)
			local hdr, phunks = patch.parse(piece)
			local ph = phunks[1]
			if not header_written then
				vim.list_extend(out_lines, hdr)
				header_written = true
			end
			local old_count, new_count = count_hunk_lines(ph.lines)
			local old_start, new_start = f.hunks[hi].old, f.hunks[hi].new
			if old_count > 0 and new_count > 0 then
				if reverse then
					old_start = new_start - cum_delta
				else
					new_start = old_start + cum_delta
				end
			else
				old_start, new_start = ph.old, ph.new
			end
			cum_delta = cum_delta + (new_count - old_count)
			table.insert(out_lines, ('@@ -%d,%d +%d,%d @@'):format(old_start, old_count, new_start, new_count))
			vim.list_extend(out_lines, ph.lines)
		end
	end
	return #out_lines > 0 and (table.concat(out_lines, '\n') .. '\n') or ''
end

---Build the combined unified diff for all marked changes in `repo`.
---@param repo table
---@param reverse? boolean When true, keep skipped additions as context for `--reverse`.
---@return string
function M.build(repo, reverse)
	local s = assert(states[repo.common], 'No custom patch built yet')
	assert(#s.order > 0, 'No custom patch built yet')
	local parts = {}
	for _, path in ipairs(s.order) do
		local f = s.files[path]
		if f then
			local part = build_file_patch(f, reverse == true)
			if part ~= '' then
				table.insert(parts, part)
			end
		end
	end
	return table.concat(parts)
end

local function head(repo)
	return vim.trim(jobs.git(repo, { 'rev-parse', '--verify', 'HEAD' }).stdout)
end

local function has_rebase_dir(repo)
	return vim.uv.fs_stat(repo.gitdir .. '/rebase-merge') ~= nil
		or vim.uv.fs_stat(repo.gitdir .. '/rebase-apply') ~= nil
end

local function read_commit_meta(repo, rev)
	local raw = jobs.git(
		repo,
		{ 'log', '-1', '--format=%P%x00%an%x00%ae%x00%aI%x00%s%x00%B', '--end-of-options', rev }
	).stdout
	raw = raw:gsub('\n$', '')
	local parts = vim.split(raw, '\0', { plain = true })
	local parents = vim.split(parts[1] or '', ' ', { plain = true, trimempty = true })
	assert(#parents <= 1, 'Choose a non-merge commit')
	return {
		parent = parents[1],
		author_name = parts[2] or '',
		author_email = parts[3] or '',
		author_date = parts[4] or '',
		subject = parts[5] or '',
		message = parts[6] or '',
	}
end

local function build_minus_commit(repo, source_rev, reverse_patch, meta)
	local tmp_idx = vim.fn.tempname()
	local ok, result = pcall(function()
		jobs.git(repo, { 'read-tree', source_rev }, { env = { GIT_INDEX_FILE = tmp_idx } })
		jobs.git(
			repo,
			{ 'apply', '--reverse', '--cached', '--whitespace=nowarn' },
			{ stdin = reverse_patch, env = { GIT_INDEX_FILE = tmp_idx } }
		)
		local tree_minus = vim.trim(jobs.git(repo, { 'write-tree' }, { env = { GIT_INDEX_FILE = tmp_idx } }).stdout)
		local args = { 'commit-tree', tree_minus }
		if meta.parent then
			vim.list_extend(args, { '-p', meta.parent })
		end
		return vim.trim(jobs.git(repo, args, {
			stdin = meta.message,
			env = {
				GIT_AUTHOR_NAME = meta.author_name,
				GIT_AUTHOR_EMAIL = meta.author_email,
				GIT_AUTHOR_DATE = meta.author_date,
			},
		}).stdout)
	end)
	vim.fn.delete(tmp_idx)
	if not ok then
		error(result, 0)
	end
	return result
end

local function rebase_onto(repo, onto_rev, upstream_rev)
	local args = { 'rebase', '--autostash', '--rebase-merges', '--empty=keep' }
	local uflag = rewrite.update_refs_flag(repo)
	if uflag then
		table.insert(args, uflag)
	end
	vim.list_extend(args, { '--onto', onto_rev, upstream_rev })
	local ok, res = pcall(jobs.git, repo, args, { write = true, editor = true })
	if not ok then
		if has_rebase_dir(repo) then
			jobs.git(repo, { 'rebase', '--abort' }, { write = true, allow_failure = true })
		end
		error(res, 0)
	end
	return res
end

local function pick_line_index(lines, oid)
	for i, line in ipairs(lines) do
		local verb, id = line:match '^(%S+)%s+(%x+)%f[%s%z]'
		if (verb == 'p' or verb == 'pick') and id and vim.startswith(oid, id) then
			return i
		end
	end
	error('Selected commit is absent from the rebase todo', 0)
end

local function first_parent_dist(repo, rev, original)
	local res = jobs.git(
		repo,
		{ 'rev-list', '--first-parent', '--count', rev .. '..' .. original },
		{ allow_failure = true }
	)
	return res.code == 0 and tonumber(vim.trim(res.stdout)) or nil
end

local function resolve_at_dist(repo, dist)
	if not dist then
		return head(repo)
	end
	local res = jobs.git(repo, { 'rev-parse', '--verify', 'HEAD~' .. dist }, { allow_failure = true })
	return res.code == 0 and vim.trim(res.stdout) or head(repo)
end

local function drop_from_source(repo, source_rev, reverse_patch)
	local original = head(repo)
	jobs.git(repo, { 'merge-base', '--is-ancestor', source_rev, original })
	local meta = read_commit_meta(repo, source_rev)
	local dist = first_parent_dist(repo, source_rev, original)
	local commit_minus = build_minus_commit(repo, source_rev, reverse_patch, meta)
	rebase_onto(repo, commit_minus, source_rev)
	return resolve_at_dist(repo, dist)
end

local function op_drop(repo, rev, on_update)
	if
		jobs.choose('Drop custom patch from ' .. rev:sub(1, 10) .. '?', { 'Cancel', 'Drop' }) ~= 'Drop'
		or not status.saved(repo, M.paths(repo))
	then
		return
	end
	local reverse_patch = M.build(repo, true)
	local new_rev = jobs.transaction(repo, function()
		return drop_from_source(repo, rev, reverse_patch)
	end)
	M.clear(repo)
	if on_update and new_rev then
		on_update(new_rev)
	end
	vim.notify('Dropped custom patch from ' .. rev:sub(1, 10))
end

local function op_move_to_worktree(repo, rev, on_update)
	if
		jobs.choose('Move custom patch from ' .. rev:sub(1, 10) .. ' to worktree?', { 'Cancel', 'Move' }) ~= 'Move'
		or not status.saved(repo, M.paths(repo))
	then
		return
	end
	local forward_patch = M.build(repo, false)
	local reverse_patch = M.build(repo, true)
	local new_rev = jobs.transaction(repo, function()
		local rewritten = drop_from_source(repo, rev, reverse_patch)
		jobs.git(repo, { 'apply', '--whitespace=nowarn' }, { write = true, stdin = forward_patch })
		return rewritten
	end)
	M.clear(repo)
	if on_update and new_rev then
		on_update(new_rev)
	end
	vim.notify 'Moved custom patch to worktree'
end

local function op_split(repo, rev, on_update)
	local original = head(repo)
	jobs.git(repo, { 'merge-base', '--is-ancestor', rev, original })
	local meta = read_commit_meta(repo, rev)
	local message = jobs.input('Message for split commit: ', 'split: ' .. meta.subject)
	if message == nil then
		return
	end
	assert(vim.trim(message) ~= '', 'Commit message cannot be empty')
	if not status.saved(repo, M.paths(repo)) then
		return
	end
	local reverse_patch = M.build(repo, true)
	local new_rev = jobs.transaction(repo, function()
		assert(head(repo) == original, 'HEAD changed during confirmation')
		local dist = first_parent_dist(repo, rev, original)
		local commit_a = build_minus_commit(repo, rev, reverse_patch, meta)
		local orig_tree = vim.trim(jobs.git(repo, { 'rev-parse', rev .. '^{tree}' }).stdout)
		local commit_b = vim.trim(jobs.git(repo, { 'commit-tree', orig_tree, '-p', commit_a }, {
			stdin = message,
			env = {
				GIT_AUTHOR_NAME = meta.author_name,
				GIT_AUTHOR_EMAIL = meta.author_email,
				GIT_AUTHOR_DATE = meta.author_date,
			},
		}).stdout)
		rebase_onto(repo, commit_b, rev)
		return resolve_at_dist(repo, dist and (dist + 1) or nil)
	end)
	M.clear(repo)
	if on_update and new_rev then
		on_update(new_rev)
	end
	vim.notify 'Split custom patch into new commit'
end

local function choose_destination_commit(repo, source_rev)
	local items, labels = {}, {}
	local raw = jobs.git(repo, { 'log', '-n', '50', '--no-merges', '--format=%H%x00%h %s', 'HEAD' }).stdout
	for _, line in ipairs(jobs.lines(raw)) do
		local oid, desc = line:match '^(%x+)%z(.*)$'
		if oid and oid ~= source_rev then
			table.insert(items, oid)
			labels[oid] = desc
		end
	end
	table.insert(items, 'Enter revision...')
	local chosen = jobs.choose('Move patch to commit', items, function(item)
		return jobs.display(labels[item] or item)
	end)
	if not chosen then
		return nil
	end
	if chosen == 'Enter revision...' then
		local input_rev = jobs.input 'Destination commit: '
		if not input_rev or input_rev == '' then
			return nil
		end
		chosen = input_rev
	end
	return vim.trim(jobs.git(repo, { 'rev-parse', '--verify', '--end-of-options', chosen .. '^{commit}' }).stdout)
end

local function op_move_to_commit(repo, rev, on_update)
	local dest_oid = choose_destination_commit(repo, rev)
	if not dest_oid then
		return
	end
	assert(dest_oid ~= rev, 'Choose a different commit from source')
	local original = head(repo)
	jobs.git(repo, { 'merge-base', '--is-ancestor', rev, original })
	jobs.git(repo, { 'merge-base', '--is-ancestor', dest_oid, original })
	local src_meta = read_commit_meta(repo, rev)
	local dest_meta = read_commit_meta(repo, dest_oid)
	local prompt = ('Move custom patch from %s to %s?'):format(rev:sub(1, 10), dest_oid:sub(1, 10))
	if jobs.choose(prompt, { 'Cancel', 'Move' }) ~= 'Move' or not status.saved(repo, M.paths(repo)) then
		return
	end
	local reverse_patch = M.build(repo, true)
	local new_rev = jobs.transaction(repo, function()
		assert(head(repo) == original, 'HEAD changed during confirmation')
		local dist = first_parent_dist(repo, rev, original)
		local commit_minus = build_minus_commit(repo, rev, reverse_patch, src_meta)
		local orig_tree = vim.trim(jobs.git(repo, { 'rev-parse', rev .. '^{tree}' }).stdout)
		local patch_commit = vim.trim(
			jobs.git(repo, { 'commit-tree', orig_tree, '-p', commit_minus, '-m', 'custom patch' }).stdout
		)
		local base
		local src_before_dest = jobs.git(repo, { 'merge-base', '--is-ancestor', rev, dest_oid }, {
			allow_failure = true,
		}).code == 0
		local dest_before_src = jobs.git(repo, { 'merge-base', '--is-ancestor', dest_oid, rev }, {
			allow_failure = true,
		}).code == 0
		if dest_before_src then
			base = dest_meta.parent
		elseif src_before_dest then
			base = src_meta.parent
		else
			local mb = vim.trim(jobs.git(repo, { 'merge-base', rev, dest_oid }).stdout)
			base = mb ~= '' and mb or nil
		end
		local args = { 'rebase', '-i', '--rebase-merges', '--autostash', '--empty=keep' }
		local uflag = rewrite.update_refs_flag(repo)
		if uflag then
			table.insert(args, uflag)
		end
		vim.list_extend(args, { '--no-autosquash', base or '--root' })
		local sequence = function(lines)
			local s_idx = pick_line_index(lines, rev)
			local d_idx = pick_line_index(lines, dest_oid)
			lines[s_idx] = 'pick ' .. commit_minus
			table.insert(lines, d_idx + 1, 'fixup ' .. patch_commit)
			return lines
		end
		local ok, err = pcall(jobs.git, repo, args, {
			write = true,
			editor = true,
			sequence = sequence,
			accept_sequence = true,
		})
		if not ok then
			if has_rebase_dir(repo) then
				jobs.git(repo, { 'rebase', '--abort' }, { write = true, allow_failure = true })
			end
			error(err, 0)
		end
		return resolve_at_dist(repo, dist)
	end)
	M.clear(repo)
	if on_update and new_rev then
		on_update(new_rev)
	end
	vim.notify(('Moved custom patch from %s to %s'):format(rev:sub(1, 10), dest_oid:sub(1, 10)))
end

---Open the custom patch builder action menu for `repo` (from Revision `rev`).
---@param repo table
---@param rev? string
---@param on_update? fun(new_rev: string)
function M.menu(repo, rev, on_update)
	local s = states[repo.common]
	if not has_any(s) then
		local choice = jobs.choose('No patch built yet (mark with m)', { 'Cancel', 'Reset patch' })
		if choice == 'Reset patch' then
			M.clear(repo)
		end
		return
	end
	local source_rev = s.rev or rev
	local items = {
		'Inspect patch',
		'Apply to worktree',
		'Reverse-apply to worktree',
		'Drop from source commit',
		'Move to worktree',
		'Split into new commit',
		'Move to another commit',
		'Reset patch',
	}
	local choice = jobs.choose(('Custom patch (%s, %d file(s))'):format(source_rev:sub(1, 10), #s.order), items)
	if not choice then
		return
	end
	if choice == 'Inspect patch' then
		return view.text(repo, 'Custom patch', M.build(repo, false))
	elseif choice == 'Apply to worktree' then
		if
			jobs.choose('Apply custom patch to worktree?', { 'Cancel', 'Apply' }) ~= 'Apply'
			or not status.saved(repo, M.paths(repo))
		then
			return
		end
		local text = M.build(repo, false)
		jobs.transaction(repo, function()
			jobs.git(repo, { 'apply', '--whitespace=nowarn' }, { write = true, stdin = text })
		end)
		vim.notify 'Applied custom patch to worktree'
	elseif choice == 'Reverse-apply to worktree' then
		if
			jobs.choose('Reverse-apply custom patch to worktree?', { 'Cancel', 'Reverse' }) ~= 'Reverse'
			or not status.saved(repo, M.paths(repo))
		then
			return
		end
		local text = M.build(repo, true)
		jobs.transaction(repo, function()
			jobs.git(repo, { 'apply', '--reverse', '--whitespace=nowarn' }, { write = true, stdin = text })
		end)
		vim.notify 'Reverse-applied custom patch to worktree'
	elseif choice == 'Drop from source commit' then
		return op_drop(repo, source_rev, on_update)
	elseif choice == 'Move to worktree' then
		return op_move_to_worktree(repo, source_rev, on_update)
	elseif choice == 'Split into new commit' then
		return op_split(repo, source_rev, on_update)
	elseif choice == 'Move to another commit' then
		return op_move_to_commit(repo, source_rev, on_update)
	elseif choice == 'Reset patch' then
		M.clear(repo)
	end
end

return M
