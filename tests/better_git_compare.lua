vim.opt.rtp:prepend(vim.fn.getcwd())
local api = vim.api
local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
local function git(...)
	local r = vim.system({ 'git', '-C', root, ... }):wait()
	assert(r.code == 0, r.stderr)
	return r.stdout
end
local function wait(fn)
	assert(vim.wait(5000, fn), 'Timed out waiting for comparison')
end
local function keys(s)
	api.nvim_feedkeys(vim.keycode(s), 'mx', false)
end
git('init', '-q')
git('config', 'core.autocrlf', 'false')
local path = 'space "quoted"\tfile'
local file = root .. '/' .. path
local function put(bytes)
	local f = assert(io.open(file, 'wb'))
	assert(f:write(bytes))
	assert(f:close())
end
put 'one\r\ntwo'
git('add', '--', path)
git('-c', 'user.name=Test', '-c', 'user.email=test@localhost', 'commit', '-qm', 'base')
put 'one\r\ntwo\r\nthree'
local origin = api.nvim_get_current_win()
vim.cmd.edit(vim.fn.fnameescape(file))
local alerts = {}
vim.notify = function(message)
	table.insert(alerts, message)
end
require('better_git').setup()
vim.cmd 'BetterGit do ediff-stage'
wait(function()
	return vim.bo.buftype == 'acwrite'
end)
assert(vim.wo.diff and #api.nvim_tabpage_list_wins(0) == 3)
assert(vim.bo.fileformat == 'dos' and not vim.bo.endofline)
api.nvim_buf_set_lines(0, 1, 2, false, { 'selected' })
vim.cmd.write()
wait(function()
	return not vim.bo.modified
end)
assert(git('show', ':' .. path) == 'one\r\nselected')
assert(git('show', 'HEAD:' .. path) == 'one\r\ntwo')
local f = assert(io.open(file, 'rb'))
assert(f:read '*a' == 'one\r\ntwo\r\nthree')
f:close()
git('add', '--', path)
api.nvim_buf_set_lines(0, 1, 2, false, { 'obsolete' })
vim.cmd.write()
wait(function()
	return table.concat(alerts):find('Index entry changed', 1, true)
end)
assert(vim.bo.modified and git('show', ':' .. path) == 'one\r\ntwo\r\nthree')
vim.ui.select = function(_, _, cb)
	cb 'Keep editing'
end
keys 'q'
vim.wait(50)
assert(vim.bo.buftype == 'acwrite')
vim.ui.select = function(_, _, cb)
	cb 'Discard'
end
keys 'q'
wait(function()
	return api.nvim_get_current_win() == origin
end)
vim.cmd 'BetterGit do ediff-show-staged'
wait(function()
	return vim.wo.diff and #api.nvim_tabpage_list_wins(0) == 2
end)
assert(vim.bo.readonly and #api.nvim_list_tabpages() == 2)
keys 'q'
assert(api.nvim_get_current_win() == origin)
-- Verify 0-byte index write when clearing buffer with noeol, and safe close when only 1 tab remains.
vim.cmd 'BetterGit do ediff-stage'
wait(function()
	return vim.bo.buftype == 'acwrite'
end)
api.nvim_buf_set_lines(0, 0, -1, false, { '' })
vim.bo.endofline = false
vim.cmd.write()
wait(function()
	return not vim.bo.modified
end)
assert(git('show', ':' .. path) == '', 'Expected 0-byte staged blob')
for _, tab in ipairs(api.nvim_list_tabpages()) do
	if tab ~= api.nvim_get_current_tabpage() then
		vim.cmd((api.nvim_tabpage_get_number(tab)) .. 'tabclose!')
	end
end
assert(#api.nvim_list_tabpages() == 1)
keys 'q'
assert(#api.nvim_list_tabpages() == 1 and vim.bo.buftype ~= 'acwrite')
vim.fn.delete(root, 'rf')
print 'Better Git editable index, CRLF, stale write and comparison navigation passed'
