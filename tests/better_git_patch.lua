vim.opt.rtp:prepend(vim.fn.getcwd())
local patch = require 'better_git.patch'
local jobs = require 'better_git.jobs'
local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
local repo = { root = root, common = root .. '/.git' }
local done, failure
jobs.start(function()
	local ok, err = pcall(function()
		local function git(...) return jobs.git(repo, { ... }).stdout end
		git('init', '-q')
		local path = ':(glob) odd name'
		local file = root .. '/' .. path
		vim.fn.writefile({ 'first', 'last' }, file)
		git('add', '--', path)
		git('-c','user.name=Test','-c','user.email=t@localhost','commit','-qm','base')
		vim.fn.writefile({ 'first', 'one', 'two', 'three', 'last' }, file)
		local entry = { layer = 'Unstaged', code = 'M', path = path }
		local raw = patch.read(repo, entry)
		patch.apply(repo, entry, raw, 1, 2, 3, 'stage')
		assert(git('show', ':' .. path) == 'first\none\ntwo\nlast\n')
		assert(not pcall(patch.apply, repo, entry, raw, 1, 2, 3, 'stage'))
		entry.layer = 'Staged'
		patch.apply(repo, entry, patch.read(repo, entry), 1, 3, 3, 'unstage')
		assert(git('show', ':' .. path) == 'first\none\nlast\n')
		assert(table.concat(vim.fn.readfile(file), '/') == 'first/one/two/three/last')
	end)
	done, failure = true, not ok and err
end)
assert(vim.wait(10000, function() return done end))
vim.fn.delete(root, 'rf')
assert(not failure, failure)
print('Better Git partial staging, unstaging and stale selection passed')

