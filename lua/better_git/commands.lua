local api = vim.api
local catalog = require 'better_git.catalog'
local inspect = require 'better_git.inspect'
local jobs = require 'better_git.jobs'
local status = require 'better_git.status'
local views = require 'better_git.view'
local M = { actions = {}, families = {} }
local options, subtree = {}, nil
local function settings(repo, family)
	local scope = repo.root .. '\0' .. family[2]
	if not options[scope] then
		options[scope] = require('better_git.config').options(repo.root, family[2])
	end
	return options[scope]
end

local function actions(family)
	return vim.list_slice(family, 3)
end
for _, f in ipairs(catalog) do
	M.families[f[2]] = f
	for _, a in ipairs(actions(f)) do
		if a[3] ~= 'link' then
			assert(not M.actions[a[2]], a[2])
			M.actions[a[2]] = { family = f, action = a }
		end
	end
end

local function ref(repo, label, kind, initial)
	local args = { 'for-each-ref', '--format=%(refname)' }
	if kind == 'branch' then
		table.insert(args, 'refs/heads')
	elseif kind == 'tag' then
		table.insert(args, 'refs/tags')
	end
	local items = jobs.lines(jobs.git(repo, args).stdout)
	table.insert(items, 1, 'Enter ' .. label .. '...')
	if not kind then
		table.insert(items, 2, 'HEAD')
	end
	if initial and initial ~= '' then
		table.insert(items, 1, initial)
	end
	local value = jobs.choose('Choose ' .. label, items)
	if value == 'Enter ' .. label .. '...' then
		return jobs.input(label .. ': ')
	end
	if value and kind == 'branch' then
		return value:gsub('^refs/heads/', '')
	end
	if value and kind == 'tag' then
		return value:gsub('^refs/tags/', '')
	end
	return value
end

local function worktree(repo)
	local items = {}
	for _, field in
		ipairs(vim.split(jobs.git(repo, { 'worktree', 'list', '--porcelain', '-z' }).stdout, '\0', { plain = true }))
	do
		if field:sub(1, 9) == 'worktree ' then
			table.insert(items, field:sub(10))
		end
	end
	return jobs.choose('Worktree', items, jobs.display)
end

