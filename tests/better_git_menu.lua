-- Tests for Better Git argument store (`vim.g.better_git_defaults`),
-- declarative registry (`which_key` menus + `?` centered help float), and direct `!` git command.
-- Run with:
--   nvim --headless -u NONE -i NONE -l tests/better_git_menu.lua
vim.opt.rtp:prepend(vim.fn.getcwd())

local menu_store = require 'better_git.menu_store'
local process = require 'better_git.process'
local registry = require 'better_git.registry'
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

local function test_menu_store()
	local repo_a = temp .. '/repo_a'
	local repo_b = temp .. '/repo_b'
	vim.fn.mkdir(repo_a, 'p')
	vim.fn.mkdir(repo_b, 'p')
	local norm_a = require('lib.path').normalize(repo_a)

	local defs = {
		{ id = 'force', key = '-f', kind = 'switch', label = 'Force', flag = '--force', default = false },
		{ id = 'verify', key = '-n', kind = 'switch', label = 'No verify', flag = '--no-verify', default = true },
		{ id = 'author', key = '=a', kind = 'option', label = 'Author', flag = '--author', default = nil },
		{ id = 'sign', key = '=S', kind = 'option', label = 'GPG sign', flag = '-S', default = 'key1', separate = true },
	}

	vim.g.better_git_defaults = nil
	menu_store.clear_session()

	-- Built-in defaults apply when neither session nor vim.g.better_git_defaults exist.
	local r0 = menu_store.resolve(repo_a, 'demo', defs)
	assert(r0.force == false and r0.verify == true and r0.author == nil and r0.sign == 'key1')

	-- Flat `vim.g.better_git_defaults` applies across repos.
	vim.g.better_git_defaults = {
		demo = { force = true, author = 'Flat Author' },
	}
	local rf = menu_store.resolve(repo_a, 'demo', defs)
	assert(rf.force == true and rf.author == 'Flat Author' and rf.sign == 'key1')
	assert(menu_store.get(repo_a, 'demo', 'force') == true, 'argless get falls back to defaults')

	-- Repo-keyed defaults override flat defaults for matching repo only.
	vim.g.better_git_defaults = {
		demo = { force = true },
		[norm_a] = { demo = { force = false, verify = false, author = 'Repo A' } },
	}
	local ra = menu_store.resolve(repo_a, 'demo', defs)
	local rb = menu_store.resolve(repo_b, 'demo', defs)
	assert(ra.force == false and ra.verify == false and ra.author == 'Repo A')
	assert(rb.force == true and rb.verify == true and rb.author == nil)

	-- Session overrides isolate repos/menus and clearing an option beats non-nil defaults.
	assert(menu_store.toggle(repo_a, 'demo', 'force', defs) == true)
	assert(menu_store.set(repo_a, 'demo', 'sign', '', defs) == nil)
	assert(menu_store.get(repo_a, 'demo', 'sign', defs) == nil)
	assert(menu_store.get(repo_a, 'demo', 'sign') == nil)
	assert(menu_store.get(repo_b, 'demo', 'sign', defs) == 'key1')

	-- CLI arg expansion reflects resolved values.
	local cli = menu_store.to_cli_args(repo_a, 'demo', defs)
	assert(vim.deep_equal(cli, { '--force', '--author=Repo A' }), vim.inspect(cli))

	-- No JSON state file or save/reset methods exist.
	assert(menu_store.save_defaults == nil and menu_store.reset == nil and menu_store.defaults_path == nil)

	vim.g.better_git_defaults = nil
	menu_store.clear_session()
end

