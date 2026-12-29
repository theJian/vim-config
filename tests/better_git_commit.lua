-- End-to-end headless tests for Better Git Commit workflows (`cc`, `ce`, `ca`,
-- `cw`, `cf`, `cs`), Status wiring, `which_key` discovery, defaults, pushed-HEAD
-- warnings, hook failure recovery, trailers, edge cases, and GPG TTY fallback.
-- Run with:
--   nvim --headless -u NONE -i NONE -l tests/better_git_commit.lua
vim.opt.rtp:prepend(vim.fn.getcwd())

vim.env.GIT_CONFIG_GLOBAL = '/dev/null'
vim.env.GIT_CONFIG_SYSTEM = '/dev/null'
vim.env.GIT_AUTHOR_NAME = 'Commit Tester'
vim.env.GIT_AUTHOR_EMAIL = 'tester@example.com'
vim.env.GIT_COMMITTER_NAME = 'Commit Tester'
vim.env.GIT_COMMITTER_EMAIL = 'tester@example.com'

local api = vim.api
local commit = require 'better_git.commit'
local commit_msg = require 'better_git.commit_msg'
local help = require 'better_git.help'
local keymaps = require 'better_git.keymaps'
local path_lib = require 'lib.path'
local process = require 'better_git.process'
local status = require 'better_git.status'

local temp = vim.fn.tempname()
vim.fn.mkdir(temp, 'p')

local function make_repo(name)
	local dir = temp .. '/' .. name
	vim.fn.mkdir(dir, 'p')
	local function git(...)
		local argv = { 'git', '-C', dir, '-c', 'commit.gpgsign=false' }
		vim.list_extend(argv, { ... })
		local res = vim.system(argv, { text = true }):wait()
		assert(res.code == 0, ('git %s failed: %s'):format(table.concat({ ... }, ' '), res.stderr or ''))
		return vim.trim(res.stdout or '')
	end
	git('init', '-b', 'main')
	return dir, git
end

local function wait_for(predicate, msg, timeout_ms)
	assert(vim.wait(timeout_ms or 5000, predicate, 20), msg or 'timed out')
end

local function open_status(dir)
	local done = false
	status.open {
		dir = dir,
		on_done = function(ok_flag, err)
			assert(ok_flag, 'status.open failed: ' .. tostring(err))
			done = true
		end,
	}
	wait_for(function()
		return done
	end, 'status.open timed out')
	local st = status.state(dir)
	assert(st and api.nvim_buf_is_valid(st.buf))
	return st
end

local function wait_for_editor(repo)
	local norm = path_lib.normalize(repo)
	local ebuf, ewin
	wait_for(function()
		for _, w in ipairs(api.nvim_list_wins()) do
			local b = api.nvim_win_get_buf(w)
			local name = api.nvim_buf_get_name(b)
			if name:find('bettergit://' .. norm .. '/Edit/', 1, true) == 1 then
				ebuf, ewin = b, w
				return true
			end
		end
		return false
	end, 'commit editor did not open')
	return ebuf, ewin
end

local function find_companion_win(repo)
	local target = 'bettergit://' .. path_lib.normalize(repo) .. '/CommitDiff'
	for _, w in ipairs(api.nvim_list_wins()) do
		local b = api.nvim_win_get_buf(w)
		if api.nvim_buf_get_name(b) == target then
			return w, b
		end
	end
end

