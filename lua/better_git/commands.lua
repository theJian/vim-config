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

local function apply_snapshot(repo, fresh)
	for _, key in ipairs {
		'root',
		'common',
		'gitdir',
		'branch',
		'oid',
		'upstream',
		'divergence',
		'bare',
		'operation',
		'entries',
	} do
		repo[key] = fresh[key]
	end
end

local function sync_snapshot(dir)
	if not dir or dir == '' or dir:find('\0', 1, true) then
		return nil
	end
	local lib = require('ffi.loader').load()
	if not lib then
		return nil
	end
	local ffi = require 'ffi'
	local abs = vim.fn.fnamemodify(dir, ':p')
	local capacity = 65536
	while capacity <= 64 * 1024 * 1024 do
		local out = ffi.new('uint8_t[?]', capacity)
		local size = tonumber(lib.ffi_git_snapshot_v1(abs, out, capacity))
		if size <= 0 then
			return nil
		end
		if size <= capacity then
			local raw = ffi.string(out, size)
			if raw:byte() == 0 then
				return nil
			end
			local fields = vim.split(raw, '\0', { plain = true })
			local snap = {
				root = fields[1],
				common = fields[2],
				gitdir = fields[3],
				branch = fields[4],
				oid = fields[5],
				upstream = fields[6],
				divergence = fields[7],
				bare = fields[8] == 'Bare',
				operation = fields[9],
				entries = {},
			}
			for i = 10, #fields - 1, 4 do
				table.insert(snap.entries, {
					layer = fields[i],
					code = fields[i + 1],
					old = fields[i + 2],
					path = fields[i + 3],
				})
			end
			return snap
		end
		capacity = size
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
	local commit_oids, commit_labels = {}, {}
	if not kind then
		local recent = jobs.git(repo, { 'log', '-n', '30', '--format=%H%x09%h %s' }, { allow_failure = true })
		if recent.code == 0 then
			for _, line in ipairs(jobs.lines(recent.stdout)) do
				local oid, desc = line:match '^(%x+)\t(.*)$'
				if oid then
					commit_oids[line] = oid
					commit_labels[line] = desc
					table.insert(items, line)
				end
			end
		end
	end
	table.insert(items, 1, 'Enter ' .. label .. '...')
	if not kind then
		table.insert(items, 2, 'HEAD')
	end
	if initial and initial ~= '' then
		table.insert(items, 1, initial)
	end
	local value = jobs.choose('Choose ' .. label, items, function(item)
		return jobs.display(commit_labels[item] or item)
	end)
	if value == 'Enter ' .. label .. '...' then
		return jobs.input(label .. ': ')
	end
	if value and commit_oids[value] then
		return commit_oids[value]
	end
	if value and kind == 'branch' then
		return value:gsub('^refs/heads/', '')
	end
	if value and kind == 'tag' then
		return value:gsub('^refs/tags/', '')
	end
	return value
end

local function optional_branch(repo)
	local res = jobs.git(repo, { 'symbolic-ref', '-q', '--short', 'HEAD' }, { allow_failure = true })
	if res.code ~= 0 then
		return nil
	end
	local name = vim.trim(res.stdout)
	return name ~= '' and name or nil
end

local function current_branch(repo)
	return assert(optional_branch(repo), 'HEAD is detached; checkout a branch first')
end

local function cursor_path(v)
	local row = v.buf and v.buf == api.nvim_get_current_buf() and views.row(v)
	if row and row.file and row.file.path then
		return row.file.path
	end
	if row and (row.file_path or row.rel_path) then
		return row.file_path or row.rel_path
	end
	if row and row.entry and row.entry.code ~= '*' and row.entry.path then
		return row.entry.path
	end
	return v.path
end

