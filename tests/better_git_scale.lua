vim.opt.rtp:prepend(vim.fn.getcwd())
local api = vim.api
local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
local function git(args, stdin)
	local argv = { 'git', '-C', root }
	vim.list_extend(argv, args)
	local result = vim.system(argv, { stdin = stdin }):wait()
	assert(result.code == 0, result.stderr)
end
git { 'init', '-q', '-b', 'main' }
local commits = {}
for i = 1, 100000 do
	commits[i] = ('commit refs/heads/main\ncommitter Load Test <load@example.test> %d +0000\ndata 6\nsample\n\n'):format(
		1000000000 + i
	)
end
git({ 'fast-import', '--quiet' }, table.concat(commits))
commits = nil
for i = 1, 10000 do
	vim.fn.writefile({ 'changed' }, ('%s/file-%05d'):format(root, i))
end
local patch = require 'better_git.patch'
local diff_reads, ticks = 0, 0
local read = patch.read
patch.read = function(...)
	diff_reads = diff_reads + 1
	return read(...)
end
local clock = vim.uv.new_timer()
clock:start(
	0,
	10,
	vim.schedule_wrap(function()
		ticks = ticks + 1
	end)
)
require('better_git').setup()
local start = vim.uv.hrtime()
vim.cmd('BetterGit status ' .. vim.fn.fnameescape(root))
assert(
	vim.wait(20000, function()
		local v = require('better_git.view').buffers[api.nvim_get_current_buf()]
		return v and v.generation >= 1 and vim.fn.search('Untracked (10000)', 'nw') > 0
	end),
	'Large status did not open'
)
local ms = (vim.uv.hrtime() - start) / 1e6
assert(ticks > 1 and diff_reads == 0, 'Blocked UI or loaded collapsed diffs')
vim.cmd 'BetterGit do log-current'
assert(vim.wait(15000, function()
	return vim.fn.search('Load 100 more', 'nw') > 0
end))
assert(api.nvim_buf_line_count(0) == 101)
api.nvim_win_set_cursor(0, { 101, 0 })
api.nvim_feedkeys(vim.keycode '<CR><CR>', 'mx', false)
assert(
	vim.wait(15000, function()
		return api.nvim_buf_line_count(0) == 201
	end),
	'Second page failed'
)
local v = require('better_git.view').buffers[api.nvim_get_current_buf()]
local seen = {}
for _, row in ipairs(v.rows) do
	if row.oid then
		assert(not seen[row.oid], 'Duplicate commit in overlapping page requests')
		seen[row.oid] = true
	end
end
assert(vim.tbl_count(seen) == 200)
vim.cmd 'BetterGit do log-graph'
assert(
	vim.wait(10000, function()
		local graph = require('better_git.view').buffers[api.nvim_get_current_buf()]
		return graph ~= v and graph and graph.rows[1] and graph.rows[1].oid and graph.rows[1].text:match '^%*'
	end),
	'Graph rows lost commit identity'
)
clock:stop()
clock:close()
vim.fn.delete(root, 'rf')
print(('Better Git: 10000 changes in %.0f ms, zero folded diff requests; paged a 100000-commit log'):format(ms))
