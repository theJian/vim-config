-- Exercise generic reusable helpers in `lua/lib/` (`path`, `win`, `keymap`, `panel`)
-- without importing any feature module.
-- Run with:
--   /usr/local/bin/nvim --headless -u NONE -i NONE -l tests/lib.lua
vim.opt.rtp:prepend(vim.fn.getcwd())

local api = vim.api
local keymap = require 'lib.keymap'
local panel = require 'lib.panel'
local path = require 'lib.path'
local win_lib = require 'lib.win'

local temp = vim.fn.tempname()
vim.fn.mkdir(temp .. '/nested', 'p')

local ok, err = xpcall(function()
	-- 1. lib.path
	local norm = path.normalize(temp .. '/')
	assert(norm:sub(-1) ~= '/', 'normalize must strip trailing slash')
	assert(path.is_inside(temp, temp .. '/nested/file.lua'))
	assert(not path.is_inside(temp, '/'))
	assert(path.display 'a\nb\tc\rd' == 'a\\nb\\tc\\rd')

	-- 2. lib.keymap
	local kbuf = api.nvim_create_buf(false, true)
	assert(not pcall(keymap.apply, kbuf, { { lhs = 'j', rhs = function() end, desc = 'No' } }, { forbidden = { j = true } }))
	keymap.apply(kbuf, {
		{ lhs = 'gr', rhs = function() end, desc = 'Refresh', group = 'Actions', nowait = true },
	})
	local entries = keymap.get(kbuf)
	assert(#entries == 1 and entries[1].lhs == 'gr' and entries[1].desc == 'Refresh')
	api.nvim_buf_delete(kbuf, { force = true })
	assert(#keymap.get(kbuf) == 0, 'BufWipeout must clear keymap registry')

	-- 3. lib.panel + lib.win option isolation, folds, jump_section, jump_kind, copy_at_point.
	local origin_buf = api.nvim_create_buf(true, false)
	local origin_win = api.nvim_get_current_win()
	api.nvim_win_set_buf(origin_win, origin_buf)
	vim.wo[origin_win].number = true
	vim.wo[origin_win].relativenumber = true
	vim.wo[origin_win].signcolumn = 'yes:2'
	vim.wo[origin_win].wrap = true
	vim.wo[origin_win].fillchars = 'fold:.'
	vim.wo[origin_win].winhighlight = 'Search:IncSearch'

	local pbuf = panel.create {
		name = 'libpanel://test/Demo',
		filetype = 'libpaneldemo',
		vars = { demo_tag = 'alpha' },
	}
	assert(vim.b[pbuf].demo_tag == 'alpha')
	assert(win_lib.is_managed(pbuf))
	panel.display(pbuf, {})
	assert(not vim.wo[origin_win].number)
	assert(vim.wo[origin_win].foldtext == '')
	assert(vim.wo[origin_win].fillchars == 'fold: ')
	assert(vim.wo[origin_win].winhighlight == 'Folded:Normal')

	panel.render(pbuf, {
		lines = {
			'Header',
			'',
			'Section 1',
			'  item A',
			'    detail 1',
			'',
			'Section 2',
			'  item B',
		},
		highlights = { { 2, 0, 9, 'Title' } },
		nodes = {
			{ id = 's1', kind = 'section', level = 1, start_line = 3, end_line = 5, foldable = true },
			{ id = 'i1', kind = 'item', level = 2, start_line = 4, end_line = 5, foldable = true, yank = 'item-a' },
			{ id = 'd1', kind = 'detail', level = 3, start_line = 5, end_line = 5, foldable = false },
			{ id = 's2', kind = 'section', level = 1, start_line = 7, end_line = 8, foldable = true },
			{ id = 'i2', kind = 'item', level = 2, start_line = 8, end_line = 8, foldable = false, yank = 'item-b' },
		},
	}, { apply_defaults = true, default_folded = { s2 = true } })
	assert(vim.fn.foldclosed(7) == 7)

	api.nvim_win_set_cursor(origin_win, { 3, 0 })
	panel.jump_section(pbuf, 1)
	assert(api.nvim_win_get_cursor(origin_win)[1] == 7)
	panel.jump_section(pbuf, -1)
	assert(api.nvim_win_get_cursor(origin_win)[1] == 3)

	panel.jump_kind(pbuf, 'detail', 1)
	assert(api.nvim_win_get_cursor(origin_win)[1] == 5)

	api.nvim_win_set_cursor(origin_win, { 4, 0 })
	assert(panel.copy_at_point(pbuf) == 'item-a')

	-- Cursor-fallback resolution when the current node disappears.
	local fb_doc = {
		lines = { 'Section', '  B', '  C' },
		highlights = {},
		nodes = {
			{ id = 'sec', kind = 'section', level = 1, start_line = 1, end_line = 3, foldable = true },
			{ id = 'b', kind = 'item', level = 2, start_line = 2, end_line = 2, foldable = false },
			{ id = 'c', kind = 'item', level = 2, start_line = 3, end_line = 3, foldable = false },
		},
	}
	-- Disappeared `a` jumps to first surviving fallback `b`.
	panel.render(pbuf, fb_doc, {
		snap = { cursor_id = 'a', cursor_line = 2, cursor_col = 0, cursor_fallback_ids = { 'b', 'c', 'sec' } },
	})
	assert(api.nvim_win_get_cursor(origin_win)[1] == 2)
	-- Disappeared last item `d` wraps to fallback `b`.
	panel.render(pbuf, fb_doc, {
		snap = { cursor_id = 'd', cursor_line = 3, cursor_col = 0, cursor_fallback_ids = { 'e', 'b', 'c' } },
	})
	assert(api.nvim_win_get_cursor(origin_win)[1] == 2)
	-- Surviving `c` stays on `c` regardless of fallbacks.
	panel.render(pbuf, fb_doc, {
		snap = { cursor_id = 'c', cursor_line = 1, cursor_col = 0, cursor_fallback_ids = { 'b' } },
	})
	assert(api.nvim_win_get_cursor(origin_win)[1] == 3)

	-- 4. lib.win.open_file restores normal options across splits/tabs.
	local sample = temp .. '/nested/with space.txt'
	vim.fn.writefile({ 'one', 'two', 'three', 'four' }, sample)
	local fbuf, fwin = win_lib.open_file(sample, { mode = 'split', line = 3, source_win = origin_win })
	assert(api.nvim_win_get_buf(fwin) == fbuf)
	assert(api.nvim_win_get_cursor(fwin)[1] == 3)
	assert(vim.wo[fwin].number == true)
	assert(vim.wo[fwin].fillchars == 'fold:.')
	assert(vim.wo[fwin].winhighlight == 'Search:IncSearch')
	api.nvim_win_close(fwin, true)

	-- 5. lib.win.open_float opens a centered floating window.
	local flbuf = api.nvim_create_buf(false, true)
	local flwin = win_lib.open_float(flbuf, { width = 30, height = 8, title = ' Demo ' })
	assert(api.nvim_win_is_valid(flwin) and api.nvim_win_get_config(flwin).relative == 'editor')
	api.nvim_win_close(flwin, true)

	-- 6. panel.close restores origin buffer and window options.
	panel.close(pbuf)
	assert(api.nvim_get_current_buf() == origin_buf)
	assert(vim.wo[origin_win].number == true)
	assert(vim.wo[origin_win].wrap == true)
	assert(vim.wo[origin_win].fillchars == 'fold:.')
	assert(vim.wo[origin_win].winhighlight == 'Search:IncSearch')

	-- Confirm no feature modules were loaded.
	for name in pairs(package.loaded) do
		assert(name:sub(1, 10) ~= 'better_git', 'lib must not import better_git: ' .. name)
	end
end, debug.traceback)

vim.fn.delete(temp, 'rf')
if not ok then
	io.stderr:write(err .. '\n')
	vim.cmd 'cquit'
end
print 'PASS: lib (path, keymap, win, panel)'
vim.cmd 'qa!'