local function cursor_stash(v)
	local row = v.buf and v.buf == api.nvim_get_current_buf() and views.row(v)
	if not row then
		return nil
	end
	local entry = row.entry and row.entry.layer == 'Stashes' and row.entry
	local selector = row.selector or (entry and (entry.selector or entry.path:match '^(stash@{%d+})'))
	local oid = row.oid or (row.entry and row.entry.layer == 'Stashes' and row.entry.old)
	if selector and selector ~= '' and oid and oid ~= '' then
		return {
			selector = selector,
			oid = oid,
			subject = row.text or (row.entry and row.entry.path) or '',
		}
	end
	return nil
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
		return current_branch(r)
	end
	if key == 'pushremote' or key == 'upremote' or key == 'updest' then
		local branch = current_branch(r)
		local atom = key == 'pushremote' and 'push:remotename'
			or key == 'upremote' and 'upstream:remotename'
			or 'upstream:remoteref'
		local result =
			vim.trim(jobs.git(r, { 'for-each-ref', '--format=%(' .. atom .. ')', 'refs/heads/' .. branch }).stdout)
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
		local row = v.buf and v.buf == api.nvim_get_current_buf() and views.row(v)
		local prefix = key == 'branch' and 'refs/heads/' or 'refs/tags/'
		local initial = row and row.ref and vim.startswith(row.ref, prefix) and row.ref:sub(#prefix + 1) or nil
		return ref(r, key, key, initial)
	elseif key == 'stash' then
		local cur = cursor_stash(v)
		if cur then
			values.stash_entry = cur
			return cur.selector
		end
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
		return 'branch.' .. current_branch(r) .. '.pushRemote'
	elseif key == 'range' then
		local row = v.buf and v.buf == api.nvim_get_current_buf() and views.row(v)
		local initial = row and (row.oid or row.entry and row.entry.code == '*' and row.entry.old) or v.rev
		return jobs.input('Commit or range: ', initial or 'HEAD')
	elseif key == 'path' then
		local path = cursor_path(v)
		if path then
			return path
		end
		local raw = jobs.git(r, { 'ls-files', '-co', '--exclude-standard', '-z' }).stdout
		return jobs.choose('Path', vim.split(raw, '\0', { plain = true, trimempty = true }), jobs.display)
	elseif key == 'remoteBranch' or key == 'pushspec' then
		local branch = key == 'pushspec' and current_branch(r) or optional_branch(r)
		local remote = values.remote
		local prefix = 'refs/remotes/' .. remote .. '/'
		local items = { 'Enter destination...' }
		if branch then
			table.insert(items, branch)
		end
		for _, name in ipairs(jobs.lines(jobs.git(r, { 'for-each-ref', '--format=%(refname)', prefix }).stdout)) do
			local rb = name:sub(#prefix + 1)
			if rb ~= 'HEAD' and rb ~= branch then
				table.insert(items, rb)
			end
		end
		local title = branch and ('Destination on ' .. remote .. ' (source ' .. branch .. ')')
			or ('Branch on ' .. remote)
		local dest = jobs.choose(title, items)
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

local function check_arg(value, allow_dash)
	assert(
		type(value) == 'string'
			and value ~= ''
			and (allow_dash or value:sub(1, 1) ~= '-')
			and not value:find('\0', 1, true),
		'Invalid Git operand'
	)
	return value
end

local function approve(repo, args)
	local choice =
		jobs.choose(jobs.display(repo.root) .. '  ' .. jobs.redact(table.concat(args, ' ')), { 'Cancel', 'Run' })
	if choice == 'Run' then
		return true
	end
	if jobs.in_prompt_scope() then
		jobs.cancel()
	end
	return false
end

local function apply_family_options(args, f, selected, pos)
	local existing = {}
	local aliases = {
		['-i'] = '--interactive',
		['-u'] = f[2] == 'Push' and '--set-upstream' or nil,
		['-m'] = (f[2] == 'Cherry-pick' or f[2] == 'Revert') and '--mainline' or nil,
		['-n'] = (f[2] == 'Cherry-pick' or f[2] == 'Revert') and '--no-commit'
			or (f[2] == 'Commit' and '--no-verify')
			or (f[2] == 'Fetch' and '--no-tags')
			or nil,
		['-e'] = '--edit',
		['-S'] = f[2] == 'Stash' and '--staged' or nil,
		['-k'] = f[2] == 'Stash' and '--keep-index' or nil,
		['-p'] = (f[2] == 'Fetch' and '--prune') or (f[2] == 'Log' and '--patch') or nil,
		['-s'] = (f[2] == 'Commit' or f[2] == 'Cherry-pick' or f[2] == 'Revert') and '--signoff' or nil,
		['-f'] = (f[2] == 'Tag' or f[2] == 'Fetch') and '--force' or nil,
		['-t'] = f[2] == 'Fetch' and '--tags' or nil,
		['-r'] = f[2] == 'Pull' and '--rebase' or nil,
		['-C'] = f[2] == 'Commit' and '--reuse-message' or nil,
	}
	for _, tok in ipairs(args) do
		if tok == '--' then
			break
		end
		existing[tok] = true
		if aliases[tok] then
			existing[aliases[tok]] = true
		end
		local long = tok:match '^(--[%w-]+)='
		if long then
			existing[long] = true
		end
		local short = tok:match '^(-[SG])'
		if short then
			existing[short] = true
		end
		if vim.startswith(tok, '--force-with-lease') then
			existing['--force-with-lease'] = true
		end
		if vim.startswith(tok, '--rebase=') then
			existing['--rebase'] = true
		end
	end
	local order_map = {
		['author-date'] = '--author-date-order',
		['author-date-order'] = '--author-date-order',
		date = '--date-order',
		['date-order'] = '--date-order',
		topo = '--topo-order',
		['topo-order'] = '--topo-order',
	}
	local extra, trailing_paths = {}, nil
	for _, opt in ipairs(f.options or {}) do
		local flag, val = opt[2], selected[opt[2]]
		if val then
			local skip = existing[flag]
				or (f[2] == 'Pull' and existing['--no-rebase'] and (flag == '--rebase' or flag == '--rebase=merges'))
				or (f[2] == 'Pull' and existing['--ff-only'] and flag == '--no-ff')
				or (f[2] == 'Fetch' and existing['--no-tags'] and flag == '--tags')
				or (f[2] == 'Fetch' and existing['--tags'] and flag == '--no-tags')
				or (f[2] == 'Push' and existing['--force-with-lease'] and flag == '--force')
			if not skip then
				if flag == '--order' then
					local mapped = order_map[val]
					assert(mapped, 'Invalid log order: ' .. tostring(val) .. ' (expected author-date, date, or topo)')
					table.insert(extra, mapped)
				elseif flag == '--paths' then
					if not (f[2] == 'Diff' and args[2] == '--no-index') then
						local parts, err = jobs.split_args(val)
						assert(parts, err)
						for _, p in ipairs(parts) do
							assert(not p:find('\0', 1, true), 'Invalid Git pathspec')
						end
						trailing_paths = parts
					end
				elseif flag == '-S' or flag == '-G' then
					assert(
						type(val) == 'string' and val ~= '' and not val:find('\0', 1, true),
						'Invalid search pattern'
					)
					table.insert(extra, flag .. val)
				elseif opt[3] then
					assert(type(val) == 'string' and val ~= '' and not val:find('\0', 1, true), 'Invalid option value')
					table.insert(extra, flag .. '=' .. val)
				else
					table.insert(extra, flag)
				end
			end
		end
	end
	if f[2] == 'Rebase' and selected['--autosquash'] and not (existing['-i'] or existing['--interactive']) then
		table.insert(extra, 1, '-i')
	end
	for idx, item in ipairs(extra) do
		table.insert(args, pos + idx - 1, item)
	end
	if trailing_paths and #trailing_paths > 0 then
		if not vim.list_contains(args, '--') then
			table.insert(args, '--')
		end
		vim.list_extend(args, trailing_paths)
	end
end

local function check_stash(repo, item)
	local result = jobs.git(repo, { 'rev-parse', '--verify', item.selector }, { allow_failure = true })
	assert(result.code == 0 and vim.trim(result.stdout) == item.oid, 'The stash list changed. Select the stash again.')
end

local function special(v, name)
	local repo = v.repo
	if name == 'browse' then
		return require('better_git.browse').open_for_view(v)
	elseif name == 'process-log' then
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
		local selected = settings(repo, M.families.Tag)
		return require('better_git.branch').release(repo, selected.terminal, {
			force = selected['--force'],
			local_user = selected['--local-user'],
			message = selected['--message'],
		})
	elseif name == 'remote-prune-refspecs' then
		local remote = operand(v, 'remote', {})
		if remote then
			return require('better_git.branch').prune_refspecs(repo, remote)
		end
	elseif name == 'pull-into-upstream' then
		return require('better_git.branch').pull_upstream(repo, approve, settings(repo, M.families.Pull).terminal)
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
		local initial = cursor_path(v)
		local path
		if initial and initial ~= '' then
			path = jobs.input('Removed path: ', initial)
		else
			local deleted, seen = {}, {}
			local out = jobs.git(
				repo,
				{ 'log', '--all', '--diff-filter=D', '--name-only', '--format=' },
				{ allow_failure = true }
			).stdout
			for _, item in ipairs(jobs.lines(out)) do
				if item ~= '' and not seen[item] then
					seen[item] = true
					table.insert(deleted, item)
				end
			end
			if #deleted > 0 then
				table.insert(deleted, 1, 'Enter path...')
				path = jobs.choose('Removed path', deleted, jobs.display)
				if path == 'Enter path...' then
					path = jobs.input('Removed path: ', '')
				end
			else
				path = jobs.input('Removed path: ', '')
			end
		end
		if not path or path == '' then
			return
		end
		assert(not path:find('\0', 1, true), 'Invalid Git operand')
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
		local log_args = parent.code == 0 and { '--ancestry-path=' .. oid, vim.trim(parent.stdout) .. '..' .. tip }
			or { tip }
		apply_family_options(log_args, M.families.Log, settings(repo, M.families.Log), 1)
		return inspect.log(repo, log_args)
	elseif name == 'diff-paths' then
		local left = jobs.input 'Left file: '
		if not left then
			return
		end
		local right = jobs.input 'Right file: '
		if not right then
			return
		end
		local diff_args = { 'diff', '--no-index', '--no-ext-diff', '--no-color' }
		apply_family_options(diff_args, M.families.Diff, settings(repo, M.families.Diff), 3)
		vim.list_extend(diff_args, { '--', left, right })
		local output = jobs.git(repo, diff_args, { allow_failure = true })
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
		local input = jobs.input('Git command: git ', 'status')
		if not input then
			return
		end
		local args
		if vim.trim(input):sub(1, 1) == '[' then
			args = vim.json.decode(input)
		else
			local err
			args, err = jobs.split_args(input)
			assert(args, err)
		end
		assert(vim.islist(args) and #args > 0, 'Expected an argument list')
		for _, a in ipairs(args) do
			assert(type(a) == 'string', 'Expected string arguments')
		end
		if approve(repo, args) and status.saved(repo) then
			local r = jobs.git(repo, args, {
				write = true,
				editor = true,
				replay = true,
				literal_pathspecs = false,
				terminal = settings(repo, M.families.Process).terminal,
			})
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
		local current = current_branch(repo)
		local other = ref(repo, 'other branch', 'branch')
		if not other then
			return
		end
		local dissolve = name == 'merge-dissolve'
		return require('better_git.transfer').merge_and_remove(
			repo,
			dissolve and current or other,
			dissolve and other or current
		)
	elseif name == 'cherry-spinoff' or name == 'cherry-spinout' then
		local current = current_branch(repo)
		local name_new = jobs.input 'New branch: '
		if not name_new then
			return
		end
		jobs.git(repo, { 'check-ref-format', '--branch', check_arg(name_new) })
		local range = v.commits or operand(v, 'range', {})
		if not range or not status.saved(repo) then
			return
		end
		return require('better_git.transfer').move(
			repo,
			current,
			name_new,
			type(range) == 'string' and check_arg(range) or range,
			name == 'cherry-spinoff' and name_new or current,
			true
		)
	elseif name == 'cherry-donate' or name == 'cherry-harvest' then
		local current = current_branch(repo)
		local other = ref(repo, 'other branch', 'branch')
		if not other then
			return
		end
		local range = jobs.input('Commit or contiguous range: ', 'HEAD')
		if not range or not status.saved(repo) then
			return
		end
		local source = name == 'cherry-donate' and current or other
		local dest = source == other and current or other
		return require('better_git.transfer').move(repo, source, dest, check_arg(range), current)
	elseif name:match '^snapshot%-' or name == 'stash-worktree' then
		local message = jobs.input('Stash message: ', name)
		if message and status.saved(repo) then
			require('better_git.transfer').snapshot(repo, name:match '%-(.+)$', message, name == 'stash-worktree')
		end
	elseif name == 'sparse-edit-patterns' then
		local current = jobs.lines(jobs.git(repo, { 'sparse-checkout', 'list' }, { allow_failure = true }).stdout)
		local sv = views.open(repo, 'Sparse patterns')
		local buf = sv.buf
		vim.bo[buf].buftype, vim.bo[buf].bufhidden, vim.bo[buf].swapfile = 'acwrite', 'hide', false
		vim.bo[buf].modifiable, vim.bo[buf].readonly = true, false
		api.nvim_buf_set_lines(buf, 0, -1, false, #current > 0 and current or {})
		vim.bo[buf].modified = false
		views.set_winbar(buf, 0, ':write apply sparse patterns   q close')
		views.bind(sv, 'q', function()
			if
				vim.bo[buf].modified
				and jobs.choose('Discard unsaved sparse patterns?', { 'Keep editing', 'Discard' }) ~= 'Discard'
			then
				return
			end
			sv.back()
		end)
		api.nvim_create_autocmd('BufWriteCmd', {
			buffer = buf,
			callback = function()
				jobs.start(function()
					local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
					local values = {}
					for _, line in ipairs(lines) do
						if line ~= '' then
							assert(not line:find('\0', 1, true), 'Invalid pattern')
							table.insert(values, line)
						end
					end
					if not status.saved(repo) then
						return
					end
					local tick = api.nvim_buf_get_changedtick(buf)
					jobs.transaction(repo, function()
						jobs.git(
							repo,
							{ 'sparse-checkout', 'set', '--no-cone', '--stdin' },
							{ stdin = #values > 0 and (table.concat(values, '\n') .. '\n') or '', write = true }
						)
					end)
					if api.nvim_buf_is_valid(buf) and api.nvim_buf_get_changedtick(buf) == tick then
						vim.bo[buf].modified = false
					end
					vim.notify 'Updated sparse-checkout patterns'
				end)
			end,
		})
	elseif name == 'edit-ignore' or name == 'ignore' then
		if name == 'edit-ignore' then
			return vim.cmd.edit(vim.fn.fnameescape(repo.root .. '/.gitignore'))
		end
		local cpath = cursor_path(v)
		local targets = {
			{ label = '.gitignore', path = repo.root .. '/.gitignore' },
		}
		local clean = cpath and cpath:gsub('/+$', '') or ''
		local dir = clean ~= '' and vim.fs.dirname(clean) or nil
		if dir and dir ~= '' and dir ~= '.' then
			table.insert(
				targets,
				{ label = dir .. '/.gitignore', path = repo.root .. '/' .. dir .. '/.gitignore', subdir = dir }
			)
		end
		table.insert(targets, {
			label = '.git/info/exclude',
			path = (repo.common or (repo.root .. '/.git')) .. '/info/exclude',
		})
		local ex = jobs.git(repo, { 'config', '--path', '--get', 'core.excludesFile' }, { allow_failure = true })
		local global_path = ex.code == 0 and vim.trim(ex.stdout) or ''
		if global_path == '' then
			local xdg = vim.env.XDG_CONFIG_HOME or (vim.env.HOME and (vim.env.HOME .. '/.config'))
			if xdg and xdg ~= '' then
				global_path = xdg .. '/git/ignore'
			end
		end
		if global_path ~= '' then
			table.insert(targets, { label = 'Global (' .. jobs.display(global_path) .. ')', path = global_path })
		end
		local target = jobs.choose('Add ignore rule to', targets, function(item)
			return item.label
		end)
		if not target then
			return
		end
		local rule
		if clean ~= '' then
			local is_dir = cpath:sub(-1) == '/'
			local base = vim.fs.basename(clean)
			local rel = target.subdir and base or clean
			local variants, seen = {}, {}
			local function add_variant(pat)
				if pat and pat ~= '' and not seen[pat] then
					seen[pat] = true
					table.insert(variants, pat)
				end
			end
			add_variant('/' .. rel .. (is_dir and '/' or ''))
			add_variant(base .. (is_dir and '/' or ''))
			local ext = not is_dir and base:match '^.+%.([^./]+)$'
			if ext and ext ~= '' then
				add_variant('*.' .. ext)
			end
			if not target.subdir and dir and dir ~= '' and dir ~= '.' then
				add_variant('/' .. dir .. '/')
			end
			table.insert(variants, 'Custom pattern...')
			rule = jobs.choose('Ignore pattern', variants)
			if not rule then
				return
			end
			if rule == 'Custom pattern...' then
				rule = jobs.input('Ignore pattern: ', rel)
			end
		else
			rule = jobs.input 'Ignore pattern: '
		end
		if not rule then
			return
		end
		assert(rule ~= '' and not rule:find '[%z\n\r]', 'Enter a single ignore rule')
		local real_root = status.canonical(repo.root)
		local real_target = status.canonical(target.path)
		if vim.startswith(real_target, real_root .. '/') then
			local rel_ignore = real_target:sub(#real_root + 2)
			if not status.saved(repo, { rel_ignore }) then
				return
			end
		end
		vim.fn.mkdir(vim.fs.dirname(target.path), 'p')
		local file = assert(io.open(target.path, 'a+b'))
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
	elseif name == 'undo' then
		return require('better_git.undo').undo(repo)
	elseif name == 'redo' then
		return require('better_git.undo').redo(repo)
	elseif name == 'cherry-clipboard-clear' then
		return require('better_git.cherry').clear(repo)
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
		local selected = settings(repo, M.families.Push)
		local args = { 'push', '--force-with-lease=' .. full .. ':' .. oid }
		apply_family_options(args, M.families.Push, selected, 2)
		vim.list_extend(args, { remote, 'HEAD:' .. full })
		if approve(repo, args) and status.saved(repo) then
			jobs.git(repo, args, { write = true, terminal = selected.terminal })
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
		and a[2] ~= 'browse'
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
	local state = repo.operation or 'Clean'
	local lower = state:lower()
	local has_conflicts = false
	for _, e in ipairs(repo.entries or {}) do
		if e.layer == 'Conflicts' then
			has_conflicts = true
			break
		end
	end
	local continuation = a[2]:match '%-continue$'
		or a[2]:match '%-skip$'
		or a[2]:match '%-abort$'
		or a[2] == 'rebase-edit-todo'
	if continuation then
		local active = (family[2] == 'Rebase' and lower:find('rebase', 1, true) ~= nil)
			or (family[2] == 'Merge' and lower == 'merge')
			or (family[2] == 'Revert' and lower:find('revert', 1, true) ~= nil)
			or (family[2] == 'Cherry-pick' and lower:find('cherrypick', 1, true) ~= nil)
			or (family[2] == 'Patches' and lower == 'applymailbox')
		if vim.tbl_contains({ 'Rebase', 'Merge', 'Revert', 'Cherry-pick', 'Patches' }, family[2]) and not active then
			return 'no operation in progress'
		end
		if a[2]:match '%-continue$' and has_conflicts then
			return 'resolve and stage conflicts first'
		end
		return
	end
	if family[2] == 'Bisect' then
		local bisecting = state == 'Bisect'
		if bisecting and (a[2] == 'bisect-start' or a[2] == 'bisect-run') then
			return 'bisect in progress'
		end
		if
			not bisecting
			and vim.tbl_contains({ 'bisect-good', 'bisect-bad', 'bisect-skip', 'bisect-reset', 'bisect-mark' }, a[2])
		then
			return 'no bisect in progress'
		end
		return
	end
	if state == 'Clean' or state == 'Bisect' then
		return
	end
	local op_msg = 'operation in progress: ' .. state
	if family[2] == 'Rebase' or family[2] == 'Cherry-pick' or family[2] == 'Revert' then
		return op_msg
	end
	if family[2] == 'Merge' and a[2] ~= 'merge-preview' then
		return op_msg
	end
	if family[2] == 'Patches' and a[2] == 'am-apply' then
		return op_msg
	end
	if family[2] == 'Commit' then
		if
			vim.tbl_contains({
				'commit-instant-fixup',
				'commit-instant-squash',
				'commit-alter',
				'commit-augment',
				'commit-revise',
				'commit-fixup',
				'commit-squash',
			}, a[2])
		then
			return op_msg
		end
		if a[2] == 'commit-create' and (has_conflicts or lower:find('rebase', 1, true) or lower == 'applymailbox') then
			return has_conflicts and 'resolve conflicts first' or op_msg
		end
		if
			(a[2] == 'commit-amend' or a[2] == 'commit-extend' or a[2] == 'commit-reword')
			and (has_conflicts or lower == 'merge' or lower == 'applymailbox')
		then
			return has_conflicts and 'resolve conflicts first' or op_msg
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
	for _, mod in ipairs { 'diff', 'inspect', 'custom' } do
		local mod_tbl = require('better_git.' .. mod)
		local list = type(mod_tbl.names) == 'function' and mod_tbl.names() or mod_tbl.names or {}
		for _, name in ipairs(list) do
			all[name] = true
		end
	end
	local result = vim.tbl_keys(all)
	table.sort(result)
	return result
end

local function run_action(v, name)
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
	if names.bindings.Blame[name] and v.title ~= 'Blame' then
		local bv = package.loaded['better_git.blame'] and require('better_git.blame').for_buf(v.buf)
		if bv then
			v = bv
		end
	end
	for title, bindings in pairs(names.bindings) do
		if bindings[name] and (v.title == title or v.status and title == 'Status') then
			return assert(v.normal[bindings[name]], 'Unavailable in this view')()
		end
	end
	if not M.actions[name] then
		local custom_spec = require('better_git.custom').get(name)
		if custom_spec then
			return require('better_git.custom').run(v, custom_spec)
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
	if v and v.repo and v.repo.root then
		local current, err = status.discover(v.repo.root)
		if current then
			apply_snapshot(v.repo, current)
		elseif a[2]:match '%-continue$' or a[2]:match '%-skip$' or a[2]:match '%-abort$' then
			error(err, 0)
		end
	end
	local reason = unavailable(v.repo, f, a)
	assert(not reason, reason)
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
		elseif token:sub(1, 1) == '$' then
			local key = token:sub(2)
			local value = operand(v, key, values)
			if not value then
				return
			end
			if key == 'stash' and (mode == 'read' or name == 'stash-apply') then
				value = values.stash_entry.oid
			end
			values[key] = value
			if key == 'message' and value == '' then
				if args[#args] == '-m' then
					table.remove(args)
				end
			elseif key == 'program' then
				local prog_args, err = jobs.split_args(value)
				assert(prog_args and #prog_args > 0, err or 'Enter a command')
				check_arg(prog_args[1])
				for i = 2, #prog_args do
					assert(not prog_args[i]:find('\0', 1, true), 'Invalid Git operand')
				end
				vim.list_extend(args, prog_args)
			elseif
				args[#args] == '--grep'
				or args[#args] == '--author'
				or args[#args] == '-S'
				or args[#args] == '-G'
			then
				check_arg(value, true)
				local prev = args[#args]
				args[#args] = prev .. (prev:sub(1, 2) == '--' and '=' or '') .. value
			else
				-- A path following -- is always literal (including an initial dash).
				local allow_dash = args[#args] == '--'
					or key == 'amendfix'
					or key == 'rewordfix'
					or key == 'pattern'
					or key == 'author'
				table.insert(args, check_arg(value, allow_dash))
			end
		else
			table.insert(args, token)
		end
	end
	if name == 'file-unstage' and v.repo.oid == '' then
		args = { 'rm', '--cached', '-f', '--', values.path }
	end
	local selected = settings(v.repo, f)
	local allow_options = not (args[1] == 'stash' and args[2] ~= 'push')
		and not vim.tbl_contains({ '--abort', '--continue', '--skip', '--edit-todo' }, args[2] or '')
		and not (f[2] == 'Merge' and args[1] == 'diff')
		and not (f[2] == 'Log' and args[1] == 'cherry')
		and not (f[2] == 'Tag' and (args[1] ~= 'tag' or args[2] == '-v' or args[2] == '-d'))
	if allow_options then
		local pos = f[2] == 'Log' and 1 or (args[1] == 'stash' and 3 or 2)
		apply_family_options(args, f, selected, pos)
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

function M.run(v, name)
	if v and v.sync_change then
		return v.sync_change(function()
			return run_action(v, name)
		end)
	end
	return run_action(v, name)
end

-- During a stopped operation the familiar prefix keys act on that sequence.
local stopped_keys = {
	Merge = { ['merge-continue'] = 'm', ['merge-abort'] = 'a' },
	Rebase = { ['rebase-continue'] = 'r', ['rebase-skip'] = 's', ['rebase-edit-todo'] = 'e', ['rebase-abort'] = 'a' },
	['Cherry-pick'] = { ['cherry-pick-continue'] = 'A', ['cherry-pick-skip'] = 's', ['cherry-pick-abort'] = 'a' },
	Revert = { ['revert-continue'] = 'V', ['revert-skip'] = 's', ['revert-abort'] = 'a' },
	Patches = { ['am-continue'] = 'm', ['am-skip'] = 's', ['am-abort'] = 'a' },
	Bisect = {
		['bisect-good'] = 'g',
		['bisect-bad'] = 'B',
		['bisect-skip'] = 's',
		['bisect-reset'] = 'r',
		['bisect-mark'] = 'm',
		['bisect-log'] = 'l',
	},
}
local operation_families = {
	CherryPick = 'Cherry-pick',
	CherryPickSequence = 'Cherry-pick',
	Revert = 'Revert',
	RevertSequence = 'Revert',
	Merge = 'Merge',
	ApplyMailbox = 'Patches',
	Bisect = 'Bisect',
}

local terminal_families = {
	Fetch = true,
	Push = true,
	Pull = true,
	Commit = true,
	Tag = true,
	Remote = true,
	Rebase = true,
	Merge = true,
	['Cherry-pick'] = true,
	Revert = true,
	Submodule = true,
	Subtree = true,
}

local function sync_git(repo, args)
	local cmd = { jobs.executable, '-C', repo.root }
	vim.list_extend(cmd, args)
	return vim.system(cmd, { text = true }):wait()
end

local function norm_config_key(k)
	local sec, mid, var = k:match '^([^.]+)%.(.*)%.([^.]+)$'
	if sec then
		return sec:lower() .. '.' .. mid .. '.' .. var:lower()
	end
	local s2, v2 = k:match '^([^.]+)%.([^.]+)$'
	return s2 and (s2:lower() .. '.' .. v2:lower()) or k:lower()
end

local function sync_config_map(repo)
	local res = sync_git(repo, { 'config', '--list', '-z' })
	local map = {}
	if res.code ~= 0 then
		return map
	end
	for _, entry in ipairs(vim.split(res.stdout or '', '\0', { plain = true, trimempty = true })) do
		local k, v = entry:match '^(.-)\n(.*)$'
		if not k then
			k, v = entry, 'true'
		end
		map[norm_config_key(k)] = v
	end
	return map
end

local function set_git_config(repo, key, value)
	if value == nil then
		return
	end
	if value == '' or value == 'unset' then
		local res = jobs.git(repo, { 'config', '--unset-all', '--', key }, { write = true, allow_failure = true })
		assert(res.code == 0 or res.code == 5, res.stderr)
	else
		jobs.git(repo, { 'config', '--', key, value }, { write = true })
	end
end

local columns = {
	{ 'Inspect', 'Diff', 'Compare', 'Log', 'References', 'Bisect', 'File' },
	{ 'Change', 'Commit', 'Selection', 'Branch', 'Merge', 'Rebase', 'Cherry-pick', 'Revert', 'Reset', 'Stash' },
	{ 'Transfer', 'Fetch', 'Pull', 'Push', 'Remote', 'Patches', 'Bundle' },
	{ 'More', 'Tag', 'Notes', 'Worktree', 'Submodule', 'Subtree', 'Sparse', 'WIP', 'Process' },
}

function M.menu(v, family, parent, subset)
	if v and v.repo and v.repo.root then
		local fresh = sync_snapshot(v.repo.root)
		if fresh then
			apply_snapshot(v.repo, fresh)
		end
	end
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
	local rows, handlers, marks, bound_keys = {}, {}, {}, {}
	local cell_width, col_count
	local active_remote
	local drawn, resizing, last_width, last_target = false, false, nil, nil
	local function close()
		if api.nvim_win_is_valid(win) then
			api.nvim_win_close(win, true)
		end
		if api.nvim_win_is_valid(origin) then
			api.nvim_set_current_win(origin)
		end
	end
	local function bind_key(key, fn)
		if key ~= '' then
			bound_keys[key] = true
			vim.keymap.set('n', key, function()
				jobs.start(fn)
			end, { buffer = buf, nowait = true })
		end
	end
	local function add(key, label, fn, hl)
		rows[#rows + 1] = string.format(' %-4s %s', key, label)
		handlers[#rows] = fn
		if hl then
			table.insert(marks, { line = #rows - 1, hl = hl })
		end
		bind_key(key, fn)
	end
	local function draw()
		if not api.nvim_buf_is_valid(buf) then
			return
		end
		local prev_cursor = drawn and api.nvim_win_is_valid(win) and api.nvim_win_get_cursor(win) or nil
		for k in pairs(bound_keys) do
			pcall(vim.keymap.del, 'n', k, { buffer = buf })
		end
		bound_keys = {}
		rows, handlers, marks =
			{
				(' %s   %s   %s'):format(subset or family and family[2] or 'Actions', jobs.display(v.repo.branch or ''), jobs.display(v.repo.root)),
				'',
			}, {}, { { line = 0, hl = 'BetterGitSectionHeading' } }
		cell_width, col_count = nil, nil
		local win_width = api.nvim_win_is_valid(win) and api.nvim_win_get_width(win) or 80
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
			if terminal_families[family[2]] then
				add('-T', (selected.terminal and '[x]' or '[ ]') .. ' Use interactive Git terminal', function()
					selected.terminal = not selected.terminal
					draw()
				end)
			end
			if subset == 'branch-configure' or subset == 'remote-configure' then
				local cfg = sync_config_map(v.repo)
				local sym = sync_git(v.repo, { 'symbolic-ref', '-q', '--short', 'HEAD' })
				local branch = sym.code == 0 and vim.trim(sym.stdout) or ''
				local function add_input_cfg(key, cfg_key, guard)
					local cur = cfg[norm_config_key(cfg_key)]
					add(key, cfg_key .. ' = ' .. jobs.display(cur or '(unset)'), function()
						if guard then
							guard()
						end
						local val = jobs.input(cfg_key .. ' (empty to unset): ', cur or '')
						set_git_config(v.repo, cfg_key, val)
						draw()
					end)
				end
				local function add_enum_cfg(key, cfg_key, choices, guard)
					local cur = cfg[norm_config_key(cfg_key)]
					add(key, cfg_key .. ' = ' .. jobs.display(cur or '(unset)'), function()
						if guard then
							guard()
						end
						local val = jobs.choose(cfg_key, choices)
						set_git_config(v.repo, cfg_key, val)
						draw()
					end)
				end
				if subset == 'branch-configure' then
					if branch ~= '' then
						local bprefix = 'branch.' .. branch .. '.'
						add_input_cfg('r', bprefix .. 'remote')
						add_input_cfg('m', bprefix .. 'merge')
						add_input_cfg('R', bprefix .. 'pushRemote')
						add_enum_cfg('b', bprefix .. 'rebase', { 'true', 'false', 'merges', 'unset' })
					else
						add('', 'HEAD is detached (checkout a branch to configure branch.*)', function() end, 'Comment')
					end
					add_enum_cfg('P', 'pull.rebase', { 'true', 'false', 'merges', 'unset' })
				else
					local remotes = jobs.lines(sync_git(v.repo, { 'remote' }).stdout)
					if not active_remote or not vim.list_contains(remotes, active_remote) then
						local br = branch ~= '' and cfg[norm_config_key('branch.' .. branch .. '.remote')]
						local pd = cfg[norm_config_key 'remote.pushDefault']
						active_remote = (br and vim.list_contains(remotes, br) and br)
							or (pd and vim.list_contains(remotes, pd) and pd)
							or (vim.list_contains(remotes, 'origin') and 'origin')
							or remotes[1]
					end
					add_input_cfg('p', 'remote.pushDefault')
					if active_remote then
						add('s', 'remote: ' .. jobs.display(active_remote) .. ' (switch)', function()
							local picked = jobs.choose('Configure remote', remotes)
							if picked then
								active_remote = picked
								draw()
							end
						end)
						local rprefix = 'remote.' .. active_remote .. '.'
						add_input_cfg('e', rprefix .. 'url')
						add_input_cfg('E', rprefix .. 'pushurl')
						add_enum_cfg('t', rprefix .. 'tagOpt', { '--tags', '--no-tags', 'unset' })
					else
						add('', '(no remotes configured)', function() end, 'Comment')
					end
				end
			end
			local visible = actions(family)
			if subset then
				visible = vim.tbl_filter(function(a)
					return vim.list_contains(names.submenus[subset], a[2])
				end, visible)
			end
			if not subset then
				local d_taken = false
				for _, a in ipairs(visible) do
					if a[1] == 'D' then
						d_taken = true
						break
					end
				end
				local d_key = d_taken and 'gD' or 'D'
				local function defaults_menu()
					local action = jobs.choose('Defaults for ' .. family[2], { 'Save defaults', 'Reset defaults' })
					if action == 'Save defaults' then
						require('better_git.config').persist(v.repo.root, family[2], selected)
						vim.notify('Saved defaults for ' .. family[2])
					elseif action == 'Reset defaults' then
						require('better_git.config').reset(v.repo.root, family[2])
						options[v.repo.root .. '\0' .. family[2]] = nil
						vim.notify('Reset defaults for ' .. family[2])
						draw()
					end
				end
				add(d_key, 'Save or reset defaults', defaults_menu)
				bind_key('=d', defaults_menu)
			end
			local state = v.repo.operation or ''
			local stopped = (state:match 'Rebase' and 'Rebase' or operation_families[state]) == family[2]
				and stopped_keys[family[2]]
			if #rows > 2 then
				table.insert(rows, '')
			end
			local items = {}
			for _, a in ipairs(visible) do
				local key = a[1]
				if stopped then
					key = stopped[a[2]] or (vim.list_contains(vim.tbl_values(stopped), key) and '' or key)
				end
				local reason = unavailable(v.repo, family, a)
				local hl = reason and 'Comment' or (stopped and stopped[a[2]] and 'DiagnosticWarn' or nil)
				local fn = function()
					if reason then
						return vim.notify(reason)
					end
					close()
					jobs.prompt_scope(function()
						M.run(v, a[2])
					end, function()
						M.menu(v, family, parent, subset)
					end)
				end
				table.insert(items, {
					key = key,
					label = a[2] .. (reason and '  [' .. reason .. ']' or ''),
					fn = fn,
					hl = hl,
				})
			end
			if not subset and win_width >= 88 and #items >= 4 then
				local cols = (win_width >= 132 and #items >= 9) and 3 or 2
				col_count = cols
				cell_width = math.floor(win_width / cols)
				local per_col = math.ceil(#items / cols)
				local base_row = #rows
				for r = 1, per_col do
					local line_idx = base_row + r
					handlers[line_idx] = {}
					local line_parts = {}
					for c = 1, cols do
						local item = items[(c - 1) * per_col + r]
						if item then
							handlers[line_idx][c] = item.fn
							bind_key(item.key, item.fn)
							local raw = string.format(' %-4s %s', item.key, item.label)
							if c < cols and vim.fn.strdisplaywidth(raw) >= cell_width then
								raw = vim.fn.strcharpart(raw, 0, cell_width - 2) .. '… '
							end
							local padded = c < cols
									and (raw .. string.rep(' ', math.max(0, cell_width - vim.fn.strdisplaywidth(raw))))
								or raw
							local start_col = (c - 1) * cell_width
							if item.hl then
								table.insert(marks, {
									line = line_idx - 1,
									col = start_col,
									end_col = start_col + #padded,
									hl = item.hl,
								})
							end
							line_parts[c] = padded
						elseif c < cols then
							line_parts[c] = string.rep(' ', cell_width)
						else
							line_parts[c] = ''
						end
					end
					rows[line_idx] = (table.concat(line_parts):gsub('%s+$', ''))
				end
			else
				for _, item in ipairs(items) do
					add(item.key, item.label, item.fn, item.hl)
				end
			end
		elseif win_width >= 72 then
			col_count = 4
			cell_width = math.floor(win_width / 4)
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
						bind_key(f[1], fn)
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
		api.nvim_buf_clear_namespace(buf, views.ns, 0, -1)
		for _, m in ipairs(marks) do
			if m.col then
				local line_len = #(rows[m.line + 1] or '')
				local s1 = math.min(m.col, line_len)
				local s2 = math.min(m.end_col, line_len)
				if s1 < s2 then
					api.nvim_buf_set_extmark(buf, views.ns, m.line, s1, { end_col = s2, hl_group = m.hl })
				end
			else
				api.nvim_buf_set_extmark(buf, views.ns, m.line, 0, { line_hl_group = m.hl })
			end
		end
		local target = math.min(#rows + 1, math.max(12, math.floor(vim.o.lines * 0.5)))
		last_width, last_target = win_width, target
		if api.nvim_win_is_valid(win) and api.nvim_win_get_height(win) ~= target then
			resizing = true
			pcall(api.nvim_win_set_height, win, target)
			resizing = false
		end
		if api.nvim_win_is_valid(win) then
			if prev_cursor then
				local r = math.max(1, math.min(prev_cursor[1], #rows))
				local c = math.max(0, math.min(prev_cursor[2], #(rows[r] or '')))
				api.nvim_win_set_cursor(win, { r, c })
			else
				local init_row = family and 3 or (cell_width and 4 or 3)
				api.nvim_win_set_cursor(win, { math.min(init_row, #rows), 0 })
			end
		end
		drawn = true
	end
	draw()
	local resize_au = api.nvim_create_autocmd('WinResized', {
		callback = function()
			if resizing or not api.nvim_win_is_valid(win) or api.nvim_win_get_buf(win) ~= buf then
				return
			end
			local cur_w = api.nvim_win_get_width(win)
			local cur_target = math.min(#rows + 1, math.max(12, math.floor(vim.o.lines * 0.5)))
			if cur_w ~= last_width or cur_target ~= last_target then
				draw()
			end
		end,
	})
	api.nvim_create_autocmd('BufWipeout', {
		buffer = buf,
		once = true,
		callback = function()
			api.nvim_del_autocmd(resize_au)
		end,
	})
	for key, step in pairs { ['<Right>'] = 1, ['<Left>'] = -1 } do
		vim.keymap.set('n', key, function()
			if cell_width and col_count then
				local cursor = api.nvim_win_get_cursor(win)
				if type(handlers[cursor[1]]) == 'table' then
					local col = math.floor(cursor[2] / cell_width) + step
					if col >= 0 and col < col_count then
						api.nvim_win_set_cursor(win, { cursor[1], col * cell_width })
					end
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
	if v.title ~= 'Processes' then
		views.bind(v, 'go', function()
			M.run(v, 'browse')
		end)
		views.bind(v, 'gu', function()
			M.run(v, 'undo')
		end)
		views.bind(v, 'gU', function()
			M.run(v, 'redo')
		end)
		require('better_git.custom').bind(v)
	end
end
return M
