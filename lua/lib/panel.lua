-- Reusable read-only, unlisted, foldable section panel buffer engine.
-- Built on `lib.win` and `lib.path` with zero feature-specific dependencies.
local M = {}

local api = vim.api
local path = require 'lib.path'
local win_lib = require 'lib.win'

---@type table<integer, table>
local states = {}

local default_win_opts = {
	wrap = false,
	number = false,
	relativenumber = false,
	signcolumn = 'no',
	foldenable = true,
	foldmethod = 'expr',
	foldexpr = "v:lua.require'lib.panel'.foldexpr(v:lnum)",
	-- Transparent native foldtext preserves extmark colors without Folded/fillchar overrides.
	foldtext = '',
	foldlevel = 99,
	foldcolumn = '0',
	fillchars = 'fold: ',
	winhighlight = 'Folded:Normal',
}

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

---Create or reuse a read-only special panel buffer with managed window options.
---@param opts { name: string, filetype: string, namespace?: string, vars?: table<string, any>, win_opts?: table<string, any> }
---@return integer buf
function M.create(opts)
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
	if opts.vars then
		for k, v in pairs(opts.vars) do
			vim.b[buf][k] = v
		end
	end

	local win_opts = vim.tbl_extend('force', default_win_opts, opts.win_opts or {})
	win_lib.manage(buf, win_opts)

	states[buf] = {
		buf = buf,
		ns = api.nvim_create_namespace(opts.namespace or ('lib-panel-' .. opts.filetype)),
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

---Display `buf` in the current window (or vertical/horizontal split),
---reusing an existing window in the current tabpage if already visible.
---@param buf integer
---@param opts? { vertical?: boolean, horizontal?: boolean }
---@return integer win
function M.display(buf, opts)
	opts = opts or {}
	local state = assert(states[buf], 'unknown panel buffer')
	local cur_win = api.nvim_get_current_win()
	local cur_buf = api.nvim_get_current_buf()
	if cur_buf ~= buf then
		if not win_lib.is_managed(cur_buf) then
			win_lib.capture(cur_win)
		end
		state.origin_win = cur_win
		state.origin_buf = cur_buf
		state.origin_cursor = api.nvim_win_get_cursor(cur_win)
	end

	local cur_tab = api.nvim_get_current_tabpage()
	for _, win in ipairs(api.nvim_tabpage_list_wins(cur_tab)) do
		if api.nvim_win_get_buf(win) == buf then
			api.nvim_set_current_win(win)
			win_lib.apply(win, buf, cur_win)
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
	win_lib.apply(win, buf, cur_win)
	return win
end

---Close the panel buffer and return to where the user came from.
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
		if not win_lib.is_managed(state.origin_buf) then
			win_lib.restore(cur_win)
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
		if not win_lib.is_managed(alt) then
			win_lib.restore(cur_win)
		end
		return
	end
	vim.cmd.enew()
	win_lib.restore(api.nvim_get_current_win())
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

---Render lines, highlights, and hierarchical nodes into a panel buffer.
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
		local folded_map = snap and snap.folded_ids or {}
		local defaults = opts.default_folded or {}
		local foldable = {}
		for _, n in ipairs(doc.nodes) do
			if n.foldable and n.end_line > n.start_line then
				if folded_map[n.id] or (opts.apply_defaults and defaults[n.id]) then
					foldable[#foldable + 1] = n
				end
			end
		end
		-- Close deepest folds first so closing a parent does not obscure children.
		table.sort(foldable, function(a, b)
			return (a.level or 0) > (b.level or 0)
		end)
		for _, n in ipairs(foldable) do
			api.nvim_win_set_cursor(win, { n.start_line, 0 })
			vim.cmd 'silent! normal! zc'
		end

		local target_line, target_col = 1, 0
		if snap then
			target_col = snap.cursor_col or 0
			if snap.cursor_id and node_by_id[snap.cursor_id] then
				target_line = node_by_id[snap.cursor_id].start_line
			else
				local matched = false
				local fallbacks = snap.cursor_fallback_ids
				if fallbacks then
					for i = 1, #fallbacks do
						local fid = fallbacks[i]
						if fid and node_by_id[fid] then
							target_line = node_by_id[fid].start_line
							matched = true
							break
						end
					end
				end
				if not matched and snap.cursor_line then
					target_line = math.min(#lines, math.max(1, snap.cursor_line))
				end
			end
		end
		target_line = math.min(#lines, math.max(1, target_line))
		target_col = math.min(target_col, #lines[target_line])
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

---Jump to the next (`dir = 1`) or previous (`dir = -1`) node at the same level.
---@param buf integer
---@param dir integer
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

---Jump to the next (`dir = 1`) or previous (`dir = -1`) node of `kind`.
---@param buf integer
---@param kind string
---@param dir integer
function M.jump_kind(buf, kind, dir)
	local state = states[buf]
	local win = find_win_for_buf(buf)
	if not state or not win then
		return
	end
	local cur_line = api.nvim_win_get_cursor(win)[1]
	local candidates = {}
	for _, n in ipairs(state.nodes) do
		if n.kind == kind then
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

---Copy the value at point (`yank`, `path`, `oid`, or `ref`).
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
	vim.notify('Copied: ' .. path.display(value), vim.log.levels.INFO)
	return value
end

return M
