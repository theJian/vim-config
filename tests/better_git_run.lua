-- Tests for direct `!` git command runner, reusable Output scratch buffer,
-- and `!`/`?` bindings across Status, Process, and Output buffers.
-- Run with:
--   nvim --headless -u NONE -i NONE -l tests/better_git_run.lua
vim.opt.rtp:prepend(vim.fn.getcwd())

local api = vim.api
local help = require 'better_git.help'
local keymaps = require 'better_git.keymaps'
local path_lib = require 'lib.path'
local process = require 'better_git.process'
local run = require 'better_git.run'

local temp = vim.fn.tempname()
vim.fn.mkdir(temp, 'p')

local function make_temp_repo(name, branch)
	local dir = temp .. '/' .. name
	vim.fn.mkdir(dir, 'p')
	local function git(...)
		local argv = { 'git', '-C', dir, '-c', 'commit.gpgsign=false' }
		vim.list_extend(argv, { ... })
		local res = vim.system(argv, {
			text = true,
			env = {
				GIT_CONFIG_GLOBAL = '/dev/null',
				GIT_CONFIG_SYSTEM = '/dev/null',
				GIT_AUTHOR_NAME = 'Test',
				GIT_AUTHOR_EMAIL = 'test@example.com',
				GIT_COMMITTER_NAME = 'Test',
				GIT_COMMITTER_EMAIL = 'test@example.com',
			},
		}):wait()
		assert(res.code == 0, 'git failed: ' .. (res.stderr or ''))
		return vim.trim(res.stdout or '')
	end
	git('init', '-b', branch or 'main')
	return dir, git
end

local function assert_help_lists_bang(buf, label)
	local seen = {}
	for _, entry in ipairs(keymaps.get(buf)) do
		seen[entry.lhs] = entry
	end
	assert(seen['!'], label .. ' missing ! binding')
	assert(seen['?'], label .. ' missing ? binding')

	local hwin, hbuf = help.open(buf)
	assert(hwin and api.nvim_win_is_valid(hwin), label .. ' help float did not open')
	assert(api.nvim_win_get_config(hwin).relative == 'editor')
	assert(vim.bo[hbuf].filetype == 'bettergithelp')
	local text = table.concat(api.nvim_buf_get_lines(hbuf, 0, -1, false), '\n')
	assert(text:find('!', 1, true) and text:find('Run git command', 1, true), label .. ' help missing ! entry')
	api.nvim_win_close(hwin, true)
end