local function test_registry_and_which_key_menus()
	registry.clear_menus_for_test()
	menu_store.clear_session()

	-- Validation checks.
	assert(not pcall(registry.define_menu, { id = '', prefix = 'c', title = 'Commit', desc = 'Commit' }))
	assert(not pcall(registry.define_menu, { id = 'bad', prefix = 'j', title = 'Bad', desc = 'Protected' }))
	assert(not pcall(registry.define_menu, { id = 'bad-q', prefix = '?', title = 'Bad', desc = 'Dispatch' }))
	assert(not pcall(registry.define_menu, { id = 'bad-r', prefix = '!', title = 'Bad', desc = 'Run' }))
	assert(
		not pcall(registry.define_menu, {
			id = 'dup-keys',
			prefix = 'd',
			title = 'Dup',
			desc = 'Dup keys',
			groups = {
				{ title = 'G1', items = { { key = 'x', label = 'One', run = function() end } } },
				{ title = 'G2', items = { { key = 'x', label = 'Two', run = function() end } } },
			},
		})
	)
	assert(
		not pcall(registry.define_menu, {
			id = 'reserved',
			prefix = 'r',
			title = 'Res',
			desc = 'Reserved key',
			groups = { { title = 'G1', items = { { key = '<Esc>', label = 'Bad', run = function() end } } } },
		})
	)

	local repo = temp .. '/reg_repo'
	vim.fn.mkdir(repo, 'p')
	local notifications = {}
	local orig_notify = vim.notify
	vim.notify = function(msg, level)
		notifications[#notifications + 1] = { msg = msg, level = level }
	end

	local ran = {}
	registry.define_menu {
		id = 'commit',
		prefix = 'c',
		title = 'Commit',
		desc = 'Commit changes',
		order = 10,
		arguments = {
			{ id = 'signoff', key = '-s', kind = 'switch', label = 'Signed-off-by', flag = '--signoff' },
			{ id = 'author', key = '=a', kind = 'option', label = 'Author', flag = '--author' },
		},
		groups = {
			{
				title = 'Create',
				items = {
					{
						key = 'c',
						label = function(ctx)
							return 'commit on ' .. (ctx.repo_data and ctx.repo_data.head and ctx.repo_data.head.name or 'HEAD')
						end,
						run = function(ctx)
							ran[#ran + 1] = { kind = 'commit', args = vim.deepcopy(ctx.cli_args) }
						end,
					},
					{
						key = 'd',
						label = 'Disabled action',
						enabled = function()
							return false, 'no staged changes'
						end,
						run = function()
							ran[#ran + 1] = 'should_not_run'
						end,
					},
				},
			},
		},
	}

	-- bind_buffer validates atomically and auto-wires menus, `!`, and `?`.
	local buf = vim.api.nvim_create_buf(false, true)
	vim.b[buf].better_git_repo = repo
	vim.api.nvim_set_current_buf(buf)
	assert(not pcall(registry.bind_buffer, buf, {
		{ lhs = 'gr', rhs = function() end, desc = 'Valid' },
		{ lhs = 'j', rhs = function() end, desc = 'Forbidden' },
	}))
	assert(#vim.api.nvim_buf_get_keymap(buf, 'n') == 0, 'failed bind_buffer must stay atomic')
	assert(not pcall(registry.bind_buffer, buf, {
		{ lhs = 'gr', rhs = function() end, desc = 'First' },
		{ lhs = 'gr', rhs = function() end, desc = 'Duplicate' },
	}))
	assert(not pcall(registry.bind_buffer, buf, { { lhs = 'gr', desc = 'Missing rhs' } }))

	registry.bind_buffer(buf, {
		{
			lhs = 'gr',
			rhs = function()
				ran[#ran + 1] = 'gr'
			end,
			desc = 'Refresh',
			group = 'Actions',
			nowait = true,
		},
	}, { view = 'testview', repo = repo })

	local seen = {}
	for _, e in ipairs(registry.buffer_entries(buf)) do
		seen[e.lhs] = e
	end
	assert(seen.gr and seen.c and seen['!'] and seen['?'])

	-- Toggle switch and run action through which_key.open.
	vim.api.nvim_feedkeys(vim.keycode '-sc', 't', false)
	registry.open_menu('commit', {
		source_buf = buf,
		repo = repo,
		repo_data = { head = { kind = 'branch', name = 'main' } },
	})
	assert(ran[1] and ran[1].kind == 'commit' and vim.deep_equal(ran[1].args, { '--signoff' }))

	-- Disabled action notifies concisely without running.
	notifications = {}
	vim.api.nvim_feedkeys(vim.keycode 'd', 't', false)
	registry.open_menu('commit', { source_buf = buf, repo = repo })
	assert(#ran == 1 and #notifications > 0 and notifications[#notifications].msg:find('no staged changes', 1, true))

	-- Submenu navigation with `<BS>` inside a which_key menu.
	registry.define_menu {
		id = 'parent_demo',
		prefix = 'p',
		title = 'Parent',
		desc = 'Parent demo menu',
		order = 20,
		groups = {
			{
				title = 'Sub',
				items = {
					{ key = 'c', label = 'Open commit menu', submenu = 'commit' },
					{
						key = 'g',
						label = 'Refresh from parent',
						run = function()
							ran[#ran + 1] = 'parent_g'
						end,
					},
				},
			},
		},
	}
	vim.api.nvim_feedkeys(vim.keycode 'c<BS>g', 't', false)
	registry.open_menu('parent_demo', { source_buf = buf, repo = repo })
	assert(ran[2] == 'parent_g')

	-- `?` opens Better Git's own centered help float (not which_key) listing buffer keys and menus.
	local help = require 'better_git.help'
	local hwin, hbuf = help.open(buf)
	assert(hwin and vim.api.nvim_win_is_valid(hwin))
	assert(vim.api.nvim_win_get_config(hwin).relative == 'editor')
	assert(vim.bo[hbuf].filetype == 'bettergithelp')
	local htext = table.concat(vim.api.nvim_buf_get_lines(hbuf, 0, -1, false), '\n')
	assert(htext:find('gr', 1, true) and htext:find('Refresh', 1, true))
	assert(htext:find('!', 1, true) and htext:find('?', 1, true))
	assert(htext:find('Menus', 1, true) and htext:find('Commit changes', 1, true))
	vim.api.nvim_win_close(hwin, true)
	assert(vim.api.nvim_get_current_buf() == buf)

	vim.api.nvim_buf_delete(buf, { force = true })
	assert(registry.get_buffer(buf) == nil)
	vim.notify = orig_notify
	menu_store.clear_session()
	registry.clear_menus_for_test()
end

local function test_run_git()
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

	local notifications = {}
	local orig_notify = vim.notify
	local orig_input = vim.ui.input
	vim.notify = function(msg, level)
		notifications[#notifications + 1] = { msg = msg, level = level }
	end

	-- Empty repo fails cleanly.
	local no_repo_err
	run.run_git('', 'status', {
		on_error = function(e)
			no_repo_err = e
		end,
	})
	assert(no_repo_err == 'no_repo')

	local repo, git = make_temp_repo('run_repo', 'main')
	local canon = require('lib.path').normalize(repo)
	vim.fn.writefile({ 'hello' }, repo .. '/file.txt')
	git('add', '.')
	git('commit', '-m', 'first commit')

	local changed = {}
	local aug = vim.api.nvim_create_augroup('TestRunGitChanged', { clear = true })
	vim.api.nvim_create_autocmd('User', {
		group = aug,
		pattern = 'BetterGitChanged',
		callback = function(ev)
			changed[#changed + 1] = ev.data and ev.data.repo
		end,
	})

	local tabs_before = #vim.api.nvim_list_tabpages()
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
			if out_buf == -1 or not vim.api.nvim_buf_is_valid(out_buf) then
				return false
			end
			return table.concat(vim.api.nvim_buf_get_lines(out_buf, 0, -1, false), '\n'):find('first commit', 1, true) ~= nil
		end),
		'expected Output buffer with git log output'
	)
	assert(vim.bo[out_buf].filetype == 'bettergitoutput')
	assert(not vim.bo[out_buf].modifiable and not vim.bo[out_buf].buflisted)
	assert(#changed >= 1)
	assert(#process.entries(canon) >= 1 and process.entries(canon)[1].label:find('log -n 1', 1, true))
	assert(#vim.api.nvim_list_tabpages() == tabs_before)

	-- Buffer wipeout cleans up state and re-opening recreates cleanly.
	vim.api.nvim_buf_delete(out_buf, { force = true })
	local out_buf2 = run.show_output(canon, 'git status', { 'recreated' }, { ok = true, code = 0 })
	assert(vim.api.nvim_buf_is_valid(out_buf2) and out_buf2 ~= out_buf)
	assert(table.concat(vim.api.nvim_buf_get_lines(out_buf2, 0, -1, false), '\n'):find('recreated', 1, true))
	vim.api.nvim_buf_delete(out_buf2, { force = true })

	-- Unclosed quote notifies warning cleanly.
	notifications = {}
	local q_err
	run.run_git(repo, "log 'unclosed", {
		on_error = function(e)
			q_err = e
		end,
	})
	assert(q_err and q_err:find('single quote', 1, true))
	assert(#notifications > 0 and notifications[#notifications].msg:find('single quote', 1, true))

	vim.api.nvim_del_augroup_by_id(aug)
	vim.notify = orig_notify
	vim.ui.input = orig_input
end

local function test_e2e_views_help()
	registry.clear_menus_for_test()
	assert(vim.fn.filereadable 'lua/better_git/help.lua' == 1, 'help.lua must exist')
	local hl_groups = require('better_git.highlights').groups
	assert(hl_groups.BetterGitHelpKey ~= nil and hl_groups.BetterGitHelpGroup ~= nil)

	local repo, git = make_temp_repo('e2e_repo', 'main')
	local canon = require('lib.path').normalize(repo)
	vim.fn.writefile({ 'line 1' }, repo .. '/one.txt')
	git('add', 'one.txt')
	git('commit', '-m', 'initial')
	vim.fn.writefile({ 'line 1', 'line 2' }, repo .. '/one.txt')
	vim.fn.writefile({ 'brand new' }, repo .. '/two.txt')

	local status = require 'better_git.status'
	local done = false
	status.open {
		dir = repo,
		on_done = function(ok_flag)
			assert(ok_flag, 'status.open failed')
			done = true
		end,
	}
	assert(
		vim.wait(5000, function()
			return done
		end),
		'status.open timed out'
	)

	local sbuf = vim.api.nvim_get_current_buf()
	local swin = vim.api.nvim_get_current_win()
	assert(vim.bo[sbuf].filetype == 'bettergitstatus')

	local function move_to_line_matching(buf, pattern)
		local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
		for i = 1, #lines do
			if lines[i]:find(pattern, 1, true) then
				vim.api.nvim_win_set_cursor(swin, { i, 0 })
				return
			end
		end
		error('line not found in status buffer: ' .. pattern)
	end

	local function wait_status_state(pred, state_pred, msg)
		assert(
			vim.wait(5000, function()
				local staged = git('diff', '--cached', '--name-only')
				local st = status.state(canon)
				return pred(staged) and st ~= nil and st.data ~= nil and state_pred(st.data)
			end),
			msg
		)
	end

	-- Every buffer-local key of Status (including `!` and `?`) appears in centered help float.
	local help = require 'better_git.help'
	local s_seen = {}
	for _, entry in ipairs(registry.buffer_entries(sbuf)) do
		s_seen[entry.lhs] = entry
	end
	local shwin, shbuf = help.open(sbuf)
	assert(vim.api.nvim_win_get_config(shwin).relative == 'editor')
	assert(vim.bo[shbuf].filetype == 'bettergithelp')
	local shtext = table.concat(vim.api.nvim_buf_get_lines(shbuf, 0, -1, false), '\n')
	for _, entry in ipairs(require('better_git.keymaps').get(sbuf)) do
		assert(s_seen[entry.lhs], 'Status registry missing ' .. entry.lhs)
		assert(shtext:find(entry.lhs, 1, true), 'Status help missing key ' .. entry.lhs)
	end
	assert(s_seen['!'] and s_seen['?'])
	vim.api.nvim_win_close(shwin, true)

	-- Registry-bound `s`, `u`, `S`, `U` mutate the index directly in Status.
	move_to_line_matching(sbuf, 'one.txt')
	vim.api.nvim_feedkeys(vim.keycode 's', 'xt', false)
	wait_status_state(function(staged)
		return staged:find('one.txt', 1, true) ~= nil
	end, function(data)
		return #(data.staged or {}) == 1
	end, 'status s should stage one.txt')

	move_to_line_matching(sbuf, 'one.txt')
	vim.api.nvim_feedkeys(vim.keycode 'u', 'xt', false)
	wait_status_state(function(staged)
		return staged == ''
	end, function(data)
		return #(data.staged or {}) == 0
	end, 'status u should unstage one.txt')

	vim.api.nvim_feedkeys(vim.keycode 'S', 'xt', false)
	wait_status_state(function(staged)
		return staged:find('one.txt', 1, true) ~= nil and staged:find('two.txt', 1, true) ~= nil
	end, function(data)
		return #(data.staged or {}) == 2
	end, 'status S should stage all')

	vim.api.nvim_feedkeys(vim.keycode 'U', 'xt', false)
	wait_status_state(function(staged)
		return staged == ''
	end, function(data)
		return #(data.staged or {}) == 0
	end, 'status U should unstage all')

	-- Process log (`$`) and Output buffer list `?` and `!` in their centered help float.
	local pbuf = process.open(canon)
	local p_seen = {}
	for _, entry in ipairs(registry.buffer_entries(pbuf)) do
		p_seen[entry.lhs] = entry
	end
	local phwin, phbuf = help.open(pbuf)
	local phtext = table.concat(vim.api.nvim_buf_get_lines(phbuf, 0, -1, false), '\n')
	for _, entry in ipairs(require('better_git.keymaps').get(pbuf)) do
		assert(p_seen[entry.lhs], 'Process registry missing ' .. entry.lhs)
		assert(phtext:find(entry.lhs, 1, true), 'Process help missing key ' .. entry.lhs)
	end
	assert(p_seen['!'] and p_seen['?'])
	vim.api.nvim_win_close(phwin, true)

	local obuf = run.show_output(canon, 'git status', { 'clean' }, { ok = true, code = 0 })
	local o_seen = {}
	for _, entry in ipairs(registry.buffer_entries(obuf)) do
		o_seen[entry.lhs] = entry
	end
	local ohwin, ohbuf = help.open(obuf)
	local ohtext = table.concat(vim.api.nvim_buf_get_lines(ohbuf, 0, -1, false), '\n')
	for _, entry in ipairs(require('better_git.keymaps').get(obuf)) do
		assert(o_seen[entry.lhs], 'Output registry missing ' .. entry.lhs)
		assert(ohtext:find(entry.lhs, 1, true), 'Output help missing key ' .. entry.lhs)
	end
	assert(o_seen['!'] and o_seen['?'])
	vim.api.nvim_win_close(ohwin, true)
end

local ok, err = xpcall(function()
	test_menu_store()
	test_registry_and_which_key_menus()
	test_run_git()
	test_e2e_views_help()
end, debug.traceback)

vim.fn.delete(temp, 'rf')
if not ok then
	io.stderr:write(err .. '\n')
	vim.cmd 'cquit'
end
print 'PASS: better_git menu engine tests'
vim.cmd 'qa!'
