-- Shared special-buffer engine, native foldexpr, node tracking, navigation,
-- yank, and close helpers for Better Git views.
local M = {}
local api = vim.api

---@type table<integer, table>
local states = {}
---@type table<integer, table<string, any>>
local saved_win_opts = {}
local win_opts_augroup_ready = false

local managed_win_opts = {
	'wrap',
	'number',
	'relativenumber',
	'signcolumn',
	'foldenable',
	'foldmethod',
	'foldexpr',
	'foldtext',
	'foldlevel',
	'foldcolumn',
}

local function capture_normal_win_opts(win)
	if not api.nvim_win_is_valid(win) then
		return
	end
	local snap = {}
	for _, opt in ipairs(managed_win_opts) do
		snap[opt] = vim.wo[win][opt]
	end
	saved_win_opts[win] = snap
end

local function inherit_saved_win_opts(win, source_win)
	if not saved_win_opts[win] and source_win and saved_win_opts[source_win] then
		saved_win_opts[win] = vim.deepcopy(saved_win_opts[source_win])
	end
end

---Restore window-local options saved before Better Git took over `win`
---(or copy from `fallback_win` for newly created splits/tabs).
---@param win integer
---@param fallback_win? integer
function M.restore_window(win, fallback_win)
	if not api.nvim_win_is_valid(win) then
		return
	end
	local snap = (fallback_win and fallback_win ~= win and saved_win_opts[fallback_win]) or saved_win_opts[win]
	if not snap then
		return
	end
	for _, opt in ipairs(managed_win_opts) do
		if snap[opt] ~= nil then
			vim.wo[win][opt] = snap[opt]
		end
	end
	saved_win_opts[win] = nil
end

local function apply_window_opts(win, buf, fallback_win)
	if not api.nvim_win_is_valid(win) then
		return
	end
	inherit_saved_win_opts(win, fallback_win)
	vim.wo[win].wrap = false
	vim.wo[win].number = false
	vim.wo[win].relativenumber = false
	vim.wo[win].signcolumn = 'no'
	vim.wo[win].foldenable = true
	vim.wo[win].foldmethod = 'expr'
	vim.wo[win].foldexpr = "v:lua.require'better_git.buffer'.foldexpr(v:lnum)"
	vim.wo[win].foldtext = "v:lua.require'better_git.buffer'.foldtext()"
	vim.wo[win].foldlevel = 99
	vim.wo[win].foldcolumn = '0'
	local state = states[buf]
	if state then
		vim.b[buf].better_git_repo = state.repo
	end
end

local function ensure_win_opts_autocmds()
	if win_opts_augroup_ready then
		return
	end
	win_opts_augroup_ready = true
	local aug = api.nvim_create_augroup('BetterGitWindowOpts', { clear = true })
	api.nvim_create_autocmd('BufLeave', {
		group = aug,
		callback = function(ev)
			local win = api.nvim_get_current_win()
			if api.nvim_win_is_valid(win) and not states[ev.buf] then
				capture_normal_win_opts(win)
			end
		end,
	})
	api.nvim_create_autocmd('BufWinEnter', {
		group = aug,
		callback = function(ev)
			local win = api.nvim_get_current_win()
			if not api.nvim_win_is_valid(win) then
				return
			end
			if states[ev.buf] then
				local prev_win = vim.fn.win_getid(vim.fn.winnr '#')
				apply_window_opts(win, ev.buf, prev_win ~= win and prev_win or nil)
			elseif saved_win_opts[win] then
				M.restore_window(win)
			end
		end,
	})
	api.nvim_create_autocmd('WinClosed', {
		group = aug,
		callback = function(ev)
			local win = tonumber(ev.match)
			if win then
				saved_win_opts[win] = nil
			end
		end,
	})
end

---@param lnum integer 1-indexed line number
---@return string
function M.foldexpr(lnum)
	local buf = api.nvim_get_current_buf()
	local state = states[buf]
	if not state or not state.fold_levels then
		return '0'
	end
	return state.fold_levels[lnum] or '0'
end

---@return string
function M.foldtext()
	local line = vim.fn.getline(vim.v.foldstart)
	local count = vim.v.foldend - vim.v.foldstart
	return ('%s  … (%d lines)'):format(line, count)
end

