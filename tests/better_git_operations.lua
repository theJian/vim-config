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
		assert(vim.fn.search('^> FINISHED.*exit 0', 'nw') > 0)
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

		-- Verify CR progress normalization in jobs.git process log output.
		local cr_res = jobs.git(repo, {
			'-c',
			'alias.cr-test=!printf "progress 10%%\\rprogress 100%%\\n"',
			'cr-test',
		}, { log = true })
		assert(cr_res.code == 0)
		local latest = jobs.history(repo)[1]
		assert(latest.output == 'progress 100%\n', vim.inspect(latest.output))

		-- Verify conflict deleted-side buffer is empty (not '(empty)'), conflict marker guard, skip_winbar, and TabClosed renumbering.
		vim.fn.writefile({ 'shared' }, dir .. '/del_conflict.txt')
		git(dir, 'add', 'del_conflict.txt')
		git(dir, 'commit', '-qm', 'add del_conflict')
		git(dir, 'switch', '-qc', 'del-side')
		git(dir, 'rm', '-q', 'del_conflict.txt')
		git(dir, 'commit', '-qm', 'delete del_conflict')
		git(dir, 'switch', '-q', 'main')
		vim.fn.writefile({ 'modified on main' }, dir .. '/del_conflict.txt')
		git(dir, 'add', 'del_conflict.txt')
		git(dir, 'commit', '-qm', 'modify del_conflict')
		local del_merge = vim.system({ 'git', '-C', dir, 'merge', 'del-side' }, { text = true }):wait()
		assert(del_merge.code == 1)
		repo = assert(status.discover(dir))

		-- Create an extra tab before opening conflict so we can test tab renumbering cleanup.
		local base_tab = vim.api.nvim_get_current_tabpage()
		vim.cmd.tabnew()
		local extra_tab = vim.api.nvim_get_current_tabpage()
		require('better_git.inspect').conflict(repo, 'del_conflict.txt')
		local conflict_tab = vim.api.nvim_get_current_tabpage()
		local conflict_buf = vim.api.nvim_get_current_buf()
		local deleted_checked = false
		for _, win in ipairs(vim.api.nvim_tabpage_list_wins(conflict_tab)) do
			local wb = vim.api.nvim_win_get_buf(win)
			assert(vim.b[wb].better_statusline_skip_winbar == true, 'Missing skip_winbar on conflict pane')
			if vim.wo[win].winbar:find('[deleted]', 1, true) then
				deleted_checked = true
				local lines = vim.api.nvim_buf_get_lines(wb, 0, -1, false)
				assert(#lines == 1 and lines[1] == '', 'Deleted side must be empty, got ' .. vim.inspect(lines))
			end
		end
		assert(deleted_checked, 'Did not find [deleted] side pane')

		-- Close extra_tab (tab 2) so conflict_tab renumbers from 3 to 2, then verify BetterGitResolve still exists.
		vim.api.nvim_set_current_tabpage(extra_tab)
		vim.cmd.tabclose()
		vim.api.nvim_set_current_tabpage(conflict_tab)
		assert(vim.fn.exists ':BetterGitResolve' == 2)

		-- Conflict marker guard: Cancel keeps conflict open, Stage anyway resolves and closes.
		vim.api.nvim_buf_set_lines(conflict_buf, 0, -1, false, {
			'<<<<<<< HEAD',
			'modified on main',
			'=======',
			'>>>>>>> del-side',
		})
		choices = { 'Stage result', 'Cancel' }
		vim.cmd.BetterGitResolve()
		assert(vim.wait(3000, function()
			return #choices == 0
		end))
		assert(vim.api.nvim_tabpage_is_valid(conflict_tab) and git(dir, 'ls-files', '-u') ~= '')

		choices = { 'Stage result', 'Stage anyway' }
		vim.cmd.BetterGitResolve()
		assert(vim.wait(5000, function()
			return not vim.api.nvim_tabpage_is_valid(conflict_tab)
		end))
		assert(git(dir, 'ls-files', '-u') == '')
		-- Verify TabClosed cleanup cleared command and buffer skip_winbar after tab renumbering.
		vim.api.nvim_buf_call(conflict_buf, function()
			assert(vim.fn.exists ':BetterGitResolve' == 0, 'BetterGitResolve leaked after TabClosed')
		end)
		assert(vim.b[conflict_buf].better_statusline_skip_winbar == nil)
		vim.api.nvim_set_current_tabpage(base_tab)
		git(dir, 'merge', '--abort')

		-- Verify WIP BufWritePost skips quietly during active transaction lock and never pollutes Process log.
		local wip = require 'better_git.wip'
		wip.toggle(repo)
		local notify_errors = {}
		local orig_notify = vim.notify
		vim.notify = function(msg, lvl)
			if lvl == vim.log.levels.ERROR then
				table.insert(notify_errors, tostring(msg))
			end
		end
		vim.cmd.edit(vim.fn.fnameescape(dir .. '/tracked'))
		local track_buf = vim.api.nvim_get_current_buf()
		local history_before = #jobs.history(repo)
		jobs.transaction(repo, function()
			assert(jobs.is_locked(repo))
			vim.api.nvim_buf_set_lines(track_buf, 0, 1, false, { 'saved under lock' })
			vim.cmd.write()
		end)
		vim.wait(150, function()
			return false
		end)
		assert(#notify_errors == 0, 'WIP raised error during lock: ' .. vim.inspect(notify_errors))
		wip.capture(repo, 'manual snapshot')
		assert(#jobs.history(repo) == history_before, 'WIP snapshot entries leaked into Process log')
		vim.notify = orig_notify
		wip.toggle(repo)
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
