vim.opt.rtp:prepend(vim.fn.getcwd())
local api = vim.api
local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
local function git(...)
	local result = vim.system({ 'git', '-C', root, ... }):wait()
	assert(result.code == 0, result.stderr)
	return result.stdout
end
git('init', '-q')
git('config', 'user.name', 'Tester')
git('config', 'user.email', 'test@localhost')
local jobs = require 'better_git.jobs'
local repo = { root = root, common = root .. '/.git' }
local function commit(abort)
	local result
	jobs.start(function()
		result = jobs.git(repo, { 'commit', '--allow-empty' }, { write = true, editor = true, allow_failure = true })
	end)
	assert(
		vim.wait(6000, function()
			return vim.bo.filetype == 'gitcommit'
		end),
		'editor never opened'
	)
	api.nvim_buf_set_lines(0, 0, 0, false, { 'Commit through the editor bridge' })
	vim.cmd.write()
	local key = abort and '<C-c><C-k>' or '<C-c><C-c>'
	api.nvim_feedkeys(vim.keycode(key), 'mx', false)
	assert(
		vim.wait(6000, function()
			return result
		end),
		'Git editor did not exit'
	)
	assert((result.code == 0) ~= abort, result.stderr)
end
vim.fn.writefile({ 'original' }, root .. '/tracked')
git('add', 'tracked')
commit(false)
commit(true)
assert(vim.trim(git('rev-list', '--count', 'HEAD')) == '1')
assert(vim.trim(git('log', '-1', '--format=%s')) == 'Commit through the editor bridge')
local target = vim.trim(git('rev-parse', 'HEAD'))
git('tag', 'target', target)
vim.fn.writefile({ 'later' }, root .. '/later')
git('add', 'later')
git('commit', '-qm', 'later')
vim.fn.writefile({ 'folded into the root' }, root .. '/tracked')
git('add', 'tracked')
vim.ui.select = function(items, _, cb)
	if vim.list_contains(items, 'Rewrite') then
		cb 'Rewrite'
	else
		cb 'refs/tags/target'
	end
end
local complete, problem
local function run(name)
	complete, problem = false, nil
	jobs.start(function()
		local ok, err = pcall(require('better_git.commands').run, { repo = repo }, name)
		complete, problem = true, not ok and err
	end)
end
local function finished()
	assert(
		vim.wait(8000, function()
			return complete
		end),
		'Rewrite timed out'
	)
	assert(not problem, problem)
end
run 'commit-instant-fixup'
finished()
assert(vim.trim(git('rev-list', '--count', 'HEAD')) == '2')
assert(vim.trim(git('show', 'HEAD^:tracked')) == 'folded into the root')
assert(vim.trim(git('log', '-1', '--format=%s', 'HEAD^')) == 'Commit through the editor bridge')
git('tag', '-f', 'target', 'HEAD^')
run 'rebase-reword-commit'
assert(vim.wait(6000, function()
	return vim.bo.filetype == 'gitrebase' or complete
end) and not complete, problem)
assert(vim.fn.search('^reword .*Commit through the editor bridge', 'nw') > 0, 'Wrong instruction selected')
api.nvim_feedkeys(vim.keycode '<C-c><C-c>', 'mx', false)
assert(vim.wait(6000, function()
	return vim.bo.filetype == 'gitcommit'
end))
api.nvim_buf_set_lines(0, 0, 1, false, { 'New root subject' })
api.nvim_feedkeys(vim.keycode '<C-c><C-c>', 'mx', false)
finished()
assert(vim.trim(git('log', '-1', '--format=%s', 'HEAD^')) == 'New root subject')
assert(vim.trim(git('log', '-1', '--format=%s')) == 'later')
local original = vim.trim(git('rev-parse', 'HEAD'))
local hook = root .. '/.git/hooks/commit-msg'
vim.fn.writefile({ '#!/bin/sh', 'echo rejected-message >&2', 'exit 1' }, hook)
assert(vim.uv.fs_chmod(hook, 493))
local result
local function begin_amend()
	result = nil
	jobs.start(function()
		result = jobs.git(
			repo,
			{ 'commit', '--amend', '--allow-empty' },
			{ write = true, editor = true, allow_failure = true }
		)
	end)
	assert(vim.wait(6000, function()
		return vim.bo.filetype == 'gitcommit'
	end))