---@param opts { name: string, filetype: string, repo: string, view: string }
---@return integer buf
function M.create(opts)
	require('better_git.highlights').ensure()
	ensure_win_opts_autocmds()
	local existing = vim.fn.bufnr(opts.name)
	if existing ~= -1 and api.nvim_buf_is_valid(existing) and states[existing] then
		return existing
	end
	local buf = api.nvim_create_buf(false, true)
	api.nvim_buf_set_name(buf, opts.name)
	vim.bo[buf].buftype = 'nofile'
	vim.bo[buf].bufhidden = 'hide'
	vim.bo[buf].buflisted = false
	vim.bo[buf].swapfile = false
	vim.bo[buf].undofile = false
	vim.bo[buf].modifiable = false
	vim.bo[buf].filetype = opts.filetype
	vim.b[buf].better_git_repo = opts.repo

	states[buf] = {
		buf = buf,
		repo = opts.repo,
		view = opts.view,
		ns = api.nvim_create_namespace('better-git-' .. opts.view),
		nodes = {},
		node_by_id = {},
		line_nodes = {},
		fold_levels = {},
		origin_win = nil,
		origin_buf = nil,
		origin_cursor = nil,
		opened_split = false,
	}

	api.nvim_create_autocmd('BufWipeout', {
		buffer = buf,
		once = true,
		callback = function()
			states[buf] = nil
		end,
	})

	return buf
end

---@param buf integer
---@return table?
function M.state(buf)
	return states[buf]
end

---@param buf integer
---@param opts? { vertical?: boolean, horizontal?: boolean }
---@return integer win
function M.display(buf, opts)
	opts = opts or {}
	local state = assert(states[buf], 'unknown Better Git buffer')
	local cur_win = api.nvim_get_current_win()
	local cur_buf = api.nvim_get_current_buf()
	if cur_buf ~= buf then
		if not states[cur_buf] then
			capture_normal_win_opts(cur_win)
		end
		state.origin_win = cur_win
		state.origin_buf = cur_buf
		state.origin_cursor = api.nvim_win_get_cursor(cur_win)
	end

	-- Reuse a window already showing this buffer inside the current tabpage.
	local cur_tab = api.nvim_get_current_tabpage()
	for _, win in ipairs(api.nvim_tabpage_list_wins(cur_tab)) do
		if api.nvim_win_get_buf(win) == buf then
			api.nvim_set_current_win(win)
			apply_window_opts(win, buf)
			return win
		end
	end

	if opts.vertical then
		vim.cmd.vsplit()
		state.opened_split = true
	elseif opts.horizontal then
		vim.cmd.split()
		state.opened_split = true
	else
		state.opened_split = false
	end
	local win = api.nvim_get_current_win()
	api.nvim_win_set_buf(win, buf)
	apply_window_opts(win, buf, cur_win)
	return win
end

---Close the Better Git buffer and return to where the user came from.
---@param buf integer
function M.close(buf)
	local state = states[buf]
	local cur_win = api.nvim_get_current_win()
	if state and state.opened_split and #api.nvim_tabpage_list_wins(0) > 1 then
		api.nvim_win_close(cur_win, true)
		if state.origin_win and api.nvim_win_is_valid(state.origin_win) then
			api.nvim_set_current_win(state.origin_win)
		end
		return
	end
	if state and state.origin_buf and api.nvim_buf_is_valid(state.origin_buf) and state.origin_buf ~= buf then
		api.nvim_win_set_buf(cur_win, state.origin_buf)
		if not states[state.origin_buf] then
			M.restore_window(cur_win)
		end
		if state.origin_cursor then
			local count = api.nvim_buf_line_count(state.origin_buf)
			local row = math.min(state.origin_cursor[1], math.max(1, count))
			pcall(api.nvim_win_set_cursor, cur_win, { row, state.origin_cursor[2] })
		end
		return
	end
	local alt = vim.fn.bufnr '#'
	if alt ~= -1 and alt ~= buf and api.nvim_buf_is_valid(alt) and vim.bo[alt].buflisted then
		api.nvim_win_set_buf(cur_win, alt)
		if not states[alt] then
			M.restore_window(cur_win)
		end
		return
	end
	vim.cmd.enew()
	M.restore_window(api.nvim_get_current_win())
end

local function find_win_for_buf(buf)
	local cur = api.nvim_get_current_win()
	if api.nvim_win_is_valid(cur) and api.nvim_win_get_buf(cur) == buf then
		return cur
	end
	for _, win in ipairs(api.nvim_list_wins()) do
		if api.nvim_win_get_buf(win) == buf then
			return win
		end
	end
end

