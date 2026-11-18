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
local function checkout_path(repo, ref)
	local result = jobs.git(repo, { 'for-each-ref', '--format=%(refname)%00%(worktreepath)%00', ref })
	for _, record in ipairs(vim.split(result.stdout, '\0\n', { plain = true, trimempty = true })) do
		local name, path = record:match '^(.-)%z(.*)$'
		if name == ref and path ~= '' then
			return path
		end
	end
end

function M.shelve(repo, restore)
	local from, to = 'refs/heads/', 'refs/shelved/'
	if restore then
		from, to = to, from
	end
	local refs = jobs.lines(jobs.git(repo, { 'for-each-ref', '--format=%(refname)', from }).stdout)
	local source = jobs.choose(restore and 'Restore shelved branch' or 'Shelve branch', refs)
	if not source then
		return
	end
	local dest = to .. source:sub(#from + 1)
	local tip = vim.trim(jobs.git(repo, { 'rev-parse', '--verify', source }).stdout)
	local function check_checkout()
		local path = checkout_path(repo, source) or checkout_path(repo, dest)
		assert(not path, 'Branch is checked out at ' .. jobs.display(path or ''))
	end
	check_checkout()
	if jobs.choose(source .. ' -> ' .. dest .. ' at ' .. tip:sub(1, 12), { 'Cancel', 'Move ref' }) ~= 'Move ref' then
		return
	end
	return jobs.transaction(repo, function()
		check_checkout()
		local read = require('better_git.revision').read
		local exists = jobs.git(repo, { 'reflog', 'exists', source }, { allow_failure = true })
		local history = exists.code == 0 and read(repo, 'reflog', source) or ''
		if history ~= '' then
			local help = jobs.git(repo, { 'reflog', '-h' }, { allow_failure = true })
			assert(
				(help.stdout .. help.stderr):find('reflog write', 1, true),
				'This Git lacks reflog write, required to preserve branch history'
			)
		end
		-- Keep the source intact during the copy. Git locks and compares both
		-- ref tips in one transaction before releasing the source name.
		jobs.git(
			repo,
			{ 'update-ref', '--create-reflog', '-m', 'Better Git branch move', dest, tip, '' },
			{ write = true }
		)
		if history ~= '' then
			jobs.git(repo, { 'reflog', 'delete', dest .. '@{0}' }, { write = true })
			local fields = vim.split(history, '\0', { plain = true })
			for i = 1, #fields - 1, 7 do
				local minutes = tonumber(fields[i + 5])
				local zone = ('%s%02d%02d'):format(
					minutes < 0 and '-' or '+',
					math.floor(math.abs(minutes) / 60),
					math.abs(minutes) % 60
				)
				local env = {
					GIT_COMMITTER_NAME = fields[i + 2],
					GIT_COMMITTER_EMAIL = fields[i + 3],
					GIT_COMMITTER_DATE = '@' .. fields[i + 4] .. ' ' .. zone,
				}
				jobs.git(repo, { 'reflog', 'write', dest, fields[i], fields[i + 1], fields[i + 6] }, { env = env })
			end
			assert(
				read(repo, 'reflog', source) == history and read(repo, 'reflog', dest) == history,
				'Reflog changed during copy. Both refs have been retained.'
			)
		end
		check_checkout()
		jobs.git(
			repo,
			{ 'update-ref', '--stdin' },
			{ write = true, stdin = ('verify %s %s\ndelete %s %s\n'):format(dest, tip, source, tip) }
		)
	end)
end
function M.prune_refspecs(repo, remote)
	local key = 'remote.' .. remote .. '.fetch'
	local function specs()
		local result = jobs.git(repo, { 'config', '--local', '--null', '--get-all', key }, { allow_failure = true })
		assert(result.code == 0 or result.code == 1, result.stderr)
		return result.stdout
	end
	local function stale(config)
		local refs = {}
		for _, line in ipairs(jobs.lines(jobs.git(repo, { 'ls-remote', '--refs', '--', remote }).stdout)) do
			table.insert(refs, assert(line:match '^%x+\t(.+)$'))
		end
		local missing, seen = {}, {}
		for _, spec in ipairs(vim.split(config, '\0', { plain = true, trimempty = true })) do
			local src = spec:match '^%+?(refs/[^:]+)'
			if src and not seen[spec] then
				seen[spec] = true
				local star = src:find('*', 1, true)
				local matches = false
				for _, name in ipairs(refs) do
					if
						name == src
						or star
							and vim.startswith(name, src:sub(1, star - 1))
							and vim.endswith(name, src:sub(star + 1))
							and #name >= #src - 1
					then
						matches = true
						break
					end
				end
				if not matches then
					table.insert(missing, spec)
				end
			end
		end
		return missing
	end
	local config = specs()
	if config == '' then
		return vim.notify('No local fetch refspecs for ' .. jobs.display(remote))
	end
	local missing = stale(config)
	if #missing == 0 then
		return vim.notify 'All fetch refspecs still match remote refs'
	end
	if
		jobs.choose(
			'Remove local fetch refspecs for '
				.. jobs.display(remote)
				.. ': '
				.. jobs.display(table.concat(missing, ', ')),
			{ 'Cancel', 'Prune refspecs' }
		) ~= 'Prune refspecs'
	then
		return
	end
	jobs.transaction(repo, function()
		assert(
			specs() == config and vim.deep_equal(stale(config), missing),
			'Local or remote refs changed. Review again.'
		)
		for _, value in ipairs(missing) do
			jobs.git(repo, { 'config', '--local', '--fixed-value', '--unset-all', key, value }, { write = true })
		end
	end)
end
return M
