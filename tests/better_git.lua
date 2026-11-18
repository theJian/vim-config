vim.opt.rtp:prepend(vim.fn.getcwd())
local api = vim.api
local root = vim.fn.tempname() .. ' odd'
vim.fn.mkdir(root, 'p')
local function git(...)
	local res = vim.system({ 'git', '-C', root, ... }):wait()
	assert(res.code == 0, res.stderr)
	return res.stdout
end
local function wait(fn, message)
	assert(vim.wait(5000, fn), message)
end
local function keys(s)
	api.nvim_feedkeys(vim.keycode(s), 'mx', false)
end
local function line(pattern)
	for i, text in ipairs(api.nvim_buf_get_lines(0, 0, -1, false)) do
		if text:find(pattern, 1, true) then
			return i
		end
	end
end
git('init', '-q')
vim.fn.writefile({ 'first', 'last' }, root .. '/parser.lua')
git('add', 'parser.lua')
git('-c', 'user.name=Test', '-c', 'user.email=test@localhost', 'commit', '-qm', 'base')
vim.fn.writefile({ 'first', 'one', 'two', 'three', 'last' }, root .. '/parser.lua')
local origin = api.nvim_get_current_buf()
require('better_git').setup()
vim.cmd('BetterGit status ' .. vim.fn.fnameescape(root))
wait(function()
	return line 'parser.lua'
end, 'status did not open')
api.nvim_win_set_cursor(0, { line 'parser.lua', 0 })
keys '<Tab>'
wait(function()
	return line '+one'
end, 'file did not expand')
api.nvim_win_set_cursor(0, { line '+one', 0 })
keys '^'
assert(api.nvim_get_current_line():find('@@', 1, true))
keys '^'
assert(api.nvim_get_current_line():find('parser.lua', 1, true))
vim.cmd 'BetterGit do section-hide-children'
assert(line '@@' and not line '+one')
vim.cmd 'BetterGit do section-show-children'
assert(line '+one')
api.nvim_win_set_cursor(0, { line '+one', 0 })
keys 'Vjs'
wait(function()
	return line 'Staged (1)'
end, 'selection was not staged')
assert(git('show', ':parser.lua') == 'first\none\ntwo\nlast\n')
keys 'c'
assert(vim.bo.filetype == 'bettergitmenu' and line 'commit-create')
keys '<Esc>'
assert(vim.bo.filetype == 'bettergit')
keys 'bC'
assert(line 'branch-set-upstream' and not line 'branch-force-delete')
keys '<Esc>q'
keys '?'
assert(line 'Worktree' and line 'Rebase')
keys '<Esc>'
keys 'q'
assert(api.nvim_get_current_buf() == origin, 'q did not restore the original buffer')
local names = {}
for _, f in ipairs(require 'better_git.catalog') do
	local used = {}
	for _, a in ipairs(vim.list_slice(f, 3)) do
		assert((not names[a[2]] or a[3] == 'link') and not used[a[1]], 'duplicate action/key: ' .. a[2])
		if a[3] ~= 'link' then
			names[a[2]] = true
		end
		used[a[1]] = true
	end
end
git('branch', 'reference-test')
git('tag', 'tag-test')
vim.cmd('BetterGit status ' .. vim.fn.fnameescape(root))
wait(function()
	return line 'Worktree'
end, 'No status for ref test')
vim.cmd 'BetterGit do show-refs-head'
wait(function()
	return line 'refs/heads/reference-test'
end, 'Missing ref row')
local refs = api.nvim_get_current_buf()
vim.ui.select = function(_, _, cb)
	cb 'Branches and tags'
end
vim.cmd 'BetterGit do refs-set-show-commit-count'
wait(function()
	return line '+0 -0'
end, 'Missing comparison counts')
assert(api.nvim_get_current_buf() == refs)
vim.ui.input = function(_, cb)
	cb 'tag-test'
end
keys 'f'
wait(function()
	return not line 'refs/heads/reference-test' and line 'refs/tags/tag-test'
end, 'Ref filter failed')
api.nvim_win_set_cursor(0, { line 'refs/tags/tag-test', 0 })
keys 'yy'
assert(vim.fn.getreg '"' == 'refs/tags/tag-test')
keys '<CR>'
wait(function()
	return require('better_git.view').buffers[api.nvim_get_current_buf()].title == 'Revision'
end, 'Ref tip did not open')
local revision_buf = api.nvim_get_current_buf()
keys 'yy'
vim.cmd 'BetterGit do go-backward'
assert(api.nvim_get_current_buf() == refs)
vim.cmd 'BetterGit do go-forward'
assert(api.nvim_get_current_buf() == revision_buf)
keys 'qq'
vim.cmd.enew()
vim.cmd 'BetterGit do pop-revision-stack'
wait(function()
	return line '(base)'
end, 'Copied revision did not insert into editable buffer')
vim.bo.modified = false
vim.cmd 'BetterGit repositories'
wait(function()
	return line(root) and line 'modified'
end, 'Repository state missing')
local roots_buf = api.nvim_get_current_buf()
vim.ui.input = function(_, cb)
	cb 'no-matching-root'
end
keys 'F'
wait(function()
	return not line(root) and line 'Browse for directory'
end, 'Repository filter failed')
vim.cmd 'BetterGit do repolist-unmark'
keys 'q'
assert(api.nvim_get_current_buf() ~= roots_buf)
local outside = vim.fn.tempname()
vim.fn.mkdir(outside, 'p')
vim.cmd.cd(vim.fn.fnameescape(outside))
local inputs = { root, outside .. '/mirror.git' }
vim.ui.input = function(_, cb)
	cb(table.remove(inputs, 1))
end
vim.cmd 'BetterGit do clone-mirror'
wait(function()
	return vim.fn.isdirectory(outside .. '/mirror.git/objects') == 1 and line 'Bare repository'
end, 'Named clone from outside a repository failed')
assert(#inputs == 0)
vim.cmd.cd(vim.fn.fnameescape(vim.fs.dirname(root)))
vim.fn.delete(outside, 'rf')
vim.fn.delete(root, 'rf')
print 'Better Git status, Visual stage, transient menus and return passed'
