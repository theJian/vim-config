vim.opt.rtp:prepend(vim.fn.getcwd())
local wk = require 'which_key'
local failures = {}
local function test(name, run)
	wk.disable()
	vim.cmd.enew()
	local ok, err = pcall(run)
	wk.disable()
	if not ok then
		failures[#failures + 1] = name .. ': ' .. tostring(err)
	end
	print((ok and 'PASS: ' or 'FAIL: ') .. name)
end
local function map(lhs, opts)
	vim.keymap.set('n', lhs, '<Nop>', vim.tbl_extend('force', { buffer = true, desc = lhs }, opts or {}))
end
local function mapping(lhs, m)
	return vim.fn.maparg(lhs, m or 'n', false, true)
end

test('discovers mapped roots and preserves exact mappings', function()
	map '<F6>ab'
	map '<F7>'
	map '<F7>a'
	map '<Plug>(which-key-test)'
	wk.setup()
	assert(mapping('<F6>').desc == 'Which-key prefix')
	assert(mapping('<F7>').desc == '<F7>')
	assert(vim.tbl_isempty(mapping '<Plug>'))
end)

test('refresh discovers added and deleted mappings', function()
	wk.setup()
	map '<F8>a'
	wk.refresh()
	assert(mapping('<F8>').desc == 'Which-key prefix')
	vim.keymap.del('n', '<F8>a', { buffer = true })
	wk.refresh()
	assert(vim.tbl_isempty(mapping '<F8>'))
end)

test('setup and disable preserve externally replaced triggers', function()
	map '<F6>a'
	wk.setup()
	wk.setup()
	map('<F6>', { desc = 'User replacement' })
	wk.disable()
	assert(mapping('<F6>').desc == 'User replacement')
	assert(#vim.api.nvim_get_autocmds { event = 'SafeState', pattern = '*' } == 0)
end)

test('global exact mappings are not shadowed', function()
	vim.keymap.set('n', '<F9>', '<Nop>', { desc = 'Global exact' })
	map '<F9>x'
	wk.setup()
	assert(mapping('<F9>').desc == 'Global exact' and mapping('<F9>').buffer == 0)
	vim.keymap.del('n', '<F9>')
end)

test('special keys, literal angle brackets and Unicode roots', function()
	map '<M-j>x'
	map '你a'
	map '<lt>x'
	wk.setup()
	assert(mapping('<M-j>').desc == 'Which-key prefix')
	assert(mapping('你').desc == 'Which-key prefix')
	assert(mapping('<lt>').desc == 'Which-key prefix')
end)

test('only requested modes receive triggers', function()
	vim.keymap.set({ 'n', 'x', 'i', 'o', 'c', 't' }, '<F10>a', '<Nop>', { buffer = true })
	wk.setup { modes = { 'x' } }
	assert(mapping('<F10>', 'x').desc == 'Which-key prefix')
	for _, m in ipairs { 'n', 'i', 'o', 'c', 't' } do
		assert(vim.tbl_isempty(mapping('<F10>', m)))
	end
end)

test('native count, register, macro and operator entry points remain unmapped', function()
	for _, lhs in ipairs { '1a', '"x', 'da', 'ca', 'ya', 'ra', 'qa', '@a' } do
		map(lhs)
	end
	wk.setup()
	for _, lhs in ipairs { '1', '"', 'd', 'c', 'y', 'r', 'q', '@' } do
		assert(vim.tbl_isempty(mapping(lhs)))
	end
end)

test('wiped buffers release their triggers and setup remains usable', function()
	map '<F6>a'
	wk.setup()
	local buf = vim.api.nvim_get_current_buf()
	vim.cmd.enew()
	vim.api.nvim_buf_delete(buf, { force = true })
	wk.refresh()
	wk.disable()
	wk.setup()
end)

test('register, unregister, and get_menu manage programmatic specs', function()
	local spec = { title = 'Demo', groups = {} }
	wk.register('demo', spec)
	assert(wk.get_menu('demo') == spec)
	wk.unregister('demo')
	assert(wk.get_menu('demo') == nil)
end)

test('format_menu handles wide columns, narrow stacking, Unicode, tiny clamp, pagination, and live labels', function()
	local model = {
		title = function(ctx)
			return 'Commit (' .. ctx.branch .. ')'
		end,
		arguments = {
			{ key = '-a', kind = 'switch', label = 'Stage all', value = true },
			{ key = '-n', kind = 'switch', label = 'No verify', value = false },
			{ key = '=A', kind = 'option', label = 'Author', value = 'Ada' },
		},
		groups = {
			{
				title = 'Create',
				items = {
					{ key = 'c', label = 'Commit changes' },
					{ key = '日本語', label = 'Unicode ✓' },
				},
			},
			{
				title = 'Edit HEAD',
				items = {
					{
						key = 'e',
						label = function(ctx)
							return 'Extend ' .. ctx.branch
						end,
					},
					{ key = 'r', label = 'Reword' },
				},
			},
		},
	}
	local ctx = { branch = 'main' }

	local wide = wk.format_menu(model, ctx, 120)
	assert(wide.columns_used >= 2, 'wide menu should flow into columns')
	local wide_text = table.concat(wide.lines, '\n')
	assert(wide.lines[1]:find('Commit (main)', 1, true))
	assert(wide_text:find('Arguments', 1, true))
	assert(wide_text:find('[x] Stage all', 1, true))
	assert(wide_text:find('[ ] No verify', 1, true))
	assert(wide_text:find('Ada', 1, true))
	assert(wide_text:find('Extend main', 1, true))

	-- Unicode key alignment in Create group.
	local c_line, u_line
	for _, line in ipairs(wide.lines) do
		if line:find('Commit changes', 1, true) then
			c_line = line
		end
		if line:find('Unicode', 1, true) then
			u_line = line
		end
	end
	assert(c_line and u_line)
	local c_col = vim.fn.strdisplaywidth(c_line:sub(1, c_line:find('Commit changes', 1, true) - 1))
	local u_col = vim.fn.strdisplaywidth(u_line:sub(1, u_line:find('Unicode', 1, true) - 1))
	assert(c_col == u_col, ('unicode alignment mismatch: %d vs %d'):format(c_col, u_col))

	-- Narrow stacks vertically with Arguments before action groups.
	local narrow = wk.format_menu(model, ctx, 32)
	assert(narrow.columns_used == 1)
	local nt = table.concat(narrow.lines, '\n')
	assert(nt:find('Arguments', 1, true) < nt:find('Create', 1, true))
	assert(nt:find('Create', 1, true) < nt:find('Edit HEAD', 1, true))

	-- Tiny truncation never emits highlight into the 3-byte ellipsis.
	local trunc = wk.format_menu({ title = 'CommitTitle', groups = {} }, ctx, 7)
	assert(trunc.lines[1] == 'Commit…', trunc.lines[1])
	for _, hl in ipairs(trunc.highlights) do
		assert(hl[2] >= 0 and hl[3] <= 6, 'highlight sliced into ellipsis: ' .. vim.inspect(hl))
	end

	-- Pagination splits tall menus into multiple pages.
	local paged = wk.format_menu(model, ctx, 60, { max_rows = 3, page = 2 })
	assert(paged.pages >= 2 and paged.page == 2)
	assert(paged.lines[1]:find('[2/', 1, true), paged.lines[1])
end)

test('open handles switch toggles, option input+reopen, multi-key chords, submenu+<BS>, and cancel', function()
	local state_val = { flag = false, opt = nil }
	local ran = {}
	local sub = {
		title = 'Sub',
		groups = {
			{
				title = 'Sub actions',
				items = {
					{
						key = 'x',
						label = 'Sub act',
						run = function()
							ran[#ran + 1] = 'sub'
						end,
					},
				},
			},
		},
	}
	local spec = {
		title = 'Demo',
		prefix = '!',
		arguments = {
			{
				key = '-f',
				kind = 'switch',
				label = 'Force',
				value = function()
					return state_val.flag
				end,
				on_toggle = function()
					state_val.flag = not state_val.flag
				end,
			},
			{
				key = '=a',
				kind = 'option',
				label = 'Author',
				prompt = 'Author\nname',
				value = function()
					return state_val.opt
				end,
				on_set = function(v)
					state_val.opt = v ~= '' and v or nil
				end,
			},
		},
		groups = {
			{
				title = 'Actions',
				items = {
					{
						key = 'gr',
						label = 'Refresh',
						run = function()
							ran[#ran + 1] = 'gr'
						end,
					},
					{
						key = '<S-Tab>',
						label = 'Cycle',
						run = function()
							ran[#ran + 1] = 'stab'
						end,
					},
					{ key = 's', label = 'Submenu', submenu = sub },
				},
			},
		},
	}

	local buf = vim.api.nvim_get_current_buf()
	local maps_before = #vim.api.nvim_buf_get_keymap(buf, 'n')

	-- Self-prefix is a no-op; -f toggles switch; gr runs chord action.
	vim.api.nvim_feedkeys(vim.keycode '!-fgr', 't', false)
	wk.open(spec)
	assert(state_val.flag == true, 'switch toggle should fire')
	assert(ran[1] == 'gr', 'multi-key chord gr should run')

	-- Submenu + <BS> returns to parent, then <S-Tab> runs.
	vim.api.nvim_feedkeys(vim.keycode 's<BS><S-Tab>', 't', false)
	wk.open(spec)
	assert(ran[2] == 'stab', 'submenu+<BS> then <S-Tab> should work')

	-- Unbound q closes cleanly without running anything.
	vim.api.nvim_feedkeys(vim.keycode 'q', 't', false)
	wk.open(spec)
	assert(#ran == 2)

	-- Option prompts single-line, sets value, and reopens menu.
	local orig_input = vim.ui.input
	local seen_prompt
	vim.ui.input = function(opts, cb)
		seen_prompt = opts.prompt
		cb 'Ada'
	end
	vim.api.nvim_feedkeys(vim.keycode '=a', 't', false)
	wk.open(spec)
	assert(seen_prompt and not seen_prompt:find('\n', 1, true), 'option prompt must be single-line')
	assert(state_val.opt == 'Ada')
	-- Wait for scheduled reopen, then cancel it with <Esc>.
	vim.api.nvim_feedkeys(vim.keycode '<Esc>', 't', false)
	vim.wait(100)
	vim.ui.input = orig_input

	-- Zero buffer-local keymaps leaked onto buffer.
	assert(#vim.api.nvim_buf_get_keymap(buf, 'n') == maps_before, 'menu must not leak buffer keymaps')
end)

if #failures > 0 then
	error(table.concat(failures, '\n'))
end