local function test_split_argv()
	assert(vim.deep_equal(run.split_argv 'status --short', { 'status', '--short' }))
	assert(vim.deep_equal(run.split_argv [[log -n 1 --format="%s %an"]], { 'log', '-n', '1', '--format=%s %an' }))
	assert(vim.deep_equal(run.split_argv [[commit -m 'it is '\''quoted'\''']], { 'commit', '-m', "it is 'quoted'" }))
	assert(vim.deep_equal(run.split_argv [[echo a\ b "c\"d" '']], { 'echo', 'a b', 'c"d', '' }))
	local bad1, err1 = run.split_argv "log 'unclosed"
	assert(bad1 == nil and err1 and err1:find('single quote', 1, true))
	local bad2, err2 = run.split_argv 'log "unclosed'
	assert(bad2 == nil and err2 and err2:find('double quote', 1, true))
	local bad3, err3 = run.split_argv 'log trailing\\'
	assert(bad3 == nil and err3 and err3:find('backslash', 1, true))

	-- process.format_cmd quotes empty strings and special chars and round-trips through split_argv.
	local sample = { 'git', 'commit', '-m', 'fix bug', '--grep', '', 'a"b', "c'd", 'e\\f', '$x', '`y`' }
	local formatted = process.format_cmd(sample)
	assert(formatted:find('"fix bug"', 1, true), formatted)
	assert(formatted:find("''", 1, true), formatted)
	-- Note: `$x` and `` `y` `` have no whitespace/quotes/backslash so format_cmd leaves them unquoted.
	assert(vim.deep_equal(run.split_argv(formatted), sample), formatted)
	local with_space_special = { 'git', 'echo', 'a $b `c` "d" \\e' }
	assert(vim.deep_equal(run.split_argv(process.format_cmd(with_space_special)), with_space_special))
end

local function test_run_git_and_views()
	local notifications = {}
	local orig_notify = vim.notify
	local orig_input = vim.ui.input
	vim.notify = function(msg, level)
		notifications[#notifications + 1] = { msg = msg, level = level }
	end

	-- Error guards.
	local err_code
	run.run_git('', 'status', {
		on_error = function(e)
			err_code = e
		end,
	})
	assert(err_code == 'no_repo')

	local repo, git = make_temp_repo('run_repo', 'main')
	local canon = path_lib.normalize(repo)
	vim.fn.writefile({ 'hello' }, repo .. '/file.txt')
	git('add', '.')
	git('commit', '-m', 'first commit')

	err_code = nil
	run.run_git(repo, '   ', {
		on_error = function(e)
			err_code = e
		end,
	})
	assert(err_code == 'empty')

	err_code = nil
	run.run_git(repo, 'git', {
		on_error = function(e)
			err_code = e
		end,
	})
	assert(err_code == 'empty')

	notifications = {}
	err_code = nil
	run.run_git(repo, "log 'unclosed", {
		on_error = function(e)
			err_code = e
		end,
	})
	assert(err_code and err_code:find('single quote', 1, true))
	assert(#notifications > 0 and notifications[#notifications].msg:find('single quote', 1, true))

	-- Prompt executes async git --no-pager command, logs in $, emits BetterGitChanged, reuses Output.
	local changed = {}
	local aug = api.nvim_create_augroup('TestRunGitChanged', { clear = true })
	api.nvim_create_autocmd('User', {
		group = aug,
		pattern = 'BetterGitChanged',
		callback = function(ev)
			changed[#changed + 1] = ev.data and ev.data.repo
		end,
	})

	local tabs_before = #api.nvim_list_tabpages()
	local seen_prompt
	vim.ui.input = function(opts, cb)
		seen_prompt = opts.prompt
		cb 'git log -n 1 --format=%s'
	end
	run.prompt(repo)
	assert(seen_prompt and not seen_prompt:find('\n', 1, true))

	local out_buf = vim.fn.bufnr('bettergit://' .. canon .. '/Output')
	assert(
		vim.wait(5000, function()
			out_buf = vim.fn.bufnr('bettergit://' .. canon .. '/Output')
			if out_buf == -1 or not api.nvim_buf_is_valid(out_buf) then
				return false
			end
			return table.concat(api.nvim_buf_get_lines(out_buf, 0, -1, false), '\n'):find('first commit', 1, true) ~= nil
		end),
		'expected Output buffer with git log output'
	)
	assert(vim.bo[out_buf].filetype == 'bettergitoutput')
	assert(not vim.bo[out_buf].modifiable and not vim.bo[out_buf].buflisted)
	assert(#changed >= 1)
	assert(#process.entries(canon) >= 1 and process.entries(canon)[1].label:find('log -n 1', 1, true))
	assert(#api.nvim_list_tabpages() == tabs_before)

	-- Re-running reuses the same Output buffer and preserves quoting / empty args in header, $, and yy.
	local done_second = false
	local expected_cmd = [[git log -n 1 --grep '' "--format=%h %s"]]
	local quoted_buf
	run.run_git(repo, [[log -n 1 --grep '' --format="%h %s"]], {
		on_done = function(_, buf)
			assert(buf == out_buf, 'Output buffer should be reused')
			quoted_buf = buf
			done_second = true
		end,
	})
	assert(
		vim.wait(5000, function()
			return done_second
		end),
		'second run_git timed out'
	)
	local qheader = api.nvim_buf_get_lines(quoted_buf, 0, 1, false)[1]
	assert(qheader:find(expected_cmd, 1, true), 'unexpected Output header: ' .. vim.inspect(qheader))
	assert(process.entries(canon)[1].label == expected_cmd, 'unexpected Process label: ' .. vim.inspect(process.entries(canon)[1].label))
	api.nvim_win_set_cursor(0, { 1, 0 })
	assert(require('lib.panel').copy_at_point(quoted_buf) == expected_cmd)

	-- Help lists `!` and `?` in Output, Process, and Status buffers.
	assert_help_lists_bang(out_buf, 'Output')

	-- Buffer wipeout cleans up state and re-opening recreates cleanly.
	-- Tabs in output lines stay literal while `\r` is stripped (headers keep path_lib.display).
	api.nvim_buf_delete(out_buf, { force = true })
	local out_buf2 = run.show_output(canon, 'git log\t--numstat', { 'recreated', '\t1\t0\tfile.txt\r' }, { ok = true, code = 0 })
	assert(api.nvim_buf_is_valid(out_buf2) and out_buf2 ~= out_buf)
	local out_lines2 = api.nvim_buf_get_lines(out_buf2, 0, -1, false)
	assert(out_lines2[1]:find('git log\\t--numstat', 1, true), 'title should remain single-line escaped')
	assert(out_lines2[3] == 'recreated')
	assert(out_lines2[4] == '\t1\t0\tfile.txt', 'tabs in output must be preserved and CR stripped: ' .. vim.inspect(out_lines2[4]))
	api.nvim_buf_delete(out_buf2, { force = true })

	-- Output opens immediately in [running] state and does not hijack a code buffer on completion.
	local code_buf = api.nvim_create_buf(true, false)
	api.nvim_buf_set_lines(code_buf, 0, -1, false, { 'local x = 1' })
	local bg_done = false
	local bg_buf
	run.run_git(repo, 'log -n 1 --format=%s', {
		on_done = function(_, buf)
			bg_buf = buf
			bg_done = true
		end,
	})
	local running_buf = vim.fn.bufnr('bettergit://' .. canon .. '/Output')
	assert(running_buf ~= -1 and api.nvim_buf_is_valid(running_buf))
	local running_header = api.nvim_buf_get_lines(running_buf, 0, 1, false)[1]
	assert(running_header:find('[running]', 1, true), 'expected [running] header immediately: ' .. vim.inspect(running_header))
	api.nvim_set_current_buf(code_buf)
	assert(
		vim.wait(5000, function()
			return bg_done
		end),
		'background run_git timed out'
	)
	assert(api.nvim_get_current_buf() == code_buf, 'async completion must not hijack code buffer')
	assert(bg_buf == running_buf)
	local bg_text = table.concat(api.nvim_buf_get_lines(bg_buf, 0, -1, false), '\n')
	assert(bg_text:find('[exit 0]', 1, true) and bg_text:find('first commit', 1, true))

	-- Opening `?` help float while a command runs (and direct show_output in a float) never hijacks the float.
	local float_done = false
	run.run_git(repo, 'log -n 1 --format=%s', {
		on_done = function()
			float_done = true
		end,
	})
	local hwin, hbuf = help.open(running_buf)
	assert(api.nvim_get_current_win() == hwin and vim.bo[hbuf].filetype == 'bettergithelp')
	assert(
		vim.wait(5000, function()
			return float_done
		end),
		'float run_git timed out'
	)
	assert(api.nvim_get_current_win() == hwin and api.nvim_get_current_buf() == hbuf, 'completion must not hijack float')
	local float_bg_text = table.concat(api.nvim_buf_get_lines(running_buf, 0, -1, false), '\n')
	assert(float_bg_text:find('[exit 0]', 1, true) and float_bg_text:find('first commit', 1, true))

	run.show_output(canon, 'git status', { 'float-safe' }, { ok = true, code = 0 })
	assert(api.nvim_get_current_win() == hwin and api.nvim_get_current_buf() == hbuf, 'show_output must not hijack float')
	assert(table.concat(api.nvim_buf_get_lines(running_buf, 0, -1, false), '\n'):find('float-safe', 1, true))
	api.nvim_win_close(hwin, true)
	api.nvim_buf_delete(running_buf, { force = true })
	api.nvim_buf_delete(code_buf, { force = true })

	local pbuf = process.open(canon)
	assert_help_lists_bang(pbuf, 'Process')

	local status = require 'better_git.status'
	local opened = false
	status.open {
		dir = repo,
		on_done = function(ok_flag)
			assert(ok_flag, 'status.open failed')
			opened = true
		end,
	}
	assert(
		vim.wait(5000, function()
			return opened
		end),
		'status.open timed out'
	)
	local sbuf = api.nvim_get_current_buf()
	assert_help_lists_bang(sbuf, 'Status')

	api.nvim_del_augroup_by_id(aug)
	vim.notify = orig_notify
	vim.ui.input = orig_input
end

local ok, err = xpcall(function()
	test_split_argv()
	test_run_git_and_views()
end, debug.traceback)

vim.fn.delete(temp, 'rf')
if not ok then
	io.stderr:write(err .. '\n')
	vim.cmd 'cquit'
end
print 'PASS: better_git direct ! git command runner and Output buffer'
vim.cmd 'qa!'
