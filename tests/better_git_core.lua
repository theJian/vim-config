-- Verify shared Better Git highlights, keymap/action registry, `?` help float,
-- and buffer fold/navigation engine.
-- Run with:
--   /usr/local/bin/nvim --headless -u NONE -i NONE -l tests/better_git_core.lua
vim.opt.rtp:prepend(vim.fn.getcwd())

local api = vim.api
local highlights = require 'better_git.highlights'
local keymaps = require 'better_git.keymaps'
local panel = require 'lib.panel'
local registry = require 'better_git.registry'

local ok, err = xpcall(function()
	-- 1. Highlights link by default and persist across ColorScheme.
	highlights.ensure()
	assert(vim.fn.hlexists 'BetterGitSectionHeading' == 1)
	local link = api.nvim_get_hl(0, { name = 'BetterGitSectionHeading', link = true })
	assert(link.link == 'Title', vim.inspect(link))
	vim.cmd 'highlight clear BetterGitSectionHeading'
	api.nvim_exec_autocmds('ColorScheme', {})
	link = api.nvim_get_hl(0, { name = 'BetterGitSectionHeading', link = true })
	assert(link.link == 'Title', 'ColorScheme must restore default BetterGit highlight links')

	-- 2. Registry refuses never-mapped keys (including bare z and bare y).
	local buf = panel.create {
		name = 'bettergit:///tmp/demo/Core',
		filetype = 'bettergitstatus',
		namespace = 'better-git-core',
		vars = { better_git_repo = '/tmp/demo' },
	}
	assert(not vim.bo[buf].buflisted)
	assert(vim.bo[buf].buftype == 'nofile')
	assert(not vim.bo[buf].modifiable)
	assert(vim.bo[buf].filetype == 'bettergitstatus')
	assert(vim.b[buf].better_git_repo == '/tmp/demo')

	for _, forbidden in ipairs { 'h', 'j', 'k', 'z', 'zz', 'y', '/', ':', ';', '<C-d>' } do
		local mapped = pcall(keymaps.apply, buf, {
			{ lhs = forbidden, rhs = function() end, desc = 'Forbidden' },
		})
		assert(not mapped, 'registry must reject forbidden key: ' .. forbidden)
	end

	local ran = {}
	registry.bind_buffer(buf, {
		{
			lhs = ']]',
			rhs = function()
				panel.jump_section(buf, 1)
			end,
			desc = 'Next section',
			group = 'Navigation',
		},
		{
			lhs = '[[',
			rhs = function()
				panel.jump_section(buf, -1)
			end,
			desc = 'Previous section',
			group = 'Navigation',
		},
		{
			lhs = ']c',
			rhs = function()
				panel.jump_kind(buf, 'hunk', 1)
			end,
			desc = 'Next hunk',
			group = 'Navigation',
		},
		{
			lhs = '[c',
			rhs = function()
				panel.jump_kind(buf, 'hunk', -1)
			end,
			desc = 'Previous hunk',
			group = 'Navigation',
		},
		{
			lhs = '<Tab>',
			rhs = function()
				panel.toggle_fold_at(buf)
			end,
			desc = 'Toggle section',
			group = 'Folding',
		},
		{
			lhs = 'gr',
			rhs = function()
				ran[#ran + 1] = 'gr'
			end,
			desc = 'Refresh buffer',
			group = 'Actions',
			nowait = true,
		},
		{
			lhs = 'yy',
			rhs = function()
				panel.copy_at_point(buf)
			end,
			desc = 'Copy value at point',
			group = 'Actions',
		},
		{
			lhs = 'q',
			rhs = function()
				panel.close(buf)
			end,
			desc = 'Close buffer',
			group = 'General',
		},
	}, { view = 'bettergitstatus', repo = '/tmp/demo' })

	-- Verify gr is mapped with nowait and every registered entry exists in buffer keymap.
	local maps = {}
	for _, m in ipairs(api.nvim_buf_get_keymap(buf, 'n')) do
		maps[m.lhs] = m
	end
	assert(maps.gr and maps.gr.nowait == 1 and maps.gr.desc == 'Refresh buffer')
	assert(not maps.z, 'bare z must never be mapped')
	assert(not maps.j and not maps.k, 'j/k must never be mapped')

	-- 3. Display buffer and verify window options, folding, navigation, yank, help, close.
	local origin_buf = api.nvim_get_current_buf()
	api.nvim_buf_set_lines(origin_buf, 0, -1, false, { 'origin line 1', 'origin line 2' })
	api.nvim_win_set_cursor(0, { 2, 3 })
	local origin_win = api.nvim_get_current_win()
	vim.wo[origin_win].number = true
	vim.wo[origin_win].relativenumber = true
	vim.wo[origin_win].signcolumn = 'yes:2'
	vim.wo[origin_win].wrap = true
	vim.wo[origin_win].foldexpr = '0'
	vim.wo[origin_win].fillchars = 'fold:.'
	vim.wo[origin_win].winhighlight = 'Search:IncSearch'

	local win = panel.display(buf, {})
	assert(not vim.wo[win].wrap)
	assert(not vim.wo[win].number)
	assert(not vim.wo[win].relativenumber)
	assert(vim.wo[win].signcolumn == 'no')
	assert(vim.wo[win].foldmethod == 'expr')
	assert(vim.wo[win].foldtext == '')
	assert(vim.wo[win].fillchars == 'fold: ')
	assert(vim.wo[win].winhighlight == 'Folded:Normal')

	local doc = {
		lines = {
			'Head: main',
			'',
			'Section A (1)',
			'  file_a.lua',
			'    @@ -1,1 +1,1 @@',
			'    -old',
			'    +new',
			'',
			'Section B (1)',
			'  file_b.lua',
		},
		highlights = {
			{ 0, 0, 5, 'BetterGitHeaderLabel' },
			{ 2, 0, 9, 'BetterGitSectionHeading' },
		},
		nodes = {
			{ id = 'sec:a', kind = 'section', level = 1, start_line = 3, end_line = 7, foldable = true },
			{
				id = 'file:a',
				kind = 'file',
				level = 2,
				start_line = 4,
				end_line = 7,
				foldable = true,
				path = 'file_a.lua',
				yank = 'file_a.lua',
			},
			{ id = 'hunk:a:1', kind = 'hunk', level = 3, start_line = 5, end_line = 7, foldable = true },
			{ id = 'sec:b', kind = 'section', level = 1, start_line = 9, end_line = 10, foldable = true },
			{
				id = 'file:b',
				kind = 'file',
				level = 2,
				start_line = 10,
				end_line = 10,
				foldable = false,
				path = 'dir/with space.lua',
				yank = 'dir/with space.lua',
			},
		},
	}
	panel.render(buf, doc, { apply_defaults = true, default_folded = { ['sec:b'] = true } })
	assert(vim.fn.foldclosed(9) == 9, 'default_folded section should start folded')
	assert(vim.fn.foldclosed(3) == -1, 'non-folded section should start open')

	-- Native fold commands work without mapping bare z.
	api.nvim_win_set_cursor(win, { 3, 0 })
	vim.cmd 'normal! zc'
	assert(vim.fn.foldclosed(3) == 3, 'native zc failed')
	vim.cmd 'normal! zo'
	assert(vim.fn.foldclosed(3) == -1, 'native zo failed')

	-- ]] / [[ navigate same-level sections; ]c / [c navigate hunks.
	api.nvim_win_set_cursor(win, { 3, 0 })
	panel.jump_section(buf, 1)
	assert(api.nvim_win_get_cursor(win)[1] == 9)
	panel.jump_section(buf, -1)
	assert(api.nvim_win_get_cursor(win)[1] == 3)
	panel.jump_kind(buf, 'hunk', 1)
	assert(api.nvim_win_get_cursor(win)[1] == 5)
	panel.jump_kind(buf, 'hunk', -1)
	assert(api.nvim_win_get_cursor(win)[1] == 5)

	-- yy copies item value.
	api.nvim_win_set_cursor(win, { 4, 0 })
	assert(panel.copy_at_point(buf) == 'file_a.lua')
	assert(vim.fn.getreg '"' == 'file_a.lua')

	-- Snapshot and restore preserve fold state and cursor identity.
	api.nvim_win_set_cursor(win, { 4, 2 })
	local snap = panel.snapshot_state(buf)
	assert(snap.cursor_id == 'file:a' and snap.folded_ids['sec:b'] == true)
	panel.render(buf, doc, { snap = snap })
	assert(api.nvim_win_get_cursor(win)[1] == 4)
	assert(vim.fn.foldclosed(9) == 9)

	-- `?` help float opens centered and lists every registered mapping (including `!` and `?`).
	local entry_lhs = {}
	for _, entry in ipairs(registry.buffer_entries(buf)) do
		entry_lhs[entry.lhs] = entry
	end
	for _, entry in ipairs(keymaps.get(buf)) do
		assert(entry_lhs[entry.lhs], 'registry missing key ' .. entry.lhs)
		assert(entry_lhs[entry.lhs].desc == entry.desc, 'registry desc mismatch for ' .. entry.lhs)
	end
	assert(entry_lhs['?'] and entry_lhs['!'])
	local hwin, hbuf = require('better_git.help').open(buf)
	assert(hwin and api.nvim_win_is_valid(hwin))
	assert(api.nvim_win_get_config(hwin).relative == 'editor')
	assert(vim.bo[hbuf].filetype == 'bettergithelp')
	local help_text = table.concat(api.nvim_buf_get_lines(hbuf, 0, -1, false), '\n')
	for _, entry in ipairs(keymaps.get(buf)) do
		assert(help_text:find(entry.lhs, 1, true), 'help float missing key ' .. entry.lhs)
		assert(help_text:find(entry.desc, 1, true), 'help float missing desc ' .. entry.desc)
	end
	api.nvim_win_close(hwin, true)
	assert(api.nvim_get_current_buf() == buf)

	-- q returns to origin buffer, cursor, and original window options.
	panel.close(buf)
	assert(api.nvim_get_current_buf() == origin_buf)
	assert(vim.deep_equal(api.nvim_win_get_cursor(0), { 2, 3 }))
	assert(vim.wo[origin_win].number == true)
	assert(vim.wo[origin_win].relativenumber == true)
	assert(vim.wo[origin_win].signcolumn == 'yes:2')
	assert(vim.wo[origin_win].wrap == true)
	assert(vim.wo[origin_win].foldexpr == '0')
	assert(vim.wo[origin_win].fillchars == 'fold:.')
	assert(vim.wo[origin_win].winhighlight == 'Search:IncSearch')
end, debug.traceback)

if not ok then
	io.stderr:write(err .. '\n')
	vim.cmd 'cquit'
end
print 'PASS: better_git highlights, registry, help float, and buffer fold engine'
vim.cmd 'qa!'
