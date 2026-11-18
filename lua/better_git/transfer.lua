local jobs = require 'better_git.jobs'
local M = {}

local function checked(repo, rev)
	return vim.trim(jobs.git(repo, { 'rev-parse', '--verify', '--end-of-options', rev .. '^{commit}' }).stdout)
end

function M.spin(repo, name, stay)
	local branch = vim.trim(jobs.git(repo, { 'symbolic-ref', '--short', 'HEAD' }).stdout)
	local head = checked(repo, 'HEAD')
	local function upstream_tip()
		local r = jobs.git(repo, { 'rev-parse', '--verify', '@{upstream}' }, { allow_failure = true })
		return r.code == 0 and vim.trim(r.stdout) or nil
	end
	local upstream = upstream_tip()
	local base = upstream and vim.trim(jobs.git(repo, { 'merge-base', head, upstream }).stdout) or head
	local dirty = jobs.git(repo, { 'status', '--porcelain', '-z' }).stdout ~= ''
	local msg = ('Create %s at %s and move %s to %s?'):format(name, head:sub(1, 10), branch, base:sub(1, 10))
	if jobs.choose(msg, { 'Cancel', 'Run' }) ~= 'Run' then
		return
	end
	jobs.transaction(repo, function()
		assert(checked(repo, 'HEAD') == head and upstream_tip() == upstream, 'Branch changed; review again')
		jobs.git(repo, { 'switch', '-c', name, '--track', branch }, { write = true })
		jobs.git(repo, { 'update-ref', '-m', 'Better Git spin', 'refs/heads/' .. branch, base, head }, { write = true })
		if stay and not dirty then
			jobs.git(repo, { 'switch', branch }, { write = true })
		end
	end)
end

