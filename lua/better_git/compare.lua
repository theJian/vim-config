local api = vim.api
local jobs = require 'better_git.jobs'
local view = require 'better_git.view'
local M = {}

-- Keep control bytes out of patch headers while retaining literal Unix paths.
local function quote(path)
	return '"' .. path:gsub('[%c"\\\128-\255]', function(byte)
		return ('\\%03o'):format(byte:byte())
	end) .. '"'
end

local function index_entry(repo, path)
	local raw = jobs.git(repo, { 'ls-files', '--stage', '-z', '--', path }).stdout
	if raw == '' then
		return nil, nil
	end
	local mode, oid, stage, name = raw:match '^(%d+) (%x+) (%d)\t(.-)%z$'
	assert(stage == '0' and name == path, 'Resolve unmerged index stages first')
	return mode, oid
end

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
		local mode, oid = index_entry(repo, path)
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
	assert(not raw:find('\0', 1, true), 'Use a whole-file action for a binary index entry')
	local buf, repo = v.buf, v.repo
	local dos = raw:find('\r\n', 1, true) and not raw:gsub('\r\n', ''):find('\n', 1, true)
	local initial = dos and raw:gsub('\r\n', '\n') or raw
	vim.bo[buf].readonly, vim.bo[buf].modifiable = false, true
	vim.bo[buf].buftype, vim.bo[buf].bufhidden = 'acwrite', 'hide'
	vim.bo[buf].fileformat, vim.bo[buf].endofline = dos and 'dos' or 'unix', raw ~= '' and raw:sub(-1) == '\n'
	api.nvim_buf_set_lines(buf, 0, -1, false, jobs.lines(initial))
	vim.bo[buf].modified = false
	local function save()
		local eol = vim.bo[buf].fileformat == 'dos' and '\r\n' or '\n'
		local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
		local data = (#lines == 1 and lines[1] == '' and not vim.bo[buf].endofline) and ''
			or table.concat(lines, eol) .. (vim.bo[buf].endofline and eol or '')
		assert(not data:find('\0', 1, true), 'Use a whole-file action for binary data')
		local tick = api.nvim_buf_get_changedtick(buf)
		jobs.transaction(repo, function()
			local current_mode, current_oid = index_entry(repo, path)
			assert(current_mode == mode and current_oid == oid, 'Index entry changed. Reopen the comparison.')
			if data ~= raw or not oid then
				local new_mode = mode or (work_mode and bit.band(work_mode, 64) ~= 0 and '100755' or '100644')
				if data == '' then
					local written = vim.trim(
						jobs.git(repo, { 'hash-object', '-w', '--stdin' }, { write = true, stdin = '' }).stdout
					)
					jobs.git(
						repo,
						{ 'update-index', '-z', '--index-info' },
						{ write = true, stdin = ('%s %s\t%s\0'):format(new_mode, written, path) }
					)
					oid = written
				else
					local left, right = quote('a/' .. path), quote('b/' .. path)
					local header = { 'diff --git ' .. left .. ' ' .. right }
					if not oid then
						table.insert(header, 'new file mode ' .. new_mode)
					end
					local diff = vim.text.diff(raw, data, { result_type = 'unified', ctxlen = math.max(#raw, #data) })
					if diff ~= '' then
						table.insert(header, '--- ' .. (oid and left or '/dev/null'))
						table.insert(header, '+++ ' .. right)
					end
					jobs.git(
						repo,
						{ 'apply', '--cached', '--whitespace=nowarn', '-' },
						{ write = true, stdin = table.concat(header, '\n') .. '\n' .. diff }
					)
					-- Remember precisely what we wrote even if another process stages again.
					oid = vim.trim(jobs.git(repo, { 'hash-object', '--stdin' }, { stdin = data }).stdout)
				end
				mode, raw = new_mode, data
			end
			if api.nvim_buf_is_valid(buf) and api.nvim_buf_get_changedtick(buf) == tick then
				vim.bo[buf].modified = false
			end
		end)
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
	local panes, editor, destination, tab = {}
	local function close()
		if editor and vim.bo[editor.buf].modified then
			if jobs.choose('Discard unsaved index edits?', { 'Keep editing', 'Discard' }) ~= 'Discard' then
				return
			end
		end
		if api.nvim_get_current_tabpage() ~= tab then
			return
		end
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
		for _, v in ipairs(panes) do
			if api.nvim_buf_is_valid(v.buf) and #vim.fn.win_findbuf(v.buf) == 0 then
				api.nvim_buf_delete(v.buf, { force = true })
			end
		end
		if api.nvim_win_is_valid(win) then
			api.nvim_set_current_win(win)
		end
	end
	for i, rev in ipairs(revisions) do
		local side_path = i == 1 and old_path or path
		local label = rev .. '  ' .. side_path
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
		local bar = jobs.display(label):gsub('%%', '%%%%')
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
	if destination then
		api.nvim_set_current_win(destination)
	end
end

return M
