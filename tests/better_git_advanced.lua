vim.opt.rtp:prepend(vim.fn.getcwd())
local commands = require 'better_git.commands'
local jobs = require 'better_git.jobs'
local status = require 'better_git.status'
local api = vim.api
local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
local dir = root .. '/work'
local function git(cwd, ...)
	local r = vim.system({ 'git', '-C', cwd, ... }):wait()
	assert(r.code == 0, r.stderr)
	return vim.trim(r.stdout)
end
git(root, 'init', '-q', '-b', 'main', dir)
git(dir, 'config', 'user.name', 'Tester')
git(dir, 'config', 'user.email', 't@example.test')
vim.fn.mkdir(dir .. '/src', 'p')
vim.fn.writefile({ 'base' }, dir .. '/src/a')
git(dir, 'add', '.')
git(dir, 'commit', '-qm', 'base')
local base = git(dir, 'rev-parse', 'HEAD')
vim.fn.writefile({ 'change' }, dir .. '/src/a')
git(dir, 'commit', '-qam', 'change')
local tip = git(dir, 'rev-parse', 'HEAD')
local done, failure
jobs.start(function()
	local ok, err = pcall(function()
		local repo = assert(status.discover(dir))
		local v = { repo = repo }
		local function run(name, answers)
			local pending = vim.list_slice(answers or {})
			vim.ui.select = function(items, opts, cb)
				local pick = table.remove(pending, 1)
				assert(vim.list_contains(items, pick), opts.prompt .. ': ' .. vim.inspect { pick, items })
				cb(pick)
			end
			vim.ui.input = function(opts, cb)
				local answer = table.remove(pending, 1)
				assert(answer, opts.prompt)
				cb(answer)
			end
			commands.run(v, name)
			assert(#pending == 0, 'unused answers for ' .. name)
		end
		v.path, v.line = 'src/a', 1
		run('log-trace-definition', { '1,1' })
		local trace = require('better_git.view').buffers[api.nvim_get_current_buf()]
		assert(trace.title == 'Log' and trace.rows[1].oid == tip)
		trace.back()
		run('log-merged', { 'Enter revision...', base, 'refs/heads/main' })
		local merged = require('better_git.view').buffers[api.nvim_get_current_buf()]
		assert(merged.rows[1].oid == tip and merged.rows[2].oid == base)
		merged.back()
		v.path, v.line = nil, nil
		local removal = require('better_git.blame').open(repo, 'src/a', base .. '..' .. tip, true, 1, true)
		assert(removal.rows[1].oid == tip, 'Expected attribution to the removing commit')
		removal.back()
		local diff = require('better_git.diff').open(
			repo,
			{ 'diff', '--unified=0', '--word-diff', base .. '..' .. tip, '--', 'src/a' }
		)
		assert(diff.rows[1].text:find('--unified=0', 1, true))
		diff.diff 'diff-toggle-refine-hunk'
		assert(not diff.rows[1].text:find('--word-diff', 1, true))
		diff.back()
		local bundle = root .. '/demo.bundle'
		run('bundle-create', { bundle, 'main' })
		run('bundle-verify', { bundle })
		run('bundle-list-heads', { bundle })
		assert(api.nvim_get_current_line():find(tip, 1, true))
		git(root, 'clone', '-q', bundle, 'clone')
		assert(git(root .. '/clone', 'rev-parse', 'main') == tip)
		run('worktree-create', { 'linked', root .. '/linked', 'HEAD' })
		local linked = assert(status.discover(root .. '/linked'))
		assert(linked.root ~= repo.root and linked.common == repo.common)
		run('worktree-lock', { linked.root })
		run('worktree-unlock', { linked.root })
		run('worktree-remove', { linked.root, 'Run' })
		run('tag-create', { 'v1', 'HEAD' })
		run('tag-release', { 'v2', 'Annotated', 'Version two' })
		assert(git(dir, 'cat-file', '-t', 'v2') == 'tag')
		if vim.fn.executable 'ssh-keygen' == 1 then
			local key = root .. '/fixture-key'
			local generated = vim.system({ 'ssh-keygen', '-q', '-t', 'ed25519', '-N', '', '-f', key }):wait()
			assert(generated.code == 0, generated.stderr)
			vim.fn.writefile({ 't@example.test ' .. vim.fn.readfile(key .. '.pub')[1] }, root .. '/signers')
			git(dir, 'config', 'gpg.format', 'ssh')
			git(dir, 'config', 'user.signingkey', key)
			git(dir, 'config', 'gpg.ssh.allowedSignersFile', root .. '/signers')
			run('tag-release', { 'v3', 'Signed', 'Signed release' })
			git(dir, 'verify-tag', 'v3')
		end
		run('checkout', { 'refs/tags/v1' })
		assert(git(dir, 'rev-parse', '--abbrev-ref', 'HEAD') == 'HEAD')
		run('branch-or-checkout', { 'Enter revision...', 'new-topic', 'HEAD' })
		assert(git(dir, 'symbolic-ref', '--short', 'HEAD') == 'new-topic')
		run('checkout', { 'refs/heads/main' })
		local saved_log = git(dir, 'reflog', '--format=%H %gs %ge', 'new-topic')
		run('branch-shelve', { 'refs/heads/new-topic', 'Move ref' })
		assert(git(dir, 'rev-parse', 'refs/shelved/new-topic') == tip)
		run('branch-unshelve', { 'refs/shelved/new-topic', 'Move ref' })
		assert(git(dir, 'reflog', '--format=%H %gs %ge', 'new-topic') == saved_log)
		assert(git(dir, 'rev-parse', 'v1') == tip)
		run('format-patch', { root, base .. '..' .. tip })
		local mail = vim.fn.glob(root .. '/*.patch')
		git(dir, 'switch', '-qc', 'replay', base)
		run('am-apply', { mail })
		assert(git(dir, 'show', 'HEAD:src/a') == 'change')
		git(dir, 'switch', '-q', 'main')
		run('bisect-start', { 'Enter bad...', tip, 'Enter good...', base, 'Run' })
		assert(git(dir, 'bisect', 'log'):find('good', 1, true))
		run('bisect-reset', { 'Run' })

		vim.fn.writefile({ 'staged' }, dir .. '/src/a')
		git(dir, 'add', 'src/a')
		vim.fn.writefile({ 'worktree' }, dir .. '/src/a')
		run('snapshot-both', { 'both layers' })
		assert(git(dir, 'show', 'stash@{0}:src/a') == 'worktree')
		assert(git(dir, 'show', 'stash@{0}^2:src/a') == 'staged')
		run('snapshot-index', { 'index snapshot' })
		assert(git(dir, 'show', 'stash@{0}:src/a') == 'staged')
		run('stash-worktree', { 'unstaged only' })
		assert(git(dir, 'show', ':src/a') == 'staged' and vim.fn.readfile(dir .. '/src/a')[1] == 'staged')
		-- The ordinal selected by the user can change while confirmation is open.
		local prior = git(dir, 'rev-parse', 'stash@{0}')
		vim.ui.select = function(items, _, cb)
			if type(items[1]) == 'table' then
				cb(items[1])
				return
			end
			git(dir, 'stash', 'store', '-m', 'external stash', git(dir, 'rev-parse', 'stash@{1}'))
			cb 'Run'
		end
		local removed, reason = pcall(commands.run, v, 'stash-drop')
		assert(not removed and tostring(reason):find('stash list changed', 1, true))
		assert(git(dir, 'rev-parse', 'stash@{1}') == prior)
		run 'wip-snapshot'
		local ref = require('better_git.wip').ref(repo)
		assert(git(dir, 'show', ref .. ':src/a') == 'staged')
		vim.fn.writefile({ 'later' }, dir .. '/src/a')
		v.path = 'src/a'
		run('wip-restore', { 'Run' })
		assert(vim.fn.readfile(dir .. '/src/a')[1] == 'staged')
		git(dir, 'reset', '--hard', 'HEAD')
		run('sparse-set', { 'src', 'Run' })
		assert(git(dir, 'sparse-checkout', 'list') == 'src')
		run('sparse-disable', { 'Run' })
		-- One branch donates its tip. Both resulting trees and HEAD matter.
		git(dir, 'branch', 'dest', base)
		run('cherry-donate', { 'refs/heads/dest', tip, 'Move commits' })
		assert(git(dir, 'symbolic-ref', '--short', 'HEAD') == 'main')
		assert(git(dir, 'rev-parse', 'main') == base)
		assert(git(dir, 'show', 'dest:src/a') == 'change')
		run('merge-absorb', { 'refs/heads/dest', 'Merge and delete locally' })
		assert(git(dir, 'branch', '--list', 'dest') == '' and git(dir, 'show', 'main:src/a') == 'change')
		run('cherry-spinout', { 'split-changes', 'HEAD', 'Move commits' })
		assert(git(dir, 'rev-parse', 'HEAD') == base and git(dir, 'show', 'split-changes:src/a') == 'change')
		git(dir, 'switch', 'split-changes')
		run('merge-dissolve', { 'refs/heads/main', 'Merge and delete locally' })
		assert(
			git(dir, 'branch', '--list', 'split-changes') == ''
				and git(dir, 'symbolic-ref', '--short', 'HEAD') == 'main'
		)
		git(dir, '-c', 'protocol.file.allow=always', 'submodule', 'add', '-q', root .. '/clone', 'module')
		run 'submodule-list'
		assert(table.concat(api.nvim_buf_get_lines(0, 0, -1, false), ' '):find('module', 1, true))
	end)
	done, failure = true, not ok and err
end)
assert(
	vim.wait(30000, function()
		return done
	end),
	'advanced Git operations timed out'
)
vim.fn.delete(root, 'rf')
assert(not failure, failure)
print 'Better Git bundles, worktrees, tagging, mail, bisect, stashes, WIP, sparse checkout, commit transfer and submodules passed'
