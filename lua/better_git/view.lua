local api = vim.api
local highlights = require 'better_git.highlights'
local jobs = require 'better_git.jobs'
local M = { buffers = {} }
local ns = api.nvim_create_namespace 'better_git'
M.ns = ns

function M.bind(view, key, fn, modes)
	if modes == nil or modes == 'n' then
		view.normal = view.normal or {}
		view.normal[key] = fn
	end
	vim.keymap.set(modes or 'n', key, function()
		jobs.start(fn)
	end, { buffer = view.buf, silent = true, nowait = true })
end

function M.open(repo, title, placement)
	highlights.ensure()
	local origin = api.nvim_get_current_buf()
	local originwin = api.nvim_get_current_win()
	local saved_wrap, saved_winbar = vim.wo[originwin].wrap, vim.wo[originwin].winbar
	local saved = vim.fn.winsaveview()
	if placement == 'split' then
		vim.cmd.split()
	elseif placement == 'vsplit' then
		vim.cmd.vsplit()
	elseif placement == 'tab' then
		vim.cmd.tabnew()
	end
	local buf = api.nvim_create_buf(false, true)
	local view = { repo = repo, buf = buf, rows = {}, title = title, from = origin, origin_pos = saved }
	if M.buffers[origin] then
		M.buffers[origin].forward = nil
	end
	M.buffers[buf] = view
	api.nvim_buf_set_name(buf, ('better-git://%d/%s'):format(buf, title))
	vim.bo[buf].bufhidden = 'hide'
	vim.bo[buf].filetype = 'bettergit'
	api.nvim_win_set_buf(0, buf)
	vim.wo.wrap = false
	view.back = function()
		local win = api.nvim_get_current_win()
		if placement and win ~= originwin and #api.nvim_list_wins() > 1 then
			api.nvim_win_close(win, true)
			if api.nvim_win_is_valid(originwin) then
				api.nvim_set_current_win(originwin)
			end
		elseif api.nvim_buf_is_valid(origin) then
			api.nvim_win_set_buf(0, origin)
			vim.fn.winrestview(saved)
			vim.wo[0].wrap = saved_wrap
			if
				not package.loaded.better_statusline
				or vim.b[buf].better_statusline_skip_winbar
				or vim.b[origin].better_statusline_skip_winbar
			then
				vim.wo[0].winbar = saved_winbar
			end
		else
			vim.cmd.enew()
		end
		if #vim.fn.win_findbuf(buf) == 0 and api.nvim_buf_is_valid(buf) then
			api.nvim_buf_delete(buf, { force = true })
		end
	end
	api.nvim_create_autocmd('BufWipeout', {
		buffer = buf,
		once = true,
		callback = function()
			M.buffers[buf] = nil
		end,
	})
	M.bind(view, 'q', view.back)
	M.bind(view, '?', function()
		require('better_git.commands').menu(view)
	end)
	for key, family in pairs { ['?'] = false, A = 'Cherry-pick' } do
		M.bind(view, key, function()
			local commands = require 'better_git.commands'
			local selection = commands.commit_selection(view)
			commands.menu(selection, family and commands.families[family] or nil)
		end, 'x')
	end
	if title ~= 'Processes' then
		M.bind(view, '$', function()
			require('better_git.inspect').process(repo)
		end)
	end
	return view
end

function M.navigate(v, forward)
	local destination = forward and v.forward or nil
	if not forward then
		local parent = M.buffers[v.from]
		assert(parent, 'No earlier review view')
		parent.forward = { buf = v.buf, pos = vim.fn.winsaveview() }
		destination = { buf = v.from, pos = v.origin_pos }
	end
	assert(destination and api.nvim_buf_is_valid(destination.buf), 'No later review view')
	api.nvim_win_set_buf(0, destination.buf)
	vim.fn.winrestview(destination.pos)
end

local revisions = {}
function M.copy_revision(repo, oid)
	vim.fn.setreg('"', oid)
	if oid:match '^0+$' then
		return
	end
	table.insert(revisions, { repo = repo, oid = oid })
end

