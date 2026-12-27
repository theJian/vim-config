-- Tests for Better Git transient menu engine, argument store, declarative
-- registry, layout engine, interactive `?` dispatch, and `!` Run menu.
-- Run with:
--   nvim --headless -u NONE -i NONE -l tests/better_git_menu.lua
vim.opt.rtp:prepend(vim.fn.getcwd())

local dispatch = require 'better_git.dispatch'
local menu = require 'better_git.menu'
local menu_layout = require 'better_git.menu_layout'
local menu_store = require 'better_git.menu_store'
local process = require 'better_git.process'
local registry = require 'better_git.registry'
local run = require 'better_git.run'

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

	-- Clearing an option with a non-nil built-in default survives save_defaults + reload.
	menu_store.set(repo_a, 'demo', 'force', true, defs)
	menu_store.set(repo_a, 'demo', 'sign', '', defs)
	local saved_entry = menu_store.save_defaults(repo_a, 'demo', defs)
	assert(saved_entry.force == true)
	-- Mutating the returned entry must not mutate disk_cache or persisted state.
	saved_entry.force = false
	assert(menu_store.get(repo_a, 'demo', 'sign', defs) == nil)
	menu_store.clear_session()
	assert(menu_store.get(repo_a, 'demo', 'sign', defs) == nil, 'cleared option default must survive reload')
	assert(menu_store.get(repo_a, 'demo', 'force', defs) == true, 'mutating returned entry must not affect saved default')
	assert(menu_store.get(repo_a, 'demo', 'force') == true, 'argless get must fall back to saved disk defaults')
	assert(menu_store.get(repo_a, 'demo', 'sign') == nil, 'argless get must treat saved empty option as nil')

	-- External session write to menu_defaults.json is preserved on save_defaults and reset.
	local repo_c = temp .. '/repo_c'
	vim.fn.mkdir(repo_c, 'p')
	local norm_c = require('lib.path').normalize(repo_c)
	local on_disk = vim.json.decode(table.concat(vim.fn.readfile(menu_store.defaults_path()), '\n'))
	on_disk[norm_c] = { demo = { force = true } }
	vim.fn.writefile({ vim.json.encode(on_disk) }, menu_store.defaults_path())
	-- Do NOT clear disk_cache here: simulate a second Neovim instance saving repo_a.
	menu_store.set(repo_a, 'demo', 'author', 'Grace', defs)
	menu_store.save_defaults(repo_a, 'demo', defs)
	local after_ext_save = vim.json.decode(table.concat(vim.fn.readfile(menu_store.defaults_path()), '\n'))
	assert(after_ext_save[norm_c] and after_ext_save[norm_c].demo.force == true, 'concurrent save must preserve other repo')
	menu_store.reset(repo_a, 'demo', defs)
	local after_ext_reset = vim.json.decode(table.concat(vim.fn.readfile(menu_store.defaults_path()), '\n'))
	assert(after_ext_reset[norm_c] and after_ext_reset[norm_c].demo.force == true, 'concurrent reset must preserve other repo')

	-- Resetting the final entry writes a JSON object `{}`, not `[]`.
	menu_store.reset(repo_b, 'demo', defs)
	menu_store.reset(repo_c, 'demo', defs)
	local empty_raw = vim.trim(table.concat(vim.fn.readfile(menu_store.defaults_path()), '\n'))
	assert(empty_raw == '{}', 'empty defaults file must encode as JSON object, got: ' .. empty_raw)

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
	assert(not pcall(registry.define_menu, { id = 'bad-q', prefix = '?', title = 'Bad', desc = 'Reserved dispatch' }))
	assert(not pcall(registry.define_menu, { id = 'bad', prefix = 'c', title = 'Bad', desc = '' }))
	assert(
		not pcall(registry.define_menu, {
			id = 'dup-item-key',
			prefix = 'd',
			title = 'Dup items',
			desc = 'Duplicate item key across groups',
			groups = {
				{ title = 'G1', items = { { key = 'x', label = 'One', run = function() end } } },
				{ title = 'G2', items = { { key = 'x', label = 'Two', run = function() end } } },
			},
		})
	)
	assert(
		not pcall(registry.define_menu, {
			id = 'arg-item-collision',
			prefix = 'd',
			title = 'Collision',
			desc = 'Arg and item share key',
			arguments = { { key = '-f', kind = 'switch', label = 'Force' } },
			groups = {
				{ title = 'G1', items = { { key = '-f', label = 'Collides', run = function() end } } },
			},
		})
	)
	for _, reserved_key in ipairs { 'q', '<CR>', '<Esc>', '<BS>', '<Up>', '<Down>', '<Left>', '<Right>' } do
		assert(
			not pcall(registry.define_menu, {
				id = 'reserved-item',
				prefix = 'r',
				title = 'Reserved',
				desc = 'Reserved menu key',
				groups = { { title = 'G1', items = { { key = reserved_key, label = 'Bad', run = function() end } } } },
			}),
			'define_menu must reject reserved control key: ' .. reserved_key
		)
	end
	for _, arg_key in ipairs { '<C-s>', '<C-r>' } do
		assert(
			not pcall(registry.define_menu, {
				id = 'reserved-arg-ctrl',
				prefix = 'r',
				title = 'Reserved ctrl',
				desc = 'Reserved when args present',
				arguments = { { key = '-f', kind = 'switch', label = 'Force' } },
				groups = { { title = 'G1', items = { { key = arg_key, label = 'Bad', run = function() end } } } },
			}),
			'define_menu must reject reserved arg control key: ' .. arg_key
		)
	end
	assert(
		pcall(registry.define_menu, {
			id = 'no-args-ctrl',
			prefix = 'r',
			title = 'No args ctrl',
			desc = 'Allowed without args',
			groups = { { title = 'G1', items = { { key = '<C-s>', label = 'Action', run = function() end } } } },
		}),
		'<C-s> should be allowed when menu defines no arguments'
	)
	registry.clear_menus_for_test()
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

	-- bind_buffer enforces never_mapped atomically, rejects duplicate lhs and missing rhs,
	-- auto-wires menu prefixes and `?`, and stores metadata.
	local buf = vim.api.nvim_create_buf(false, true)
	vim.b[buf].better_git_repo = temp .. '/repo_a'
	assert(not pcall(registry.bind_buffer, buf, {
		{ lhs = 'gr', rhs = function() end, desc = 'Valid before forbidden' },
		{ lhs = 'j', rhs = function() end, desc = 'Forbidden' },
	}))
	assert(#vim.api.nvim_buf_get_keymap(buf, 'n') == 0, 'failed bind_buffer must not leave partial keymaps')
	assert(not pcall(registry.bind_buffer, buf, {
		{ lhs = 'gr', rhs = function() end, desc = 'First' },
		{ lhs = 'gr', rhs = function() end, desc = 'Duplicate' },
	}))
	assert(not pcall(registry.bind_buffer, buf, {
		{ lhs = 'gr', desc = 'Missing rhs' },
	}))

	-- ensure_builtin_menus propagates real load errors instead of swallowing them.
	local bad_rtp = temp .. '/bad_rtp'
	vim.fn.mkdir(bad_rtp .. '/lua/better_git', 'p')
	vim.fn.writefile({ 'error("boom from broken run.lua")' }, bad_rtp .. '/lua/better_git/run.lua')
	local orig_rtp = vim.o.rtp
	local orig_run_loaded = package.loaded['better_git.run']
	package.loaded['better_git.run'] = nil
	vim.opt.rtp:prepend(bad_rtp)
	local run_ok, run_err = pcall(registry.ensure_builtin_menus)
	vim.o.rtp = orig_rtp
	package.loaded['better_git.run'] = orig_run_loaded
	assert(not run_ok and tostring(run_err):find('boom from broken run.lua', 1, true), 'must propagate real load error')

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

local function test_layout()
	local highlights = require 'better_git.highlights'
	highlights.ensure()
	for _, group in ipairs {
		'BetterGitMenuTitle',
		'BetterGitMenuRepo',
		'BetterGitMenuBranch',
		'BetterGitMenuGroup',
		'BetterGitMenuKey',
		'BetterGitMenuSwitchOn',
		'BetterGitMenuSwitchOff',
		'BetterGitMenuOptionValue',
		'BetterGitMenuDisabled',
		'BetterGitMenuReason',
		'BetterGitMenuHint',
		'BetterGitMenuCursor',
	} do
		assert(vim.fn.hlexists(group) == 1, 'missing highlight group: ' .. group)
	end

	local model = {
		title = 'Commit',
		repo = 'vim-config',
		branch = 'main',
		has_args = true,
		arguments = {
			{ key = '-a', kind = 'switch', label = 'Stage all modified', value = true },
			{ key = '-s', kind = 'switch', label = 'Add Signed-off-by', value = false },
			{ key = '=A', kind = 'option', label = 'Author', value = 'Ada' },
		},
		groups = {
			{
				title = 'Create',
				items = {
					{ key = 'c', label = 'Commit changes' },
					{ key = '日本語', label = 'Unicode action ✓' },
				},
			},
			{
				title = 'Edit HEAD',
				items = {
					{ key = 'e', label = 'Extend HEAD' },
					{ key = 'r', label = 'Reword HEAD', disabled = true, reason = 'no commits yet' },
				},
			},
		},
	}

	-- Wide window flows groups into multiple columns with Arguments first.
	local wide = menu_layout.render(model, 120)
	assert(wide.columns_used >= 2, 'wide layout should use multiple columns: ' .. wide.columns_used)
	local wide_text = table.concat(wide.lines, '\n')
	assert(wide.lines[1]:find('Commit', 1, true))
	assert(wide.lines[1]:find('vim-config', 1, true))
	assert(wide.lines[1]:find('(main)', 1, true))
	assert(wide_text:find('Arguments', 1, true))
	assert(wide_text:find('[x] Stage all modified', 1, true))
	assert(wide_text:find('[ ] Add Signed-off-by', 1, true))
	assert(wide_text:find('Ada', 1, true))
	assert(wide_text:find('Reword HEAD (no commits yet)', 1, true))
	assert(#wide.items == 7)
	assert(wide.height == #wide.lines)

	-- Unicode key alignment: display width of `  日本語  ` matches `  c       `.
	local c_item, uni_item
	for _, entry in ipairs(wide.items) do
		if entry.item.key == 'c' then
			c_item = entry
		elseif entry.item.key == '日本語' then
			uni_item = entry
		end
	end
	assert(c_item and uni_item)
	local c_line = wide.lines[c_item.row + 1]
	local uni_line = wide.lines[uni_item.row + 1]
	local c_lbl_col = vim.fn.strdisplaywidth(c_line:sub(1, c_line:find('Commit changes', 1, true) - 1))
	local uni_lbl_col = vim.fn.strdisplaywidth(uni_line:sub(1, uni_line:find('Unicode action', 1, true) - 1))
	assert(c_lbl_col == uni_lbl_col, ('unicode alignment mismatch: %d vs %d'):format(c_lbl_col, uni_lbl_col))

	-- Disabled highlight applied cleanly.
	local saw_disabled, saw_reason = false, false
	for _, hl in ipairs(wide.highlights) do
		if hl[4] == 'BetterGitMenuDisabled' then
			saw_disabled = true
		elseif hl[4] == 'BetterGitMenuReason' then
			saw_reason = true
		end
		local line = wide.lines[hl[1] + 1]
		assert(line and hl[2] >= 0 and hl[3] <= #line and hl[3] > hl[2], 'highlight out of bounds')
	end
	assert(saw_disabled and saw_reason)

	-- Narrow window stacks groups into a single column.
	local narrow = menu_layout.render(model, 36)
	assert(narrow.columns_used == 1, 'narrow layout should stack groups vertically')
	local p_args = table.concat(narrow.lines, '\n'):find('Arguments', 1, true)
	local p_create = table.concat(narrow.lines, '\n'):find('Create', 1, true)
	local p_edit = table.concat(narrow.lines, '\n'):find('Edit HEAD', 1, true)
	assert(p_args < p_create and p_create < p_edit, 'Arguments must appear before action groups')

	-- Tiny window clamps cleanly with valid extmark ranges.
	local tiny = menu_layout.render(model, 12)
	assert(tiny.height == #tiny.lines and vim.fn.strdisplaywidth(tiny.lines[1]) <= 12)
	for _, hl in ipairs(tiny.highlights) do
		local line = tiny.lines[hl[1] + 1]
		assert(line and hl[2] >= 0 and hl[3] <= #line and hl[3] > hl[2])
	end

	-- Truncated title highlights stop before the 3-byte UTF-8 ellipsis.
	local trunc = menu_layout.render({ title = 'Commit', repo = 'abc' }, 7)
	assert(trunc.lines[1] == 'Commit…', 'unexpected truncated title: ' .. trunc.lines[1])
	local row0_hls = {}
	for _, hl in ipairs(trunc.highlights) do
		if hl[1] == 0 then
			row0_hls[#row0_hls + 1] = hl
		end
	end
	assert(#row0_hls == 1, 'truncated repo must not emit highlight into ellipsis: ' .. vim.inspect(row0_hls))
	assert(row0_hls[1][2] == 0 and row0_hls[1][3] == 6 and row0_hls[1][4] == 'BetterGitMenuTitle')

	local bare_ellipsis = menu_layout.render({ title = 'AB' }, 1)
	assert(bare_ellipsis.lines[1] == '…')
	for _, hl in ipairs(bare_ellipsis.highlights) do
		assert(hl[1] ~= 0, 'bare ellipsis must not emit title highlight: ' .. vim.inspect(hl))
	end

	-- Exact 3-column gap keeps the title hint instead of dropping it by off-by-one.
	local hint = '<Esc>/q close'
	local exact_w = vim.fn.strdisplaywidth 'Commit' + 3 + vim.fn.strdisplaywidth(hint)
	local exact = menu_layout.render({ title = 'Commit' }, exact_w)
	assert(exact.lines[1] == 'Commit   ' .. hint, 'exact-fit hint dropped: ' .. vim.inspect(exact.lines[1]))
end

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

local function test_menu_window()
	registry.clear_menus_for_test()
	local repo, git = make_temp_repo('menu_win_repo', 'feature/menus')
	vim.fn.writefile({ 'hello' }, repo .. '/a.txt')
	git('add', '.')
	git('commit', '-m', 'init')

	registry.define_menu {
		id = 'sample',
		prefix = 'c',
		title = 'Sample',
		desc = 'Sample menu',
		groups = {
			{
				title = 'Actions',
				items = {
					{
						key = 'a',
						label = function(ctx)
							local b = ctx.repo_data and ctx.repo_data.head and ctx.repo_data.head.name or 'pending'
							return 'act on ' .. b
						end,
						run = function() end,
					},
				},
			},
		},
	}

	local tabs_before = #vim.api.nvim_list_tabpages()
	local origin_win = vim.api.nvim_get_current_win()

	-- Opening with uncached repo renders immediately (zero sync git calls) and updates async.
	local session = menu.open('sample', { repo = repo, source_win = origin_win })
	assert(#vim.api.nvim_list_tabpages() == tabs_before, 'menu must never open a new tab')
	assert(vim.bo[session.buf].filetype == 'bettergitmenu')
	assert(vim.bo[session.buf].buftype == 'nofile')
	assert(vim.bo[session.buf].bufhidden == 'wipe')
	assert(not vim.bo[session.buf].buflisted)
	assert(not vim.bo[session.buf].modifiable)
	assert(not vim.wo[session.win].wrap)
	assert(vim.wo[session.win].winfixheight)
	assert(vim.api.nvim_get_current_win() == session.win)

	local initial_text = table.concat(vim.api.nvim_buf_get_lines(session.buf, 0, -1, false), '\n')
	assert(initial_text:find('Sample', 1, true))
	assert(initial_text:find('menu_win_repo', 1, true))
	assert(initial_text:find('act on pending', 1, true))

	-- Async ffi.git.head refreshes title and live label in place.
	assert(
		vim.wait(5000, function()
			if not vim.api.nvim_buf_is_valid(session.buf) then
				return false
			end
			local txt = table.concat(vim.api.nvim_buf_get_lines(session.buf, 0, -1, false), '\n')
			return txt:find('(feature/menus)', 1, true) ~= nil and txt:find('act on feature/menus', 1, true) ~= nil
		end),
		'expected async header and live label update'
	)

	-- Detached and unborn headers format properly.
	local detached_s = menu.open('sample', {
		repo = repo,
		source_win = origin_win,
		repo_data = { head = { kind = 'detached', short_oid = 'abc1234' } },
	})
	assert(vim.api.nvim_buf_get_lines(detached_s.buf, 0, 1, false)[1]:find('detached @ abc1234', 1, true))
	local unborn_s = menu.open('sample', {
		repo = repo,
		source_win = origin_win,
		repo_data = { head = { kind = 'unborn', name = 'main' } },
	})
	assert(vim.api.nvim_buf_get_lines(unborn_s.buf, 0, 1, false)[1]:find('main (no commits yet)', 1, true))

	-- VimResized triggers clean redraw.
	vim.api.nvim_exec_autocmds('VimResized', {})
	assert(menu.active() == unborn_s)

	-- Close restores focus and wipes buffer.
	menu.close(true)
	assert(menu.active() == nil)
	assert(vim.api.nvim_get_current_win() == origin_win)
	assert(not vim.api.nvim_buf_is_valid(unborn_s.buf))

	-- Stale async callback after close is safely ignored.
	local stale_cb
	local orig_head = require('ffi.git').head
	require('ffi.git').head = function(_, cb)
		stale_cb = cb
		return true
	end
	local s2 = menu.open('sample', { repo = repo, source_win = origin_win })
	assert(stale_cb ~= nil)
	menu.close(true)
	stale_cb({ head = { kind = 'branch', name = 'stale-branch' } }, nil)
	assert(menu.active() == nil and not vim.api.nvim_buf_is_valid(s2.buf))
	require('ffi.git').head = orig_head

	registry.clear_menus_for_test()
end

local function map_by_lhs(buf)
	local maps = {}
	for _, m in ipairs(vim.api.nvim_buf_get_keymap(buf, 'n')) do
		maps[m.lhs] = m
		maps[vim.keycode(m.lhs)] = m
	end
	return maps
end

local function find_map(maps, lhs)
	return maps[lhs] or maps[vim.keycode(lhs)]
end

local function test_menu_interactions()
	registry.clear_menus_for_test()
	menu_store.clear_session()

	local repo = temp .. '/interact_repo'
	vim.fn.mkdir(repo, 'p')
	local origin_buf = vim.api.nvim_get_current_buf()
	local origin_win = vim.api.nvim_get_current_win()

	local ran = {}
	local notifications = {}
	local orig_notify = vim.notify
	local orig_input = vim.ui.input
	vim.notify = function(msg, level)
		notifications[#notifications + 1] = { msg = msg, level = level }
	end

	registry.define_menu {
		id = 'sub',
		prefix = 's',
		title = 'Submenu',
		desc = 'Nested submenu',
		groups = {
			{
				title = 'Sub',
				items = {
					{
						key = 'x',
						label = 'Sub action',
						run = function(ctx)
							ran[#ran + 1] = 'sub:' .. ctx.repo
						end,
					},
				},
			},
		},
	}

	registry.define_menu {
		id = 'parent',
		prefix = 'p',
		title = 'Parent',
		desc = 'Parent menu',
		arguments = {
			{ id = 'force', key = '-f', kind = 'switch', label = 'Force', flag = '--force', default = false },
			{ id = 'author', key = '=a', kind = 'option', label = 'Author', flag = '--author', prompt = 'Author\nname' },
		},
		groups = {
			{
				title = 'Actions',
				items = {
					{
						key = 'a',
						label = 'Run with prompt',
						run = function(ctx)
							assert(menu.active() == nil, 'menu must close before running action')
							ran[#ran + 1] = 'before_prompt'
							ctx.input('Commit\nmessage', '', function(val)
								ran[#ran + 1] = { val = val, args = vim.deepcopy(ctx.args), cli = vim.deepcopy(ctx.cli_args) }
							end)
						end,
					},
					{
						key = 'd',
						label = 'Disabled action',
						enabled = function()
							return false, 'nothing staged'
						end,
						run = function()
							ran[#ran + 1] = 'should_not_run'
						end,
					},
					{
						key = 's',
						label = 'Open submenu',
						submenu = 'sub',
					},
				},
			},
		},
	}

	local session = menu.open('parent', {
		repo = repo,
		source_buf = origin_buf,
		source_win = origin_win,
		repo_data = { head = { kind = 'branch', name = 'main' } },
	})
	local maps = map_by_lhs(session.buf)

	-- Every menu mapping carries a non-empty desc and does not leak to source buffer.
	for lhs, m in pairs(maps) do
		assert(m.desc and m.desc ~= '', 'missing desc for menu mapping: ' .. lhs)
	end
	local origin_maps = map_by_lhs(origin_buf)
	assert(not origin_maps['-f'] and not origin_maps['=a'] and not origin_maps['<C-s>'], 'menu keymaps leaked')

	-- Pressing menu's own prefix is a safe no-op.
	assert(maps.p and maps.p.nowait == 1)
	maps.p.callback()
	assert(menu.active() == session)

	-- Switch toggles in place keeping menu open.
	maps['-f'].callback()
	assert(menu.active() == session)
	assert(table.concat(vim.api.nvim_buf_get_lines(session.buf, 0, -1, false), '\n'):find('[x] Force', 1, true))

	-- Option prompts single-line and updates in place keeping menu open.
	local seen_prompt
	vim.ui.input = function(opts, cb)
		seen_prompt = opts.prompt
		cb 'Ada <ada@example.com>'
	end
	maps['=a'].callback()
	assert(seen_prompt and not seen_prompt:find('\n', 1, true), 'option prompt must be single-line')
	assert(menu.active() == session)
	assert(table.concat(vim.api.nvim_buf_get_lines(session.buf, 0, -1, false), '\n'):find('Ada <ada@example.com>', 1, true))

	-- <C-s> saves defaults; clearing session and reopening restores them; <C-r> resets them.
	find_map(maps, '<C-s>').callback()
	assert(menu.active() == session)
	menu.close(true)
	menu_store.clear_session()
	session = menu.open('parent', { repo = repo, source_buf = origin_buf, source_win = origin_win })
	maps = map_by_lhs(session.buf)
	local restored_text = table.concat(vim.api.nvim_buf_get_lines(session.buf, 0, -1, false), '\n')
	assert(restored_text:find('[x] Force', 1, true) and restored_text:find('Ada <ada@example.com>', 1, true))

	find_map(maps, '<C-r>').callback()
	local reset_text = table.concat(vim.api.nvim_buf_get_lines(session.buf, 0, -1, false), '\n')
	assert(reset_text:find('[ ] Force', 1, true) and not reset_text:find('Ada <ada@example.com>', 1, true))

	-- Disabled action notifies its reason and keeps menu open without executing.
	notifications = {}
	maps.d.callback()
	assert(menu.active() == session)
	assert(#ran == 0)
	assert(#notifications > 0 and notifications[#notifications].msg:find('nothing staged', 1, true))

	-- Prompt cancel closes before running and reopens the same menu with identical arguments.
	maps['-f'].callback()
	vim.ui.input = function(opts, cb)
		assert(not opts.prompt:find('\n', 1, true))
		cb(nil)
	end
	maps.a.callback()
	assert(ran[1] == 'before_prompt')
	assert(
		vim.wait(1000, function()
			return menu.active() ~= nil
		end),
		'cancelling prompt should reopen parent menu'
	)
	session = menu.active()
	assert(session.spec.id == 'parent')
	assert(table.concat(vim.api.nvim_buf_get_lines(session.buf, 0, -1, false), '\n'):find('[x] Force', 1, true))

	-- Submenu pushes parent; <BS> returns to parent; <BS> at root is a no-op.
	maps = map_by_lhs(session.buf)
	maps.s.callback()
	local sub = menu.active()
	assert(sub and sub.spec.id == 'sub')
	map_by_lhs(sub.buf)['<BS>'].callback()
	session = menu.active()
	assert(session and session.spec.id == 'parent')
	map_by_lhs(session.buf)['<BS>'].callback()
	assert(menu.active() == session, '<BS> at root must be a no-op')

	-- Arrow navigation and <CR> activate focused item.
	maps = map_by_lhs(session.buf)
	maps['<Down>'].callback() -- focus moves from -f to =a
	local focused = session.layout.items[session.focus_index]
	assert(focused and focused.item.key == '=a')
	maps['<Up>'].callback() -- back to -f
	assert(session.layout.items[session.focus_index].item.key == '-f')
	maps['<CR>'].callback() -- toggles -f off
	assert(table.concat(vim.api.nvim_buf_get_lines(session.buf, 0, -1, false), '\n'):find('[ ] Force', 1, true))

	-- <Esc> and q close cleanly and restore source focus.
	maps['<Esc>'].callback()
	assert(menu.active() == nil and vim.api.nvim_get_current_win() == origin_win)
	session = menu.open('parent', { repo = repo, source_buf = origin_buf, source_win = origin_win })
	map_by_lhs(session.buf).q.callback()
	assert(menu.active() == nil and vim.api.nvim_get_current_win() == origin_win)

	vim.notify = orig_notify
	vim.ui.input = orig_input
	menu_store.clear_session()
	registry.clear_menus_for_test()
end

local function test_dispatch_and_edge_cases()
	registry.clear_menus_for_test()
	menu_store.clear_session()

	local repo = temp .. '/dispatch_repo'
	vim.fn.mkdir(repo, 'p')
	local src_buf = vim.api.nvim_create_buf(false, true)
	vim.b[src_buf].better_git_repo = repo
	local src_win = vim.api.nvim_get_current_win()
	vim.api.nvim_win_set_buf(src_win, src_buf)

	local calls = {}
	local notifications = {}
	local orig_notify = vim.notify
	vim.notify = function(msg, level)
		notifications[#notifications + 1] = { msg = msg, level = level }
	end

	registry.define_menu {
		id = 'demo_menu',
		prefix = 'c',
		title = 'Commit',
		desc = 'Commit changes',
		group = 'Actions',
		groups = {
			{
				title = 'Create',
				items = {
					{
						key = 'c',
						label = 'Commit staged',
						run = function()
							calls[#calls + 1] = 'commit'
						end,
					},
				},
			},
		},
	}

	registry.bind_buffer(src_buf, {
		{
			lhs = 'gr',
			rhs = function()
				calls[#calls + 1] = 'gr'
			end,
			desc = 'Refresh buffer',
			group = 'Actions',
			nowait = true,
		},
		{
			lhs = '<S-Tab>',
			rhs = function()
				calls[#calls + 1] = 'stab'
			end,
			desc = 'Cycle visibility',
			group = 'Folding',
		},
		{
			lhs = 'q',
			rhs = function()
				calls[#calls + 1] = 'buf_q'
			end,
			desc = 'Close source buffer',
			group = 'General',
		},
	}, { view = 'testbuf', repo = repo })

	-- `?` lists "This buffer" first, then menu prefix groups.
	local ds = dispatch.open(src_buf, { source_win = src_win, repo_data = { head = { kind = 'branch', name = 'main' } } })
	local dtext = table.concat(vim.api.nvim_buf_get_lines(ds.buf, 0, -1, false), '\n')
	local p_this = dtext:find('This buffer', 1, true)
	local p_actions = dtext:find('Actions', 1, true)
	assert(p_this and p_actions and p_this < p_actions, 'This buffer must come before menu prefix groups')
	assert(dtext:find('Refresh buffer', 1, true))
	assert(dtext:find('Cycle visibility', 1, true))
	assert(dtext:find('Close source buffer', 1, true))
	assert(dtext:find('Commit changes', 1, true))

	-- Self-prefix `?` is a no-op; pressing buffer key executes the exact rhs.
	local dmaps = map_by_lhs(ds.buf)
	assert(dmaps['?'])
	dmaps['?'].callback()
	assert(menu.active() == ds)
	find_map(dmaps, '<S-Tab>').callback()
	assert(menu.active() == nil and calls[1] == 'stab')

	-- Pressing a menu prefix inside `?` opens it as a submenu; <BS> returns to `?`.
	ds = dispatch.open(src_buf, { source_win = src_win, repo_data = { head = { kind = 'branch', name = 'main' } } })
	dmaps = map_by_lhs(ds.buf)
	dmaps.c.callback()
	local sub = menu.active()
	assert(sub and sub.spec.id == 'demo_menu')
	find_map(map_by_lhs(sub.buf), '<BS>').callback()
	assert(menu.active() and menu.active().spec.id == 'dispatch')
	menu.close(true)

	-- Selecting the `q` row via arrows + <CR> invokes the source buffer's `q` rhs.
	ds = dispatch.open(src_buf, { source_win = src_win, repo_data = { head = { kind = 'branch', name = 'main' } } })
	local found_q = false
	for _ = 1, #ds.layout.items do
		if ds.layout.items[ds.focus_index].item.key == 'q' then
			found_q = true
			break
		end
		find_map(map_by_lhs(ds.buf), '<Down>').callback()
	end
	assert(found_q, 'q row should be reachable with <Down> in This buffer')
	find_map(map_by_lhs(ds.buf), '<CR>').callback()
	assert(calls[#calls] == 'buf_q', 'arrow+<CR> on q row should run source buffer q action')

	-- Rapid consecutive opens cleanly replace the first menu without leaving stale windows.
	local wins_before = #vim.api.nvim_list_wins()
	local m1 = menu.open('demo_menu', { source_buf = src_buf, source_win = src_win, repo = repo })
	local m2 = dispatch.open(src_buf, { source_win = src_win, repo = repo })
	assert(not vim.api.nvim_buf_is_valid(m1.buf))
	assert(menu.active() == m2)
	assert(#vim.api.nvim_list_wins() == wins_before + 1)

	-- Replacing an active menu without explicit origin preserves original source_win/source_buf/repo.
	local m_rep = menu.open('demo_menu')
	assert(m_rep.source_win == src_win and m_rep.source_buf == src_buf)
	assert(m_rep.repo == require('lib.path').normalize(repo))
	menu.close(true)
	assert(vim.api.nvim_get_current_win() == src_win)

	-- Lowercase modifier keys cannot bypass reserved menu controls.
	local shadowed_called = false
	local lc_menu = menu.open {
		id = 'lowercase_ctrl',
		prefix = 'l',
		title = 'Lowercase',
		desc = 'Lowercase control keys',
		arguments = { { id = 'flag', key = '-f', kind = 'switch', label = 'Flag' } },
		groups = {
			{
				title = 'Actions',
				items = {
					{
						key = '<cr>',
						label = 'Should not override CR',
						run = function()
							shadowed_called = true
						end,
					},
					{
						key = '<esc>',
						label = 'Should not override Esc',
						run = function()
							shadowed_called = true
						end,
					},
					{
						key = '<c-s>',
						label = 'Should not override C-s',
						run = function()
							shadowed_called = true
						end,
					},
				},
			},
		},
	}
	find_map(map_by_lhs(lc_menu.buf), '<Esc>').callback()
	assert(menu.active() == nil and not shadowed_called, 'lowercase <esc> must not override menu close')

	-- Dispatch refuses to run against wrong buffer when source_win switches away,
	-- and jumps to source_buf if visible in another split.
	local other_buf = vim.api.nvim_create_buf(false, true)
	local d_sw = dispatch.open(src_buf, { source_win = src_win, repo = repo })
	vim.api.nvim_win_set_buf(src_win, other_buf)
	notifications = {}
	map_by_lhs(d_sw.buf).gr.callback()
	assert(#notifications > 0 and notifications[#notifications].msg:find('no longer visible', 1, true))

	vim.cmd.vsplit()
	local alt_win = vim.api.nvim_get_current_win()
	vim.api.nvim_win_set_buf(alt_win, src_buf)
	local calls_before = #calls
	local d_alt = dispatch.open(src_buf, { source_win = src_win, repo = repo })
	map_by_lhs(d_alt.buf).gr.callback()
	assert(#calls == calls_before + 1 and calls[#calls] == 'gr' and vim.api.nvim_get_current_buf() == src_buf)
	vim.api.nvim_win_close(alt_win, true)
	vim.api.nvim_win_set_buf(src_win, src_buf)
	vim.api.nvim_buf_delete(other_buf, { force = true })

	-- Re-open dispatch for remaining tiny-window and wipeout checks.
	m2 = dispatch.open(src_buf, { source_win = src_win, repo = repo })

	-- Very small editor window clamps cleanly without throwing.
	local orig_lines, orig_cols = vim.o.lines, vim.o.columns
	vim.o.lines = 6
	vim.o.columns = 20
	local ok_small = pcall(menu.rerender)
	assert(ok_small, 'tiny window rerender must not throw')
	vim.o.lines = orig_lines
	vim.o.columns = orig_cols

	-- Wiping the source buffer while a menu is open does not throw on redraw, action, or close.
	vim.api.nvim_buf_delete(src_buf, { force = true })
	assert(pcall(menu.rerender))
	notifications = {}
	assert(pcall(function()
		map_by_lhs(m2.buf).gr.callback()
	end))
	assert(#notifications > 0 and notifications[#notifications].msg:find('no longer open', 1, true))
	assert(menu.active() == nil)

	-- Also verify explicit close after source buffer wipeout.
	local m3 = menu.open('demo_menu', { repo = repo })
	assert(pcall(menu.close, true))
	assert(menu.active() == nil and not vim.api.nvim_buf_is_valid(m3.buf))

	vim.notify = orig_notify
	menu_store.clear_session()
	registry.clear_menus_for_test()
end

local function test_run_menu()
	registry.clear_menus_for_test()
	run.ensure()

	-- Safe Lua argv splitting (quotes, escapes, empty quoted args, error cases).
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

	local repo, git = make_temp_repo('run_repo', 'main')
	vim.fn.writefile({ 'hello world' }, repo .. '/file.txt')
	git('add', '.')
	git('commit', '-m', 'first commit')
	local canon = require('lib.path').normalize(repo)

	local changed = {}
	local aug = vim.api.nvim_create_augroup('TestRunMenuChanged', { clear = true })
	vim.api.nvim_create_autocmd('User', {
		group = aug,
		pattern = 'BetterGitChanged',
		callback = function(ev)
			changed[#changed + 1] = ev.data and ev.data.repo
		end,
	})

	local notifications = {}
	local orig_notify = vim.notify
	local orig_input = vim.ui.input
	vim.notify = function(msg, level)
		notifications[#notifications + 1] = { msg = msg, level = level }
	end

	local tabs_before = #vim.api.nvim_list_tabpages()
	local origin_win = vim.api.nvim_get_current_win()

	-- `! r` runs git asynchronously, records in $, emits BetterGitChanged, opens Output buffer.
	vim.ui.input = function(_, cb)
		cb 'git log -n 1 --format=%s'
	end
	local rs = menu.open('run', { repo = repo, source_win = origin_win })
	local rmaps = map_by_lhs(rs.buf)
	assert(rmaps['!'], 'self-prefix ! must be mapped')
	rmaps['!'].callback()
	assert(menu.active() == rs)
	rmaps.r.callback()

	local out_buf = vim.fn.bufnr('bettergit://' .. canon .. '/Output')
	assert(
		vim.wait(5000, function()
			out_buf = vim.fn.bufnr('bettergit://' .. canon .. '/Output')
			if out_buf == -1 or not vim.api.nvim_buf_is_valid(out_buf) then
				return false
			end
			local txt = table.concat(vim.api.nvim_buf_get_lines(out_buf, 0, -1, false), '\n')
			return txt:find('first commit', 1, true) ~= nil
		end),
		'expected Output buffer with git log result'
	)
	assert(vim.bo[out_buf].filetype == 'bettergitoutput')
	assert(not vim.bo[out_buf].modifiable)
	assert(not vim.bo[out_buf].buflisted)
	assert(#changed >= 1)
	assert(#process.entries(canon) >= 1 and process.entries(canon)[1].label:find('log -n 1', 1, true))
	assert(#vim.api.nvim_list_tabpages() == tabs_before)
	local omaps = map_by_lhs(out_buf)
	assert(omaps.q and omaps['?'] and omaps['$'] and omaps['!'])

	-- Unclosed quote notifies error and reopens `!`.
	vim.ui.input = function(_, cb)
		cb "log 'unclosed"
	end
	rs = menu.open('run', { repo = repo, source_win = origin_win })
	notifications = {}
	map_by_lhs(rs.buf).r.callback()
	assert(
		vim.wait(1000, function()
			return menu.active() ~= nil and menu.active().spec.id == 'run'
		end),
		'unclosed quote must reopen ! Run menu'
	)
	assert(#notifications > 0 and notifications[#notifications].msg:find('single quote', 1, true))

	-- Cancelling `! r` prompt reopens `!`.
	vim.ui.input = function(_, cb)
		cb(nil)
	end
	map_by_lhs(menu.active().buf).r.callback()
	assert(
		vim.wait(1000, function()
			return menu.active() ~= nil and menu.active().spec.id == 'run'
		end),
		'cancelling ! r prompt must reopen ! Run menu'
	)

	-- Cancelling `! t` prompt reopens `!`.
	map_by_lhs(menu.active().buf).t.callback()
	assert(
		vim.wait(1000, function()
			return menu.active() ~= nil and menu.active().spec.id == 'run'
		end),
		'cancelling ! t prompt must reopen ! Run menu'
	)

	-- `! t` opens a bottom terminal split (never a new tab) running in repo root,
	-- splits multi-flag shellcmdflag, and emits BetterGitChanged on exit.
	local orig_jobstart = vim.fn.jobstart
	local orig_shellcmdflag = vim.o.shellcmdflag
	local job_argv, job_opts
	vim.fn.jobstart = function(argv, opts)
		job_argv, job_opts = argv, opts
		return 1
	end
	menu.close(true)
	local wins_before = #vim.api.nvim_list_wins()
	local ts = menu.open('run', { repo = repo, source_win = origin_win })
	vim.o.shellcmdflag = '-l -c'
	vim.ui.input = function(_, cb)
		cb 'echo hi'
	end
	map_by_lhs(ts.buf).t.callback()
	assert(
		vim.deep_equal(job_argv, { vim.o.shell, '-l', '-c', 'echo hi' }),
		'shellcmdflag must be split into separate argv flags: ' .. vim.inspect(job_argv)
	)
	assert(job_opts and job_opts.cwd == canon and job_opts.term == true)
	assert(#vim.api.nvim_list_tabpages() == tabs_before, 'terminal must never open a new tab')
	assert(#vim.api.nvim_list_wins() == wins_before + 1)
	local changed_before = #changed
	assert(type(job_opts.on_exit) == 'function', 'terminal job must attach on_exit')
	job_opts.on_exit()
	assert(
		vim.wait(1000, function()
			return #changed == changed_before + 1 and changed[#changed] == canon
		end),
		'terminal on_exit must emit User BetterGitChanged'
	)
	vim.cmd 'stopinsert'
	vim.api.nvim_win_close(0, true)

	-- Empty repo passes cwd = nil in run_terminal and errors cleanly in run_git.
	run.run_terminal('', 'echo no-repo')
	assert(job_opts and job_opts.cwd == nil, 'empty repo must pass cwd = nil')
	vim.cmd 'stopinsert'
	vim.api.nvim_win_close(0, true)
	local no_repo_err
	run.run_git('', 'status', {
		on_error = function(e)
			no_repo_err = e
		end,
	})
	assert(no_repo_err == 'no_repo', 'run_git with empty repo must fail cleanly')

	-- Wiping the Output buffer cleans up state cleanly; recreating works.
	vim.api.nvim_buf_delete(out_buf, { force = true })
	local out_buf2 = run.show_output(canon, 'git status', { 'recreated' }, { ok = true, code = 0 })
	assert(vim.api.nvim_buf_is_valid(out_buf2) and out_buf2 ~= out_buf)
	assert(table.concat(vim.api.nvim_buf_get_lines(out_buf2, 0, -1, false), '\n'):find('recreated', 1, true))
	vim.api.nvim_buf_delete(out_buf2, { force = true })

	-- Unused help highlights removed along with help.lua.
	local hl_groups = require('better_git.highlights').groups
	assert(hl_groups.BetterGitHelpKey == nil and hl_groups.BetterGitHelpGroup == nil)

	vim.o.shellcmdflag = orig_shellcmdflag
	vim.fn.jobstart = orig_jobstart
	vim.api.nvim_del_augroup_by_id(aug)
	vim.notify = orig_notify
	vim.ui.input = orig_input
	registry.clear_menus_for_test()
end

local function test_e2e_views_dispatch()
	registry.clear_menus_for_test()
	assert(vim.fn.filereadable 'lua/better_git/help.lua' == 0, 'help.lua must be deleted')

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

	-- 1. Status `?` lists every buffer-local key of Status plus `!` Run.
	local ds = dispatch.open(sbuf, { source_win = swin })
	local stext = table.concat(vim.api.nvim_buf_get_lines(ds.buf, 0, -1, false), '\n')
	for _, entry in ipairs(require('better_git.keymaps').get(sbuf)) do
		if entry.lhs ~= '?' then
			assert(stext:find(entry.lhs, 1, true), 'Status dispatch missing key ' .. entry.lhs)
			assert(stext:find(entry.desc, 1, true), 'Status dispatch missing desc ' .. entry.desc)
		end
	end
	assert(stext:find('Run Git or shell command', 1, true), 'Status dispatch missing ! Run')

	-- Navigating `?` -> `!` -> `<BS>` returns cleanly to `?`.
	map_by_lhs(ds.buf)['!'].callback()
	assert(menu.active() and menu.active().spec.id == 'run')
	find_map(map_by_lhs(menu.active().buf), '<BS>').callback()
	assert(menu.active() and menu.active().spec.id == 'dispatch')
	menu.close(true)

	-- Triggering `s`, `u`, `S`, `U` through `?` mutates the Git index identically to direct keys.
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

	local function wait_status_refresh(pred, state_pred, msg)
		assert(
			vim.wait(5000, function()
				local staged = git('diff', '--cached', '--name-only')
				local st = status.state(canon)
				return pred(staged) and st ~= nil and st.data ~= nil and state_pred(st.data)
			end),
			msg
		)
	end

	move_to_line_matching(sbuf, 'one.txt')
	ds = dispatch.open(sbuf, { source_win = swin })
	map_by_lhs(ds.buf).s.callback()
	wait_status_refresh(function(staged)
		return staged:find('one.txt', 1, true) ~= nil
	end, function(data)
		return #(data.staged or {}) == 1
	end, 'dispatch `s` should stage one.txt')

	move_to_line_matching(sbuf, 'one.txt')
	ds = dispatch.open(sbuf, { source_win = swin })
	map_by_lhs(ds.buf).u.callback()
	wait_status_refresh(function(staged)
		return staged == ''
	end, function(data)
		return #(data.staged or {}) == 0
	end, 'dispatch `u` should unstage one.txt')

	ds = dispatch.open(sbuf, { source_win = swin })
	map_by_lhs(ds.buf).S.callback()
	wait_status_refresh(function(staged)
		return staged:find('one.txt', 1, true) ~= nil and staged:find('two.txt', 1, true) ~= nil
	end, function(data)
		return #(data.staged or {}) == 2
	end, 'dispatch `S` should stage all')

	ds = dispatch.open(sbuf, { source_win = swin })
	map_by_lhs(ds.buf).U.callback()
	wait_status_refresh(function(staged)
		return staged == ''
	end, function(data)
		return #(data.staged or {}) == 0
	end, 'dispatch `U` should unstage all')

	-- `!` opens Run from Status.
	map_by_lhs(sbuf)['!'].callback()
	assert(menu.active() and menu.active().spec.id == 'run' and menu.active().repo == canon)
	menu.close(true)

	-- 2. Process buffer (`$`) `?` lists every buffer-local key plus `!` Run.
	local pbuf = process.open(canon)
	assert(vim.bo[pbuf].filetype == 'bettergitprocess')
	local pds = dispatch.open(pbuf)
	local ptext = table.concat(vim.api.nvim_buf_get_lines(pds.buf, 0, -1, false), '\n')
	for _, entry in ipairs(require('better_git.keymaps').get(pbuf)) do
		if entry.lhs ~= '?' then
			assert(ptext:find(entry.lhs, 1, true), 'Process dispatch missing key ' .. entry.lhs)
			assert(ptext:find(entry.desc, 1, true), 'Process dispatch missing desc ' .. entry.desc)
		end
	end
	assert(ptext:find('Run Git or shell command', 1, true))
	menu.close(true)
	map_by_lhs(pbuf)['!'].callback()
	assert(menu.active() and menu.active().spec.id == 'run' and menu.active().repo == canon)
	menu.close(true)

	-- 3. Output buffer `?` lists every buffer-local key plus `!` Run.
	local obuf = run.show_output(canon, 'git status', { 'clean' }, { ok = true, code = 0 })
	assert(vim.bo[obuf].filetype == 'bettergitoutput')
	local ods = dispatch.open(obuf)
	local otext = table.concat(vim.api.nvim_buf_get_lines(ods.buf, 0, -1, false), '\n')
	for _, entry in ipairs(require('better_git.keymaps').get(obuf)) do
		if entry.lhs ~= '?' then
			assert(otext:find(entry.lhs, 1, true), 'Output dispatch missing key ' .. entry.lhs)
			assert(otext:find(entry.desc, 1, true), 'Output dispatch missing desc ' .. entry.desc)
		end
	end
	assert(otext:find('Run Git or shell command', 1, true))
	menu.close(true)
	map_by_lhs(obuf)['!'].callback()
	assert(menu.active() and menu.active().spec.id == 'run' and menu.active().repo == canon)
	menu.close(true)
end

local ok, err = xpcall(function()
	test_menu_store()
	test_registry()
	test_layout()
	test_menu_window()
	test_menu_interactions()
	test_dispatch_and_edge_cases()
	test_run_menu()
	test_e2e_views_dispatch()
end, debug.traceback)

vim.fn.delete(temp, 'rf')
if not ok then
	io.stderr:write(err .. '\n')
	vim.cmd 'cquit'
end
print 'PASS: better_git menu engine tests'
vim.cmd 'qa!'
