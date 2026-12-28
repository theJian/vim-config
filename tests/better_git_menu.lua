-- Tests for Better Git argument store (`vim.g.better_git_defaults`),
-- declarative registry + `which_key`-backed `?` dispatch, and direct `!` git command.
-- Run with:
--   nvim --headless -u NONE -i NONE -l tests/better_git_menu.lua
vim.opt.rtp:prepend(vim.fn.getcwd())

local menu_store = require 'better_git.menu_store'
local registry = require 'better_git.registry'

local temp = vim.fn.tempname()
vim.fn.mkdir(temp, 'p')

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

	-- Dispatch `?` runs buffer action directly and navigates submenu + `<BS>`.
	vim.api.nvim_feedkeys(vim.keycode 'gr', 't', false)
	registry.open_dispatch(buf, { repo = repo })
	assert(ran[2] == 'gr')

	vim.api.nvim_feedkeys(vim.keycode 'c<BS>gr', 't', false)
	registry.open_dispatch(buf, { repo = repo })
	assert(ran[3] == 'gr')

	-- Dispatch refuses to run against wrong buffer when source_buf is not visible.
	local other = vim.api.nvim_create_buf(false, true)
	vim.api.nvim_set_current_buf(other)
	notifications = {}
	vim.api.nvim_feedkeys(vim.keycode 'gr', 't', false)
	registry.open_dispatch(buf, { repo = repo })
	assert(#notifications > 0 and notifications[#notifications].msg:find('no longer visible', 1, true))
	vim.api.nvim_buf_delete(other, { force = true })

	vim.api.nvim_buf_delete(buf, { force = true })
	assert(registry.get_buffer(buf) == nil)
	vim.notify = orig_notify
	menu_store.clear_session()
	registry.clear_menus_for_test()
end

local ok, err = xpcall(function()
	test_menu_store()
	test_registry_and_which_key_menus()
end, debug.traceback)

vim.fn.delete(temp, 'rf')
if not ok then
	io.stderr:write(err .. '\n')
	vim.cmd 'cquit'
end
print 'PASS: better_git menu engine tests'
vim.cmd 'qa!'
