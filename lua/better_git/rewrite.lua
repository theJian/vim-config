local jobs = require 'better_git.jobs'
local status = require 'better_git.status'
local M = {}

local function head(repo)
	return vim.trim(jobs.git(repo, { 'rev-parse', '--verify', 'HEAD' }).stdout)
end

local function branch(repo)
	return jobs.git(repo, { 'symbolic-ref', '-q', 'HEAD' }, { allow_failure = true }).stdout
end

-- Git may abbreviate verbs and OIDs, or add labels and reset instructions.
-- Match only actual pick instructions and preserve the rest of Git's todo.
local function pick(lines, oid)
	for i, line in ipairs(lines) do
		local verb, id = line:match '^(%S+)%s+(%x+)%f[%s%z]'
		if (verb == 'p' or verb == 'pick') and id and vim.startswith(oid, id) then
			return i
		end
	end
	error('Selected commit is absent from the rebase todo', 0)
end

function M.run(repo, revision, verb)
	local fields = vim.split(vim.trim(jobs.git(repo, { 'rev-list', '-1', '--parents', revision, '--' }).stdout), ' ')
	assert(#fields <= 2 and fields[1] ~= '', 'Choose a non-merge commit')
	local target, parent = fields[1], fields[2]
	local original, ref = head(repo), branch(repo)
	jobs.git(repo, { 'merge-base', '--is-ancestor', target, original })
	local instant = verb == 'fixup' or verb == 'squash'
	local preview = ('%s %s in %s from %s through %s'):format(
		verb,
		target:sub(1, 12),
		jobs.display(repo.root),
		parent and parent:sub(1, 12) or 'root',
		original:sub(1, 12)
	)
	if jobs.choose(preview, { 'Cancel', 'Rewrite' }) ~= 'Rewrite' or not status.saved(repo) then
		return
	end
	return jobs.transaction(repo, function()
		assert(head(repo) == original and branch(repo) == ref, 'HEAD changed. Select the target again.')
		local added
		if instant then
			jobs.git(repo, { 'commit', '--no-edit', '--' .. verb .. '=' .. target }, { write = true })
			added = head(repo)
			assert(
				vim.trim(jobs.git(repo, { 'rev-parse', added .. '^' }).stdout) == original,
				'HEAD changed while committing'
			)
		end
		local sequence = function(lines)
			if added then
				local amendment = table.remove(lines, pick(lines, added))
				table.insert(lines, pick(lines, target) + 1, (amendment:gsub('^%S+', verb, 1)))
			else
				local at = pick(lines, target)
				lines[at] = lines[at]:gsub('^%S+', verb, 1)
			end
			return lines
		end
		return jobs.git(
			repo,
			{ 'rebase', '-i', '--rebase-merges', '--no-update-refs', '--no-autosquash', parent or '--root' },
			{
				write = true,
				editor = true,
				sequence = sequence,
				accept_sequence = instant,
			}
		)
	end)
end
return M