local function operand(v, key, values)
	local r = v.repo
	if key == 'amendfix' or key == 'rewordfix' or key == 'mergebaseRange' then
		local rev = operand(v, 'revision', values)
		if not rev then
			return
		end
		if key == 'mergebaseRange' then
			return 'HEAD...' .. rev
		end
		return '--fixup=' .. (key == 'amendfix' and 'amend:' or 'reword:') .. rev
	end
	if key == 'term' then
		local terms = {}
		for _, flag in ipairs { '--term-good', '--term-bad' } do
			table.insert(terms, vim.trim(jobs.git(r, { 'bisect', 'terms', flag }).stdout))
		end
		return jobs.choose('Mark current commit', terms)
	end
	if key == 'upstream' then
		return '@{upstream}'
	end
	if key == 'currentbranch' then
		return r.branch
	end
	if key == 'pushremote' or key == 'upremote' or key == 'updest' then
		local atom = key == 'pushremote' and 'push:remotename'
			or key == 'upremote' and 'upstream:remotename'
			or 'upstream:remoteref'
		local result =
			vim.trim(jobs.git(r, { 'for-each-ref', '--format=%(' .. atom .. ')', 'refs/heads/' .. r.branch }).stdout)
		assert(result ~= '', 'Configure the branch remote first')
		return key == 'updest' and ('HEAD:' .. result) or result
	end
	if key == 'wipref' then
		return require('better_git.wip').ref(r)
	end
	if key == 'revision' or key == 'base' or key == 'good' or key == 'bad' then
		local row = v.buf and v.buf == api.nvim_get_current_buf() and views.row(v)
		local initial = row and (row.oid or row.ref or (row.entry and row.entry.code == '*' and row.entry.old)) or v.rev
		return ref(r, key, nil, initial)
	elseif key == 'tag' or key == 'branch' then
		return ref(r, key, key)
	elseif key == 'stash' then
		local raw = jobs.git(r, { 'stash', 'list', '--format=%gd%x00%H%x00%s' }).stdout
		local items = {}
		for _, line in ipairs(jobs.lines(raw)) do
			local selector, oid, subject = line:match '^(.-)%z(%x+)%z(.*)$'
			if selector then
				table.insert(items, { selector = selector, oid = oid, subject = subject })
			end
		end
		local item = jobs.choose('Stash', items, function(value)
			return jobs.display(value.selector .. '  ' .. value.oid:sub(1, 10) .. '  ' .. value.subject)
		end)
		if item then
			values.stash_entry = item
			return item.selector
		end
		return
	elseif key == 'remote' then
		return jobs.choose('Remote', jobs.lines(jobs.git(r, { 'remote' }).stdout))
	elseif key == 'worktree' then
		return worktree(r)
	elseif key == 'fetchkey' then
		local remote = operand(v, 'remote', values)
		return remote and ('remote.' .. remote .. '.fetch')
	elseif key == 'pushkey' then
		return 'branch.' .. r.branch .. '.pushRemote'
	elseif key == 'range' then
		local row = v.buf and v.buf == api.nvim_get_current_buf() and views.row(v)
		local initial = row and (row.oid or row.entry and row.entry.code == '*' and row.entry.old) or v.rev
		return jobs.input('Commit or range: ', initial or 'HEAD')
	elseif key == 'path' then
		local row = v.buf == api.nvim_get_current_buf() and views.row(v)
		if v.path then
			return v.path
		end
		if row and row.file then
			return row.file.path
		end
		if row and row.entry and row.entry.code ~= '*' then
			return row.entry.path
		end
		local raw = jobs.git(r, { 'ls-files', '-co', '--exclude-standard', '-z' }).stdout
		return jobs.choose('Path', vim.split(raw, '\0', { plain = true, trimempty = true }), jobs.display)
	elseif key == 'remoteBranch' or key == 'pushspec' then
		local remote = values.remote
		local prefix = 'refs/remotes/' .. remote .. '/'
		local items = { 'Enter destination...', r.branch }
		for _, name in ipairs(jobs.lines(jobs.git(r, { 'for-each-ref', '--format=%(refname)', prefix }).stdout)) do
			local branch = name:sub(#prefix + 1)
			if branch ~= 'HEAD' and branch ~= r.branch then
				table.insert(items, branch)
			end
		end
		local dest = jobs.choose('Destination on ' .. remote .. ' (source ' .. r.branch .. ')', items)
		if dest == items[1] then
			dest = jobs.input 'Remote branch: '
		end
		if dest and key == 'pushspec' then
			return 'HEAD:refs/heads/' .. dest
		end
		return dest
	end
	return jobs.input(key .. ': ', key == 'range' and 'HEAD' or nil)
end

local function check_arg(value)
	assert(value ~= '' and value:sub(1, 1) ~= '-' and not value:find('\0', 1, true), 'Invalid Git operand')
	return value
end

local function approve(repo, args)
	return jobs.choose(jobs.display(repo.root) .. '  ' .. jobs.redact(table.concat(args, ' ')), { 'Cancel', 'Run' })
		== 'Run'
end

local function check_stash(repo, item)
	local result = jobs.git(repo, { 'rev-parse', '--verify', item.selector }, { allow_failure = true })
	assert(result.code == 0 and vim.trim(result.stdout) == item.oid, 'The stash list changed. Select the stash again.')
end

local function special(v, name)
	local repo = v.repo
	if name == 'process-log' then
		return inspect.process(repo)
	elseif name:match '^show%-refs%-' or name == 'refs-set-show-commit-count' then
		local base, counts
		if name == 'show-refs-other' then
			base = operand(v, 'revision', {})
			if not base then
				return
			end
			check_arg(base)
		elseif name == 'show-refs-current' then
			local result = jobs.git(repo, { 'symbolic-ref', '-q', 'HEAD' }, { allow_failure = true })
			base = result.code == 0 and vim.trim(result.stdout) or 'HEAD'
		elseif name == 'refs-set-show-commit-count' then
			counts = jobs.choose('Compare commit counts', { 'Hidden', 'Branches', 'Branches and tags' })
			if not counts then
				return
			end
		else
			base = 'HEAD'
		end
		return require('better_git.refs').open(v, base, counts)
	elseif name == 'branch-shelve' or name == 'branch-unshelve' then
		return require('better_git.branch').shelve(repo, name == 'branch-unshelve')
	elseif name == 'checkout' or name == 'branch-or-checkout' then
		local rev = operand(v, 'revision', {})
		if rev then
			return require('better_git.branch').checkout(repo, check_arg(rev), name == 'branch-or-checkout', function()
				local base = operand(v, 'base', {})
				return base and check_arg(base)
			end)
		end
	elseif name == 'tag-release' then
		return require('better_git.branch').release(repo, settings(repo, M.families.Tag).terminal)
	elseif name == 'remote-prune-refspecs' then
		local remote = operand(v, 'remote', {})
		if remote then
			return require('better_git.branch').prune_refspecs(repo, remote)
		end
	elseif name == 'pull-into-upstream' then
		return require('better_git.branch').pull_upstream(repo, approve)
	elseif name == 'worktree-open' or name == 'submodule-open' then
		local dir
		if name == 'worktree-open' then
			dir = worktree(repo)
		else
			local path = jobs.input 'Submodule path: '
			if path then
				dir = vim.fs.joinpath(repo.root, path)
			end
		end
		if dir then
			require('better_git').open(dir)
		end
	elseif name == 'list-repositories' then
		return require('better_git').repositories()
	elseif name == 'patch-save' then
		local rev = ref(repo, 'revision')
		if not rev then
			return
		end
		local dest = jobs.input 'Save patch to file: '
		if not dest then
			return
		end
		local data = jobs.git(repo, { 'format-patch', '-1', '--stdout', check_arg(rev) }).stdout
		if vim.uv.fs_stat(dest) and not approve(repo, { 'Overwrite', dest }) then
			return
		end
		assert(vim.fn.writefile(vim.split(data, '\n', { plain = true }), dest, 'b') == 0, 'Cannot write patch')
	elseif name:match '^run%-git' then
		local gui = name == 'run-git-gui'
		local args = gui and { jobs.executable, 'gui' } or { 'gitk' }
		if not gui then
			assert(vim.fn.executable 'gitk' == 1, 'gitk is unavailable')
		end
		if name == 'run-gitk-all' or name == 'run-gitk-branches' then
			table.insert(args, '--' .. name:match 'gitk%-(.+)')
		end
		vim.system(args, { cwd = repo.root }, function(result)
			if result.code ~= 0 then
				vim.schedule(function()
					vim.notify(jobs.redact(result.stderr or 'Git GUI exited'), vim.log.levels.ERROR)
				end)
			end
		end)
	elseif name == 'reset-quickly' then
		local kind = jobs.choose('Reset layers', { 'HEAD and index', 'HEAD, index and worktree' })
		if kind then
			return M.run(v, kind == 'HEAD and index' and 'reset-mixed' or 'reset-hard')
		end
	elseif name == 'show-commit-removing-file' then
		local path = jobs.input('Removed path: ', v.path)
		if not path then
			return
		end
		local ids = jobs.lines(jobs.git(repo, { 'log', '--all', '--diff-filter=D', '--format=%H', '--', path }).stdout)
		assert(#ids > 0, 'No deletion found for this path')
		local id = #ids == 1 and ids[1] or jobs.choose('Deletion commit', ids)
		if id then
			return require('better_git.revision').open(repo, id)
		end
	elseif name == 'log-merged' then
		local commit = operand(v, 'revision', {})
		if not commit then
			return
		end
		local branch = ref(repo, 'branch', 'branch')
		if not branch then
			return
		end
		local oid =
			vim.trim(jobs.git(repo, { 'rev-parse', '--verify', '--end-of-options', commit .. '^{commit}' }).stdout)
		jobs.git(repo, { 'merge-base', '--is-ancestor', oid, 'refs/heads/' .. branch })
		local parent = jobs.git(repo, { 'rev-parse', '--verify', oid .. '^' }, { allow_failure = true })
		local tip = 'refs/heads/' .. branch
		return inspect.log(
			repo,
			parent.code == 0 and { '--ancestry-path=' .. oid, vim.trim(parent.stdout) .. '..' .. tip } or { tip }
		)
	elseif name == 'diff-paths' then
		local left = jobs.input 'Left file: '
		if not left then
			return
		end
		local right = jobs.input 'Right file: '
		if not right then
			return
		end
		local output = jobs.git(
			repo,
			{ 'diff', '--no-index', '--no-ext-diff', '--no-color', '--', left, right },
			{ allow_failure = true }
		)
		assert(output.code == 0 or output.code == 1, output.stderr)
		return views.text(
			repo,
			'File comparison',
			jobs.display(left) .. ' -> ' .. jobs.display(right) .. '\n' .. output.stdout
		)
	elseif name == 'git-terminal' or name == 'shell-command' then
		vim.cmd.botright 'new'
		vim.fn.jobstart(
			{ vim.o.shell },
			{ cwd = name == 'shell-command' and vim.fn.getcwd() or repo.root, term = true }
		)
		vim.cmd.startinsert()
	elseif name == 'git-command' then
		local input = jobs.input('Git arguments (JSON array): ', '["status"]')
		if not input then
			return
		end
		local args = vim.json.decode(input)
		assert(vim.islist(args) and #args > 0, 'Expected an argument list')
		for _, a in ipairs(args) do
			assert(type(a) == 'string', 'Expected string arguments')
		end
		if approve(repo, args) and status.saved(repo) then
			local r = jobs.git(repo, args, { write = true, editor = true })
			views.text(repo, 'Output', r.stdout .. r.stderr)
		end
	elseif name:match '^commit%-instant%-' or name:match '^rebase%-.+%-commit$' then
		local rev = operand(v, 'revision', {})
		if not rev then
			return
		end
		local verb = name:match '^commit%-instant%-(.+)' or name:match '^rebase%-(.+)%-commit$'
		return require('better_git.rewrite').run(repo, check_arg(rev), verb == 'remove' and 'drop' or verb)
	elseif name == 'branch-spinoff' or name == 'branch-spinout' then
		local new = jobs.input 'New branch: '
		if new and status.saved(repo) then
			require('better_git.transfer').spin(repo, check_arg(new), name == 'branch-spinout')
		end
	elseif name == 'merge-absorb' or name == 'merge-dissolve' then
		local other = ref(repo, 'other branch', 'branch')
		if not other then
			return
		end
		local current = vim.trim(jobs.git(repo, { 'symbolic-ref', '--short', 'HEAD' }).stdout)
		local dissolve = name == 'merge-dissolve'
		return require('better_git.transfer').merge_and_remove(
			repo,
			dissolve and current or other,
			dissolve and other or current
		)
	elseif name == 'cherry-spinoff' or name == 'cherry-spinout' then
		local name_new = jobs.input 'New branch: '
		if not name_new then
			return
		end
		jobs.git(repo, { 'check-ref-format', '--branch', check_arg(name_new) })
		local range = v.commits or operand(v, 'range', {})
		if not range or not status.saved(repo) then
			return
		end
		local current = vim.trim(jobs.git(repo, { 'symbolic-ref', '--short', 'HEAD' }).stdout)
		return require('better_git.transfer').move(
			repo,
			current,
			name_new,
			type(range) == 'string' and check_arg(range) or range,
			name == 'cherry-spinoff' and name_new or current,
			true
		)
	elseif name == 'cherry-donate' or name == 'cherry-harvest' then
		local other = ref(repo, 'other branch', 'branch')
		if not other then
			return
		end
		local range = jobs.input('Commit or contiguous range: ', 'HEAD')
		if not range or not status.saved(repo) then
			return
		end
		local source = name == 'cherry-donate' and repo.branch or other
		local dest = source == other and repo.branch or other
		return require('better_git.transfer').move(repo, source, dest, check_arg(range), repo.branch)
	elseif name:match '^snapshot%-' or name == 'stash-worktree' then
		local message = jobs.input('Stash message: ', name)
		if message and status.saved(repo) then
			require('better_git.transfer').snapshot(repo, name:match '%-(.+)$', message, name == 'stash-worktree')
		end
	elseif name == 'sparse-edit-patterns' then
		local patterns = jobs.input('Non-cone patterns (JSON array): ', '[]')
		if not patterns then
			return
		end
		local values = vim.json.decode(patterns)
		assert(vim.islist(values), 'Expected a pattern list')
		for _, value in ipairs(values) do
			assert(type(value) == 'string' and not value:find '[%z\n\r]', 'Invalid pattern')
		end
		if approve(repo, { 'sparse-checkout', 'set', '--no-cone', unpack(values) }) and status.saved(repo) then
			jobs.git(
				repo,
				{ 'sparse-checkout', 'set', '--no-cone', '--stdin' },
				{ stdin = table.concat(values, '\n') .. '\n', write = true }
			)
		end
	elseif name == 'edit-ignore' or name == 'ignore' then
		local path = repo.root .. '/.gitignore'
		if name == 'edit-ignore' then
			return vim.cmd.edit(vim.fn.fnameescape(path))
		end
		local rule = jobs.input('Ignore pattern: ', v.path)
		if not rule then
			return
		end
		assert(rule ~= '' and not rule:find '[%z\n\r]', 'Enter a single ignore rule')
		if not status.saved(repo, { '.gitignore' }) then
			return
		end
		local file = assert(io.open(path, 'a+b'))
		local size = file:seek 'end'
		if size > 0 then
			file:seek('set', size - 1)
			local last = file:read(1)
			file:seek 'end'
			if last ~= '\n' then
				file:write '\n'
			end
		end
		local ok, err = file:write(rule, '\n')
		local closed, close_err = file:close()
		assert(ok and closed, err or close_err)
		vim.cmd 'silent! checktime'
		vim.api.nvim_exec_autocmds('User', { pattern = 'BetterGitChanged', data = { common = repo.common } })
	elseif name == 'stash-branch-here' then
		local selected = {}
		if not operand(v, 'stash', selected) then
			return
		end
		local item = selected.stash_entry
		local branch_name = jobs.input 'New branch: '
		if not branch_name then
			return
		end
		jobs.git(repo, { 'check-ref-format', '--branch', check_arg(branch_name) })
		local head = vim.trim(jobs.git(repo, { 'rev-parse', 'HEAD' }).stdout)
		if
			not approve(repo, { 'Create', branch_name, 'at', head, 'and apply', item.selector, item.oid })
			or not status.saved(repo)
		then
			return
		end
		return jobs.transaction(repo, function()
			check_stash(repo, item)
			assert(vim.trim(jobs.git(repo, { 'rev-parse', 'HEAD' }).stdout) == head, 'HEAD changed')
			jobs.git(repo, { 'switch', '-c', branch_name, head }, { write = true })
			jobs.git(repo, { 'stash', 'apply', '--index', item.oid }, { write = true })
			check_stash(repo, item)
			jobs.git(repo, { 'stash', 'drop', item.selector }, { write = true })
		end)
	elseif name == 'wip-snapshot' then
		local oid = require('better_git.wip').capture(repo, 'manual snapshot')
		vim.notify(oid and 'Saved snapshot ' .. oid:sub(1, 10) or 'No new tracked state to snapshot')
	elseif name == 'wip-toggle' then
		return require('better_git.wip').toggle(repo)
	elseif name == 'push-with-lease' then
		local remote = operand(v, 'remote', {})
		if not remote then
			return
		end
		local dest = operand(v, 'remoteBranch', { remote = remote })
		if not dest then
			return
		end
		check_arg(dest)
		local tracking = 'refs/remotes/' .. remote .. '/' .. dest
		local oid = vim.trim(jobs.git(repo, { 'rev-parse', '--verify', tracking }).stdout)
		local full = 'refs/heads/' .. dest
		local args = { 'push', '--force-with-lease=' .. full .. ':' .. oid, remote, 'HEAD:' .. full }
		if approve(repo, args) then
			jobs.git(repo, args, { write = true })
		end
	else
		local line_action = name == 'edit-line-commit'
			or name == 'diff-edit-hunk-commit'
			or name:match 'trace%-definition$'
		local located, number, revision
		if line_action and v.location then
			located, number, revision = v.location()
		end
		local path = located or operand(v, 'path', {})
		if not path then
			return
		end
		if name == 'blame-echo' then
			return require('better_git.line').echo(repo, path)
		end
		if line_action then
			local rev = revision or v.rev
			local line = number or v.line or api.nvim_win_get_cursor(0)[1]
			local action = name:match 'trace%-definition$' and 'trace' or 'edit'
			return require('better_git.line')[action](v, path, line, rev)
		end
		if name == 'diff-side-by-side' or name == 'git-mergetool' or name:match '^ediff%-' then
			local row = v.buf == api.nvim_get_current_buf() and views.row(v)
			local entry = row and (row.entry or row.file)
			if name == 'ediff-dwim' then
				name = entry and entry.layer == 'Conflicts' and 'ediff-resolve-rest'
					or v.rev and v.rev ~= ':index' and 'ediff-show-commit'
					or 'ediff-stage'
			end
			if name == 'ediff-resolve-rest' or name == 'ediff-resolve-all' or name == 'git-mergetool' then
				local current = assert(status.discover(repo.root))
				for _, e in ipairs(current.entries) do
					if e.path == path and e.layer == 'Conflicts' then
						if name == 'git-mergetool' then
							if status.saved(current, { path }) then
								return jobs.git(
									current,
									{ 'mergetool', '--gui', '--', path },
									{ write = true, terminal = true }
								)
							end
							return
						end
						return inspect.conflict(current, path, name == 'ediff-resolve-all')
					end
				end
				error('Choose a conflicted file', 0)
			end
			local head = repo.oid == '' and 'EMPTY' or 'HEAD'
			local sides = { 'INDEX', 'WORKTREE' }
			if name == 'ediff-stage' then
				sides = { head, 'INDEX', 'WORKTREE' }
			elseif name == 'ediff-show-staged' then
				sides = { head, 'INDEX' }
			elseif name == 'ediff-show-working-tree' then
				sides = { head, 'WORKTREE' }
			elseif name == 'ediff-compare' then
				local a = v.commits and v.commits[#v.commits] or operand(v, 'base', {})
				if not a then
					return
				end
				local b = v.commits and v.commits[1] or operand(v, 'revision', {})
				if not b then
					return
				end
				sides = { check_arg(a), check_arg(b) }
			elseif name == 'ediff-show-commit' or name == 'ediff-show-stash' then
				local selected = {}
				local rev = operand(v, name == 'ediff-show-stash' and 'stash' or 'revision', selected)
				if selected.stash_entry then
					rev = selected.stash_entry.oid
				end
				if not rev then
					return
				end
				local parents = vim.split(
					vim.trim(jobs.git(repo, { 'rev-list', '-1', '--parents', check_arg(rev), '--' }).stdout),
					' '
				)
				sides = { parents[2] or 'EMPTY', parents[1] }
			end
			local old = entry and entry.code == 'R' and entry.old or nil
			return require('better_git.compare').open(repo, path, sides, name == 'ediff-stage', old)
		end
		if name == 'file-visit-revision' or name:match '^find%-file%-other%-' then
			local rev = ref(repo, 'revision')
			if rev then
				local place = name == 'find-file-other-frame' and 'tab'
					or name == 'find-file-other-window' and 'split'
					or nil
				require('better_git.revision').blob(repo, check_arg(rev), path, place)
			end
		else
			assert(
				name == 'blame' or name == 'blame-reverse' or name == 'blame-removal',
				'Unsupported action: ' .. name
			)
			local rev = v.rev ~= ':index' and v.rev or nil
			local reverse = name == 'blame-reverse'
			if name == 'blame-removal' then
				assert(rev and v.title == 'Blob', 'Visit a committed blob first')
				local finish = operand(v, 'base', {})
				if not finish then
					return
				end
				local function resolve(target)
					return vim.trim(
						jobs.git(repo, { 'rev-parse', '--verify', '--end-of-options', target .. '^{commit}' }).stdout
					)
				end
				local start, last = resolve(rev), resolve(finish)
				jobs.git(repo, { 'merge-base', '--is-ancestor', start, last })
				return require('better_git.blame').open(
					repo,
					path,
					start .. '..' .. last,
					true,
					api.nvim_win_get_cursor(0)[1],
					true
				)
			end
			if reverse then
				rev = jobs.input('Reverse blame range: ', 'HEAD~1..HEAD')
				if not rev then
					return
				end
				check_arg(rev)
			end
			return require('better_git.blame').open(repo, path, rev, reverse, v.line)
		end
	end
end

local function unavailable(repo, family, a)
	if family[2] == 'Subtree' and subtree == false then
		return 'git-subtree is unavailable'
	end
	if
		repo.bare
		and vim.tbl_contains({
			'Commit',
			'Rebase',
			'Merge',
			'Cherry-pick',
			'Revert',
			'Stash',
			'Selection',
			'Sparse',
			'Submodule',
			'File',
		}, family[2])
	then
		return 'requires a working tree'
	end
	local continuation = a[2]:match '%-continue$'
		or a[2]:match '%-skip$'
		or a[2]:match '%-abort$'
		or a[2] == 'rebase-edit-todo'
	if continuation then
		local state = (repo.operation or ''):lower()
		local states = {
			Rebase = 'rebase',
			Merge = 'merge',
			Revert = 'revert',
			['Cherry-pick'] = 'cherrypick',
			Patches = 'applymailbox',
		}
		if states[family[2]] and not state:find(states[family[2]], 1, true) then
			return 'no operation in progress'
		end
		if a[2]:match '%-continue$' then
			for _, e in ipairs(repo.entries or {}) do
				if e.layer == 'Conflicts' then
					return 'resolve and stage conflicts first'
				end
			end
		end
	end
end

local names = require 'better_git.names'

function M.names()
	local all = {}
	for name in pairs(M.actions) do
		all[name] = true
	end
	for _, group in ipairs { names.alias, names.families, require('better_git').creation_actions } do
		for name in pairs(group) do
			all[name] = true
		end
	end
	for _, bindings in pairs(names.bindings) do
		for name in pairs(bindings) do
			all[name] = true
		end
	end
	for _, name in ipairs {
		'status',
		'dispatch',
		'refresh-all',
		'mode-bury-buffer',
		'show-commit',
		'switch-to-repository-buffer',
		'parent-status',
		'go-backward',
		'go-forward',
		'pop-revision-stack',
		'scroll-up',
		'scroll-down',
		'diff-visit-worktree-file',
		'diff-visit-worktree-file-other-window',
		'diff-visit-worktree-file-other-frame',
		'diff-show-or-scroll-up',
		'diff-show-or-scroll-down',
		'diff-dwim',
		'sequence-abort',
		'sequence-skip',
		'sequence-continue',
	} do
		all[name] = true
	end
	for _, name in ipairs(names.sections) do
		all[name] = true
	end
	for _, name in ipairs(require('better_git.compose').names) do
		all[name] = true
	end
	for _, mod in ipairs { 'diff', 'inspect' } do
		for _, name in ipairs(require('better_git.' .. mod).names or {}) do
			all[name] = true
		end
	end
	local result = vim.tbl_keys(all)
	table.sort(result)
	return result
end

function M.run(v, name)
	if v.editor and vim.list_contains(require('better_git.compose').names, name) then
		return v.editor(name)
	end
	name = names.alias[name] or name
	if vim.list_contains(names.sections, name) then
		return assert(v.section, 'Open a status or layered diff view')(name)
	end
	if v.log and vim.list_contains(inspect.names, name) then
		return v.log(name)
	end
	if vim.list_contains(require('better_git.diff').names, name) then
		if not v.diff then
			v = require('better_git.diff').open(v.repo, v.layer == 'Staged' and { 'diff', '--cached' } or { 'diff' })
		end
		return v.diff(name)
	end
	if require('better_git').creation_actions[name] then
		return require('better_git').create(name)
	end
	if name == 'go-backward' or name == 'go-forward' then
		return views.navigate(v, name == 'go-forward')
	end
	if name == 'pop-revision-stack' then
		return views.pop_revision()
	end
	if name == 'scroll-up' or name == 'scroll-down' then
		return vim.cmd.normal { vim.keycode(name == 'scroll-up' and '<C-f>' or '<C-b>'), bang = true }
	end
	if name:match '^diff%-visit%-worktree%-file' then
		local place = name:match 'frame$' and 'tab' or name:match 'window$' and 'split' or nil
		return assert(v.visit_worktree, 'Select a status or revision file row')(place)
	end
	if name:match '^sequence%-' then
		local current = assert(status.discover(v.repo.root))
		local family = current.operation:match 'CherryPick' and 'cherry-pick'
			or current.operation:match 'Revert' and 'revert'
		assert(family, 'No cherry-pick or revert in progress')
		return M.run(v, family .. name:sub(9))
	end
	if name == 'diff-dwim' or name:match '^diff%-show%-or%-scroll%-' then
		local row = v.buf == api.nvim_get_current_buf() and views.row(v)
		local entry = row and row.entry
		local rev = row and (row.oid or row.ref) or entry and entry.code == '*' and entry.old or v.rev
		if name == 'diff-dwim' and not rev then
			local args = { 'diff' }
			if (row and row.layer or entry and entry.layer) == 'Staged' then
				table.insert(args, '--cached')
			end
			local path = entry and entry.path or v.path
			if path then
				vim.list_extend(args, { '--', path })
			end
			return require('better_git.diff').open(v.repo, args)
		end
		rev = rev or operand(v, 'revision', {})
		if not rev then
			return
		end
		if name == 'diff-dwim' then
			return require('better_git.revision').open(v.repo, check_arg(rev))
		end
		local origin = api.nvim_get_current_win()
		for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
			local shown = views.buffers[api.nvim_win_get_buf(win)]
			if shown and shown.title == 'Revision' and shown.rev == rev and shown.repo.root == v.repo.root then
				return api.nvim_win_call(win, function()
					vim.cmd.normal { vim.keycode(name:match 'up$' and '<C-f>' or '<C-b>'), bang = true }
				end)
			end
		end
		require('better_git.revision').open(v.repo, check_arg(rev), 'split')
		if api.nvim_win_is_valid(origin) then
			api.nvim_set_current_win(origin)
		end
		return
	end
	if name == 'status' then
		return require('better_git').open(v.repo.root)
	end
	if name == 'parent-status' then
		local parent = vim.trim(jobs.git(v.repo, { 'rev-parse', '--show-superproject-working-tree' }).stdout)
		assert(parent ~= '', 'No parent repository')
		return require('better_git').open(parent)
	end
	if name == 'refresh-all' then
		for _, buf in pairs(views.buffers) do
			if buf.status and #vim.fn.win_findbuf(buf.buf) > 0 then
				status.refresh(buf)
			end
		end
		return
	end
	if name == 'dispatch' then
		return M.menu(v)
	end
	if name == 'mode-bury-buffer' then
		return assert(v.back, 'Open a Better Git view')()
	end
	if name == 'switch-to-repository-buffer' then
		local items = {}
		for _, buf in pairs(views.buffers) do
			if buf.repo.root == v.repo.root then
				table.insert(items, buf)
			end
		end
		local chosen = jobs.choose('Repository buffer', items, function(buf)
			return buf.title .. ' [' .. buf.buf .. ']'
		end)
		if chosen then
			api.nvim_win_set_buf(0, chosen.buf)
		end
		return
	end
	if name == 'show-commit' then
		local rev = operand(v, 'revision', {})
		if rev then
			require('better_git.revision').open(v.repo, check_arg(rev))
		end
		return
	end
	if names.families[name] and not M.actions[name] then
		return M.menu(v, M.families[names.families[name]])
	end
	for title, bindings in pairs(names.bindings) do
		if bindings[name] and (v.title == title or v.status and title == 'Status') then
			return assert(v.normal[bindings[name]], 'Unavailable in this view')()
		end
	end
	local entry = assert(M.actions[name], 'Unknown Better Git action: ' .. name)
	local a, f = entry.action, entry.family
	if a[3] == 'selection' then
		assert(v.status, 'Select a status row first')
		return status.action(v, name)
	end
	local mode = a[3]
	if mode == 'submenu' then
		return M.menu(v, f, true, name)
	end
	if a[2]:match '%-continue$' or a[2]:match '%-skip$' or a[2]:match '%-abort$' then
		local current, err = status.discover(v.repo.root)
		assert(current, err)
		assert(not unavailable(current, f, a), unavailable(current, f, a))
	end
	if mode == 'special' then
		return special(v, name)
	end
	if name == 'worktree-list' then
		return inspect.worktrees(v.repo)
	end
	if name == 'submodule-list' then
		return inspect.modules(v.repo)
	end
	if name == 'stash-list' then
		return inspect.stashes(v.repo)
	end
	local args, values = {}, {}
	for token in a[4]:gmatch '%S+' do
		if token == '$range' and v.commits and (a[4]:match '^cherry%-pick' or a[4]:match '^revert') then
			local selected = vim.list_slice(v.commits)
			if a[4]:match '^cherry%-pick' then
				selected = vim.fn.reverse(selected)
			end
			vim.list_extend(args, selected)
		else
			if token:sub(1, 1) == '$' then
				local key = token:sub(2)
				local value = operand(v, key, values)
				if not value then
					return
				end
				if key == 'stash' and (mode == 'read' or name == 'stash-apply') then
					value = values.stash_entry.oid
				end
				values[key] = value
				-- A path following -- is always literal (including an initial dash).
				token = (args[#args] == '--' or key == 'amendfix' or key == 'rewordfix') and value or check_arg(value)
			end
			table.insert(args, token)
		end
	end
	if name == 'file-unstage' and v.repo.oid == '' then
		args = { 'rm', '--cached', '-f', '--', values.path }
	end
	local selected = settings(v.repo, f)
	local pos = args[1] == 'stash' and 3 or 2
	if
		not (args[1] == 'stash' and args[2] ~= 'push')
		and not vim.tbl_contains({ '--abort', '--continue', '--skip', '--edit-todo' }, args[2] or '')
	then
		for _, opt in ipairs(f.options or {}) do
			if selected[opt[2]] then
				table.insert(args, pos, opt[3] and opt[2] .. '=' .. selected[opt[2]] or opt[2])
			end
		end
	end
	if mode == 'log' then
		return inspect.log(v.repo, args)
	end
	if mode == 'read' then
		if name == 'stash-show' then
			return require('better_git.revision').open(v.repo, values.stash)
		end
		if (name == 'diff-staged' or name == 'diff-unstaged') and #args == (name == 'diff-staged' and 2 or 1) then
			local repo, err = status.discover(v.repo.root)
			assert(repo, err)
			return status.open(repo, nil, name == 'diff-staged' and 'Staged' or 'Unstaged')
		end
		if args[1] == 'diff' then
			return require('better_git.diff').open(v.repo, args)
		end
		return views.text(v.repo, name, jobs.git(v.repo, args).stdout)
	end
	if not status.saved(v.repo) then
		return
	end
	if (mode == 'confirm' or mode == 'rewrite' or mode == 'publish') and not approve(v.repo, args) then
		return
	end
	local function execute()
		if values.stash_entry then
			check_stash(v.repo, values.stash_entry)
		end
		return jobs.git(v.repo, args, {
			write = true,
			terminal = selected.terminal,
			replay = not values.stash_entry,
			editor = mode == 'editor' or mode == 'rewrite',
		})
	end
	local res = jobs.transaction(v.repo, execute)
	if res.stdout ~= '' then
		vim.notify(jobs.redact(vim.trim(res.stdout)):sub(1, 1000), vim.log.levels.INFO)
	end
end

-- During a stopped operation the familiar prefix keys act on that sequence.
local stopped_keys = {
	Merge = { ['merge-continue'] = 'm', ['merge-abort'] = 'a' },
	Rebase = { ['rebase-continue'] = 'r', ['rebase-skip'] = 's', ['rebase-edit-todo'] = 'e', ['rebase-abort'] = 'a' },
	['Cherry-pick'] = { ['cherry-pick-continue'] = 'A', ['cherry-pick-skip'] = 's', ['cherry-pick-abort'] = 'a' },
	Revert = { ['revert-continue'] = 'V', ['revert-skip'] = 's', ['revert-abort'] = 'a' },
}
local operation_families = {
	CherryPick = 'Cherry-pick',
	CherryPickSequence = 'Cherry-pick',
	Revert = 'Revert',
	RevertSequence = 'Revert',
	Merge = 'Merge',
}

local columns = {
	{ 'Inspect', 'Diff', 'Compare', 'Log', 'References', 'Bisect', 'File' },
	{ 'Change', 'Commit', 'Selection', 'Branch', 'Merge', 'Rebase', 'Cherry-pick', 'Revert', 'Reset', 'Stash' },
	{ 'Transfer', 'Fetch', 'Pull', 'Push', 'Remote', 'Patches', 'Bundle' },
	{ 'More', 'Tag', 'Notes', 'Worktree', 'Submodule', 'Subtree', 'Sparse', 'WIP', 'Process' },
}

function M.menu(v, family, parent, subset)
	if family and family[2] == 'Subtree' and subtree == nil then
		local path = jobs.git(v.repo, { '--exec-path' }).stdout
		subtree = vim.fn.executable(vim.fs.joinpath(vim.trim(path), 'git-subtree')) == 1
			or vim.fn.executable 'git-subtree' == 1
	end
	local origin = api.nvim_get_current_win()
	vim.cmd 'botright 12new'
	local win = api.nvim_get_current_win()
	local buf = api.nvim_get_current_buf()
	vim.bo[buf].buftype, vim.bo[buf].bufhidden, vim.bo[buf].swapfile = 'nofile', 'wipe', false
	vim.bo[buf].filetype = 'bettergitmenu'
	local rows, handlers = {}, {}
	local cell_width
	local function close()
		if api.nvim_win_is_valid(win) then
			api.nvim_win_close(win, true)
		end
		if api.nvim_win_is_valid(origin) then
			api.nvim_set_current_win(origin)
		end
	end
	local function add(key, label, fn)
		rows[#rows + 1] = string.format(' %-4s %s', key, label)
		handlers[#rows] = fn
		if key ~= '' then
			vim.keymap.set('n', key, function()
				jobs.start(fn)
			end, { buffer = buf, nowait = true })
		end
	end
	local function draw()
		rows, handlers =
			{
				(' %s   %s   %s'):format(subset or family and family[2] or 'Actions', jobs.display(v.repo.branch or ''), jobs.display(v.repo.root)),
				'',
			}, {}
		cell_width = nil
		if family then
			local selected = settings(v.repo, family)
			for _, opt in ipairs(family.options or {}) do
				add(
					opt[1],
					(selected[opt[2]] and '[x] ' or '[ ] ')
						.. opt[2]
						.. (opt[3] and selected[opt[2]] and '=' .. selected[opt[2]] or ''),
					function()
						if opt[3] then
							local value = jobs.input(opt[3] .. ' (empty to clear): ', selected[opt[2]] or '')
							if value ~= nil then
								selected[opt[2]] = value ~= '' and value or nil
							end
						else
							selected[opt[2]] = not selected[opt[2]]
						end
						draw()
					end
				)
			end
			if vim.tbl_contains({ 'Fetch', 'Push', 'Pull', 'Commit', 'Tag', 'Remote' }, family[2]) then
				add('-T', (selected.terminal and '[x]' or '[ ]') .. ' Use interactive Git terminal', function()
					selected.terminal = not selected.terminal
					draw()
				end)
			end
			if family.options then
				add('D', 'Save these options as defaults', function()
					require('better_git.config').persist(v.repo.root, family[2], selected)
					vim.notify('Saved defaults for ' .. family[2])
				end)
			end
			local visible = actions(family)
			if subset then
				visible = vim.tbl_filter(function(a)
					return vim.list_contains(names.submenus[subset], a[2])
				end, visible)
			end
			local state = v.repo.operation or ''
			local stopped = (state:match 'Rebase' and 'Rebase' or operation_families[state]) == family[2]
				and stopped_keys[family[2]]
			for _, a in ipairs(visible) do
				local key = a[1]
				if stopped then
					key = stopped[a[2]] or (vim.list_contains(vim.tbl_values(stopped), key) and '' or key)
				end
				local reason = unavailable(v.repo, family, a)
				add(key, a[2] .. (reason and '  [' .. reason .. ']' or ''), function()
					if reason then
						return vim.notify(reason)
					end
					close()
					jobs.prompt_scope(function()
						M.run(v, a[2])
					end, function()
						M.menu(v, family, parent, subset)
					end)
				end)
			end
		elseif api.nvim_win_get_width(win) >= 72 then
			cell_width = math.floor(api.nvim_win_get_width(win) / 4)
			local cells = {}
			for col, group in ipairs(columns) do
				for row, name in ipairs(group) do
					cells[row] = cells[row] or {}
					local f = M.families[name]
					local label = row == 1 and name or ((f[1] ~= '' and f[1] .. ' ' or '  ') .. name)
					cells[row][col] = (' %-' .. (cell_width - 1) .. 's'):format(label)
					if f then
						local fn = function()
							close()
							M.menu(v, f, true)
						end
						handlers[row + 2] = handlers[row + 2] or {}
						handlers[row + 2][col] = fn
						if f[1] ~= '' then
							vim.keymap.set('n', f[1], function()
								jobs.start(fn)
							end, { buffer = buf })
						end
					end
				end
			end
			for _, line in ipairs(cells) do
				for i = 1, 4 do
					line[i] = line[i] or string.rep(' ', cell_width)
				end
				table.insert(rows, (table.concat(line):gsub('%s+$', '')))
			end
		else
			for _, f in ipairs(catalog) do
				add(f[1], f[2], function()
					close()
					M.menu(v, f, true)
				end)
			end
		end
		vim.bo[buf].modifiable = true
		api.nvim_buf_set_lines(buf, 0, -1, false, rows)
		vim.bo[buf].modifiable = false
	end
	draw()
	api.nvim_win_set_cursor(win, { cell_width and 4 or 3, 0 })
	api.nvim_create_autocmd('WinResized', {
		buffer = buf,
		callback = function()
			if api.nvim_win_is_valid(win) then
				draw()
			end
		end,
	})
	for key, step in pairs { ['<Right>'] = 1, ['<Left>'] = -1 } do
		vim.keymap.set('n', key, function()
			if cell_width then
				local cursor = api.nvim_win_get_cursor(win)
				local col = math.floor(cursor[2] / cell_width) + step
				if col >= 0 and col < 4 then
					api.nvim_win_set_cursor(win, { cursor[1], col * cell_width })
				end
			end
		end, { buffer = buf })
	end
	views.set_winbar(buf, win, '<CR> choose   <Esc> back   q close')
	vim.keymap.set('n', '<CR>', function()
		local cursor = api.nvim_win_get_cursor(win)
		local fn = handlers[cursor[1]]
		if type(fn) == 'table' then
			fn = fn[math.floor(cursor[2] / cell_width) + 1]
		end
		if fn then
			jobs.start(fn)
		end
	end, { buffer = buf })
	vim.keymap.set('n', '<Esc>', function()
		close()
		if subset then
			M.menu(v, family, true)
		elseif parent then
			M.menu(v)
		end
	end, { buffer = buf })
	vim.keymap.set('n', 'q', close, { buffer = buf })
end

function M.commit_selection(v)
	local a, b = vim.fn.line 'v', vim.fn.line '.'
	if a > b then
		a, b = b, a
	end
	local commits = {}
	for i = a, b do
		local r = v.rows[i]
		local oid = r and (r.oid or (r.entry and r.entry.code == '*' and r.entry.old))
		assert(oid, 'Select only commit rows')
		table.insert(commits, oid)
	end
	vim.cmd.normal { vim.keycode '<Esc>', bang = true }
	return setmetatable({ commits = commits }, { __index = v })
end

function M.bind(v)
	for _, f in ipairs(catalog) do
		if f[1] ~= '' and v.title ~= 'Processes' then
			views.bind(v, f[1], function()
				M.menu(v, f)
			end)
		end
	end
	views.bind(v, '?', function()
		M.menu(v)
	end)
	views.bind(v, '$', function()
		inspect.process(v.repo)
	end)
end
return M