end
begin_amend()
api.nvim_buf_set_lines(0, 0, -1, false, { 'Recovered after rejection' })
vim.ui.select = function(_, _, cb)
	cb 'Resume editing'
end
local draft = api.nvim_get_current_buf()
vim.cmd.close { bang = true }
assert(vim.wait(5000, function()
	return api.nvim_get_current_buf() == draft
end))
assert(vim.bo.modified and api.nvim_get_current_line() == 'Recovered after rejection')
api.nvim_feedkeys(vim.keycode '<C-c><C-c>', 'mx', false)
assert(vim.wait(6000, function()
	return result
end))
assert(result.code ~= 0 and result.stderr:find('rejected-message', 1, true), vim.inspect(result))
assert(vim.trim(git('rev-parse', 'HEAD')) == original)
assert(vim.fn.delete(hook) == 0)
begin_amend()
vim.ui.select = function(items, _, cb)
	assert(vim.list_contains(items, 'Recover last draft'))
	cb 'Recover last draft'
end
api.nvim_feedkeys('?', 'mx', false)
assert(vim.wait(5000, function()
	return api.nvim_get_current_line() == 'Recovered after rejection'
end))
api.nvim_feedkeys(vim.keycode '<C-c><C-c>', 'mx', false)
assert(vim.wait(6000, function()
	return result
end) and result.code == 0)
assert(vim.trim(git('log', '-1', '--format=%s')) == 'Recovered after rejection')
local before = vim.trim(git('rev-parse', 'HEAD'))
result = nil
jobs.start(function()
	result = jobs.git(repo, { 'rebase', '-i', '--root' }, { write = true, editor = true, allow_failure = true })
end)
assert(vim.wait(6000, function()
	return vim.bo.filetype == 'gitrebase'
end))
api.nvim_feedkeys(vim.keycode '<C-c><C-k>', 'mx', false)
assert(vim.wait(6000, function()
	return result
end) and result.code ~= 0)
assert(vim.trim(git('rev-parse', 'HEAD')) == before and git('status', '--porcelain') == '')

-- 1. Verify :wq commits, :q aborts, and Insert-mode <C-c><C-c> exits Insert mode.
local function start_commit(args)
	result = nil
	jobs.start(function()
		result = jobs.git(repo, args or { 'commit', '--allow-empty' }, { write = true, editor = true, allow_failure = true })
	end)
	assert(vim.wait(6000, function()
		return vim.bo.filetype == 'gitcommit'
	end))
end
start_commit()
api.nvim_buf_set_lines(0, 0, 0, false, { 'Committed with :wq' })
vim.cmd.wq()
assert(vim.wait(6000, function()
	return result
end) and result.code == 0, result.stderr)
assert(vim.trim(git('log', '-1', '--format=%s')) == 'Committed with :wq')

start_commit()
vim.cmd.quit()
assert(vim.wait(6000, function()
	return result
end) and result.code ~= 0)
assert(vim.trim(git('log', '-1', '--format=%s')) == 'Committed with :wq')

start_commit()
api.nvim_buf_set_lines(0, 0, 0, false, { 'Committed from insert mode' })
api.nvim_feedkeys(vim.keycode 'i<C-c><C-c>', 'mx', false)
assert(vim.wait(6000, function()
	return result
end) and result.code == 0)
assert(vim.fn.mode():sub(1, 1) == 'n', 'Previous window remained in Insert mode: ' .. vim.fn.mode())

-- 2. Verify automatic commit message history (prev/next) and footer trailer insertion.
start_commit()
api.nvim_buf_set_lines(0, 0, 0, false, { 'Aborted draft for history' })
api.nvim_feedkeys(vim.keycode '<C-c><C-k>', 'mx', false)
assert(vim.wait(6000, function()
	return result
end) and result.code ~= 0)

