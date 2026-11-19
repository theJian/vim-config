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
		result = jobs.git(repo, { 'commit', '--amend' }, { write = true, editor = true, allow_failure = true })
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
vim.fn.delete(root, 'rf')
print 'Better Git editor finish and abort passed'