function M.pop_revision()
	assert(vim.bo.modifiable, 'Choose an editable buffer')
	local buf, pos = api.nvim_get_current_buf(), api.nvim_win_get_cursor(0)
	local value = assert(revisions[#revisions], 'Copy a commit ID from a review view first')
	local result = jobs.git(value.repo, { 'show', '-s', '--format=%h (%s)', value.oid })
	if api.nvim_get_current_buf() ~= buf or revisions[#revisions] ~= value then
		return
	end
	api.nvim_buf_set_text(buf, pos[1] - 1, pos[2], pos[1] - 1, pos[2], { vim.trim(result.stdout) })
	table.remove(revisions)
end

function M.row(view)
	return view.rows[api.nvim_win_get_cursor(0)[1]]
end

function M.render(view, rows)
	if not api.nvim_buf_is_valid(view.buf) then
		return
	end
	local old = view.rows
	local anchors = {}
	for _, win in ipairs(vim.fn.win_findbuf(view.buf)) do
		local pos = api.nvim_win_get_cursor(win)
		local row = view.rows[pos[1]]
		anchors[win] =
			{ id = row and row.id, line = pos[1], col = pos[2], saved = api.nvim_win_call(win, vim.fn.winsaveview) }
	end
	local lines, ids = {}, {}
	for i, row in ipairs(rows) do
		lines[i] = row.text
		if row.id then
			ids[row.id] = i
		end
	end
	if #lines == 0 then
		lines[1] = '(empty)'
	end
	vim.bo[view.buf].modifiable = true
	api.nvim_buf_set_lines(view.buf, 0, -1, false, lines)
	api.nvim_buf_clear_namespace(view.buf, ns, 0, -1)
	for i, row in ipairs(rows) do
		local line_idx = i - 1
		local len = #lines[i]
		if row.hl then
			api.nvim_buf_set_extmark(view.buf, ns, line_idx, 0, { line_hl_group = row.hl, priority = 50 })
		end
		if row.spans then
			for _, s in ipairs(row.spans) do
				local s1 = math.max(0, math.min(s[1], len))
				local s2 = math.max(0, math.min(s[2], len))
				if s1 < s2 and s[3] then
					api.nvim_buf_set_extmark(view.buf, ns, line_idx, s1, {
						end_col = s2,
						hl_group = s[3],
						priority = 150,
					})
				end
			end
		end
		if row.virt_text and #row.virt_text > 0 then
			api.nvim_buf_set_extmark(view.buf, ns, line_idx, 0, {
				virt_text = row.virt_text,
				virt_text_pos = row.virt_text_pos or 'eol',
			})
		end
		if row.extra_virt_text and #row.extra_virt_text > 0 then
			api.nvim_buf_set_extmark(view.buf, ns, line_idx, 0, {
				virt_text = row.extra_virt_text,
				virt_text_pos = row.extra_virt_text_pos or 'eol',
			})
		end
	end
	view.rows = rows
	vim.bo[view.buf].modifiable = false
	vim.bo[view.buf].modified = false
	for win, anchor in pairs(anchors) do
		local i = ids[anchor.id]
		local current = old[anchor.line]
		if not i and current and current.entry then
			local layer = current.entry.layer
			for _, step in ipairs { 1, -1 } do
				for n = anchor.line + step, step == 1 and #old or 1, step do
					local r = old[n]
					if not r.entry or r.entry.layer ~= layer then
						break
					end
					if ids[r.id] then
						i = ids[r.id]
						break
					end
				end
				if i then
					break
				end
			end
			i = i or ids[layer]
		end
		i = i or math.min(anchor.line, #lines)
		local saved = anchor.saved
		saved.topline = math.max(1, saved.topline + i - anchor.line)
		saved.lnum, saved.col = i, math.min(anchor.col, #lines[i])
		api.nvim_win_call(win, function()
			vim.fn.winrestview(saved)
		end)
	end
end

---Set a buffer-specific window bar and opt out of better_statusline's winbar refresh.
---@param buf integer? Buffer handle (defaults to the window's buffer).
---@param win integer? Window handle (defaults to 0, the current window).
---@param text string Winbar format string.
function M.set_winbar(buf, win, text)
	win = win or 0
	buf = buf or api.nvim_win_get_buf(win)
	vim.b[buf].better_statusline_skip_winbar = true
	vim.wo[win].winbar = text
end

-- Diff windows need literal source lines so :diffget preserves indentation.
function M.source(repo, title, raw, placement, opts)
	local v = M.open(repo, title, placement)
	local rows = {}
	local is_binary = raw:find('\0', 1, true) ~= nil
	if is_binary then
		rows[1] = { text = '(binary blob, ' .. #raw .. ' bytes)', hl = 'Comment' }
	elseif raw == '' and opts and opts.allow_empty then
		rows[1] = { text = '' }
	else
		for _, line in ipairs(jobs.lines(raw)) do
			table.insert(rows, { text = line:gsub('\r$', '') })
		end
	end
	M.render(v, rows)
	if not is_binary and opts and opts.path and opts.path ~= '' then
		local ok, ft = pcall(vim.filetype.match, { filename = opts.path, buf = v.buf })
		if ok and ft and ft ~= '' then
			vim.bo[v.buf].filetype = ft
			pcall(vim.treesitter.start, v.buf)
		end
	end
	vim.bo[v.buf].readonly = true
	return v
end

function M.text(repo, title, raw, placement)
	local v = M.open(repo, title, placement)
	local rows = {}
	for _, line in ipairs(jobs.lines(raw)) do
		table.insert(
			rows,
			{ text = jobs.display(line), hl = line:match '^%+' and 'DiffAdd' or line:match '^%-' and 'DiffDelete' }
		)
	end
	M.render(v, rows)
	return v
end

return M
