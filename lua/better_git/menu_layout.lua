-- Responsive layout engine for Better Git transient menus.
-- Pure formatting module (no windows, buffers, or Git calls) so wide/narrow
-- column packing, Unicode alignment, and tiny-window clamping are directly testable.
local M = {}

local path_lib = require 'lib.path'

local COL_GAP = 3
local MIN_KEY_WIDTH = 2

local function dw(text)
	return vim.fn.strdisplaywidth(text or '')
end

local function clean(text)
	return path_lib.display(tostring(text or ''))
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
	local chars = vim.fn.strchars(text)
	local out = ''
	local cur_w = 0
	for i = 0, chars - 1 do
		local ch = vim.fn.strcharpart(text, i, 1)
		local cw = dw(ch)
		if cur_w + cw > limit then
			break
		end
		out = out .. ch
		cur_w = cur_w + cw
	end
	return out .. ellipsis, #out
end

local function format_row(entry, key_width)
	local key = clean(entry.key)
	local label = clean(entry.label)
	local indent = '  '
	local key_pad = string.rep(' ', math.max(2, key_width - dw(key) + 2))
	local hls = {}
	local text = indent .. key .. key_pad
	local key_start = #indent
	local key_end = key_start + #key
	hls[#hls + 1] = { key_start, key_end, entry.disabled and 'BetterGitMenuDisabled' or 'BetterGitMenuKey' }

	if entry.kind == 'switch' then
		local active = entry.value == true
		local badge = active and '[x]' or '[ ]'
		local badge_start = #text
		text = text .. badge .. ' '
		hls[#hls + 1] = { badge_start, badge_start + #badge, active and 'BetterGitMenuSwitchOn' or 'BetterGitMenuSwitchOff' }
		text = text .. label
	elseif entry.kind == 'option' then
		text = text .. label
		if entry.value ~= nil and entry.value ~= '' then
			local sep = '  '
			local val_text = clean(entry.value)
			local val_start = #text + #sep
			text = text .. sep .. val_text
			hls[#hls + 1] = { val_start, val_start + #val_text, 'BetterGitMenuOptionValue' }
		else
			local empty_text = clean(entry.empty_label or '(unset)')
			local sep = '  '
			local val_start = #text + #sep
			text = text .. sep .. empty_text
			hls[#hls + 1] = { val_start, val_start + #empty_text, 'BetterGitMenuDisabled' }
		end
	elseif entry.disabled then
		local lbl_start = #text
		text = text .. label
		hls[#hls + 1] = { lbl_start, #text, 'BetterGitMenuDisabled' }
		if entry.reason and entry.reason ~= '' then
			local reason_text = ' (' .. clean(entry.reason) .. ')'
			local r_start = #text
			text = text .. reason_text
			hls[#hls + 1] = { r_start, #text, 'BetterGitMenuReason' }
		end
	else
		text = text .. label
	end

	return {
		text = text,
		width = dw(text),
		hls = hls,
		item = entry.item or entry,
		interactive = entry.interactive ~= false,
	}
end

local function build_group_block(group_spec)
	local items = group_spec.items or {}
	local key_width = MIN_KEY_WIDTH
	for i = 1, #items do
		local kw = dw(clean(items[i].key))
		if kw > key_width then
			key_width = kw
		end
	end

	local title = clean(group_spec.title or '')
	local rows = {}
	local max_width = dw(title)

	rows[1] = {
		text = title,
		width = dw(title),
		hls = { { 0, #title, 'BetterGitMenuGroup' } },
		interactive = false,
	}

	for i = 1, #items do
		local row = format_row(items[i], key_width)
		if row.width > max_width then
			max_width = row.width
		end
		rows[#rows + 1] = row
	end

	return {
		title = title,
		rows = rows,
		width = max_width,
		height = #rows,
	}
end

local function pack_bands(blocks, usable_width)
	local bands = {}
	local cur_band = {}
	local cur_width = 0
	for i = 1, #blocks do
		local blk = blocks[i]
		if #cur_band == 0 then
			cur_band[1] = blk
			cur_width = blk.width
		elseif cur_width + COL_GAP + blk.width <= usable_width then
			cur_band[#cur_band + 1] = blk
			cur_width = cur_width + COL_GAP + blk.width
		else
			bands[#bands + 1] = cur_band
			cur_band = { blk }
			cur_width = blk.width
		end
	end
	if #cur_band > 0 then
		bands[#bands + 1] = cur_band
	end
	return bands
end

local function build_title_line(model, usable_width)
	local title = clean(model.title or 'Menu')
	local repo = model.repo and clean(model.repo) or ''
	local branch = model.branch and clean(model.branch) or ''

	local line = title
	local hls = { { 0, #title, 'BetterGitMenuTitle' } }
	if repo ~= '' then
		local start = #line + 2
		line = line .. '  ' .. repo
		hls[#hls + 1] = { start, #line, 'BetterGitMenuRepo' }
	end
	if branch ~= '' then
		local btext = '(' .. branch .. ')'
		local start = #line + 2
		line = line .. '  ' .. btext
		hls[#hls + 1] = { start, #line, 'BetterGitMenuBranch' }
	end

	local hint = model.hint
	if hint == nil then
		local parts = {}
		if model.has_args then
			parts[#parts + 1] = '<C-s> save'
			parts[#parts + 1] = '<C-r> reset'
		end
		if model.has_parent then
			parts[#parts + 1] = '<BS> back'
		end
		parts[#parts + 1] = '<Esc>/q close'
		hint = table.concat(parts, '  ')
	else
		hint = clean(hint)
	end

	if hint ~= '' and usable_width >= dw(line) + 3 + dw(hint) then
		local pad = string.rep(' ', math.max(3, usable_width - dw(line) - dw(hint)))
		local hstart = #line + #pad
		line = line .. pad .. hint
		hls[#hls + 1] = { hstart, #line, 'BetterGitMenuHint' }
	elseif dw(line) > usable_width then
		local kept_bytes
		line, kept_bytes = truncate_display(line, usable_width)
		local clamped = {}
		for i = 1, #hls do
			local sc = math.max(0, math.min(hls[i][1], kept_bytes))
			local ec = math.max(sc, math.min(hls[i][2], kept_bytes))
			if ec > sc then
				clamped[#clamped + 1] = { sc, ec, hls[i][3] }
			end
		end
		hls = clamped
	end

	return line, hls
end

---Render a transient menu model to buffer lines, highlights, and navigation grid.
---@param model table { title, repo?, branch?, hint?, arguments?, groups?, has_args?, has_parent? }
---@param width? integer Available window column width
---@return { lines: string[], highlights: table[], items: table[], height: integer, columns_used: integer }
function M.render(model, width)
	local usable_width = math.max(1, math.floor(tonumber(width) or 80))
	local blocks = {}

	local args = model.arguments or {}
	if #args > 0 then
		local arg_items = {}
		for i = 1, #args do
			local a = args[i]
			arg_items[#arg_items + 1] = {
				key = a.key,
				kind = a.kind,
				label = a.label,
				value = a.value,
				empty_label = a.empty_label,
				item = a.item or a,
				interactive = true,
			}
		end
		blocks[#blocks + 1] = build_group_block { title = 'Arguments', items = arg_items }
	end

	local groups = model.groups or {}
	for i = 1, #groups do
		local g = groups[i]
		if g.items and #g.items > 0 then
			blocks[#blocks + 1] = build_group_block(g)
		end
	end

	local bands = pack_bands(blocks, usable_width)
	local lines = {}
	local highlights = {}
	local interactive = {}
	local columns_used = 1

	local title_line, title_hls = build_title_line(model, usable_width)
	lines[1] = title_line
	for i = 1, #title_hls do
		highlights[#highlights + 1] = { 0, title_hls[i][1], title_hls[i][2], title_hls[i][3] }
	end

	local grid_row_base = 0
	for b = 1, #bands do
		local band = bands[b]
		if #band > columns_used then
			columns_used = #band
		end
		lines[#lines + 1] = ''
		local band_height = 0
		for c = 1, #band do
			if band[c].height > band_height then
				band_height = band[c].height
			end
		end

		for r = 1, band_height do
			local row_text = ''
			local row_idx = #lines -- 0-indexed for extmarks
			for c = 1, #band do
				local blk = band[c]
				local cell = blk.rows[r]
				local byte_offset = #row_text
				local cell_text = cell and cell.text or ''
				row_text = row_text .. cell_text

				if cell then
					for h = 1, #cell.hls do
						local hl = cell.hls[h]
						local sc = byte_offset + hl[1]
						local ec = byte_offset + hl[2]
						if ec > sc then
							highlights[#highlights + 1] = { row_idx, sc, ec, hl[3] }
						end
					end
					if cell.interactive then
						interactive[#interactive + 1] = {
							row = row_idx,
							col = byte_offset,
							end_col = byte_offset + #cell_text,
							grid_row = grid_row_base + r,
							grid_col = c,
							item = cell.item,
						}
					end
				end

				if c < #band then
					local pad_w = math.max(0, blk.width - dw(cell_text)) + COL_GAP
					row_text = row_text .. string.rep(' ', pad_w)
				end
			end
			lines[row_idx + 1] = row_text
		end
		grid_row_base = grid_row_base + band_height
	end

	-- Clamp every highlight range to valid byte bounds of its line.
	local safe_hls = {}
	for i = 1, #highlights do
		local hl = highlights[i]
		local line = lines[hl[1] + 1]
		if line then
			local sc = math.max(0, math.min(hl[2], #line))
			local ec = math.max(sc, math.min(hl[3], #line))
			if ec > sc then
				safe_hls[#safe_hls + 1] = { hl[1], sc, ec, hl[4] }
			end
		end
	end

	return {
		lines = lines,
		highlights = safe_hls,
		items = interactive,
		height = #lines,
		columns_used = #bands == 0 and 1 or columns_used,
	}
end

return M