---@param buf integer
---@return table?
function M.snapshot_state(buf)
	local state = states[buf]
	if not state then
		return nil
	end
	local win = find_win_for_buf(buf)
	local cursor_id, cursor_line, cursor_col
	local folded_ids = {}
	if win then
		local pos = api.nvim_win_get_cursor(win)
		cursor_line, cursor_col = pos[1], pos[2]
		local node = state.line_nodes[cursor_line]
		cursor_id = node and node.id or nil
		api.nvim_win_call(win, function()
			for _, n in ipairs(state.nodes) do
				if n.foldable and n.end_line > n.start_line then
					if vim.fn.foldclosed(n.start_line) == n.start_line then
						folded_ids[n.id] = true
					end
				end
			end
		end)
	end
	return {
		cursor_id = cursor_id,
		cursor_line = cursor_line,
		cursor_col = cursor_col,
		folded_ids = folded_ids,
	}
end

local function build_fold_levels(line_count, nodes)
	local levels = {}
	for i = 1, line_count do
		levels[i] = 0
	end
	local starts = {}
	for _, n in ipairs(nodes) do
		if n.foldable and n.level and n.level > 0 and n.end_line > n.start_line then
			for l = n.start_line, math.min(line_count, n.end_line) do
				if n.level > levels[l] then
					levels[l] = n.level
				end
			end
			if not starts[n.start_line] or n.level > starts[n.start_line] then
				starts[n.start_line] = n.level
			end
		end
	end
	local expr = {}
	for i = 1, line_count do
		if starts[i] then
			expr[i] = '>' .. starts[i]
		else
			expr[i] = tostring(levels[i])
		end
	end
	return expr
end

