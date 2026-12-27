-- Tests for Better Git transient menu engine, argument store, declarative
-- registry, layout engine, interactive `?` dispatch, and `!` Run menu.
-- Run with:
--   nvim --headless -u NONE -i NONE -l tests/better_git_menu.lua
vim.opt.rtp:prepend(vim.fn.getcwd())

local menu_store = require 'better_git.menu_store'
local registry = require 'better_git.registry'

local temp = vim.fn.tempname()
vim.fn.mkdir(temp, 'p')
local state_dir = temp .. '/state/better_git'
menu_store.set_state_dir(state_dir)

local function test_menu_store()
	local repo_a = temp .. '/repo_a'
	local repo_b = temp .. '/repo_b'
	vim.fn.mkdir(repo_a, 'p')
	vim.fn.mkdir(repo_b, 'p')

	local defs = {
		{ id = 'force', key = '-f', kind = 'switch', label = 'Force', flag = '--force', default = false },
		{ id = 'verify', key = '-n', kind = 'switch', label = 'No verify', flag = '--no-verify', default = true },
		{ id = 'author', key = '=a', kind = 'option', label = 'Author', flag = '--author', default = nil },
		{ id = 'sign', key = '=S', kind = 'option', label = 'GPG sign', flag = '-S', default = 'key1', separate = true },
	}

	-- Built-in defaults apply when neither session nor disk overrides exist.
	local r0 = menu_store.resolve(repo_a, 'demo', defs)
	assert(r0.force == false)
	assert(r0.verify == true)
	assert(r0.author == nil)
	assert(r0.sign == 'key1')

	-- Toggle switch and set option stay isolated per repo and menu.
	assert(menu_store.toggle(repo_a, 'demo', 'force', defs) == true)
	assert(menu_store.set(repo_a, 'demo', 'author', 'Ada <ada@example.com>', defs) == 'Ada <ada@example.com>')
	assert(menu_store.get(repo_a, 'demo', 'force', defs) == true)
	assert(menu_store.get(repo_b, 'demo', 'force', defs) == false, 'session state must isolate repos')
	assert(menu_store.get(repo_a, 'other', 'force', defs) == false, 'session state must isolate menus')

	-- CLI arg expansion reflects resolved switches and options.
	local cli = menu_store.to_cli_args(repo_a, 'demo', defs)
	assert(
		vim.deep_equal(cli, { '--force', '--no-verify', '--author=Ada <ada@example.com>', '-S', 'key1' }),
		vim.inspect(cli)
	)

	-- Save defaults persists atomically and survives clearing session memory.
	menu_store.set(repo_a, 'demo', 'verify', false, defs)
	menu_store.save_defaults(repo_a, 'demo', defs)
	menu_store.save_defaults(repo_b, 'demo', {
		{ id = 'force', key = '-f', kind = 'switch', label = 'Force', flag = '--force', default = false },
	})
	assert(vim.fn.filereadable(menu_store.defaults_path()) == 1)

	menu_store.clear_session()
	local reloaded = menu_store.resolve(repo_a, 'demo', defs)
	assert(reloaded.force == true, 'saved switch default must survive reload')
	assert(reloaded.verify == false, 'saved false override must beat built-in true')
	assert(reloaded.author == 'Ada <ada@example.com>', 'saved option default must survive reload')
	assert(reloaded.sign == 'key1')

	-- Clearing an option in session overrides a non-empty disk default.
	assert(menu_store.set(repo_a, 'demo', 'author', '', defs) == nil)
	assert(menu_store.get(repo_a, 'demo', 'author', defs) == nil)
	assert(menu_store.resolve(repo_a, 'demo', defs).author == nil)

	-- Reloading without saving restores the saved default again.
	menu_store.clear_session()
	assert(menu_store.get(repo_a, 'demo', 'author', defs) == 'Ada <ada@example.com>')

	-- Reset clears session AND removes only the targeted (repo, menu) from disk.
	local reset_vals = menu_store.reset(repo_a, 'demo', defs)
	assert(reset_vals.force == false)
	assert(reset_vals.verify == true)
	assert(reset_vals.author == nil)
	assert(reset_vals.sign == 'key1')

	menu_store.clear_session()
	local after_reset = menu_store.resolve(repo_a, 'demo', defs)
	assert(after_reset.force == false and after_reset.verify == true and after_reset.author == nil)

	-- Unrelated repo entry remains intact in menu_defaults.json.
	local raw = vim.json.decode(table.concat(vim.fn.readfile(menu_store.defaults_path()), '\n'))
	local norm_a = require('lib.path').normalize(repo_a)
	local norm_b = require('lib.path').normalize(repo_b)
	assert(raw[norm_a] == nil, 'empty repo table should be pruned after reset')
	assert(raw[norm_b] and raw[norm_b].demo and raw[norm_b].demo.force == false)

	-- Invalid JSON on disk is handled safely without crashing.
	vim.fn.writefile({ '{not valid json' }, menu_store.defaults_path())
	menu_store.clear_session()
	assert(menu_store.get(repo_a, 'demo', 'force', defs) == false)

	menu_store.clear_session()
