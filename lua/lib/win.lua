-- Reusable window-option isolation, file opening, and centered float helpers.
-- Strictly lazy leaf module with no feature dependencies.
local M = {}
local api = vim.api

---@type table<integer, table<string, any>> Managed options registered per buffer.
local buffer_opts = {}
---@type table<integer, table<string, any>> Saved normal options keyed by window ID.
local saved_win_opts = {}
local augroup_ready = false

local managed_opt_names = {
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
	'fillchars',
	'winhighlight',
}

local function tracked_names(extra)
	if not extra then
		return managed_opt_names
	end
	local seen = {}
	local names = {}
	for _, opt in ipairs(managed_opt_names) do
		seen[opt] = true
		names[#names + 1] = opt
	end
	for opt in pairs(extra) do
		if not seen[opt] then
			names[#names + 1] = opt
		end
	end
	return names
end

---Snapshot the current window-local options onto `saved_win_opts[win]`.
---Call while a non-managed buffer is still displayed in `win`.
---@param win integer
---@param extra_opts? table<string, any>
function M.capture(win, extra_opts)
	if not api.nvim_win_is_valid(win) then
		return
	end
	local snap = {}
	for _, opt in ipairs(tracked_names(extra_opts)) do
		snap[opt] = vim.wo[win][opt]
	end
	saved_win_opts[win] = snap
end

local function inherit_saved(win, source_win)
	if not saved_win_opts[win] and source_win and saved_win_opts[source_win] then
		saved_win_opts[win] = vim.deepcopy(saved_win_opts[source_win])
	end
end

---Return true when `buf` has managed window options registered.
---@param buf integer
---@return boolean
function M.is_managed(buf)
	return buffer_opts[buf] ~= nil
end

---Restore window-local options saved before a managed buffer took over `win`
---(or copy from `fallback_win` for newly created splits/tabs).
---@param win integer
---@param fallback_win? integer
function M.restore(win, fallback_win)
	if not api.nvim_win_is_valid(win) then
		return
	end
	local snap = (fallback_win and fallback_win ~= win and saved_win_opts[fallback_win]) or saved_win_opts[win]
	if not snap then
		return
	end
	for opt, value in pairs(snap) do
		vim.wo[win][opt] = value
	end
	saved_win_opts[win] = nil
end

---Apply the window options registered for `buf` to `win`.
---@param win integer
---@param buf integer
---@param fallback_win? integer
function M.apply(win, buf, fallback_win)
	local opts = buffer_opts[buf]
	if not opts or not api.nvim_win_is_valid(win) then
		return
	end
	inherit_saved(win, fallback_win)
	for opt, value in pairs(opts) do
		vim.wo[win][opt] = value
	end
end

local function ensure_autocmds()
	if augroup_ready then
		return
	end
	augroup_ready = true
	local aug = api.nvim_create_augroup('LibWinOpts', { clear = true })
	api.nvim_create_autocmd('BufLeave', {
		group = aug,
		callback = function(ev)
			local win = api.nvim_get_current_win()
			if api.nvim_win_is_valid(win) and not buffer_opts[ev.buf] then
				M.capture(win)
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
			if buffer_opts[ev.buf] then
				local prev_win = vim.fn.win_getid(vim.fn.winnr '#')
				M.apply(win, ev.buf, prev_win ~= win and prev_win or nil)
			elseif saved_win_opts[win] then
				M.restore(win)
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

---Register window-local options for a managed buffer. Options are saved when
---leaving normal buffers and restored when returning to them or opening files.
---@param buf integer
---@param win_opts table<string, any>
function M.manage(buf, win_opts)
	ensure_autocmds()
	buffer_opts[buf] = vim.deepcopy(win_opts)
	api.nvim_create_autocmd('BufWipeout', {
		buffer = buf,
		once = true,
		callback = function()
			buffer_opts[buf] = nil
		end,
	})
end

---Open a file safely (preserving spaces, `%`, and newlines) in the current
---window, a horizontal/vertical split, or a new tab, restoring any managed
---window options from `opts.source_win`.
---@param path string
---@param opts? { line?: integer, col?: integer, mode?: 'current'|'split'|'vsplit'|'tab', source_win?: integer }
---@return integer buf
---@return integer win
function M.open_file(path, opts)
	opts = opts or {}
	local source_win = opts.source_win or api.nvim_get_current_win()
	local target_buf = vim.fn.bufadd(path)
	vim.fn.bufload(target_buf)
	vim.bo[target_buf].buflisted = true
	if opts.mode == 'split' then
		vim.cmd.split()
	elseif opts.mode == 'vsplit' then
		vim.cmd.vsplit()
	elseif opts.mode == 'tab' then
		vim.cmd.tabnew()
	end
	local win = api.nvim_get_current_win()
	api.nvim_win_set_buf(win, target_buf)
	M.restore(win, source_win)
	local line_count = api.nvim_buf_line_count(target_buf)
	local lno = math.min(math.max(1, line_count), math.max(1, opts.line or 1))
	local col = math.max(0, opts.col or 0)
	pcall(api.nvim_win_set_cursor, win, { lno, col })
	return target_buf, win
end

---Open a centered floating window for `buf`.
---@param buf integer
---@param opts? { width?: integer, height?: integer, title?: string, border?: string, wrap?: boolean }
---@return integer win
function M.open_float(buf, opts)
	opts = opts or {}
	local width = math.min(opts.width or 48, math.max(20, vim.o.columns - 4))
	local height = math.min(opts.height or 12, math.max(6, vim.o.lines - 4))
	local row = math.max(0, math.floor((vim.o.lines - height - 2) / 2))
	local col = math.max(0, math.floor((vim.o.columns - width - 2) / 2))
	local cfg = {
		relative = 'editor',
		width = width,
		height = height,
		row = row,
		col = col,
		style = 'minimal',
		border = opts.border or 'rounded',
	}
	if opts.title then
		cfg.title = opts.title
		cfg.title_pos = 'center'
	end
	local win = api.nvim_open_win(buf, true, cfg)
	vim.wo[win].wrap = opts.wrap == true
	return win
end

return M
