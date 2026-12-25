-- Registry-driven `?` help popup for Better Git buffers (Stage 1).
local M = {}
local api = vim.api
local ns = api.nvim_create_namespace 'better-git-help'

local group_order = {
	'Navigation',
	'Folding',
	'Actions',
	'Views',
	'General',
}

---@param entries table[]
---@return string[] lines
---@return table[] highlights { row, start_col, end_col, hl }
function M.format_entries(entries)
	local grouped = {}
	local order = {}
	for _, g in ipairs(group_order) do
		grouped[g] = {}
	end
	for _, entry in ipairs(entries) do
		local g = entry.group or 'General'
		if not grouped[g] then
			grouped[g] = {}
			order[#order + 1] = g
		end
		grouped[g][#grouped[g] + 1] = entry
	end
	local all_groups = {}
	for _, g in ipairs(group_order) do
		all_groups[#all_groups + 1] = g
	end
	for _, g in ipairs(order) do
		all_groups[#all_groups + 1] = g
	end

	local lines = { 'Better Git keys (press q, <Esc>, or ? to close)', '' }
	local hls = { { 0, 0, #lines[1], 'BetterGitHelpGroup' } }
	for _, g in ipairs(all_groups) do
		local list = grouped[g]
		if list and #list > 0 then
			local row = #lines
			lines[row + 1] = g
			hls[#hls + 1] = { row, 0, #g, 'BetterGitHelpGroup' }
			for _, item in ipairs(list) do
				local key = item.lhs
				local pad = math.max(1, 10 - vim.fn.strdisplaywidth(key))
				local line = '  ' .. key .. string.rep(' ', pad) .. item.desc
				local item_row = #lines
				lines[item_row + 1] = line
				hls[#hls + 1] = { item_row, 2, 2 + #key, 'BetterGitHelpKey' }
			end
			lines[#lines + 1] = ''
		end
	end
	return lines, hls
end

---@param source_buf integer
---@return integer? win
---@return integer? buf
function M.open(source_buf)
	require('better_git.highlights').ensure()
	local entries = require('better_git.registry').get(source_buf)
	local lines, hls = M.format_entries(entries)
	local width = 48
	for _, line in ipairs(lines) do
		width = math.max(width, vim.fn.strdisplaywidth(line) + 2)
	end
	width = math.min(width, math.max(20, vim.o.columns - 4))
	local height = math.min(#lines, math.max(6, vim.o.lines - 4))

	local buf = api.nvim_create_buf(false, true)
	vim.bo[buf].buftype = 'nofile'
	vim.bo[buf].bufhidden = 'wipe'
	vim.bo[buf].buflisted = false
	vim.bo[buf].swapfile = false
	vim.bo[buf].filetype = 'bettergithelp'
	api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	for _, hl in ipairs(hls) do
		api.nvim_buf_set_extmark(buf, ns, hl[1], hl[2], { end_col = hl[3], hl_group = hl[4] })
	end
	vim.bo[buf].modifiable = false

	local row = math.max(0, math.floor((vim.o.lines - height - 2) / 2))
	local col = math.max(0, math.floor((vim.o.columns - width - 2) / 2))
	local win = api.nvim_open_win(buf, true, {
		relative = 'editor',
		width = width,
		height = height,
		row = row,
		col = col,
		style = 'minimal',
		border = 'rounded',
		title = ' Better Git Help ',
		title_pos = 'center',
	})
	vim.wo[win].wrap = false

	local function close()
		if api.nvim_win_is_valid(win) then
			api.nvim_win_close(win, true)
		end
	end
	for _, key in ipairs { 'q', '<Esc>', '?' } do
		vim.keymap.set('n', key, close, { buffer = buf, silent = true, nowait = true, desc = 'Close help popup' })
	end
	return win, buf
end

return M
