-- Tests for Better Git transient menu engine, argument store, declarative
-- registry, layout engine, interactive `?` dispatch, and `!` Run menu.
-- Run with:
--   nvim --headless -u NONE -i NONE -l tests/better_git_menu.lua
vim.opt.rtp:prepend(vim.fn.getcwd())

local menu_store = require 'better_git.menu_store'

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

local ok, err = xpcall(function()
	test_menu_store()
end, debug.traceback)

vim.fn.delete(temp, 'rf')
if not ok then
	io.stderr:write(err .. '\n')
	vim.cmd 'cquit'
end
print 'PASS: better_git menu engine tests'
vim.cmd 'qa!'
