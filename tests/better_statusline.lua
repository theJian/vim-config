-- Check native bar rendering, asynchronous Git updates, LSP progress, and repeated
-- setup without loading configured plugins. Git fixtures stay in a temporary directory.
-- Run after cargo build --release with nvim --headless -u NONE -i NONE -l tests/better_statusline.lua.
vim.opt.rtp:prepend(vim.fn.getcwd())
local api = vim.api
local m = require 'better_statusline'
local function settle()
	vim.wait(100, function()
		return false
	end, 10)
end
local function contains(text, needle)
	assert(text:find(needle, 1, true), needle .. ' missing from ' .. text)
end
local function bar(win)
	return api.nvim_eval_statusline(vim.wo[win].winbar, { winid = win, use_winbar = true, maxwidth = 240 }).str
end
local function status()
	return api.nvim_eval_statusline(vim.o.statusline, { maxwidth = 240 }).str
end
local temp = vim.fn.tempname()
vim.fn.mkdir(temp, 'p')
local function git(...)
	local args = { 'git', '-C', temp }
	vim.list_extend(args, { ... })
	local r = vim.system(args, { text = true }):wait()
	assert(r.code == 0, r.stderr)
	return vim.trim(r.stdout)
end
local ok, err = xpcall(function()
	api.nvim_set_hl(0, 'StatusLine', { fg = '#111111', bg = '#eeeeee' })
	api.nvim_set_hl(0, 'TestModeInsert', { fg = '#0055cc', bold = true })
	m.setup {
		mode_colors = {
			normal = { fg = '#222222' },
			insert = 'TestModeInsert',
			visual = { fg = '#aa5500', bg = '#ffddaa' },
			replace = 'MissingModeGroup',
		},
	}
	local function hl(family)
		return api.nvim_get_hl(0, { name = 'BetterStatuslineMode_' .. family, link = false })
	end
	assert(hl('insert').fg == 0x0055cc and hl('insert').bg == 0xeeeeee and hl('insert').bold)
	assert(hl('visual').bg == 0xffddaa)
	assert(hl('select').fg == hl('visual').fg)
	assert(hl('operator').fg == hl('normal').fg)
	assert(hl('replace').fg == 0x111111)
	local get_mode = api.nvim_get_mode
	for _, case in ipairs {
		{ 'n', 'normal' },
		{ 'ic', 'insert' },
		{ 'V', 'visual' },
		{ '\22', 'visual' },
		{ '\19', 'select' },
		{ 'Rvc', 'replace' },
		{ 'r?', 'command' },
		{ 't', 'terminal' },
		{ 'noV', 'operator' },
	} do
		api.nvim_get_mode = function()
			return { mode = case[1] }
		end
		api.nvim_exec_autocmds('ModeChanged', { pattern = 'n:' .. case[1] })
		settle()
		contains(m.statusline(), '%#BetterStatuslineMode_' .. case[2] .. '#')
	end
	api.nvim_get_mode = get_mode
	api.nvim_set_hl(0, 'TestModeInsert', { fg = '#0066dd' })
	api.nvim_set_hl(0, 'StatusLine', { fg = '#111111', bg = '#dddddd' })
	api.nvim_exec_autocmds('ColorScheme', {})
	assert(hl('insert').fg == 0x0066dd and hl('insert').bg == 0xdddddd)
	m.setup()
	assert(hl('insert').fg == 0x111111)
	-- Exercise an actual mode transition as well as the family variants above.
	vim.cmd.normal 'v'
	settle()
	contains(m.statusline(), '%#BetterStatuslineMode_visual#')
	vim.cmd.normal { args = { vim.keycode '<Esc>' }, bang = true }
	settle()
	contains(m.statusline(), '%#BetterStatuslineMode_normal#')
	print 'PASS: mode colors, family fallbacks, transitions, colorscheme reload, reset'
	git('init', '-b', 'status-test')
	vim.fn.writefile({ 'one', 'two', 'three' }, temp .. '/sample.lua')
	git('add', '.')
	git('-c', 'user.name=Test', '-c', 'user.email=test@example.com', 'commit', '-m', 'initial')
	vim.fn.writefile({ 'ONE', 'two', 'three', 'four' }, temp .. '/sample.lua')
	vim.cmd.edit(temp .. '/sample.lua')
	vim.bo.filetype = 'lua'
	vim.b.gitsigns_head = 'stale-plugin-branch'
	vim.b.gitsigns_status_dict = { head = 'stale-plugin-branch' }
	m.setup()
	assert(vim.wait(3000, function()
		return status():find('status-test', 1, true) ~= nil
	end))
	contains(status(), 'status-test  +1')
	for _, symbol in ipairs { '?', '↑', '↓', '↔' } do
		assert(not status():find(symbol, 1, true), 'zero count displayed: ' .. symbol)
	end
	local function git_update(expected, event)
		if event then
			api.nvim_exec_autocmds(event, {})
		else
			api.nvim_exec_autocmds('User', { pattern = 'BetterGitChanged' })
		end
		assert(
			vim.wait(3000, function()
				return status():find(expected, 1, true) ~= nil
			end),
			expected .. ' missing from ' .. status()
		)
	end
	vim.fn.mkdir(temp .. '/new/nested', 'p')
	vim.fn.writefile({ 'new' }, temp .. '/new/a.txt')
	vim.fn.writefile({ 'new' }, temp .. '/new/nested/b.txt')
	git_update 'status-test  +1 ?2'
	contains(m.statusline(), '%#BetterStatuslineGitTracked#+1%*')
	contains(m.statusline(), '%#BetterStatuslineGitUntracked#?2%*')
	local base = api.nvim_get_hl(0, { name = 'StatusLine', link = false })
	for _, name in ipairs { 'Tracked', 'Untracked', 'Upstream', 'Conflict' } do
		local color = api.nvim_get_hl(0, { name = 'BetterStatuslineGit' .. name, link = false })
		assert(color.bg == base.bg, 'Git color must preserve the statusline background')
	end
	git('config', 'user.name', 'Test')
	git('config', 'user.email', 'test@example.com')
	git('add', '.')
	git('commit', '-m', 'save all changes')
	git_update('status-test ', 'FocusGained')
	assert(
		vim.wait(3000, function()
			return not status():find('+', 1, true) and not status():find('?', 1, true)
		end),
		'clean repository retained file counts'
	)
	-- A save invalidates the cache even inside the ordinary Git throttle.
	api.nvim_buf_set_lines(0, 0, 1, false, { 'saved in Neovim' })
	vim.cmd.write()
	assert(
		vim.wait(3000, function()
			return status():find('status-test  +1', 1, true) ~= nil
		end),
		'write did not refresh Git counts'
	)
	git('commit', '-am', 'Neovim save')
	git('branch', 'upstream')
	git('branch', '--set-upstream-to=upstream')
	vim.fn.writefile({ 'local', 'two', 'three' }, temp .. '/sample.lua')
	git('commit', '-am', 'local change')
	git_update 'status-test  ↑1'
	git('checkout', 'upstream')
	vim.fn.writefile({ 'upstream', 'two', 'three' }, temp .. '/sample.lua')
	git('commit', '-am', 'upstream change')
	git('checkout', 'status-test')
	git_update('status-test  ↑1 ↓1', 'FocusGained')
	local merge = vim.system({ 'git', '-C', temp, 'merge', 'upstream' }, { text = true }):wait()
	assert(merge.code == 1, merge.stderr)
	git_update 'status-test  ↑1 ↓1 ↔1'
	assert(not status():find('+1', 1, true), 'conflict also counted as a tracked change')
	contains(m.statusline(), '%#BetterStatuslineGitConflict#↔1%*')
	git('merge', '--abort')
	git('reset', '--hard', 'upstream')
	git('checkout', '-b', 'status%#Error#')
	git_update 'status%#Error#'
	contains(m.statusline(), 'status%%#Error#')
	git('checkout', 'status-test')
	git_update 'status-test '
	assert(
		vim.wait(3000, function()
			return not status():find('↑', 1, true)
				and not status():find('↓', 1, true)
				and not status():find('↔', 1, true)
		end),
		'clean synchronized repository retained counts'
	)
	vim.cmd.edit { bang = true }
	contains(status(), 'NORMAL')
	api.nvim_win_set_cursor(0, { 2, 1 })
	contains(status(), '󿂡 2, 󿂣 2')
	local first = api.nvim_get_current_win()
	local buf = api.nvim_get_current_buf()
	vim.bo.modified, vim.bo.readonly = true, true
	local ns = api.nvim_create_namespace 'statusline-test'
	vim.diagnostic.set(ns, buf, {
		{ lnum = 0, col = 0, message = 'error', severity = 1 },
		{ lnum = 1, col = 0, message = 'warning', severity = 2 },
		{ lnum = 1, col = 0, message = 'info', severity = 3 },
		{ lnum = 1, col = 0, message = 'hint', severity = 4 },
	})
	settle()
	contains(bar(first), 'sample.lua* 󿂢')
	for _, symbol in ipairs { '● 1', '▲ 1', '□ 1', '◊ 1', 'lua' } do
		contains(bar(first), symbol)
	end
	vim.cmd.vnew()
	api.nvim_buf_set_name(0, temp .. '/100%#Error#你好.lua')
	settle()
	contains(bar(api.nvim_get_current_win()), '100%#Error#你好.lua')
	contains(bar(first), 'sample.lua* 󿂢')
	vim.cmd.tabnew()
	vim.t.tabname = 'custom%tab'
	m.refresh()
	settle()
	contains(m.tabline(), '1*')
	contains(m.tabline(), 'custom%%tab')
	assert(vim.o.showtabline == 1)
	vim.fn.jobstart({ 'sh', '-c', 'printf terminal' }, { term = true })
	m.refresh()
	settle()
	assert(vim.wo.winbar == '')
	vim.cmd.enew()
	api.nvim_set_hl(0, 'WinBar', { fg = '#ffffff', bg = '#000000' })
	api.nvim_set_hl(0, 'WinBarNC', { fg = '#000000', bg = '#ffffff' })
	api.nvim_exec_autocmds('ColorScheme', {})
	local dim = api.nvim_get_hl(0, { name = 'BetterStatuslineShimmerWinBar1', link = false })
	assert(dim.fg == 0x737373 and dim.bg == 0)
	local bright = api.nvim_get_hl(0, { name = 'BetterStatuslineShimmerWinBarNC3', link = false })
	assert(bright.fg == 0 and bright.bg == 0xffffff)
	local lookup = vim.lsp.get_client_by_id
	vim.lsp.get_client_by_id = function(id)
		return id == 999 and { id = id } or lookup(id)
	end
	local clients = vim.lsp.get_clients
	vim.lsp.get_clients = function()
		return { { id = 999, name = 'test-lsp' }, { id = 998, name = '静%ls' } }
	end
	local function progress(kind, token)
		api.nvim_exec_autocmds(
			'LspProgress',
			{ data = { client_id = 999, params = { token = token, value = { kind = kind } } } }
		)
		settle()
	end
	progress('begin', 'a')
	progress('begin', 'b')
	progress('end', 'a')
	contains(bar(api.nvim_get_current_win()), '‹test-lsp 静%ls›')
	contains(m.winbar(), 'BetterStatuslineShimmerWinBar')
	local before = m.winbar()
	assert(vim.wait(1500, function()
		return m.winbar() ~= before
	end, 20))
	contains(bar(api.nvim_get_current_win()), '‹test-lsp 静%ls›')
	progress('end', 'b')
	contains(bar(api.nvim_get_current_win()), '‹test-lsp 静%ls›')
	assert(not m.winbar():find('BetterStatuslineShimmer', 1, true))
	vim.lsp.get_clients = clients
	vim.lsp.get_client_by_id = lookup
	-- Cached renderers must not query services, spawn commands, or inspect files.
	local native_git = require 'ffi.git'
	local saved = { vim.system, vim.diagnostic.count, vim.lsp.get_clients, api.nvim_list_tabpages, native_git.status }
	local function forbidden()
		error 'expensive work during rendering'
	end
	vim.system, vim.diagnostic.count, vim.lsp.get_clients, api.nvim_list_tabpages =
		forbidden, forbidden, forbidden, forbidden
	native_git.status = forbidden
	local start = vim.uv.hrtime()
	for _ = 1, 10000 do
		m.statusline()
		m.winbar()
		m.tabline()
	end
	local elapsed = (vim.uv.hrtime() - start) / 1e6
	vim.system, vim.diagnostic.count, vim.lsp.get_clients, api.nvim_list_tabpages, native_git.status = unpack(saved)
	print(('PASS: 10,000 cached render triplets in %.2f ms'):format(elapsed))
	m.setup()
	settle()
	assert(#api.nvim_get_autocmds { group = 'BetterStatusline', event = 'ModeChanged' } == 1)
	vim.cmd('buffer! ' .. buf)
	git('checkout', '--detach')
	vim.b.gitsigns_head = nil
	m.setup()
	local hash = git('rev-parse', '--short=6', 'HEAD')
	assert(vim.wait(3000, function()
		return status():find(hash, 1, true) ~= nil
	end))
	-- Verify better_statusline_skip_winbar on buffer and window leaves custom winbars untouched.
	local skip_buf = api.nvim_create_buf(false, true)
	local skip_win = api.nvim_get_current_win()
	api.nvim_win_set_buf(skip_win, skip_buf)
	vim.b[skip_buf].better_statusline_skip_winbar = true
	vim.wo[skip_win].winbar = 'CustomBufBar'
	m.refresh()
	settle()
	assert(vim.wo[skip_win].winbar == 'CustomBufBar', 'buffer skip_winbar was overwritten: ' .. vim.wo[skip_win].winbar)
	vim.b[skip_buf].better_statusline_skip_winbar = nil
	vim.w[skip_win].better_statusline_skip_winbar = true
	vim.wo[skip_win].winbar = 'CustomWinBar'
	m.refresh()
	settle()
	assert(vim.wo[skip_win].winbar == 'CustomWinBar', 'window skip_winbar was overwritten: ' .. vim.wo[skip_win].winbar)
	vim.w[skip_win].better_statusline_skip_winbar = nil
	-- Verify better-git:// views resolve Git status from view.repo.root even when cwd is outside any repo.
	git('checkout', 'status-test')
	local outside = vim.fn.tempname()
	vim.fn.mkdir(outside, 'p')
	local prev_cwd = vim.fn.getcwd()
	vim.cmd.cd(vim.fn.fnameescape(outside))
	local v = require('better_git.view').open({ root = temp, common = temp .. '/.git' }, 'Status')
	m.setup()
	assert(vim.wait(3000, function()
		return status():find('status-test', 1, true) ~= nil
	end), 'better-git:// buffer did not resolve repo branch: ' .. status())
	v.back()
	vim.cmd.cd(vim.fn.fnameescape(prev_cwd))
	vim.fn.delete(outside, 'rf')
	api.nvim_buf_delete(skip_buf, { force = true })
end, debug.traceback)
vim.fn.delete(temp, 'rf')
if not ok then
	api.nvim_err_writeln(err)
	vim.cmd.cquit()
end
print 'PASS: better_statusline information, splits, escaping, LSP, Git, lifecycle'
vim.cmd 'qa!'
