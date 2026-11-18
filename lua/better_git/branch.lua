local jobs = require 'better_git.jobs'
local M = {}

function M.checkout(repo, rev, create, choose_base)
	local local_name = rev:gsub('^refs/heads/', '')
	local local_ref = jobs.git(
		repo,
		{ 'show-ref', '--verify', '--quiet', 'refs/heads/' .. local_name },
		{ allow_failure = true }
	)
	local args
	if local_ref.code == 0 then
		args = { 'switch', '--', local_name }
	else
		local resolved = jobs.git(
			repo,
			{ 'rev-parse', '--verify', '--end-of-options', rev .. '^{commit}' },
			{ allow_failure = true }
		)
		if resolved.code == 0 then
			args = { 'switch', '--detach', vim.trim(resolved.stdout) }
		elseif create then
			jobs.git(repo, { 'check-ref-format', '--branch', rev })
			local start = choose_base()
			if not start then
				return
			end
			args = { 'switch', '-c', rev, '--', start }
		else
			error('Unknown revision ' .. jobs.display(rev), 0)
		end
	end
	if require('better_git.status').saved(repo) then
		return jobs.git(repo, args, { write = true })
	end
end

function M.pull_upstream(repo, approve)
	local upstream = vim.trim(jobs.git(repo, { 'rev-parse', '--symbolic-full-name', '@{upstream}' }).stdout)
	assert(vim.startswith(upstream, 'refs/heads/'), 'Set a local upstream branch first')
	local function tracking()
		local format = '--format=%(upstream:remotename)%00%(upstream:remoteref)%00%(worktreepath)'
		return jobs.git(repo, { 'for-each-ref', format, upstream }).stdout
	end
	local before = tracking()
	local fields = vim.split((before:gsub('\n$', '')), '\0', { plain = true })
	assert(
		fields[1] and fields[1] ~= '.' and fields[1] ~= '' and fields[2] ~= '',
		'The local upstream needs a remote upstream'
	)
	assert(fields[3] == '', 'The local upstream is checked out in another worktree')
	local args = { 'fetch', '--', fields[1], fields[2] .. ':' .. upstream }
	if approve(repo, args) then
		assert(before == tracking(), 'Upstream configuration or checkout changed')
		return jobs.git(repo, args, { write = true })
	end
end

function M.release(repo, terminal)
	local latest
	for _, tag in ipairs(jobs.lines(jobs.git(repo, { 'tag', '--list', '--sort=-version:refname' }).stdout)) do
		if tag:match '^v?%d' then
			latest = tag
			break
		end
	end
	local tag = jobs.input('New release tag: ', latest or 'v0.1.0')
	if not tag then
		return
	end
	jobs.git(repo, { 'check-ref-format', 'refs/tags/' .. tag })
	local oid = vim.trim(jobs.git(repo, { 'rev-parse', 'HEAD' }).stdout)
	local kind = jobs.choose(
		'Release tag ' .. jobs.display(tag) .. ' at ' .. oid:sub(1, 12),
		{ 'Lightweight', 'Annotated', 'Signed' }
	)
	if not kind then
		return
	end
	local args = { 'tag' }
	if kind ~= 'Lightweight' then
		local message = jobs.input('Release message: ', vim.fs.basename(repo.root) .. ' ' .. tag)
		if not message then
			return
		end
		vim.list_extend(args, { kind == 'Signed' and '-s' or '-a', '-m', message })
	end
	vim.list_extend(args, { '--', tag, oid })
	return jobs.git(repo, args, { write = true, terminal = terminal })
end
return M
