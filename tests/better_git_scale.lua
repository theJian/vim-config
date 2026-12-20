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
local jobs = require 'better_git.jobs'
local no_walk_calls = 0
local orig_jobs_git = jobs.git
jobs.git = function(repo_arg, args, opts)
	if args and args[1] == 'log' then
		for _, arg in ipairs(args) do
			if type(arg) == 'string' and vim.startswith(arg, '--no-walk') then
				no_walk_calls = no_walk_calls + 1
			end
		end
	end
	return orig_jobs_git(repo_arg, args, opts)
end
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
jobs.git = orig_jobs_git
assert(no_walk_calls == 0, 'Expected zero git log --no-walk calls, got ' .. no_walk_calls)
local v = require('better_git.view').buffers[api.nvim_get_current_buf()]
assert(
	v.rows[1].virt_text and v.rows[1].virt_text[1][1] == 'Load Test' and v.rows[1].virt_text[3][1] ~= '',
	'Missing author/age margin on log_rich rows'
)
v.log 'toggle-margin-details'
assert(
	v.rows[1].virt_text[3][1]:match '^%d%d%d%d%-%d%d%-%d%d %d%d:%d%d:%d%d %+0000$',
	'Missing formatted iso_date on log_rich rows: ' .. tostring(v.rows[1].virt_text[3][1])
)
v.log 'toggle-margin-details'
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

-- Verify parallel status.refresh populates Stashes, Incoming, Outgoing, pushRemote sections, and summaries.
local status = require 'better_git.status'
local view = require 'better_git.view'
local function git_in(dir, ...)
	local argv = {
		'git',
		'-C',
		dir,
		'-c',
		'user.name=Scale Tester',
		'-c',
		'user.email=scale@example.test',
		'-c',
		'commit.gpgsign=false',
	}
	vim.list_extend(argv, { ... })
	local res = vim.system(argv, { text = true }):wait()
	assert(res.code == 0, res.stderr)
	return vim.trim(res.stdout)
end

local par_dir = vim.fn.tempname()
vim.fn.mkdir(par_dir, 'p')
git_in(par_dir, 'init', '--bare', '-b', 'main', 'up.git')
git_in(par_dir, 'init', '--bare', '-b', 'main', 'push.git')
git_in(par_dir, 'clone', '-q', 'up.git', 'work')
local par_work = par_dir .. '/work'
git_in(par_work, 'remote', 'add', 'fork', par_dir .. '/push.git')
git_in(par_work, 'config', 'remote.pushDefault', 'fork')
vim.fn.writefile({ 'init' }, par_work .. '/a.txt')
git_in(par_work, 'add', 'a.txt')
git_in(par_work, 'commit', '-qm', 'base commit')
git_in(par_work, 'push', '-qu', 'origin', 'main')
git_in(par_work, 'push', '-q', 'fork', 'main')

git_in(par_dir, 'clone', '-q', 'up.git', 'peer_up')
vim.fn.writefile({ 'up' }, par_dir .. '/peer_up/up.txt')
git_in(par_dir .. '/peer_up', 'add', 'up.txt')
git_in(par_dir .. '/peer_up', 'commit', '-qm', 'upstream incoming commit')
git_in(par_dir .. '/peer_up', 'push', '-q', 'origin', 'main')

git_in(par_dir, 'clone', '-q', 'push.git', 'peer_push')
vim.fn.writefile({ 'push' }, par_dir .. '/peer_push/push.txt')
git_in(par_dir .. '/peer_push', 'add', 'push.txt')
git_in(par_dir .. '/peer_push', 'commit', '-qm', 'push incoming commit')
git_in(par_dir .. '/peer_push', 'push', '-q', 'origin', 'main')