function M.move(repo, source, target, range, finish, create)
	assert(source ~= target, 'Choose two different branches')
	local source_tip = checked(repo, 'refs/heads/' .. source)
	local target_tip = not create and checked(repo, 'refs/heads/' .. target)
	local ids
	if type(range) == 'table' then
		ids = vim.fn.reverse(vim.list_slice(range))
	elseif range:find('..', 1, true) then
		ids = jobs.lines(jobs.git(repo, { 'rev-list', '--reverse', range, '--' }).stdout)
	else
		ids = { checked(repo, range) }
	end
	assert(#ids > 0, 'Empty commit selection')
	local parent = checked(repo, ids[1] .. '^')
	target_tip = target_tip or parent
	local previous = parent
	for _, id in ipairs(ids) do
		local parents = vim.trim(jobs.git(repo, { 'show', '-s', '--format=%P', id }).stdout)
		assert(parents == previous, 'Choose contiguous non-merge commits')
		previous = id
	end
	jobs.git(repo, { 'merge-base', '--is-ancestor', previous, source_tip })
	local msg = ('Move %d commits %s..%s from %s to %s?'):format(
		#ids,
		parent:sub(1, 8),
		previous:sub(1, 8),
		source,
		target
	)
	if jobs.choose(msg, { 'Cancel', 'Move commits' }) ~= 'Move commits' then
		return
	end
	jobs.transaction(repo, function()
		assert(
			checked(repo, 'refs/heads/' .. source) == source_tip
				and (create or checked(repo, 'refs/heads/' .. target) == target_tip),
			'Branch tips changed'
		)
		jobs.git(repo, create and { 'switch', '-c', target, target_tip } or { 'switch', target }, { write = true })
		local copy = jobs.git(
			repo,
			vim.list_extend({ 'cherry-pick' }, ids),
			{ write = true, editor = true, allow_failure = true }
		)
		assert(copy.code == 0, copy.stderr .. '\nSource branch still contains the selected commits.')
		assert(
			checked(repo, 'refs/heads/' .. source) == source_tip,
			'Source branch moved. Copied commits are on ' .. target
		)
		jobs.git(repo, { 'switch', source }, { write = true })
		if previous == source_tip then
			jobs.git(repo, { 'reset', '--keep', parent }, { write = true })
		else
			jobs.git(repo, { 'rebase', '--onto', parent, previous }, { write = true, editor = true })
		end
		if finish ~= source then
			jobs.git(repo, { 'switch', finish }, { write = true })
		end
	end)
end

function M.merge_and_remove(repo, source, target)
	assert(source ~= target, 'Choose two different branches')
	local src, dest = 'refs/heads/' .. source, 'refs/heads/' .. target
	local a, b = checked(repo, src), checked(repo, dest)
	local current = vim.trim(jobs.git(repo, { 'symbolic-ref', 'HEAD' }).stdout)
	assert(current == src or current == dest, 'Selected branch is no longer current')
	local config = jobs.git(repo, { 'for-each-ref', '--format=%(push:remotename)%00%(push:remoteref)', src }).stdout
	local remote, remote_ref = config:match '^(.-)%z(.-)\n$'
	local lease
	if remote and remote ~= '' and remote ~= '.' then
		if remote_ref == '' then
			remote_ref = src
		end
		local r = jobs.git(repo, { 'ls-remote', '--refs', '--', remote, remote_ref })
		lease = r.stdout:match '^(%x+)%s'
	end
	local choices = { 'Cancel', 'Merge and delete locally' }
	local prompt = ('Merge %s (%s) into %s (%s), then delete %s'):format(
		source,
		a:sub(1, 10),
		target,
		b:sub(1, 10),
		source
	)
	if lease and lease ~= a then
		prompt = prompt .. ('; %s %s is at %s'):format(jobs.redact(remote), remote_ref, lease)
		table.insert(choices, 'Push with lease, merge and delete')
	end
	local choice = jobs.choose(prompt, choices)
	if not choice or choice == choices[1] or not require('better_git.status').saved(repo) then
		return
	end
	return jobs.transaction(repo, function()
		assert(
			checked(repo, src) == a
				and checked(repo, dest) == b
				and vim.trim(jobs.git(repo, { 'symbolic-ref', 'HEAD' }).stdout) == current,
			'Branches changed during review'
		)
		if current == dest then
			local checkout = jobs.git(repo, { 'for-each-ref', '--format=%(worktreepath)', src }).stdout
			assert(vim.trim(checkout) == '', 'Source is checked out in another worktree')
		else
			jobs.git(repo, { 'switch', '--', target }, { write = true })
		end
		if choice == choices[3] then
			jobs.git(
				repo,
				{ 'push', '--force-with-lease=' .. remote_ref .. ':' .. lease, '--', remote, a .. ':' .. remote_ref },
				{ write = true }
			)
		end
		assert(checked(repo, 'HEAD') == b, 'Target moved before merge')
		jobs.git(repo, { 'merge', '--no-edit', a }, { write = true, editor = true })
		jobs.git(repo, { 'merge-base', '--is-ancestor', a, 'HEAD' })
		assert(checked(repo, src) == a, 'Source changed and has been retained')
		jobs.git(repo, { 'branch', '-d', '--', source }, { write = true })
	end)
end

-- Build stash objects from the index/worktree snapshots captured together by
-- Git. A worktree-only stash uses the index tree as its merge base.
function M.snapshot(repo, kind, message, clear_worktree)
	jobs.transaction(repo, function()
		local both = vim.trim(jobs.git(repo, { 'stash', 'create', message }).stdout)
		assert(both ~= '', 'No tracked edits to save')
		local oid = both
		if kind ~= 'both' then
			local index = checked(repo, both .. '^2')
			local base = kind == 'index' and checked(repo, both .. '^1') or index
			local tree = (kind == 'index' and index or both) .. '^{tree}'
			-- The second parent records the index. For worktree-only snapshots
			-- create a distinct commit with the same tree as the base.
			if base == index then
				index = vim.trim(
					jobs.git(repo, { 'commit-tree', index .. '^{tree}', '-p', base, '-m', 'index snapshot' }).stdout
				)
			end
			oid = vim.trim(jobs.git(repo, { 'commit-tree', tree, '-p', base, '-p', index, '-m', message }).stdout)
		end
		local delta
		if clear_worktree then
			delta = jobs.git(repo, { 'diff', '--binary', '--no-ext-diff', '--no-textconv', both .. '^2', both }).stdout
			assert(delta ~= '', 'No unstaged tracked edits')
			jobs.git(repo, { 'apply', '--reverse', '--check' }, { stdin = delta })
		end
		jobs.git(repo, { 'stash', 'store', '-m', message, oid }, { write = true })
		if delta then
			jobs.git(repo, { 'apply', '--reverse' }, { stdin = delta, write = true })
		end
	end)
end
return M
