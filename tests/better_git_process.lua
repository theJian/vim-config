-- Verify per-repository Process log (`$`), async argv CLI runner, native write
-- recording, foldable output, and `User BetterGitChanged` emission.
-- Run with:
--   /usr/local/bin/nvim --headless -u NONE -i NONE -l tests/better_git_process.lua
vim.opt.rtp:prepend(vim.fn.getcwd())

local api = vim.api
local process = require 'better_git.process'
local temp = vim.fn.tempname()
local repo_a = temp .. '/repo_a'
local repo_b = temp .. '/repo_b'
vim.fn.mkdir(repo_a, 'p')
vim.fn.mkdir(repo_b, 'p')

local ok, err = xpcall(function()
	local events = {}
	local aug = api.nvim_create_augroup('TestBetterGitProcess', { clear = true })
	api.nvim_create_autocmd('User', {
		group = aug,
		pattern = 'BetterGitChanged',
		callback = function(ev)
			events[#events + 1] = ev.data and ev.data.repo
		end,
	})

	-- Native write recorded on repo_a emits BetterGitChanged.
	process.record_native(repo_a, 'git2 stage file.txt', {
		ok = true,
		duration_ms = 2.4,
		output = 'staged file.txt\n',
	})
	assert(#events == 1 and events[1] == repo_a, vim.inspect(events))

	-- Async CLI argv command recorded newest-first with output and duration.
	local done, res
	process.run_cli(repo_a, { 'git', 'init', '-b', 'main' }, {}, function(r)
		res, done = r, true
	end)
	assert(
		vim.wait(5000, function()
			return done
		end),
		'run_cli timed out'
	)
	assert(res.ok and res.code == 0)
	assert(#events == 2 and events[2] == repo_a)

	-- Failed CLI command stays recorded with exit code and error output.
	local fail_done, fail_res
	process.run_cli(repo_a, { 'git', 'rev-parse', '--verify', 'no-such-ref' }, {}, function(r)
		fail_res, fail_done = r, true
	end)
	assert(
		vim.wait(5000, function()
			return fail_done
		end),
		'failing run_cli timed out'
	)
	assert(not fail_res.ok and fail_res.code ~= 0)
	assert(#events == 3 and events[3] == repo_a)

	-- Per-repo isolation: repo_b has no entries.
	assert(#process.entries(repo_b) == 0)
	assert(#process.entries(repo_a) == 3)
	assert(process.entries(repo_a)[1].label:find('rev-parse', 1, true), 'newest entry must be first')

	-- Process buffer properties, newest-first display, foldable output.
	local buf = process.open(repo_a)
	assert(api.nvim_buf_get_name(buf) == 'bettergit://' .. repo_a .. '/Process')
	assert(vim.bo[buf].filetype == 'bettergitprocess')
	assert(not vim.bo[buf].buflisted)
	assert(not vim.bo[buf].modifiable)
	assert(not vim.wo.wrap)
	local text = table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
	local p_fail = text:find('rev-parse', 1, true)
	local p_init = text:find('git init', 1, true)
	local p_native = text:find('git2 stage file.txt', 1, true)
	assert(p_fail and p_init and p_native)
	assert(p_fail < p_init and p_init < p_native, 'process log must render newest first')
	assert(text:find('exit 0', 1, true))
	assert(text:find('ok (native)', 1, true))

	-- Succeeded entry output starts folded; failed entry output stays visible.
	local init_line
	for i, line in ipairs(api.nvim_buf_get_lines(buf, 0, -1, false)) do
		if line:find('git init', 1, true) then
			init_line = i
			break
		end
	end
	assert(init_line and vim.fn.foldclosed(init_line) == init_line, 'succeeded output should start folded')

	-- Raw stdin with text = false preserves exact CRLF bytes (verified via git blob hash).
	local expected_oid = vim.trim(
		assert(vim.system({ 'git', 'hash-object', '--stdin' }, { stdin = 'a\r\nb\r\n', text = false }):wait().stdout)
	)
	local lf_oid = vim.trim(
		assert(vim.system({ 'git', 'hash-object', '--stdin' }, { stdin = 'a\nb\n', text = false }):wait().stdout)
	)
	assert(expected_oid ~= lf_oid)
	local crlf_done, crlf_res
	process.run_cli(repo_a, { 'git', 'hash-object', '--stdin' }, {
		stdin = 'a\r\nb\r\n',
		text = false,
		label = 'git hash-object raw crlf',
		notify = false,
	}, function(r)
		crlf_res, crlf_done = r, true
	end)
	assert(
		vim.wait(5000, function()
			return crlf_done
		end),
		'raw stdin run_cli timed out'
	)
	assert(crlf_res.ok and vim.trim(crlf_res.stdout) == expected_oid, 'CRLF bytes must pass through unmodified')
	assert(process.entries(repo_a)[1].label == 'git hash-object raw crlf')

	-- Concise single-line error formatter.
	local msg1 = process.format_error('Stage hunk', { code = 1, stderr = '\nerror: patch failed\nsecond line\n' })
	assert(msg1 == 'Stage hunk failed: error: patch failed (press $ for details)', msg1)
	local msg2 = process.format_error('Stage', { error = 'index locked' })
	assert(msg2 == 'Stage failed: index locked (press $ for details)', msg2)
	local msg3 = process.format_error('Discard', { code = 128 })
	assert(msg3 == 'Discard failed: exit 128 (press $ for details)', msg3)

	api.nvim_del_augroup_by_id(aug)
end, debug.traceback)

vim.fn.delete(temp, 'rf')
if not ok then
	io.stderr:write(err .. '\n')
	vim.cmd 'cquit'
end
print 'PASS: better_git process log, async argv runner, and BetterGitChanged events'
vim.cmd 'qa!'
