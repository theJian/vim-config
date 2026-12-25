-- End-to-end tests for Better Git Status cockpit (`:BetterGit`, `<leader>gg`).
-- Run after cargo build --release:
--   /usr/local/bin/nvim --headless -u NONE -i NONE -l tests/better_git.lua
vim.opt.rtp:prepend(vim.fn.getcwd())

vim.env.GIT_CONFIG_GLOBAL = '/dev/null'
vim.env.GIT_CONFIG_SYSTEM = '/dev/null'
vim.env.GIT_AUTHOR_NAME = 'Test'
vim.env.GIT_AUTHOR_EMAIL = 'test@example.com'
vim.env.GIT_COMMITTER_NAME = 'Test'
vim.env.GIT_COMMITTER_EMAIL = 'test@example.com'

local api = vim.api
require('better_git').setup()
local process = require 'better_git.process'
local status = require 'better_git.status'

local temp = vim.fn.tempname()
vim.fn.mkdir(temp, 'p')

local function git(dir, ...)
	local args = { 'git', '-C', dir, '-c', 'commit.gpgsign=false' }
	vim.list_extend(args, { ... })
	local r = vim.system(args, { text = true }):wait()
	assert(r.code == 0, ('git %s failed: %s'):format(table.concat({ ... }, ' '), r.stderr))
	return vim.trim(r.stdout)
end

local function realpath(path)
	return (vim.uv.fs_realpath(path) or path):gsub('/+$', '')
end

local function wait_status(dir, opts)
	opts = opts or {}
	local done, ok_flag, err_msg
	opts.on_done = function(s, e)
		ok_flag, err_msg, done = s, e, true
	end
	status.open(opts)
	assert(
		vim.wait(5000, function()
			return done
		end),
		'status.open timed out for ' .. tostring(dir)
	)
	return ok_flag, err_msg
end

local function buf_text(buf)
	return table.concat(api.nvim_buf_get_lines(buf or api.nvim_get_current_buf(), 0, -1, false), '\n')
end

local ok, err = xpcall(function()
	-- 1. Out-of-repo git init flow: safe choice first, cancel does nothing.
	local outside = temp .. '/outside'
	vim.fn.mkdir(outside, 'p')
	local orig_select = vim.ui.select
	local seen_prompt, seen_items
	vim.ui.select = function(items, opts, cb)
		seen_items, seen_prompt = items, opts and opts.prompt
		cb(items[1], 1) -- safe choice: Cancel
	end
	local cancel_ok = wait_status(outside, { dir = outside })
	assert(not cancel_ok)
	assert(seen_items and seen_items[1] == 'Cancel' and seen_items[2] == 'Initialize Git repository')
	assert(seen_prompt and not seen_prompt:find('\n', 1, true), 'prompt must be single-line')
	assert(vim.fn.isdirectory(outside .. '/.git') == 0, 'cancel must not run git init')

	-- Confirming initializes repo, records in $, emits BetterGitChanged, opens Status.
	local changed = {}
	local aug = api.nvim_create_augroup('TestBetterGitInit', { clear = true })
	api.nvim_create_autocmd('User', {
		group = aug,
		pattern = 'BetterGitChanged',
		callback = function(ev)
			changed[#changed + 1] = ev.data and ev.data.repo
		end,
	})
	vim.ui.select = function(items, _, cb)
		cb(items[2], 2)
	end
	local init_ok, init_err = wait_status(outside, { dir = outside })
	vim.ui.select = orig_select
	api.nvim_del_augroup_by_id(aug)
	assert(init_ok, init_err)
	assert(vim.fn.isdirectory(outside .. '/.git') == 1)
	assert(#changed >= 1)
	assert(#process.entries(outside) >= 1 and process.entries(outside)[1].label:find('git init', 1, true))
	assert(vim.bo.filetype == 'bettergitstatus')
	assert(buf_text():find('(no commits yet)', 1, true))

	-- 2. Nested discovery, reuse, split mods, and no extra tabpages.
	local tabs_before = #api.nvim_list_tabpages()
	local repo = temp .. '/repo'
	vim.fn.mkdir(repo .. '/a/b/c', 'p')
	git(repo, 'init', '-b', 'main')
	vim.fn.writefile({ 'hello' }, repo .. '/a/b/c/file.txt')
	git(repo, 'add', '.')
	git(repo, 'commit', '-m', 'initial')
	vim.cmd.edit(repo .. '/a/b/c/file.txt')
	local origin_buf = api.nvim_get_current_buf()
	local ok_open = wait_status(repo)
	assert(ok_open)
	local sbuf = api.nvim_get_current_buf()
	local canonical = realpath(repo)
	assert(api.nvim_buf_get_name(sbuf) == 'bettergit://' .. canonical .. '/Status')
	assert(vim.bo[sbuf].filetype == 'bettergitstatus')
	assert(not vim.bo[sbuf].buflisted)
	assert(not vim.bo[sbuf].modifiable)
	assert(not vim.wo.wrap)
	assert(#api.nvim_list_tabpages() == tabs_before, 'must not open new tabpage')

	-- Reuse existing buffer from :vertical BetterGit and :horizontal BetterGit.
	api.nvim_set_current_buf(origin_buf)
	local wins_before = #api.nvim_list_wins()
	assert(wait_status(repo, { vertical = true }))
	assert(api.nvim_get_current_buf() == sbuf, 'must reuse Status buffer')
	assert(#api.nvim_list_wins() == wins_before + 1)
	api.nvim_win_close(0, true)

	assert(wait_status(repo, { horizontal = true }))
	assert(api.nvim_get_current_buf() == sbuf)
	assert(#api.nvim_list_wins() == wins_before + 1)
	api.nvim_win_close(0, true)

	-- :BetterGit status {dir} command works.
	local done_cmd = false
	vim.cmd('BetterGit status ' .. vim.fn.fnameescape(repo .. '/a/b'))
	assert(
		vim.wait(5000, function()
			if api.nvim_get_current_buf() == sbuf then
				done_cmd = true
				return true
			end
			return false
		end) and done_cmd
	)

	-- 3. Linked worktree discovery.
	local linked = temp .. '/linked'
	git(repo, 'worktree', 'add', '-b', 'wt', linked)
	assert(wait_status(linked, { dir = linked }))
	assert(api.nvim_buf_get_name(0) == 'bettergit://' .. realpath(linked) .. '/Status')
	assert(buf_text():find('wt', 1, true))

	-- 4. Bare repository handling.
	local bare = temp .. '/bare.git'
	vim.fn.mkdir(bare, 'p')
	git(bare, 'init', '--bare', '-b', 'main')
	assert(wait_status(bare, { dir = bare }))
	assert(buf_text():find('Bare repository', 1, true))
	assert(buf_text():find('no working tree', 1, true))
end, debug.traceback)

vim.fn.delete(temp, 'rf')
if not ok then
	io.stderr:write(err .. '\n')
	vim.cmd 'cquit'
end
print 'PASS: better_git Status discovery, reuse, splits, git init, and bare repo'
vim.cmd 'qa!'
