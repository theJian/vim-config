-- Show continuations of mapped prefixes in Normal and Visual modes.
--
-- Call setup() after defining bindings, as in init.lua. It keeps per-buffer,
-- per-mode indexes of global and local mappings and owns buffer-local triggers
-- for eligible roots without exact mappings. Binding actions belong to
-- lua/keymaps.lua and their defining modules; native mapping timeouts control
-- the hint delay configured in lua/options.lua.
--
-- A trigger shows a panel without taking focus and reads continuation keys.
-- Completed input returns to native mapping resolution with its trigger detached
-- to prevent recursion. SafeState restores triggers after resolution finishes;
-- context changes cancel an open panel.
--
-- show(prefix) handles a prefix explicitly, refresh() rediscovers mappings, and
-- disable() releases owned resources. See :help better-start-nvim-which-key for
-- options, trigger exclusions, and input semantics.
local M = {}
local api, fn = vim.api, vim.fn
local defaults = {
	modes = { 'n', 'x' },
	groups = {},
	max_height = 12,
	min_column_width = 30,
	page_down = '<C-d>',
	page_up = '<C-u>',
}
local state = { caches = {}, generation = 0 }
local menus = {}
local ns = api.nvim_create_namespace 'native-which-key'
local replay

local function raw(lhs)
	-- getcharstr() and keytrans() use literal UTF-8. vim.keycode() escapes
	-- each 0x80 byte as K_SPECIAL KS_SPECIAL KE_FILLER for the typeahead buffer.
	return (vim.keycode(lhs):gsub('\128\254X', '\128'))
end

