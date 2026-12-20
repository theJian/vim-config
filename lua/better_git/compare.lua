local api = vim.api
local fugitive = require 'better_git.fugitive'
local jobs = require 'better_git.jobs'
local view = require 'better_git.view'
local M = {}

local function worktree(path)
	local stat, err, code = vim.uv.fs_lstat(path)
	if code == 'ENOENT' then
		return ''
	end
	assert(stat, err)
	if stat.type == 'link' then
		return assert(vim.uv.fs_readlink(path))
	end
	assert(stat.type == 'file' and stat.size < 64 * 1024 * 1024, 'Choose a regular file below 64 MiB')
	local file = assert(io.open(path, 'rb'))
	local data, problem = file:read '*a'
	file:close()
	return assert(data, problem), stat.mode
end

local function side(repo, revision, path)
	if revision == 'WORKTREE' then
		assert(not repo.bare, 'A bare repository has no worktree')
		return worktree(repo.root .. '/' .. path)
	elseif revision == 'INDEX' then
		local mode, oid = fugitive.index_entry(repo, path)
		return oid and jobs.git(repo, { 'cat-file', 'blob', oid }).stdout or '', mode, oid
	elseif revision == 'EMPTY' then
		return ''
	end
	local oid = vim.trim(jobs.git(repo, { 'rev-parse', '--verify', '--end-of-options', revision .. '^{tree}' }).stdout)
	local entry = jobs.git(repo, { 'ls-tree', '-z', oid, '--', path }).stdout
	if entry == '' then
		return ''
	end
	local id = assert(entry:match '^%d+ blob (%x+)\t', 'Choose a file rather than a tree or submodule')
	return jobs.git(repo, { 'cat-file', 'blob', id }).stdout
end

local function index_editor(v, path, raw, mode, oid, work_mode)
	local buf, repo = v.buf, v.repo
	fugitive.load_raw_into_buffer(buf, raw, {
		path = path,
		buftype = 'acwrite',
		bufhidden = 'hide',
		readonly = false,
		reject_binary = true,
	})
	local state = { mode = mode, oid = oid, raw = raw, work_mode = work_mode }
	local function save()
		local data = fugitive.buffer_bytes(buf)
		local tick = api.nvim_buf_get_changedtick(buf)
		fugitive.write_index_blob(repo, path, data, state, 'Index entry changed. Reopen the comparison.')
		if api.nvim_buf_is_valid(buf) and api.nvim_buf_get_changedtick(buf) == tick then
			vim.bo[buf].modified = false
		end
	end
	api.nvim_create_autocmd('BufWriteCmd', {
		buffer = buf,
		callback = function()
			jobs.start(save)
		end,
	})
end