require('better_git').setup()
start_commit()
vim.cmd 'BetterGit do git-commit-prev-message'
assert(api.nvim_buf_get_lines(0, 0, 1, false)[1] == 'Aborted draft for history')
vim.cmd 'BetterGit do git-commit-prev-message'
assert(api.nvim_buf_get_lines(0, 0, 1, false)[1] == 'Committed from insert mode')
vim.cmd 'BetterGit do git-commit-next-message'
assert(api.nvim_buf_get_lines(0, 0, 1, false)[1] == 'Aborted draft for history')
-- Footer trailer insertion from line 1 must not split the subject line.
api.nvim_buf_set_lines(0, 0, -1, false, { 'Trailer subject', '', 'Body paragraph', '', '# Please enter message' })
api.nvim_win_set_cursor(0, { 1, 0 })
vim.ui.input = function(opts, cb)
	cb(opts.default)
end
vim.cmd 'BetterGit do git-commit-signoff'
assert(vim.wait(4000, function()
	return #api.nvim_buf_get_lines(0, 0, -1, false) > 5
end))
local signed = api.nvim_buf_get_lines(0, 0, -1, false)
assert(signed[1] == 'Trailer subject' and signed[3] == 'Body paragraph', vim.inspect(signed))
assert(signed[5] and signed[5]:match '^Signed%-off%-by: Tester <test@localhost>$', vim.inspect(signed))
assert(signed[#signed] == '# Please enter message', vim.inspect(signed))
api.nvim_feedkeys(vim.keycode '<C-c><C-c>', 'mx', false)
assert(vim.wait(6000, function()
	return result
end) and result.code == 0)

-- 3. Verify TAG_EDITMSG does not overwrite commit draft or offer Recover last draft.
vim.fn.writefile({ '#!/bin/sh', 'exit 1' }, hook)
assert(vim.uv.fs_chmod(hook, 493))
begin_amend()
api.nvim_buf_set_lines(0, 0, -1, false, { 'Preserved commit draft' })
api.nvim_feedkeys(vim.keycode '<C-c><C-c>', 'mx', false)
assert(vim.wait(6000, function()
	return result
end) and result.code ~= 0)
assert(vim.fn.delete(hook) == 0)

result = nil
jobs.start(function()
	result = jobs.git(repo, { 'tag', '-a', 'v-editor-test' }, { write = true, editor = true, allow_failure = true })
end)
assert(vim.wait(6000, function()
	return vim.bo.filetype ~= 'gitcommit' and api.nvim_buf_get_name(0):find('TAG_EDITMSG', 1, true)
end))
local tag_menu_items
vim.ui.select = function(items, _, cb)
	tag_menu_items = items
	assert(not vim.list_contains(items, 'Recover last draft'))
	cb(nil)
end
api.nvim_feedkeys('?', 'mx', false)
assert(tag_menu_items ~= nil)
api.nvim_buf_set_lines(0, 0, 0, false, { 'Tag release message' })
vim.cmd.wq()
assert(vim.wait(6000, function()
	return result
end) and result.code == 0)

begin_amend()
vim.ui.select = function(items, _, cb)
	assert(vim.list_contains(items, 'Recover last draft'))
	cb 'Recover last draft'
end
api.nvim_feedkeys('?', 'mx', false)
assert(vim.wait(5000, function()
	return api.nvim_get_current_line() == 'Preserved commit draft'
end))
api.nvim_feedkeys(vim.keycode '<C-c><C-k>', 'mx', false)
assert(vim.wait(6000, function()
	return result
end))

-- 4. Verify core.commentChar = auto and single-key git-rebase-todo bindings (r, f, d, J, K, <M-j>, <M-k>, c, F, A).
git('config', 'core.commentChar', 'auto')
start_commit()
api.nvim_buf_set_lines(0, 0, 0, false, { '# Markdown heading subject', '', 'Details' })
vim.cmd.wq()
assert(vim.wait(6000, function()
	return result
end) and result.code == 0)

local count_before = vim.trim(git('rev-list', '--count', 'HEAD'))
result = nil
jobs.start(function()
	result = jobs.git(repo, { 'rebase', '-i', 'HEAD~3' }, { write = true, editor = true, allow_failure = true })
end)
assert(vim.wait(6000, function()
	return vim.bo.filetype == 'gitrebase'
end))
-- Check ? menu has no duplicate 'drop' entry.
local todo_items
vim.ui.select = function(items, _, cb)
	todo_items = items
	cb(nil)
end
api.nvim_feedkeys('?', 'mx', false)
assert(todo_items ~= nil)
local drops = 0
for _, item in ipairs(todo_items) do
	if item == 'drop' then
		drops = drops + 1
	end
end
assert(drops == 1, 'Expected single drop entry in todo menu, got ' .. drops)
-- Test J, K, <M-j>, <M-k>, r, f, F, A, c, d on todo lines.
local line1 = api.nvim_buf_get_lines(0, 0, 1, false)[1]
local line2 = api.nvim_buf_get_lines(0, 1, 2, false)[1]
api.nvim_win_set_cursor(0, { 1, 0 })
api.nvim_feedkeys('J', 'mx', false)
assert(api.nvim_buf_get_lines(0, 0, 2, false)[1] == line2 and api.nvim_buf_get_lines(0, 0, 2, false)[2] == line1)
api.nvim_feedkeys('K', 'mx', false)
assert(api.nvim_buf_get_lines(0, 0, 2, false)[1] == line1 and api.nvim_buf_get_lines(0, 0, 2, false)[2] == line2)
api.nvim_feedkeys(vim.keycode '<M-j>', 'mx', false)
assert(api.nvim_buf_get_lines(0, 0, 2, false)[1] == line2 and api.nvim_buf_get_lines(0, 0, 2, false)[2] == line1)
api.nvim_feedkeys(vim.keycode '<M-k>', 'mx', false)
assert(api.nvim_buf_get_lines(0, 0, 2, false)[1] == line1 and api.nvim_buf_get_lines(0, 0, 2, false)[2] == line2)
api.nvim_feedkeys('r', 'mx', false)
assert(api.nvim_get_current_line():match '^reword ')
api.nvim_feedkeys('F', 'mx', false)
assert(api.nvim_get_current_line():match '^fixup %-c ')
api.nvim_feedkeys('A', 'mx', false)
assert(api.nvim_get_current_line():match '^fixup %-C ')
api.nvim_feedkeys('c', 'mx', false)
assert(api.nvim_get_current_line():match '^# fixup %-C ')
api.nvim_feedkeys('p', 'mx', false)
assert(api.nvim_get_current_line():match '^pick ')
api.nvim_win_set_cursor(0, { 2, 0 })
api.nvim_feedkeys('f', 'mx', false)
assert(api.nvim_get_current_line():match '^fixup ')
api.nvim_win_set_cursor(0, { 3, 0 })
api.nvim_feedkeys('d', 'mx', false)
assert(api.nvim_get_current_line():match '^drop ')
-- Verify validation failure on <C-c><C-c> notifies without throwing raw traceback and keeps editor open.
local saved_line3 = api.nvim_buf_get_lines(0, 2, 3, false)[1]
local errors = {}
local orig_notify = vim.notify
vim.notify = function(msg, lvl)
	if lvl == vim.log.levels.ERROR then
		table.insert(errors, tostring(msg))
	end
end
api.nvim_buf_set_lines(0, 2, 3, false, { 'boguscmd abc1234 bad' })
api.nvim_feedkeys(vim.keycode '<C-c><C-c>', 'mx', false)
assert(#errors == 1 and errors[1]:find('Unknown instruction', 1, true) and vim.bo.filetype == 'gitrebase')
vim.notify = orig_notify
api.nvim_buf_set_lines(0, 2, 3, false, { saved_line3 })
-- Finish rebase with :wq (pick 1st, fixup 2nd, drop 3rd).
vim.cmd.wq()
assert(vim.wait(6000, function()
	return result
end) and result.code == 0, result.stderr)
assert(tonumber(vim.trim(git('rev-list', '--count', 'HEAD'))) == tonumber(count_before) - 2)
-- Also verify ZZ commits when modified.
start_commit()
api.nvim_buf_set_lines(0, 0, 0, false, { 'Committed with ZZ' })
api.nvim_feedkeys('ZZ', 'mx', false)
assert(vim.wait(6000, function()
	return result
end) and result.code == 0, result.stderr)
assert(vim.trim(git('log', '-1', '--format=%s')) == 'Committed with ZZ')
vim.fn.delete(root, 'rf')
print 'Better Git editor finish and abort passed'
