-- Exercise the same command catalog and Git jobs used by the transient menus.
vim.opt.rtp:prepend(vim.fn.getcwd())
local commands = require 'better_git.commands'
local jobs = require 'better_git.jobs'
local status = require 'better_git.status'
local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
local function git(dir, ...)
	local r = vim.system({ 'git', '-C', dir, ... }):wait()
	assert(r.code == 0, r.stderr)
	return vim.trim(r.stdout)
end
local function identity(dir)
	git(dir, 'config', 'user.name', 'Test')
	git(dir, 'config', 'user.email', 't@localhost')
end
local function put(dir, text)
	vim.fn.writefile({ text }, dir .. '/tracked')
	git(dir, 'add', 'tracked')
	git(dir, 'commit', '-qm', text)
end
git(root, 'init', '--bare', '-b', 'main', 'central.git')
git(root, 'clone', 'central.git', 'first')
local dir = root .. '/first'
identity(dir)
put(dir, 'base')
git(dir, 'push', '-u', 'origin', 'main')
git(root, 'clone', 'central.git', 'other')
identity(root .. '/other')
local done, failure
jobs.start(function()
	local ok, err = pcall(function()
		local repo = assert(status.discover(dir))
		local v = { repo = repo }
		local choices = {}
		local function run(name, ...)
			choices = { ... }
			commands.run(v, name)
			assert(#choices == 0, 'Unused choice for ' .. name)
		end
		vim.ui.select = function(items, _, cb)
			local wanted = table.remove(choices, 1)
			assert(vim.list_contains(items, wanted), vim.inspect { wanted, items })
			cb(wanted)
		end
		-- Gate a child on a file so the test can inspect its output before exit.
		local result
		jobs.start(function()
			result = jobs.git(repo, {
				'-c',
				'alias.progress-test=!printf "fetching refs\\n"; for wait in 1 2 3 4 5 6 7 8; do test -f .git/release-test && exit 0; sleep 1; done; exit 1',
				'progress-test',
			}, { write = true })
		end)
		require('better_git.inspect').process(repo)
		assert(vim.wait(4000, function()
			return vim.fn.search('^  fetching refs$', 'nw') > 0
		end))
		assert(vim.fn.search('RUNNING', 'nw') > 0)
		vim.api.nvim_feedkeys(vim.keycode '<Tab>', 'mx', false)
		assert(vim.fn.search('^  fetching refs$', 'nw') == 0)
		vim.api.nvim_feedkeys('q', 'mx', false)
		vim.fn.writefile({}, dir .. '/.git/release-test')
		assert(vim.wait(4000, function()
			return result
		end))
		require('better_git.inspect').process(repo)
		assert(vim.fn.search('FINISHED.*exit 0', 'nw') > 0)
		vim.api.nvim_feedkeys('q', 'mx', false)
		local base = repo.oid
		git(dir, 'switch', '-qc', 'topic')
		put(dir, 'topic change')
		git(dir, 'switch', '-q', 'main')
		put(dir, 'main change')
		git(dir, 'switch', '-q', 'topic')
		local result = pcall(run, 'rebase-onto', 'refs/heads/main', 'Run')
		assert(not result, 'Expected a conflict')
		repo = assert(status.discover(dir))
		assert(repo.operation:find 'Rebase' and repo.entries[1].layer == 'Conflicts')
		commands.menu({ repo = repo }, commands.families.Rebase)
		assert(vim.fn.search('^ s  .*rebase-skip', 'nw') > 0 and vim.fn.search('^ e  .*rebase-edit-todo', 'nw') > 0)
		vim.api.nvim_feedkeys(vim.keycode '<Esc>', 'mx', false)
		local original = vim.fn.readfile(dir .. '/tracked', 'b')
		choices = { 'Rebuild' }
		require('better_git.inspect').conflict(repo, 'tracked', true)
		assert(vim.deep_equal(vim.fn.readfile(dir .. '/tracked.ORIG', 'b'), original))
		assert(vim.wo.diff and vim.fn.exists ':BetterGitResolve' == 2)
		vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'resolved' })
		choices = { 'Stage result' }
		vim.cmd.BetterGitResolve()
		assert(vim.wait(5000, function()
			return #vim.api.nvim_list_tabpages() == 1
		end))
		assert(git(dir, 'ls-files', '-u') == '')
		-- Let the ordinary finish binding release Git's rebase message editor.
		local poll = vim.uv.new_timer()
		poll:start(
			20,
			20,
			vim.schedule_wrap(function()
				if vim.bo.filetype == 'gitcommit' then
					poll:stop()
					poll:close()
					vim.api.nvim_feedkeys(vim.keycode '<C-c><C-c>', 'mx', false)
				end
			end)
		)
		run 'rebase-continue'
		assert(status.discover(dir).operation == 'Clean')
		assert(git(dir, 'show', 'HEAD:tracked') == 'resolved')
		git(dir, 'switch', '-q', 'main')
		put(root .. '/other', 'external advance')
		git(root .. '/other', 'push')
		local published = git(root .. '/central.git', 'rev-parse', 'main')
		assert(not pcall(run, 'push-current', 'origin', 'main', 'Run'))
		assert(not pcall(run, 'push-with-lease', 'origin', 'main', 'Run'))
		assert(git(root .. '/central.git', 'rev-parse', 'main') == published)
		run('fetch-from-remote', 'origin')
		assert(git(dir, 'rev-parse', 'origin/main') == published)
		run('push-current', 'origin', 'Enter destination...', 'Run')
		assert(git(root .. '/central.git', 'rev-parse', 'published') == git(dir, 'rev-parse', 'HEAD'))
		assert(base ~= published)
		git(dir, 'branch', 'local-upstream', base)
		git(dir, 'branch', '--set-upstream-to=origin/main', 'local-upstream')
		git(dir, 'branch', '--set-upstream-to=local-upstream', 'main')
		local live = git(dir, 'config', '--get-all', 'remote.origin.fetch')
		git(dir, 'config', '--add', 'remote.origin.fetch', '+refs/heads/gone:refs/remotes/origin/gone')
		run('remote-prune-refspecs', 'origin', 'Prune refspecs')
		assert(git(dir, 'config', '--get-all', 'remote.origin.fetch') == live)
		local current = git(dir, 'rev-parse', 'HEAD')
		run('pull-into-upstream', 'Run')
		assert(git(dir, 'rev-parse', 'local-upstream') == published)
		assert(git(dir, 'rev-parse', 'HEAD') == current)
	end)
	done, failure = true, not ok and err
end)
vim.ui.input = function(_, cb)
	cb 'published'
end
assert(
	vim.wait(25000, function()
		return done
	end),
	'Timed out exercising operations'
)
vim.fn.delete(root, 'rf')
assert(not failure, failure)
print 'Better Git conflict recovery, fetch, normal push and stale lease passed'