---Render lines, highlights, and node hierarchy into a Better Git buffer.
---@param buf integer
---@param doc { lines: string[], highlights: table[], nodes: table[] }
---@param opts? { snap?: table, default_folded?: table<string, boolean>, apply_defaults?: boolean }
function M.render(buf, doc, opts)
	local state = states[buf]
	if not state or not api.nvim_buf_is_valid(buf) then
		return
	end
	opts = opts or {}
	local snap = opts.snap

	local lines = doc.lines
	if #lines == 0 then
		lines = { '' }
	end
	local node_by_id = {}
	local line_nodes = {}
	for _, n in ipairs(doc.nodes) do
		node_by_id[n.id] = n
		for l = n.start_line, math.min(#lines, n.end_line) do
			-- Deepest node covering line l wins.
			local prev = line_nodes[l]
			if not prev or (n.level or 0) >= (prev.level or 0) then
				line_nodes[l] = n
			end
		end
	end

	state.nodes = doc.nodes
	state.node_by_id = node_by_id
	state.line_nodes = line_nodes
	state.fold_levels = build_fold_levels(#lines, doc.nodes)

	vim.bo[buf].modifiable = true
	api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	api.nvim_buf_clear_namespace(buf, state.ns, 0, -1)
	for _, hl in ipairs(doc.highlights or {}) do
		local row, c1, c2, group = hl[1], hl[2], hl[3], hl[4]
		if row >= 0 and row < #lines then
			local len = #lines[row + 1]
			local sc = math.max(0, math.min(c1, len))
			local ec = math.max(sc, math.min(c2, len))
			if ec > sc then
				api.nvim_buf_set_extmark(buf, state.ns, row, sc, { end_col = ec, hl_group = group })
			end
		end
	end
	vim.bo[buf].modifiable = false

	local win = find_win_for_buf(buf)
	if not win then
		return
	end
	api.nvim_win_call(win, function()
		vim.cmd 'silent! normal! zR'
		local to_fold = {}
		local folded_map = snap and snap.folded_ids or {}
		local defaults = opts.default_folded or {}
		-- Close deepest folds first so closing a parent does not hide child lookup.
		local foldable = {}
		for _, n in ipairs(doc.nodes) do
			if n.foldable and n.end_line > n.start_line then
				if folded_map[n.id] or (opts.apply_defaults and defaults[n.id]) then
					foldable[#foldable + 1] = n
				end
			end
		end
		table.sort(foldable, function(a, b)
			return (a.level or 0) > (b.level or 0)
		end)
		for _, n in ipairs(foldable) do
			to_fold[#to_fold + 1] = n
		end
		for _, n in ipairs(to_fold) do
			api.nvim_win_set_cursor(win, { n.start_line, 0 })
			vim.cmd 'silent! normal! zc'
		end

		local target_line, target_col = 1, 0
		if snap then
			target_col = snap.cursor_col or 0
			if snap.cursor_id and node_by_id[snap.cursor_id] then
				target_line = node_by_id[snap.cursor_id].start_line
			elseif snap.cursor_line then
				target_line = math.min(#lines, math.max(1, snap.cursor_line))
			end
		end
		target_line = math.min(#lines, math.max(1, target_line))
		-- Ensure cursor does not violate line length.
		local max_col = #lines[target_line]
		target_col = math.min(target_col, max_col)
		pcall(api.nvim_win_set_cursor, win, { target_line, target_col })
	end)
end

---@param buf integer
---@param line? integer 1-indexed
---@return table?
function M.node_at(buf, line)
	local state = states[buf]
	if not state then
		return nil
	end
	if not line then
		local win = find_win_for_buf(buf)
		line = win and api.nvim_win_get_cursor(win)[1] or 1
	end
	return state.line_nodes[line]
end

---Toggle native fold on the node covering the cursor line.
---@param buf integer
---@return boolean toggled
function M.toggle_fold_at(buf)
	local state = states[buf]
	local win = find_win_for_buf(buf)
	if not state or not win then
		return false
	end
	local node = M.node_at(buf)
	if not node or not node.foldable or node.end_line <= node.start_line then
		return false
	end
	api.nvim_win_call(win, function()
		api.nvim_win_set_cursor(win, { node.start_line, 0 })
		vim.cmd 'silent! normal! za'
	end)
	return true
end

---Jump to the next (dir=1) or previous (dir=-1) section/item at the same level.
---@param buf integer
---@param dir integer 1 or -1
function M.jump_section(buf, dir)
	local state = states[buf]
	local win = find_win_for_buf(buf)
	if not state or not win then
		return
	end
	local cur_line = api.nvim_win_get_cursor(win)[1]
	local cur_node = state.line_nodes[cur_line]
	local target_level = cur_node and cur_node.level or 1
	local candidates = {}
	for _, n in ipairs(state.nodes) do
		if n.level == target_level then
			candidates[#candidates + 1] = n.start_line
		end
	end
	table.sort(candidates)
	if #candidates == 0 then
		return
	end
	if dir > 0 then
		for _, line in ipairs(candidates) do
			if line > cur_line then
				api.nvim_win_set_cursor(win, { line, 0 })
				return
			end
		end
	else
		for i = #candidates, 1, -1 do
			if candidates[i] < cur_line then
				api.nvim_win_set_cursor(win, { candidates[i], 0 })
				return
			end
		end
	end
end

---Jump to the next (dir=1) or previous (dir=-1) hunk header.
---@param buf integer
---@param dir integer 1 or -1
function M.jump_hunk(buf, dir)
	local state = states[buf]
	local win = find_win_for_buf(buf)
	if not state or not win then
		return
	end
	local cur_line = api.nvim_win_get_cursor(win)[1]
	local candidates = {}
	for _, n in ipairs(state.nodes) do
		if n.kind == 'hunk' then
			candidates[#candidates + 1] = n.start_line
		end
	end
	table.sort(candidates)
	if #candidates == 0 then
		return
	end
	if dir > 0 then
		for _, line in ipairs(candidates) do
			if line > cur_line then
				api.nvim_win_set_cursor(win, { line, 0 })
				return
			end
		end
	else
		for i = #candidates, 1, -1 do
			if candidates[i] < cur_line then
				api.nvim_win_set_cursor(win, { candidates[i], 0 })
				return
			end
		end
	end
end

---Copy the value at point (path, full commit hash, or ref name).
---@param buf integer
---@return string? copied
function M.copy_at_point(buf)
	local node = M.node_at(buf)
	if not node then
		return nil
	end
	local value = node.yank or node.path or node.oid or node.ref
	if not value or value == '' then
		return nil
	end
	vim.fn.setreg('"', value)
	if vim.o.clipboard:find('unnamedplus', 1, true) then
		pcall(vim.fn.setreg, '+', value)
	end
	vim.notify('Copied: ' .. value:gsub('\n', '\\n'), vim.log.levels.INFO)
	return value
end

---Escape control characters for safe single-line display while leaving raw
---paths untouched in structured node metadata.
---@param text string
---@return string
function M.display_text(text)
	return (text:gsub('\r', '\\r'):gsub('\n', '\\n'):gsub('\t', '\\t'))
end

return M