end

local function test_registry()
	registry.clear_menus_for_test()

	-- Invalid specs are rejected.
	assert(not pcall(registry.define_menu, { id = '', prefix = 'c', title = 'Commit', desc = 'Commit' }))
	assert(not pcall(registry.define_menu, { id = 'bad', prefix = 'j', title = 'Bad', desc = 'Protected key' }))
	assert(not pcall(registry.define_menu, { id = 'bad', prefix = 'c', title = 'Bad', desc = '' }))
	assert(
		not pcall(registry.define_menu, {
			id = 'bad-arg',
			prefix = 'c',
			title = 'Bad',
			desc = 'Bad arg',
			arguments = { { key = 'f', kind = 'switch', label = 'Missing dash' } },
		})
	)
	assert(
		not pcall(registry.define_menu, {
			id = 'bad-opt',
			prefix = 'c',
			title = 'Bad',
			desc = 'Bad opt',
			arguments = { { key = '-a', kind = 'option', label = 'Missing equals' } },
		})
	)

	-- Register ordered menus and reject duplicate prefix across distinct IDs.
	registry.define_menu {
		id = 'push',
		prefix = 'P',
		title = 'Push',
		desc = 'Push commits',
		order = 20,
		arguments = {
			{ id = 'force', key = '-f', kind = 'switch', label = 'Force with lease', flag = '--force-with-lease' },
		},
		groups = {
			{
				title = 'Push to',
				items = {
					{
						key = 'p',
						label = function()
							return 'push to origin/main'
						end,
						run = function() end,
					},
				},
			},
		},
	}
	registry.define_menu {
		id = 'commit',
		prefix = 'c',
		title = 'Commit',
		desc = 'Commit changes',
		order = 10,
	}
	assert(not pcall(registry.define_menu, {
		id = 'dup',
		prefix = 'c',
		title = 'Dup',
		desc = 'Duplicate prefix',
	}))

	local list = registry.list_menus()
	assert(#list == 2 and list[1].id == 'commit' and list[2].id == 'push')
	assert(registry.get_menu('push').prefix == 'P')
	assert(registry.get_menu_by_prefix('c').id == 'commit')

	-- bind_buffer enforces never_mapped, auto-wires menu prefixes and `?`, and stores metadata.
	local buf = vim.api.nvim_create_buf(false, true)
	vim.b[buf].better_git_repo = temp .. '/repo_a'
	assert(not pcall(registry.bind_buffer, buf, {
		{ lhs = 'j', rhs = function() end, desc = 'Forbidden' },
	}))

	local called = false
	registry.bind_buffer(buf, {
		{
			lhs = 'gr',
			rhs = function()
				called = true
			end,
			desc = 'Refresh view',
			label = function()
				return 'Refresh now'
			end,
			group = 'Actions',
			nowait = true,
			enabled = function()
				return true
			end,
			target = 'buffer',
		},
	}, { view = 'testview', repo = temp .. '/repo_a' })

	local info = registry.get_buffer(buf)
	assert(info and info.view == 'testview' and info.repo == temp .. '/repo_a')
	local seen = {}
	for _, e in ipairs(registry.buffer_entries(buf)) do
		seen[e.lhs] = e
	end
	assert(seen.gr and type(seen.gr.label) == 'function' and seen.gr.target == 'buffer')
	assert(seen.c and seen.c.menu_id == 'commit')
	assert(seen.P and seen.P.menu_id == 'push')
	assert(seen['?'] and seen['?'].desc == 'Open dispatch menu')
	seen.gr.rhs()
	assert(called)

	-- Keymap registry stayed synchronized with declarative bind_buffer.
	local km = {}
	for _, e in ipairs(require('better_git.keymaps').get(buf)) do
		km[e.lhs] = e
	end
	assert(km.gr and km.c and km.P and km['?'])

	-- BufWipeout cleans up registry metadata.
	vim.api.nvim_buf_delete(buf, { force = true })
	assert(registry.get_buffer(buf) == nil)
	registry.clear_menus_for_test()
end

local ok, err = xpcall(function()
	test_menu_store()
	test_registry()
end, debug.traceback)

vim.fn.delete(temp, 'rf')
if not ok then
	io.stderr:write(err .. '\n')
	vim.cmd 'cquit'
end
print 'PASS: better_git menu engine tests'
vim.cmd 'qa!'