git_in(par_work, 'fetch', '-q', 'origin')
git_in(par_work, 'fetch', '-q', 'fork')
vim.fn.writefile({ 'out1' }, par_work .. '/a.txt')
git_in(par_work, 'commit', '-qam', 'outgoing one')
vim.fn.writefile({ 'out2' }, par_work .. '/a.txt')
git_in(par_work, 'commit', '-qam', 'outgoing two')
vim.fn.writefile({ 'stash-edit' }, par_work .. '/a.txt')
git_in(par_work, 'stash', 'push', '-qm', 'parallel stash')

local par_done, par_err
jobs.start(function()
	local ok, err = pcall(function()
		local repo = assert(status.discover(par_work))
		local sv = status.open(repo)
		assert(sv.repo.upstream_summary == 'upstream incoming commit', tostring(sv.repo.upstream_summary))
		assert(sv.repo.push == 'fork/main', tostring(sv.repo.push))
		assert(sv.repo.push_summary == 'push incoming commit', tostring(sv.repo.push_summary))
		assert(sv.repo.push_divergence == '+2 -1', tostring(sv.repo.push_divergence))
		local by_layer = {}
		for _, e in ipairs(sv.repo.entries) do
			by_layer[e.layer] = by_layer[e.layer] or {}
			table.insert(by_layer[e.layer], e.path)
		end
		assert(#(by_layer.Stashes or {}) == 1 and by_layer.Stashes[1]:find('parallel stash', 1, true))
		assert(vim.deep_equal(by_layer.Incoming, { 'upstream incoming commit' }))
		assert(vim.deep_equal(by_layer.Outgoing, { 'outgoing two', 'outgoing one' }))
		assert(vim.deep_equal(by_layer['Unpulled from pushRemote'], { 'push incoming commit' }))
		assert(vim.deep_equal(by_layer['Unpushed to pushRemote'], { 'outgoing two', 'outgoing one' }))
		sv.back()
	end)
	par_done, par_err = true, not ok and err
end)
assert(
	vim.wait(10000, function()
		return par_done
	end),
	'Parallel status refresh timed out'
)
vim.fn.delete(par_dir, 'rf')
assert(not par_err, par_err)

-- Verify repositories.lua standalone without projects, +A -B divergence spans, and resilient batch fetch.
local repos_dir = vim.fn.tempname()
vim.fn.mkdir(repos_dir, 'p')
git_in(repos_dir, 'init', '--bare', '-b', 'main', 'ok.git')
git_in(repos_dir, 'clone', '-q', 'ok.git', 'ok_repo')
local ok_repo = repos_dir .. '/ok_repo'
vim.fn.writefile({ 'v1' }, ok_repo .. '/f.txt')
git_in(ok_repo, 'add', 'f.txt')
git_in(ok_repo, 'commit', '-qm', 'init ok')
git_in(ok_repo, 'push', '-qu', 'origin', 'main')

git_in(repos_dir, 'clone', '-q', 'ok.git', 'ok_peer')
vim.fn.writefile({ 'p1' }, repos_dir .. '/ok_peer/p1.txt')
git_in(repos_dir .. '/ok_peer', 'add', 'p1.txt')
git_in(repos_dir .. '/ok_peer', 'commit', '-qm', 'peer 1')
git_in(repos_dir .. '/ok_peer', 'push', '-q', 'origin', 'main')
git_in(ok_repo, 'fetch', '-q', 'origin')
vim.fn.writefile({ 'l1' }, ok_repo .. '/f.txt')
git_in(ok_repo, 'commit', '-qam', 'local 1')

vim.fn.writefile({ 'p2' }, repos_dir .. '/ok_peer/p2.txt')
git_in(repos_dir .. '/ok_peer', 'add', 'p2.txt')
git_in(repos_dir .. '/ok_peer', 'commit', '-qm', 'peer 2')
git_in(repos_dir .. '/ok_peer', 'push', '-q', 'origin', 'main')

local bad_repo = repos_dir .. '/bad_repo'
vim.fn.mkdir(bad_repo, 'p')
git_in(bad_repo, 'init', '-q', '-b', 'main')
vim.fn.writefile({ 'bad' }, bad_repo .. '/b.txt')
git_in(bad_repo, 'add', 'b.txt')
git_in(bad_repo, 'commit', '-qm', 'init bad')
git_in(bad_repo, 'remote', 'add', 'origin', repos_dir .. '/missing-remote.git')

local ok_real = status.canonical(ok_repo)
local bad_real = status.canonical(bad_repo)
local orig_projects_loaded = package.loaded.projects
local orig_projects_preload = package.preload.projects
package.loaded.projects = nil
package.preload.projects = function()
	error 'projects module unavailable'
end

local function find_buf_line(buf, pattern)
	for i, text in ipairs(api.nvim_buf_get_lines(buf, 0, -1, false)) do
		if text:find(pattern, 1, true) then
			return i, text
		end
	end
end

local repo_done, repo_err
local rv
jobs.start(function()
	local ok, err = pcall(function()
		rv = require('better_git.repositories').open { [ok_repo] = true, [bad_repo] = true }
	end)
	repo_done, repo_err = true, not ok and err
end)
assert(
	vim.wait(10000, function()
		return repo_done and rv and find_buf_line(rv.buf, ok_real) and find_buf_line(rv.buf, bad_real)
	end),
	'Standalone repositories list failed to load: ' .. tostring(repo_err)
)
assert(not repo_err, repo_err)

local ok_row, ok_text = assert(find_buf_line(rv.buf, ok_real))
assert(ok_text:find('+1 -1', 1, true), 'Missing +1 -1 divergence on row: ' .. ok_text)
local marks = api.nvim_buf_get_extmarks(rv.buf, view.ns, { ok_row - 1, 0 }, { ok_row - 1, -1 }, { details = true })
local hl_seen = {}
for _, m in ipairs(marks) do
	if m[4].hl_group then
		hl_seen[m[4].hl_group] = true
	end
end
assert(hl_seen.BetterGitBranch and hl_seen.BetterGitHash, 'Missing branch/hash spans on repository row')
assert(hl_seen.BetterGitAhead and hl_seen.BetterGitBehind, 'Missing ahead/behind spans on repository row')

api.nvim_win_set_cursor(0, { ok_row, 0 })
api.nvim_feedkeys('m', 'mx', false)
local bad_row = assert(find_buf_line(rv.buf, bad_real))
api.nvim_win_set_cursor(0, { bad_row, 0 })
api.nvim_feedkeys('m', 'mx', false)
assert(
	vim.wait(5000, function()
		local _, t1 = find_buf_line(rv.buf, ok_real)
		local _, t2 = find_buf_line(rv.buf, bad_real)
		return t1 and vim.startswith(t1, '*') and t2 and vim.startswith(t2, '*')
	end),
	'Failed to mark repositories'
)

local warns = {}
local orig_notify = vim.notify
vim.notify = function(msg, level)
	if level == vim.log.levels.WARN then
		table.insert(warns, tostring(msg))
	end
end
api.nvim_feedkeys('f', 'mx', false)
assert(
	vim.wait(10000, function()
		local _, t1 = find_buf_line(rv.buf, ok_real)
		return t1 and t1:find('+1 -2', 1, true) ~= nil and #warns > 0
	end),
	'Batch fetch did not update valid repo and warn on broken remote'
)
vim.notify = orig_notify
local _, final_ok = find_buf_line(rv.buf, ok_real)
local _, final_bad = find_buf_line(rv.buf, bad_real)
assert(not vim.startswith(final_ok, '*'), 'Successful repo should be unmarked: ' .. final_ok)
assert(vim.startswith(final_bad, '*'), 'Failed repo should stay marked: ' .. final_bad)
assert(warns[1]:find(bad_real, 1, true), 'Warning missing failed repository path: ' .. warns[1])

rv.back()
package.preload.projects = orig_projects_preload
package.loaded.projects = orig_projects_loaded
vim.fn.delete(repos_dir, 'rf')
print(('Better Git: 10000 changes in %.0f ms, zero folded diff requests; paged a 100000-commit log'):format(ms))