-- A modifier prefix and its following key are one token, as are UTF-8 characters.
local function tokens(keys)
	local result, i = {}, 1
	while i <= #keys do
		local start = i
		if keys:byte(i) == 128 and keys:byte(i + 1) == 252 then
			i = i + 3
		end
		local byte = keys:byte(i)
		if not byte then
			break
		end
		i = i + (byte == 128 and 3 or byte < 192 and 1 or byte < 224 and 2 or byte < 240 and 3 or 4)
		result[#result + 1] = keys:sub(start, i - 1)
	end
	return result
end

local function mode()
	local current = api.nvim_get_mode().mode
	if current == 'n' or current == 'nt' or current == 'ntT' then
		return 'n'
	elseif current == 'v' or current == 'V' or current == '\22' then
		return 'x'
	end
end

local function hide()
	if state.win and api.nvim_win_is_valid(state.win) then
		api.nvim_win_close(state.win, true)
	end
	state.win = nil
end

local function cancel()
	local active = state.active
	if active and not active.cancelled then
		active.cancelled = true
		-- Wake a blocked getchar without consuming the next real input key.
		if active.reading then
			api.nvim_feedkeys(raw '<Esc>', 'ni', false)
		end
	end
	hide()
end

local function detach(buf, mapping_mode, only_key)
	local cache = state.caches[buf]
	if not cache or not api.nvim_buf_is_valid(buf) then
		return
	end
	for _, m in ipairs(mapping_mode and { mapping_mode } or state.opts.modes) do
		local index = cache[m]
		if index then
			for _, map in ipairs(api.nvim_buf_get_keymap(buf, m)) do
				local key = raw(map.lhs)
				if (not only_key or key == only_key) and index.owned[key] and map.callback == index.owned[key] then
					vim.keymap.del(m, map.lhs, { buffer = buf })
					index.owned[key] = nil
				end
			end
		end
	end
end

local function build(buf, mapping_mode)
	local maps = {}
	for _, list in ipairs { api.nvim_get_keymap(mapping_mode), api.nvim_buf_get_keymap(buf, mapping_mode) } do
		for _, map in ipairs(list) do
			local key = raw(map.lhs)
			if not key:find(raw '<Plug>', 1, true) and not key:find(raw '<SNR>', 1, true) then
				maps[key] = map
			end
		end
	end
	local root = { children = {}, count = 0 }
	for key, map in pairs(maps) do
		local node = root
		for _, token in ipairs(tokens(key)) do
			node.count = node.count + 1
			node.children[token] = node.children[token] or { children = {}, count = 0 }
			node = node.children[token]
		end
		node.count = node.count + 1
		node.map = map
	end
	return { root = root, owned = {} }
end

local function node_at(root, prefix)
	local node = root
	for _, token in ipairs(tokens(prefix)) do
		node = node.children[token]
		if not node then
			return
		end
	end
	return node
end

local function label(map)
	return map.desc or (map.rhs and map.rhs ~= '' and map.rhs) or 'Lua callback'
end

local function entries(node, prefix)
	local result = {}
	for key, child in pairs(node.children) do
		local group = state.groups[prefix .. key]
		result[#result + 1] = {
			key = fn.keytrans(key),
			text = child.map and label(child.map) or ('+ ' .. (group or (child.count .. ' mappings'))),
		}
	end
	table.sort(result, function(a, b)
		return a.key < b.key
	end)
	return result
end

local function fit(text, width)
	text = text:gsub('[\r\n\t]', ' ')
	if fn.strdisplaywidth(text) <= width then
		return text
	end
	local lo, hi = 0, fn.strchars(text)
	while lo < hi do
		local mid = math.ceil((lo + hi) / 2)
		if fn.strdisplaywidth(fn.strcharpart(text, 0, mid)) <= width - 1 then
			lo = mid
		else
			hi = mid - 1
		end
	end
	return fn.strcharpart(text, 0, lo) .. '…'
end

local function render(active, node)
	local items = entries(node, active.prefix)
	if #items == 0 or vim.o.lines < 5 or vim.o.columns < 10 then
		hide()
		return
	end
	local width = math.max(1, vim.o.columns - 2)
	local cols = math.max(1, math.floor(width / state.opts.min_column_width))
	cols = math.min(cols, #items)
	local cell = math.floor(width / cols)
	local rows = math.min(math.ceil(#items / cols), state.opts.max_height - 1, vim.o.lines - 4)
	local size = rows * cols
	local pages = math.ceil(#items / size)
	active.page = math.min(active.page or 1, pages)
	active.pages = pages
	active.down = not node.children[raw(state.opts.page_down)] and raw(state.opts.page_down) or nil
	active.up = not node.children[raw(state.opts.page_up)] and raw(state.opts.page_up) or nil
	local title = fn.keytrans(active.prefix)
	if state.groups[active.prefix] then
		title = title .. ' — ' .. state.groups[active.prefix]
	end
	if pages > 1 then
		title = title .. ('  [%d/%d]'):format(active.page, pages)
		if active.down then
			title = title .. '  ' .. state.opts.page_down .. ' next'
		end
		if active.up then
			title = title .. '  ' .. state.opts.page_up .. ' previous'
		end
	end
	local lines, highlights = { fit(title, width) }, {}
	for row = 1, rows do
		local line = ''
		for col = 1, cols do
			local item = items[(active.page - 1) * size + (col - 1) * rows + row]
			if item then
				local text = fit(item.key .. '  ' .. item.text, cell - 2)
				highlights[#highlights + 1] = { row, #line, #line + math.min(#item.key, #text) }
				line = line .. text .. string.rep(' ', cell - fn.strdisplaywidth(text))
			end
		end
		lines[#lines + 1] = line
	end
	if not state.buf or not api.nvim_buf_is_valid(state.buf) then
		state.buf = api.nvim_create_buf(false, true)
		vim.bo[state.buf].bufhidden = 'hide'
		vim.bo[state.buf].filetype = 'which-key'
	end
	api.nvim_buf_set_lines(state.buf, 0, -1, false, lines)
	api.nvim_buf_clear_namespace(state.buf, ns, 0, -1)
	api.nvim_buf_set_extmark(state.buf, ns, 0, 0, { end_row = 1, hl_group = 'Title' })
	for _, hl in ipairs(highlights) do
		api.nvim_buf_set_extmark(state.buf, ns, hl[1], hl[2], { end_col = hl[3], hl_group = 'Special' })
	end
	local config = {
		relative = 'editor',
		row = math.max(0, vim.o.lines - #lines - math.max(1, vim.o.cmdheight) - 1),
		col = 1,
		width = width,
		height = #lines,
		style = 'minimal',
		focusable = false,
		border = 'none',
		zindex = 60,
		noautocmd = true,
	}
	if state.win and api.nvim_win_is_valid(state.win) then
		api.nvim_win_set_config(state.win, config)
	else
		state.win = api.nvim_open_win(state.buf, false, config)
		vim.wo[state.win].winhighlight = 'Normal:NormalFloat'
		vim.wo[state.win].wrap = false
	end
	vim.cmd.redraw()
end

local function attach(buf, mapping_mode, index)
	for key, child in pairs(index.root.children) do
		-- Counts, registers, operators and cancellation keep their native entry points.
		local unsafe = key:match '^[0-9"\27]$' or key == raw '<C-c>' or (mapping_mode == 'n' and key:match '^[dcyrq@]$')
		if not child.map and next(child.children) and not unsafe then
			local callback = function()
				if api.nvim_get_mode().mode:match '^ni' then
					-- A <C-o> command returns to Insert when this callback finishes.
					replay {
						buf = buf,
						mode = mapping_mode,
						prefix = key,
						count = vim.v.count,
						register = vim.v.register,
						temporary = true,
					}
					return
				end
				M.show(fn.keytrans(key))
			end
			vim.keymap.set(mapping_mode, fn.keytrans(key), callback, {
				buffer = buf,
				silent = true,
				desc = 'Which-key prefix',
			})
			index.owned[key] = callback
		end
	end
end

-- Reindex current-buffer mappings and replace owned triggers; no-op when disabled.
-- An active panel or native replay defers the refresh until it can safely run.
function M.refresh()
	if not state.enabled then
		return
	end
	if state.replaying or state.active then
		state.pending = true
		return
	end
	local buf = api.nvim_get_current_buf()
	if buf == state.buf then
		return
	end
	detach(buf)
	local cache = {}
	state.caches[buf] = cache
	for _, m in ipairs(state.opts.modes) do
		cache[m] = build(buf, m)
		attach(buf, m, cache[m])
	end
	state.pending = false
end

local function request_refresh()
	if state.queued then
		return
	end
	state.queued = true
	local generation = state.generation
	vim.schedule(function()
		if state.generation == generation then
			state.queued = false
			M.refresh()
		end
	end)
end

replay = function(active)
	detach(active.buf, active.mode, tokens(active.prefix)[1])
	state.replaying = true
	local context = (active.register ~= '"' and '"' .. active.register or '')
	-- An empty expression prompt reuses the expression already entered by the user.
	if active.register == '=' then
		context = context .. raw '<CR>'
	end
	context = context .. (active.count > 0 and tostring(active.count) or '')
	-- SafeState reinstalls triggers only after Neovim finishes resolving the input.
	local encoded_prefix = vim.keycode(fn.keytrans(active.prefix))
	api.nvim_feedkeys((active.temporary and raw '<C-o>' or '') .. context .. encoded_prefix, 'mi', false)
end

-- Handle a prefix in Vim key notation (e.g. '<leader>p'), waiting for continuation
-- keys as needed. Feed completed input to native mappings; return no selection.
-- No-op when disabled, another panel is active, or the current mode is unsupported.
function M.show(prefix)
	local mapping_mode = mode()
	if not state.enabled or state.active or not vim.tbl_contains(state.opts.modes, mapping_mode) then
		return
	end
	local active = {
		buf = api.nvim_get_current_buf(),
		win = api.nvim_get_current_win(),
		mode = mapping_mode,
		prefix = raw(prefix),
		count = vim.v.count,
		register = vim.v.register,
		page = 1,
	}
	state.replaying = false
	M.refresh()
	state.active = active
	local ok, err = xpcall(function()
		local root = state.caches[active.buf][mapping_mode].root
		while not active.cancelled do
			local node = node_at(root, active.prefix)
			if not node or node.map or not next(node.children) or fn.reg_executing() ~= '' then
				break
			end
			-- Drain already typed keys before rendering; fast mappings never flash a panel.
			local key = fn.getcharstr(0)
			if key == '' then
				render(active, node)
				active.reading = true
				key = fn.getcharstr()
				active.reading = false
			end
			if active.cancelled or key == raw '<Esc>' or key == raw '<C-c>' then
				active.cancel_key = not active.cancelled and key or nil
				active.cancelled = true
				break
			end
			if active.pages and active.pages > 1 and (key == active.down or key == active.up) then
				active.page = (active.page - 1 + (key == active.down and 1 or -1)) % active.pages + 1
			else
				active.prefix = active.prefix .. key
				active.page, active.pages = 1, nil
			end
		end
	end, debug.traceback)
	hide()
	state.active = nil
	if not ok then
		active.cancelled = true
		-- CTRL-C interrupts getchar with an error; it is cancellation, not a failure.
		if tostring(err):find('Keyboard interrupt', 1, true) or tostring(err):find('Vim:Interrupt', 1, true) then
			-- getchar consumes the interrupt; also leave Visual mode as native CTRL-C would.
			active.cancel_key = raw '<Esc>'
		else
			vim.notify('Which-key: ' .. tostring(err), vim.log.levels.ERROR)
		end
	end
	if not active.cancelled and state.enabled and api.nvim_get_current_buf() == active.buf then
		replay(active)
	else
		if active.cancel_key and api.nvim_get_current_buf() == active.buf then
			api.nvim_feedkeys(active.cancel_key, 'ni', false)
		end
		if state.pending then
			request_refresh()
		end
	end
end

-- Cancel input and remove owned triggers, autocommands, and scratch resources.
-- Preserve mappings that have replaced an owned trigger.
function M.disable()
	cancel()
	for buf in pairs(state.caches) do
		detach(buf)
	end
	if state.augroup then
		api.nvim_del_augroup_by_id(state.augroup)
	end
	if state.buf and api.nvim_buf_is_valid(state.buf) then
		api.nvim_buf_delete(state.buf, { force = true })
	end
	state = { caches = {}, generation = state.generation + 1 }
end

-- Replace any previous setup; opts overrides defaults above. See the help for
-- option details. Only n (Normal) and x (Visual) modes are supported; invalid
-- modes or panel dimensions raise an error.
function M.setup(opts)
	M.disable()
	state.opts = vim.tbl_deep_extend('force', defaults, opts or {})
	assert(state.opts.max_height >= 2 and state.opts.min_column_width >= 8, 'Invalid which-key panel dimensions')
	for _, m in ipairs(state.opts.modes) do
		assert(m == 'n' or m == 'x', 'Which-key supports n and x modes')
	end
	state.groups = {}
	for key, name in pairs(state.opts.groups) do
		state.groups[raw(key)] = name
	end
	state.enabled = true
	state.augroup = api.nvim_create_augroup('NativeWhichKey', { clear = true })
	api.nvim_create_autocmd(
		{ 'VimEnter', 'BufEnter', 'FileType', 'LspAttach', 'LspDetach', 'SourcePost', 'PackChanged' },
		{
			group = state.augroup,
			callback = request_refresh,
		}
	)
	api.nvim_create_autocmd('SafeState', {
		group = state.augroup,
		callback = function()
			if state.replaying then
				state.replaying = false
				M.refresh()
			end
		end,
	})
	api.nvim_create_autocmd({ 'BufLeave', 'WinLeave', 'TabLeave' }, { group = state.augroup, callback = cancel })
	api.nvim_create_autocmd('ModeChanged', {
		group = state.augroup,
		callback = function()
			if state.active and mode() ~= state.active.mode then
				cancel()
			end
		end,
	})
	api.nvim_create_autocmd('VimResized', {
		group = state.augroup,
		callback = function()
			local active = state.active
			if active and not active.cancelled then
				if active.render_fn then
					active.render_fn()
				else
					local node = node_at(state.caches[active.buf][active.mode].root, active.prefix)
					if node then
						render(active, node)
					end
				end
			end
		end,
	})
	api.nvim_create_autocmd('BufWipeout', {
		group = state.augroup,
		callback = function(ev)
			state.caches[ev.buf] = nil
		end,
	})
	M.refresh()
end

-- Programmatic grouped and transient floating menus.

local function dw(text)
	return fn.strdisplaywidth(text or '')
end

local function clean_text(val, ctx)
	if type(val) == 'function' then
		local ok, res = pcall(val, ctx)
		val = ok and res or ''
	end
	return (tostring(val or ''):gsub('[\r\n\t]', ' '))
end

local function truncate_display(text, max_width)
	if max_width <= 0 then
		return '', 0
	end
	if dw(text) <= max_width then
		return text, #text
	end
	local ellipsis = '…'
	local limit = max_width - dw(ellipsis)
	if limit <= 0 then
		return ellipsis, 0
	end
	local chars = fn.strchars(text)
	local out = ''
	local cur_w = 0
	for i = 0, chars - 1 do
		local ch = fn.strcharpart(text, i, 1)
		local cw = dw(ch)
		if cur_w + cw > limit then
			break
		end
		out = out .. ch
		cur_w = cur_w + cw
	end
	return out .. ellipsis, #out
end

local function format_menu_row(item, key_width, ctx)
	local key = clean_text(item.key, ctx)
	local lbl = clean_text(item.label or item.desc, ctx)
	local indent = '  '
	local pad = string.rep(' ', math.max(2, key_width - dw(key) + 2))
	local text = indent .. key .. pad
	local hls = { { #indent, #indent + #key, 'Special' } }

	if item.kind == 'switch' then
		local on = type(item.value) == 'function' and item.value(ctx) or item.value
		local active = on == true
		local badge = active and '[x]' or '[ ]'
		local bstart = #text
		text = text .. badge .. ' ' .. lbl
		hls[#hls + 1] = { bstart, bstart + #badge, active and 'DiagnosticOk' or 'Comment' }
	elseif item.kind == 'option' then
		local val = type(item.value) == 'function' and item.value(ctx) or item.value
		text = text .. lbl
		if val ~= nil and tostring(val) ~= '' then
			local vtext = clean_text(val, ctx)
			local vstart = #text + 2
			text = text .. '  ' .. vtext
			hls[#hls + 1] = { vstart, vstart + #vtext, 'String' }
		else
			local etext = clean_text(item.empty_label or '(unset)', ctx)
			local vstart = #text + 2
			text = text .. '  ' .. etext
			hls[#hls + 1] = { vstart, vstart + #etext, 'Comment' }
		end
	else
		text = text .. lbl
	end

	return {
		text = text,
		width = dw(text),
		hls = hls,
	}
end

local function build_menu_block(title, items, ctx)
	local key_width = 2
	for i = 1, #items do
		local kw = dw(clean_text(items[i].key, ctx))
		if kw > key_width then
			key_width = kw
		end
	end
	local clean_title = clean_text(title, ctx)
	local rows = {
		{
			text = clean_title,
			width = dw(clean_title),
			hls = { { 0, #clean_title, 'Title' } },
		},
	}
	local max_w = dw(clean_title)
	for i = 1, #items do
		local row = format_menu_row(items[i], key_width, ctx)
		if row.width > max_w then
			max_w = row.width
		end
		rows[#rows + 1] = row
	end
	return {
		rows = rows,
		width = max_w,
		height = #rows,
	}
end

local function pack_menu_bands(blocks, usable_width, col_gap)
	local bands = {}
	local band = {}
	local band_w = 0
	for i = 1, #blocks do
		local blk = blocks[i]
		if #band == 0 then
			band[1] = blk
			band_w = blk.width
		elseif band_w + col_gap + blk.width <= usable_width then
			band[#band + 1] = blk
			band_w = band_w + col_gap + blk.width
		else
			bands[#bands + 1] = band
			band = { blk }
			band_w = blk.width
		end
	end
	if #band > 0 then
		bands[#bands + 1] = band
	end
	return bands
end

-- Pure layout helper for programmatic grouped menus.
-- Returns { lines, highlights, pages, page, columns_used, width }.
function M.format_menu(spec, ctx, width, opts)
	opts = opts or {}
	local cfg = state.opts or defaults
	local col_gap = 3
	local usable = math.max(1, math.floor(tonumber(width) or math.max(1, vim.o.columns - 2)))
	local max_rows = opts.max_rows
		or math.max(1, math.min(cfg.max_height - 1, math.max(1, vim.o.lines - math.max(1, vim.o.cmdheight) - 3)))

	local blocks = {}
	if spec.arguments and #spec.arguments > 0 then
		blocks[#blocks + 1] = build_menu_block('Arguments', spec.arguments, ctx)
	end
	local groups = spec.groups or {}
	for i = 1, #groups do
		local g = groups[i]
		if g.items and #g.items > 0 then
			blocks[#blocks + 1] = build_menu_block(g.title or 'Actions', g.items, ctx)
		end
	end

	local bands = pack_menu_bands(blocks, usable, col_gap)
	local columns_used = 1
	local body_lines = {}
	local body_hls = {}

	for b = 1, #bands do
		local band = bands[b]
		if #band > columns_used then
			columns_used = #band
		end
		if b > 1 then
			body_lines[#body_lines + 1] = ''
		end
		local band_h = 0
		for c = 1, #band do
			if band[c].height > band_h then
				band_h = band[c].height
			end
		end
		for r = 1, band_h do
			local line = ''
			local row_idx = #body_lines -- 0-indexed within body
			for c = 1, #band do
				local blk = band[c]
				local cell = blk.rows[r]
				local offset = #line
				local ctext = cell and cell.text or ''
				line = line .. ctext
				if cell then
					for h = 1, #cell.hls do
						local hl = cell.hls[h]
						local sc = offset + hl[1]
						local ec = offset + hl[2]
						if ec > sc then
							body_hls[#body_hls + 1] = { row_idx, sc, ec, hl[3] }
						end
					end
				end
				if c < #band then
					local pad_w = math.max(0, blk.width - dw(ctext)) + col_gap
					line = line .. string.rep(' ', pad_w)
				end
			end
			body_lines[#body_lines + 1] = line
		end
	end

	local pages = math.max(1, math.ceil(#body_lines / max_rows))
	local page = math.max(1, math.min(opts.page or 1, pages))
	local first_row = (page - 1) * max_rows
	local last_row = math.min(#body_lines, first_row + max_rows)

	local title = clean_text(spec.title or 'Menu', ctx)
	if opts.pending_prefix and opts.pending_prefix ~= '' then
		title = title .. '  ' .. fn.keytrans(opts.pending_prefix) .. '…'
	end
	local title_hls = { { 0, #title, 'Title' } }
	local hint_parts = {}
	if pages > 1 then
		hint_parts[#hint_parts + 1] = ('[%d/%d]'):format(page, pages)
		hint_parts[#hint_parts + 1] = cfg.page_down .. ' next'
		hint_parts[#hint_parts + 1] = cfg.page_up .. ' previous'
	end
	if opts.has_parent then
		hint_parts[#hint_parts + 1] = '<BS> back'
	end
	if #hint_parts > 0 then
		local hint = table.concat(hint_parts, '  ')
		if usable >= dw(title) + 3 + dw(hint) then
			local gap = string.rep(' ', math.max(3, usable - dw(title) - dw(hint)))
			local hstart = #title + #gap
			title = title .. gap .. hint
			title_hls[#title_hls + 1] = { hstart, #title, 'Comment' }
		end
	end

	if dw(title) > usable then
		local kept
		title, kept = truncate_display(title, usable)
		local clamped = {}
		for i = 1, #title_hls do
			local sc = math.max(0, math.min(title_hls[i][1], kept))
			local ec = math.max(sc, math.min(title_hls[i][2], kept))
			if ec > sc then
				clamped[#clamped + 1] = { sc, ec, title_hls[i][3] }
			end
		end
		title_hls = clamped
	end

	local lines = { title }
	local highlights = {}
	for i = 1, #title_hls do
		highlights[#highlights + 1] = { 0, title_hls[i][1], title_hls[i][2], title_hls[i][3] }
	end

	for i = first_row + 1, last_row do
		local line, kept = truncate_display(body_lines[i], usable)
		local out_row = #lines
		lines[out_row + 1] = line
		local src_row = i - 1
		for h = 1, #body_hls do
			local hl = body_hls[h]
			if hl[1] == src_row then
				local sc = math.max(0, math.min(hl[2], kept))
				local ec = math.max(sc, math.min(hl[3], kept))
				if ec > sc then
					highlights[#highlights + 1] = { out_row, sc, ec, hl[4] }
				end
			end
		end
	end

	return {
		lines = lines,
		highlights = highlights,
		pages = pages,
		page = page,
		columns_used = columns_used,
		width = usable,
	}
end

local function build_menu_trie(spec)
	local root = { children = {}, count = 0 }
	local function add_items(list)
		if not list then
			return
		end
		for i = 1, #list do
			local item = list[i]
			if item.key and item.key ~= '' then
				local node = root
				for _, tok in ipairs(tokens(raw(item.key))) do
					node.count = node.count + 1
					node.children[tok] = node.children[tok] or { children = {}, count = 0 }
					node = node.children[tok]
				end
				node.count = node.count + 1
				node.item = item
			end
		end
	end
	add_items(spec.arguments)
	local groups = spec.groups or {}
	for i = 1, #groups do
		add_items(groups[i].items)
	end
	return root
end

local function resolve_menu_spec(spec_or_id, ctx)
	if type(spec_or_id) == 'string' then
		return menus[spec_or_id]
	elseif type(spec_or_id) == 'function' then
		return spec_or_id(ctx)
	elseif type(spec_or_id) == 'table' then
		return spec_or_id
	end
	return nil
end

local function render_menu_float(layout)
	local lines = layout.lines
	if #lines == 0 or vim.o.lines < 4 or vim.o.columns < 6 then
		hide()
		return
	end
	if not state.buf or not api.nvim_buf_is_valid(state.buf) then
		state.buf = api.nvim_create_buf(false, true)
		vim.bo[state.buf].bufhidden = 'hide'
		vim.bo[state.buf].filetype = 'which-key'
	end
	api.nvim_buf_set_lines(state.buf, 0, -1, false, lines)
	api.nvim_buf_clear_namespace(state.buf, ns, 0, -1)
	for i = 1, #layout.highlights do
		local hl = layout.highlights[i]
		api.nvim_buf_set_extmark(state.buf, ns, hl[1], hl[2], { end_col = hl[3], hl_group = hl[4] })
	end
	local config = {
		relative = 'editor',
		row = math.max(0, vim.o.lines - #lines - math.max(1, vim.o.cmdheight) - 1),
		col = 1,
		width = layout.width,
		height = #lines,
		style = 'minimal',
		focusable = false,
		border = 'none',
		zindex = 60,
		noautocmd = true,
	}
	if state.win and api.nvim_win_is_valid(state.win) then
		api.nvim_win_set_config(state.win, config)
	else
		state.win = api.nvim_open_win(state.buf, false, config)
		vim.wo[state.win].winhighlight = 'Normal:NormalFloat'
		vim.wo[state.win].wrap = false
	end
	vim.cmd.redraw()
end

-- Register a reusable programmatic menu spec under `id`.
function M.register(id, spec)
	assert(type(id) == 'string' and id ~= '', 'which_key menu id must be a non-empty string')
	assert(type(spec) == 'table' or type(spec) == 'function', 'which_key menu spec must be a table or function')
	menus[id] = spec
end

function M.unregister(id)
	menus[id] = nil
end

function M.get_menu(id)
	return menus[id]
end

-- Open a programmatic grouped/transient menu in which_key's non-focusable float.
-- Supports `-` switches (toggle & redraw in place), `=` options (hide -> vim.ui.input
-- -> update & reopen), nested submenus (`<BS>` returns), multi-key chords, live
-- title/label functions, and fast-chord draining via getcharstr(0).
function M.open(spec_or_id, opts)
	opts = opts or {}
	if state.active or fn.reg_executing() ~= '' then
		return
	end
	local cfg = state.opts or defaults
	local ctx = opts.ctx
	local spec = resolve_menu_spec(spec_or_id, ctx)
	if not spec then
		return
	end
	local stack = {}
	if opts.stack then
		for i = 1, #opts.stack do
			stack[i] = opts.stack[i]
		end
	end

	local active = {
		buf = api.nvim_get_current_buf(),
		win = api.nvim_get_current_win(),
		mode = mode() or 'n',
		page = opts.page or 1,
		cancelled = false,
	}
	local cur_spec = spec
	local cur_ctx = ctx
	local trie = build_menu_trie(cur_spec)
	local pending_tokens = {}
	local pending_action, pending_option

	local function draw()
		local width = math.max(1, vim.o.columns - 2)
		local prefix_str = table.concat(pending_tokens)
		local layout = M.format_menu(cur_spec, cur_ctx, width, {
			page = active.page,
			pending_prefix = prefix_str,
			has_parent = #stack > 0,
		})
		active.page = layout.page
		active.pages = layout.pages
		render_menu_float(layout)
		return layout
	end

	active.render_fn = draw
	state.active = active

	local ok, err = xpcall(function()
		local down_key = raw(cfg.page_down)
		local up_key = raw(cfg.page_up)
		local esc_key = raw '<Esc>'
		local ctrl_c = raw '<C-c>'
		local bs_key = raw '<BS>'
		local q_key = raw 'q'

		while not active.cancelled do
			local node = trie
			for i = 1, #pending_tokens do
				node = node and node.children[pending_tokens[i]] or nil
			end
			if not node then
				pending_tokens = {}
				node = trie
			end

			local key = fn.getcharstr(0)
			if key == '' then
				draw()
				active.reading = true
				key = fn.getcharstr()
				active.reading = false
			end

			if active.cancelled or key == esc_key or key == ctrl_c then
				active.cancelled = true
				break
			end
			if #pending_tokens == 0 and key == q_key and not node.children[q_key] then
				active.cancelled = true
				break
			end
			if key == bs_key then
				if #pending_tokens > 0 then
					table.remove(pending_tokens)
				elseif #stack > 0 then
					local parent = table.remove(stack)
					cur_spec = parent.spec
					cur_ctx = parent.ctx
					active.page = parent.page or 1
					trie = build_menu_trie(cur_spec)
				end
			elseif active.pages and active.pages > 1 and key == down_key and not node.children[down_key] then
				active.page = (active.page % active.pages) + 1
			elseif active.pages and active.pages > 1 and key == up_key and not node.children[up_key] then
				active.page = ((active.page - 2) % active.pages) + 1
			else
				local prefix_key = cur_spec.prefix and raw(cur_spec.prefix) or nil
				if #pending_tokens == 0 and prefix_key and key == prefix_key and not node.children[key] then
					-- Self-prefix is a safe no-op.
				else
					local child = node.children[key]
					if child then
						if child.item and not next(child.children) then
							local item = child.item
							pending_tokens = {}
							if item.kind == 'switch' then
								if type(item.on_toggle) == 'function' then
									item.on_toggle(cur_ctx)
								end
							elseif item.kind == 'option' then
								pending_option = {
									item = item,
									spec = cur_spec,
									ctx = cur_ctx,
									stack = stack,
									page = active.page,
								}
								break
							elseif item.submenu ~= nil then
								local next_spec = resolve_menu_spec(item.submenu, cur_ctx)
								if next_spec then
									stack[#stack + 1] = { spec = cur_spec, ctx = cur_ctx, page = active.page }
									cur_spec = next_spec
									active.page = 1
									trie = build_menu_trie(cur_spec)
								end
							else
								pending_action = { item = item, ctx = cur_ctx }
								break
							end
						elseif child.item and next(child.children) then
							-- Wait briefly? No, keep narrowing if more keys buffered; else execute exact match only when unambiguous.
							pending_tokens[#pending_tokens + 1] = key
						else
							pending_tokens[#pending_tokens + 1] = key
						end
					else
						-- If a parent node had an exact item match, treat unrelated input as reset.
						pending_tokens = {}
					end
				end
			end
		end
	end, debug.traceback)

	hide()
	state.active = nil

	if not ok then
		active.cancelled = true
		if not (tostring(err):find('Keyboard interrupt', 1, true) or tostring(err):find('Vim:Interrupt', 1, true)) then
			vim.notify('Which-key: ' .. tostring(err), vim.log.levels.ERROR)
		end
	end

	if pending_option then
		local po = pending_option
		local item = po.item
		local prompt = clean_text(item.prompt or item.label or item.key, po.ctx)
		if not prompt:match ':%s*$' then
			prompt = prompt .. ': '
		end
		local cur_val = type(item.value) == 'function' and item.value(po.ctx) or item.value
		vim.ui.input({
			prompt = prompt,
			default = cur_val and tostring(cur_val) or '',
		}, function(value)
			if value ~= nil and type(item.on_set) == 'function' then
				item.on_set(value, po.ctx)
			end
			vim.schedule(function()
				M.open(po.spec, { ctx = po.ctx, stack = po.stack, page = po.page })
			end)
		end)
		return
	end

	if pending_action then
		local pa = pending_action
		if type(pa.item.run) == 'function' then
			pa.item.run(pa.ctx)
		end
		return
	end

	if state.pending then
		request_refresh()
	end
end

return M