function M.open(repo, path, revisions, edit, old_path)
	local win, origin = api.nvim_get_current_win(), api.nvim_get_current_buf()
	local data = {}
	for i, rev in ipairs(revisions) do
		local text, mode, oid = side(repo, rev, i == 1 and old_path or path)
		data[i] = { text = text, mode = mode, oid = oid }
	end
	if edit then
		assert(not data[2].mode or data[2].mode:match '^100', 'Use a whole-file action for this index mode')
		for _, item in ipairs(data) do
			assert(not item.text:find('\0', 1, true), 'Use a whole-file action for binary data')
		end
		local stat = vim.uv.fs_lstat(repo.root .. '/' .. path)
		assert(not stat or stat.type == 'file', 'Use a whole-file action for a symlink or submodule')
	end
	if api.nvim_get_current_win() ~= win or api.nvim_get_current_buf() ~= origin then
		return
	end
	local panes, editor, worktree_pane, destination, tab = {}
	local function restore_worktree()
		if not worktree_pane or not api.nvim_buf_is_valid(worktree_pane.buf) then
			return
		end
		local wb = worktree_pane.buf
		vim.b[wb].better_statusline_skip_winbar = worktree_pane.prev_skip
		if worktree_pane.prev_q and next(worktree_pane.prev_q) then
			vim.fn.mapset('n', false, worktree_pane.prev_q)
		else
			pcall(vim.keymap.del, 'n', 'q', { buffer = wb })
		end
	end
	local function close()
		if editor and api.nvim_buf_is_valid(editor.buf) and vim.bo[editor.buf].modified then
			if jobs.choose('Discard unsaved index edits?', { 'Keep editing', 'Discard' }) ~= 'Discard' then
				return
			end
		end
		if worktree_pane and api.nvim_buf_is_valid(worktree_pane.buf) and vim.bo[worktree_pane.buf].modified then
			local choice = jobs.choose(
				'Unsaved edits in ' .. jobs.display(path),
				{ 'Keep editing', 'Save and close', 'Close without saving' }
			)
			if choice == 'Save and close' then
				api.nvim_buf_call(worktree_pane.buf, function()
					vim.cmd.write()
				end)
			elseif choice ~= 'Close without saving' then
				return
			end
		end
		if api.nvim_get_current_tabpage() ~= tab then
			return
		end
		restore_worktree()
		if #api.nvim_list_tabpages() > 1 then
			vim.cmd.tabclose { bang = true }
		else
			for i = #panes, 2, -1 do
				for _, w in ipairs(vim.fn.win_findbuf(panes[i].buf)) do
					if #api.nvim_list_wins() > 1 then
						api.nvim_win_close(w, true)
					end
				end
			end
			vim.wo.diff = false
			if api.nvim_buf_is_valid(origin) then
				api.nvim_win_set_buf(0, origin)
			else
				vim.cmd.enew()
			end
			vim.wo.winbar = ''
		end
		for _, p in ipairs(panes) do
			if not p.real and api.nvim_buf_is_valid(p.buf) and #vim.fn.win_findbuf(p.buf) == 0 then
				api.nvim_buf_delete(p.buf, { force = true })
			end
		end
		if api.nvim_win_is_valid(win) then
			api.nvim_set_current_win(win)
		end
	end
	for i, rev in ipairs(revisions) do
		local side_path = i == 1 and old_path or path
		local label = rev .. '  ' .. side_path
		local bar = jobs.display(label):gsub('%%', '%%%%')
		local full = repo.root .. '/' .. side_path
		local st = (rev == 'WORKTREE' and not old_path) and vim.uv.fs_lstat(full) or nil
		if st and st.type == 'file' and st.size < 64 * 1024 * 1024 then
			if i == 1 then
				vim.cmd.tabnew()
			else
				vim.cmd.vsplit()
			end
			tab = api.nvim_get_current_tabpage()
			local wb = vim.fn.bufadd(full)
			vim.fn.bufload(wb)
			api.nvim_win_set_buf(0, wb)
			if vim.bo[wb].filetype == '' then
				local ok, ft = pcall(vim.filetype.match, { filename = side_path, buf = wb })
				if ok and ft and ft ~= '' then
					vim.bo[wb].filetype = ft
					pcall(vim.treesitter.start, wb)
				end
			end
			local prev_q = vim.fn.maparg('q', 'n', false, true)
			local prev_skip = vim.b[wb].better_statusline_skip_winbar
			view.set_winbar(wb, 0, bar .. '   :write file')
			vim.cmd.diffthis()
			vim.keymap.set('n', 'q', function()
				jobs.start(close)
			end, { buffer = wb, silent = true, nowait = true })
			worktree_pane = { buf = wb, real = true, prev_q = prev_q, prev_skip = prev_skip }
			table.insert(panes, worktree_pane)
		else
			local v = view.source(
				repo,
				'Compare',
				data[i].text,
				i == 1 and 'tab' or 'vsplit',
				{ allow_empty = true, path = side_path }
			)
			tab = api.nvim_get_current_tabpage()
			table.insert(panes, v)
			v.path = side_path
			if edit and rev == 'INDEX' then
				editor, destination = v, api.nvim_get_current_win()
				index_editor(v, path, data[i].text, data[i].mode, data[i].oid, data[3] and data[3].mode)
				bar = bar .. '   :write stage'
			else
				vim.bo[v.buf].bufhidden = 'wipe'
			end
			view.set_winbar(v.buf, 0, bar)
			vim.cmd.diffthis()
			v.back = close
			view.bind(v, 'q', close)
		end
	end
	if destination then
		api.nvim_set_current_win(destination)
	end
	if worktree_pane and tab then
		local target_tab = tab
		local watcher
		watcher = api.nvim_create_autocmd('TabClosed', {
			callback = function()
				if not api.nvim_tabpage_is_valid(target_tab) then
					pcall(api.nvim_del_autocmd, watcher)
					restore_worktree()
				end
			end,
		})
	end
end

return M
