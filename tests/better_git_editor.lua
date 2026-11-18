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
	assert(vim.wait(6000, function() return vim.bo.filetype == 'gitcommit' end), 'editor never opened')
	api.nvim_buf_set_lines(0, 0, 0, false, { 'Commit through the editor bridge' })
	vim.cmd.write()
	local key = abort and '<C-c><C-k>' or '<C-c><C-c>'
	api.nvim_feedkeys(vim.keycode(key), 'mx', false)
	assert(vim.wait(6000, function() return result end), 'Git editor did not exit')
	assert((result.code == 0) ~= abort, result.stderr)
end
commit(false)
commit(true)
assert(vim.trim(git('rev-list', '--count', 'HEAD')) == '1')
assert(vim.trim(git('log', '-1', '--format=%s')) == 'Commit through the editor bridge')
vim.fn.delete(root, 'rf')
print('Better Git editor finish and abort passed')