local function capture_notifications(fn)
	local orig = vim.notify
	local list = {}
	vim.notify = function(msg, level)
		list[#list + 1] = { msg = tostring(msg), level = level }
	end
	local ok, err = xpcall(fn, debug.traceback)
	vim.notify = orig
	if not ok then
		error(err)
	end
	return list
end

local function has_notice(list, needle)
	for i = 1, #list do
		if list[i].msg:find(needle, 1, true) then
			return true
		end
	end
	return false
end

local function test_wiring_and_discovery()
	local repo, git = make_repo 'wiring'
	vim.fn.writefile({ 'a' }, repo .. '/a.txt')
	git('add', 'a.txt')
	git('commit', '-m', 'seed')

	local st = open_status(repo)
	local seen = {}
	for _, entry in ipairs(keymaps.get(st.buf)) do
		seen[entry.lhs] = entry
	end
	for _, lhs in ipairs { 'cc', 'ce', 'ca', 'cw', 'cf', 'cs' } do
		assert(seen[lhs] and seen[lhs].group == 'Commit', 'missing Commit chord: ' .. lhs)
	end

	-- ? help popup lists all six Commit bindings under Commit.
	local hwin, hbuf = help.open(st.buf)
	local htext = table.concat(api.nvim_buf_get_lines(hbuf, 0, -1, false), '\n')
	assert(htext:find('Commit', 1, true))
	for _, lhs in ipairs { 'cc', 'ce', 'ca', 'cw', 'cf', 'cs' } do
		assert(htext:find(lhs, 1, true), 'help popup missing ' .. lhs)
	end
	api.nvim_win_close(hwin, true)

	-- which_key opt-in metadata is set on Status buffer.
	assert(vim.deep_equal(vim.b[st.buf].which_key_allow_unsafe, { 'c', 'd', 'r' }))
	assert(vim.b[st.buf].which_key_groups.c == 'Commit')
	local wk = require 'which_key'
	wk.setup()
	api.nvim_set_current_buf(st.buf)
	wk.refresh()
	assert(vim.fn.maparg('c', 'n', false, true).desc == 'Which-key prefix')
	local scratch = api.nvim_create_buf(false, true)
	api.nvim_set_current_buf(scratch)
	vim.keymap.set('n', 'cc', '<Nop>', { buffer = scratch, desc = 'Test' })
	wk.refresh()
	assert(vim.tbl_isempty(vim.fn.maparg('c', 'n', false, true)), 'ordinary buffer must keep c unmapped')
	wk.disable()
	api.nvim_buf_delete(scratch, { force = true })
end

local function test_unborn_and_create_extend_amend_reword()
	local repo, git = make_repo 'lifecycle'
	local norm = path_lib.normalize(repo)
	commit_msg.clear_repo(repo)
	local st = open_status(repo)

	-- Unborn repo refuses ce/ca/cw/cf/cs cleanly.
	local notices = {}
	local orig_notify = vim.notify
	vim.notify = function(m, l)
		notices[#notices + 1] = { msg = tostring(m), level = l }
	end
	for _, fn in ipairs { commit.extend, commit.amend, commit.reword, commit.fixup, commit.squash } do
		fn(st)
	end
	wait_for(function()
		return #notices >= 5
	end, 'expected unborn warnings')
	assert(has_notice(notices, 'No commits yet'))
	vim.notify = orig_notify

	-- Unborn initial commit via `cc`.
	vim.fn.writefile({ 'one' }, repo .. '/a.txt')
	git('add', 'a.txt')
	local changed = 0
	local aug = api.nvim_create_augroup('TestCommitChanged', { clear = true })
	api.nvim_create_autocmd('User', {
		group = aug,
		pattern = 'BetterGitChanged',
		callback = function(ev)
			if ev.data and path_lib.normalize(ev.data.repo or '') == norm then
				changed = changed + 1
			end
		end,
	})
	local tabs_before = #api.nvim_list_tabpages()
	commit.commit(st)
	local ebuf, ewin = wait_for_editor(repo)
	assert(#api.nvim_list_tabpages() == tabs_before)
	local cwin = find_companion_win(repo)
	assert(cwin, 'cc must open companion diff')
	api.nvim_set_current_win(ewin)
	api.nvim_buf_set_lines(ebuf, 0, 1, false, { 'initial commit' })
	api.nvim_feedkeys(vim.keycode '<C-c><C-c>', 'mx', false)
	wait_for(function()
		local ok, count = pcall(git, 'rev-list', '--count', 'HEAD')
		return ok and count == '1' and changed >= 1
	end, 'initial commit did not finish')
	assert(git('log', '-n', '1', '--format=%s') == 'initial commit')
	assert(changed >= 1 and #process.entries(norm) >= 1)
	wait_for(function()
		local body = table.concat(api.nvim_buf_get_lines(st.buf, 0, -1, false), '\n')
		return not find_companion_win(repo)
			and body:find('Recent commits', 1, true) ~= nil
			and api.nvim_win_get_cursor(api.nvim_get_current_win())[1] == 1
	end, 'Status should refresh with Recent commits and return to line 1')
	api.nvim_del_augroup_by_id(aug)

	-- Move cursor down before `ce` extend (no editor), verify cursor resets to line 1.
	api.nvim_set_current_buf(st.buf)
	api.nvim_win_set_cursor(0, { math.min(4, api.nvim_buf_line_count(st.buf)), 0 })
	vim.fn.writefile({ 'one', 'two' }, repo .. '/a.txt')
	git('add', 'a.txt')
	commit.extend(st)
	wait_for(function()
		return git('show', 'HEAD:a.txt'):find('two', 1, true) ~= nil
	end, 'ce extend did not amend HEAD')
	assert(git('rev-list', '--count', 'HEAD') == '1')
	assert(git('log', '-n', '1', '--format=%s') == 'initial commit')
	wait_for(function()
		return api.nvim_win_get_cursor(0)[1] == 1
	end, 'Status cursor must move to line 1 after ce')

	-- `ca` amend opens editor + companion diff.
	vim.fn.writefile({ 'one', 'two', 'three' }, repo .. '/a.txt')
	git('add', 'a.txt')
	commit.amend(st)
	ebuf, ewin = wait_for_editor(repo)
	assert(find_companion_win(repo), 'ca must open companion diff')
	api.nvim_set_current_win(ewin)
	api.nvim_buf_set_lines(ebuf, 0, 1, false, { 'amended subject' })
	vim.cmd 'wq'
	wait_for(function()
		return git('log', '-n', '1', '--format=%s') == 'amended subject'
	end, 'ca amend failed')
	assert(git('show', 'HEAD:a.txt'):find('three', 1, true))

	-- `cw` reword ignores staged changes and omits companion diff.
	vim.fn.writefile({ 'keep staged' }, repo .. '/staged.txt')
	git('add', 'staged.txt')
	commit.reword(st)
	ebuf, ewin = wait_for_editor(repo)
	assert(not find_companion_win(repo), 'cw must omit companion diff')
	api.nvim_set_current_win(ewin)
	api.nvim_buf_set_lines(ebuf, 0, 1, false, { 'reworded subject' })
	vim.cmd 'wq'
	wait_for(function()
		return git('log', '-n', '1', '--format=%s') == 'reworded subject'
	end, 'cw reword failed')
	assert(git('diff', '--cached', '--name-only') == 'staged.txt', 'cw must keep staged.txt staged')
end

local function test_fixup_squash_defaults_and_pushed_warning()
	local repo, git = make_repo 'fixup_squash'
	local remote = temp .. '/remote_fs.git'
	git('init', '--bare', '-b', 'main', remote)
	vim.fn.writefile({ 'v1' }, repo .. '/f.txt')
	git('add', 'f.txt')
	git('commit', '-m', 'base commit')
	local base_oid = git('rev-parse', 'HEAD')
	vim.fn.writefile({ 'v2' }, repo .. '/f.txt')
	git('add', 'f.txt')
	git('commit', '-m', 'second commit')
	git('remote', 'add', 'origin', remote)
	git('push', '-u', 'origin', 'main')

	local st = open_status(repo)

	-- Pushed HEAD warning notification + [ALREADY PUSHED] winbar note on ca.
	local notices = {}
	local orig_notify = vim.notify
	vim.notify = function(m, l)
		notices[#notices + 1] = { msg = tostring(m), level = l }
	end
	commit.amend(st)
	local ebuf, ewin = wait_for_editor(repo)
	assert(vim.wo[ewin].winbar:find('ALREADY PUSHED', 1, true), 'expected ALREADY PUSHED winbar note')
	assert(has_notice(notices, 'already pushed'), 'expected pushed-HEAD warning notice')
	api.nvim_feedkeys(vim.keycode '<C-c><C-k>', 'mx', false)
	wait_for(function()
		return not api.nvim_win_is_valid(ewin)
	end, 'amend abort did not close editor')
	vim.notify = orig_notify

	-- Put cursor on `base commit` row in Status and run `cf`.
	local base_line
	for lno = 1, api.nvim_buf_line_count(st.buf) do
		local line = api.nvim_buf_get_lines(st.buf, lno - 1, lno, false)[1]
		if line:find('base commit', 1, true) then
			base_line = lno
			break
		end
	end
	assert(base_line, 'expected base commit row in Status')
	api.nvim_set_current_buf(st.buf)
	api.nvim_win_set_cursor(0, { base_line, 0 })
	vim.fn.writefile({ 'v3' }, repo .. '/f.txt')
	git('add', 'f.txt')
	commit.fixup(st)
	wait_for(function()
		return git('log', '-n', '1', '--format=%s') == 'fixup! base commit'
	end, 'cf fixup at point failed')

	-- `cs` via picker fallback (cursor at line 1, not a commit row) + defaults (`--signoff`, `--verbose`).
	git('config', 'commit.verbose', 'true')
	vim.g.better_git_defaults = { commit = { '--signoff' } }
	api.nvim_win_set_cursor(0, { 1, 0 })
	vim.fn.writefile({ 'v4' }, repo .. '/f.txt')
	git('add', 'f.txt')
	local orig_select = vim.ui.select
	vim.ui.select = function(items, opts, cb)
		assert(opts.prompt == 'Squash commit:')
		for _, it in ipairs(items) do
			if it:find(base_oid:sub(1, 7), 1, true) then
				cb(it)
				return
			end
		end
		cb(nil)
	end
	commit.squash(st)
	ebuf, ewin = wait_for_editor(repo)
	vim.ui.select = orig_select
	assert(find_companion_win(repo), 'companion diff must still open when commit.verbose is true')
	api.nvim_set_current_win(ewin)
	vim.cmd 'wq'
	wait_for(function()
		return git('log', '-n', '1', '--format=%s') == 'squash! base commit'
	end, 'cs squash via picker failed')
	local full_msg = git('log', '-n', '1', '--format=%B')
	assert(full_msg:find('Signed-off-by: Commit Tester <tester@example.com>', 1, true), 'expected --signoff from defaults')
	vim.g.better_git_defaults = nil
end

local function test_nothing_staged_hook_recovery_and_edge_cases()
	local repo, git = make_repo 'edges'
	local norm = path_lib.normalize(repo)
	commit_msg.clear_repo(repo)
	vim.fn.writefile({ 'init' }, repo .. '/a.txt')
	git('add', 'a.txt')
	git('commit', '-m', 'init')

	local st = open_status(repo)

	-- Nothing staged -> Cancel, Allow empty commit, Stage all and commit.
	local orig_select = vim.ui.select
	vim.ui.select = function(items, opts, cb)
		assert(opts.prompt == 'Nothing staged:')
		assert(vim.deep_equal(items, { 'Cancel', 'Stage all and commit', 'Allow empty commit' }))
		cb 'Allow empty commit'
	end
	commit.commit(st)
	local ebuf, ewin = wait_for_editor(repo)
	vim.ui.select = orig_select
	api.nvim_set_current_win(ewin)
	api.nvim_buf_set_lines(ebuf, 0, 1, false, { 'empty ok' })
	vim.cmd 'wq'
	wait_for(function()
		return git('log', '-n', '1', '--format=%s') == 'empty ok'
	end, 'Allow empty commit failed')

	-- Empty message aborts with clear notification.
	local notices = {}
	local orig_notify = vim.notify
	vim.notify = function(m, l)
		notices[#notices + 1] = { msg = tostring(m), level = l }
	end
	vim.fn.writefile({ 'changed' }, repo .. '/a.txt')
	git('add', 'a.txt')
	commit.commit(st)
	ebuf, ewin = wait_for_editor(repo)
	api.nvim_set_current_win(ewin)
	api.nvim_buf_set_lines(ebuf, 0, 1, false, { '' })
	vim.cmd 'wq'
	wait_for(function()
		return has_notice(notices, 'empty commit message')
	end, 'expected empty commit message notice')

	-- Hook rejection saves message in `$` and pre-fills on next `cc`.
	local hook = repo .. '/.git/hooks/commit-msg'
	vim.fn.writefile({ '#!/bin/sh', 'echo "Hook rejected commit" >&2', 'exit 1' }, hook)
	vim.uv.fs_chmod(hook, tonumber('755', 8))
	notices = {}
	commit.commit(st)
	ebuf, ewin = wait_for_editor(repo)
	api.nvim_set_current_win(ewin)
	api.nvim_buf_set_lines(ebuf, 0, 1, false, { 'precious rejected message' })
	vim.cmd 'wq'
	wait_for(function()
		return has_notice(notices, 'saved for next cc')
	end, 'expected hook rejection recovery notice')
	assert(not process.entries(norm)[1].ok, 'failed hook must be recorded as failed in $')

	vim.fn.delete(hook)
	notices = {}
	commit.commit(st)
	ebuf, ewin = wait_for_editor(repo)
	assert(api.nvim_buf_get_lines(ebuf, 0, 1, false)[1] == 'precious rejected message')
	assert(has_notice(notices, 'Restored previous failed commit message'))
	api.nvim_set_current_win(ewin)
	vim.cmd 'wq'
	wait_for(function()
		return git('log', '-n', '1', '--format=%s') == 'precious rejected message'
	end, 'recovered commit failed')
	vim.notify = orig_notify

	-- Stage all and commit when only unstaged file exists.
	vim.fn.writefile({ 'new-file' }, repo .. '/u.txt')
	vim.ui.select = function(_, _, cb)
		cb 'Stage all and commit'
	end
	commit.commit(st)
	ebuf, ewin = wait_for_editor(repo)
	vim.ui.select = orig_select
	api.nvim_set_current_win(ewin)
	api.nvim_buf_set_lines(ebuf, 0, 1, false, { 'staged all commit' })
	vim.cmd 'wq'
	wait_for(function()
		return git('log', '-n', '1', '--format=%s') == 'staged all commit'
	end, 'Stage all and commit failed')

	-- Active merge (MERGE_HEAD / MERGE_MSG) commits without newly staged changes or failed draft overwrite.
	commit_msg.set_failed(repo, 'do not overwrite merge msg')
	git('checkout', '-b', 'branch-b', 'HEAD~1')
	vim.fn.writefile({ 'branch-b' }, repo .. '/a.txt')
	git('add', 'a.txt')
	git('commit', '-m', 'branch b change')
	git('checkout', 'main')
	vim.fn.writefile({ 'main-change' }, repo .. '/a.txt')
	git('add', 'a.txt')
	git('commit', '-m', 'main change')
	local mres = vim.system({ 'git', '-C', repo, 'merge', 'branch-b' }, { text = true }):wait()
	assert(mres.code ~= 0)
	vim.fn.writefile({ 'resolved' }, repo .. '/a.txt')
	git('add', 'a.txt')
	commit.commit(st)
	ebuf, ewin = wait_for_editor(repo)
	local mtext = table.concat(api.nvim_buf_get_lines(ebuf, 0, -1, false), '\n')
	assert(mtext:find("Merge branch 'branch-b'", 1, true), 'MERGE_MSG must be preserved: ' .. mtext)
	assert(not mtext:find('do not overwrite merge msg', 1, true))
	api.nvim_set_current_win(ewin)
	vim.cmd 'wq'
	wait_for(function()
		return git('log', '-n', '1', '--format=%s'):find("Merge branch 'branch-b'", 1, true) ~= nil
	end, 'merge commit failed')

	-- Bare repo guard.
	local bare = temp .. '/bare.git'
	vim.fn.mkdir(bare, 'p')
	vim.system({ 'git', '-C', bare, 'init', '--bare', '-b', 'main' }):wait()
	local bare_st = open_status(bare)
	notices = {}
	orig_notify = vim.notify
	vim.notify = function(m, l)
		notices[#notices + 1] = { msg = tostring(m), level = l }
	end
	commit.commit(bare_st)
	wait_for(function()
		return has_notice(notices, 'bare repository')
	end, 'expected bare repository warning')
	vim.notify = orig_notify
end

local function test_gpg_tty_terminal_fallback()
	local repo, git = make_repo 'gpg_fallback'
	vim.fn.writefile({ 'sign me' }, repo .. '/s.txt')
	git('add', 's.txt')
	git('commit', '-m', 'seed')

	-- Create a fake gpg.program that fails without a TTY (triggering fallback)
	-- and succeeds when invoked inside Neovim's terminal split (actually signing!).
	-- Use `git -c commit.gpgsign=false` isn't used here; instead verify fallback
	-- through a commit-msg / gpg-style fake executable.
	assert(commit.is_gpg_tty_error 'error: gpg failed to sign the data')
	assert(commit.is_gpg_tty_error 'pinentry: inappropriate ioctl for device')
	assert(not commit.is_gpg_tty_error 'commit-msg hook rejected')

	local fake_gpg = temp .. '/fake-gpg.sh'
	vim.fn.writefile({
		'#!/bin/sh',
		'if [ ! -t 0 ]; then',
		'  echo "gpg: signing failed: Inappropriate ioctl for device" >&2',
		'  exit 2',
		'fi',
		'echo "fake signature" >&2',
		'exit 0',
	}, fake_gpg)
	vim.uv.fs_chmod(fake_gpg, tonumber('755', 8))
	git('config', 'gpg.program', fake_gpg)
	git('config', 'user.signingkey', 'DUMMYKEY')
	git('config', 'commit.gpgsign', 'true')

	local st = open_status(repo)
	local tabs_before = #api.nvim_list_tabpages()
	vim.fn.writefile({ 'sign me', 'signed line' }, repo .. '/s.txt')
	git('add', 's.txt')

	commit.commit(st)
	local ebuf, ewin = wait_for_editor(repo)
	api.nvim_set_current_win(ewin)
	api.nvim_buf_set_lines(ebuf, 0, 1, false, { 'signed fallback commit' })
	vim.cmd 'wq'

	-- Note: our fake gpg emits no OpenPGP signature block so git itself may exit
	-- non-zero in terminal too, OR we verify that the terminal fallback entry
	-- was recorded in `$` without opening a tab!
	local norm = path_lib.normalize(repo)
	wait_for(function()
		for _, entry in ipairs(process.entries(norm)) do
			if entry.label:find('(terminal)', 1, true) then
				return true
			end
		end
		return false
	end, 'expected GPG TTY fallback to retry in terminal split and record in $')
	assert(#api.nvim_list_tabpages() == tabs_before, 'terminal fallback must never open a tab')
end

local ok, err = xpcall(function()
	test_wiring_and_discovery()
	test_unborn_and_create_extend_amend_reword()
	test_fixup_squash_defaults_and_pushed_warning()
	test_nothing_staged_hook_recovery_and_edge_cases()
	test_gpg_tty_terminal_fallback()
end, debug.traceback)

vim.fn.delete(temp, 'rf')
if not ok then
	io.stderr:write(err .. '\n')
	vim.cmd 'cquit'
end
print 'PASS: better_git Commit workflows, recovery, defaults, warnings, edge cases, and GPG fallback'
vim.cmd 'qa!'
