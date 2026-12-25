-- End-to-end tests for Better Git Status cockpit (`:BetterGit`, `<leader>gg`).
-- Run after cargo build --release:
--   /usr/local/bin/nvim --headless -u NONE -i NONE -l tests/better_git.lua
vim.opt.rtp:prepend(vim.fn.getcwd())

vim.env.GIT_CONFIG_GLOBAL = '/dev/null'
vim.env.GIT_CONFIG_SYSTEM = '/dev/null'
vim.env.GIT_AUTHOR_NAME = 'Test'
vim.env.GIT_AUTHOR_EMAIL = 'test@example.com'
vim.env.GIT_COMMITTER_NAME = 'Test'
vim.env.GIT_COMMITTER_EMAIL = 'test@example.com'

local api = vim.api
require('better_git').setup()
local process = require 'better_git.process'
local status = require 'better_git.status'

local temp = vim.fn.tempname()
vim.fn.mkdir(temp, 'p')

local function git(dir, ...)
	local args = { 'git', '-C', dir, '-c', 'commit.gpgsign=false' }
	vim.list_extend(args, { ... })
	local r = vim.system(args, { text = true }):wait()
	assert(r.code == 0, ('git %s failed: %s'):format(table.concat({ ... }, ' '), r.stderr))
	return vim.trim(r.stdout)
end

local function realpath(path)
	return (vim.uv.fs_realpath(path) or path):gsub('/+$', '')
end

local function wait_status(dir, opts)
	opts = opts or {}
	local done, ok_flag, err_msg
	opts.on_done = function(s, e)
		ok_flag, err_msg, done = s, e, true
	end
	status.open(opts)
	assert(
		vim.wait(5000, function()
			return done
		end),
		'status.open timed out for ' .. tostring(dir)
	)
	return ok_flag, err_msg
end

local function buf_text(buf)
	return table.concat(api.nvim_buf_get_lines(buf or api.nvim_get_current_buf(), 0, -1, false), '\n')
end

local ok, err = xpcall(function()
	-- 1. Out-of-repo git init flow: safe choice first, cancel does nothing.
	local outside = temp .. '/outside'
	vim.fn.mkdir(outside, 'p')
	local orig_select = vim.ui.select
	local seen_prompt, seen_items
	vim.ui.select = function(items, opts, cb)
		seen_items, seen_prompt = items, opts and opts.prompt
		cb(items[1], 1) -- safe choice: Cancel
	end
	local cancel_ok = wait_status(outside, { dir = outside })
	assert(not cancel_ok)
	assert(seen_items and seen_items[1] == 'Cancel' and seen_items[2] == 'Initialize Git repository')
	assert(seen_prompt and not seen_prompt:find('\n', 1, true), 'prompt must be single-line')
	assert(vim.fn.isdirectory(outside .. '/.git') == 0, 'cancel must not run git init')

	-- Confirming initializes repo, records in $, emits BetterGitChanged, opens Status.
	local changed = {}
	local aug = api.nvim_create_augroup('TestBetterGitInit', { clear = true })
	api.nvim_create_autocmd('User', {
		group = aug,
		pattern = 'BetterGitChanged',
		callback = function(ev)
			changed[#changed + 1] = ev.data and ev.data.repo
		end,
	})
	vim.ui.select = function(items, _, cb)
		cb(items[2], 2)
	end
	local init_ok, init_err = wait_status(outside, { dir = outside })
	vim.ui.select = orig_select
	api.nvim_del_augroup_by_id(aug)
	assert(init_ok, init_err)
	assert(vim.fn.isdirectory(outside .. '/.git') == 1)
	assert(#changed >= 1)
	assert(#process.entries(realpath(outside)) >= 1 and process.entries(realpath(outside))[1].label:find('git init', 1, true))
	assert(vim.bo.filetype == 'bettergitstatus')
	assert(buf_text():find('(no commits yet)', 1, true))

	-- 2. Nested discovery, reuse, split mods, and no extra tabpages.
	local tabs_before = #api.nvim_list_tabpages()
	local repo = temp .. '/repo'
	vim.fn.mkdir(repo .. '/a/b/c', 'p')
	git(repo, 'init', '-b', 'main')
	vim.fn.writefile({ 'hello' }, repo .. '/a/b/c/file.txt')
	git(repo, 'add', '.')
	git(repo, 'commit', '-m', 'initial')
	vim.cmd.edit(repo .. '/a/b/c/file.txt')
	local origin_buf = api.nvim_get_current_buf()
	local ok_open = wait_status(repo)
	assert(ok_open)
	local sbuf = api.nvim_get_current_buf()
	local canonical = realpath(repo)
	assert(api.nvim_buf_get_name(sbuf) == 'bettergit://' .. canonical .. '/Status')
	assert(vim.bo[sbuf].filetype == 'bettergitstatus')
	assert(not vim.bo[sbuf].buflisted)
	assert(not vim.bo[sbuf].modifiable)
	assert(not vim.wo.wrap)
	assert(#api.nvim_list_tabpages() == tabs_before, 'must not open new tabpage')

	-- Reuse existing buffer from :vertical BetterGit and :horizontal BetterGit.
	api.nvim_set_current_buf(origin_buf)
	local wins_before = #api.nvim_list_wins()
	assert(wait_status(repo, { vertical = true }))
	assert(api.nvim_get_current_buf() == sbuf, 'must reuse Status buffer')
	assert(#api.nvim_list_wins() == wins_before + 1)
	api.nvim_win_close(0, true)

	assert(wait_status(repo, { horizontal = true }))
	assert(api.nvim_get_current_buf() == sbuf)
	assert(#api.nvim_list_wins() == wins_before + 1)
	api.nvim_win_close(0, true)

	-- :BetterGit status {dir} command works.
	local done_cmd = false
	vim.cmd('BetterGit status ' .. vim.fn.fnameescape(repo .. '/a/b'))
	assert(
		vim.wait(5000, function()
			if api.nvim_get_current_buf() == sbuf then
				done_cmd = true
				return true
			end
			return false
		end) and done_cmd
	)

	-- 3. Linked worktree discovery.
	local linked = temp .. '/linked'
	git(repo, 'worktree', 'add', '-b', 'wt', linked)
	assert(wait_status(linked, { dir = linked }))
	assert(api.nvim_buf_get_name(0) == 'bettergit://' .. realpath(linked) .. '/Status')
	assert(buf_text():find('wt', 1, true))

	-- 4. Bare repository handling.
	local bare = temp .. '/bare.git'
	vim.fn.mkdir(bare, 'p')
	git(bare, 'init', '--bare', '-b', 'main')
	assert(wait_status(bare, { dir = bare }))
	assert(buf_text():find('Bare repository', 1, true))
	assert(buf_text():find('no working tree', 1, true))

	-- 5. Clean working tree, headers, ordering, auto-fold (>10), >200 truncation, tricky paths.
	local rich = temp .. '/rich'
	local origin_bare = temp .. '/rich_origin.git'
	local fork_bare = temp .. '/rich_fork.git'
	vim.fn.mkdir(rich, 'p')
	git(temp, 'init', '--bare', '-b', 'main', origin_bare)
	git(temp, 'init', '--bare', '-b', 'main', fork_bare)
	git(rich, 'init', '-b', 'main')
	vim.fn.writefile({ 'init' }, rich .. '/seed.txt')
	git(rich, 'add', '.')
	git(rich, 'commit', '-m', 'seed commit')
	git(rich, 'remote', 'add', 'origin', origin_bare)
	git(rich, 'remote', 'add', 'fork', fork_bare)
	git(rich, 'push', '-u', 'origin', 'main')
	git(rich, 'push', 'fork', 'main')
	git(rich, 'config', 'branch.main.pushRemote', 'fork')

	assert(wait_status(rich, { dir = rich }))
	local clean_text = buf_text()
	assert(clean_text:find('Head:     main seed commit', 1, true))
	assert(clean_text:find('Upstream: origin/main', 1, true))
	assert(clean_text:find('Push:     fork/main', 1, true))
	assert(clean_text:find('Working tree clean', 1, true))
	assert(not clean_text:find('Untracked files', 1, true))
	assert(clean_text:find('Recent commits (1)', 1, true))

	-- Push 12 commits ahead so Unpushed starts folded (>10), Recent stays expanded.
	for i = 1, 12 do
		vim.fn.writefile({ 'c' .. i }, rich .. '/seed.txt')
		git(rich, 'commit', '-am', 'commit ' .. i)
	end
	-- Add >200 untracked files plus tricky paths.
	vim.fn.mkdir(rich .. '/many', 'p')
	for i = 1, 205 do
		vim.fn.writefile({ 'x' }, ('%s/many/f_%03d.txt'):format(rich, i))
	end
	vim.fn.writefile({ 'u' }, rich .. '/space name 你好.txt')
	local nl_file = 'nl\nname.txt'
	local f = assert(io.open(rich .. '/' .. nl_file, 'wb'))
	f:write 'nl'
	f:close()

	-- Stage one file and modify another so ordering is verified.
	vim.fn.writefile({ 'staged' }, rich .. '/staged.txt')
	git(rich, 'add', 'staged.txt')
	vim.fn.writefile({ 'unstaged' }, rich .. '/seed.txt')

	-- Close existing buffer so initial auto-fold defaults run.
	local rich_st = status.state(rich)
	if rich_st and api.nvim_buf_is_valid(rich_st.buf) then
		api.nvim_buf_delete(rich_st.buf, { force = true })
	end
	assert(wait_status(rich, { dir = rich }))
	local rbuf = api.nvim_get_current_buf()
	local rtext = buf_text(rbuf)
	assert(rtext:find('Untracked files (207)', 1, true), rtext)
	assert(rtext:find('… 7 more', 1, true), rtext)
	-- Tricky paths sort after many/* so they appear once the truncation row is expanded.
	assert(not rtext:find('space name 你好.txt', 1, true))

	local p_untracked = rtext:find('Untracked files', 1, true)
	local p_unstaged = rtext:find('Unstaged changes', 1, true)
	local p_staged = rtext:find('Staged changes', 1, true)
	local p_unpushed = rtext:find('Unpushed to origin/main (12)', 1, true)
	local p_recent = rtext:find('Recent commits (10)', 1, true)
	assert(p_untracked and p_unstaged and p_staged and p_unpushed and p_recent)
	assert(p_untracked < p_unstaged and p_unstaged < p_staged and p_staged < p_unpushed and p_unpushed < p_recent)

	local unpushed_line, recent_line, more_line
	for i, line in ipairs(api.nvim_buf_get_lines(rbuf, 0, -1, false)) do
		if line:find('^Unpushed to origin/main') then
			unpushed_line = i
		elseif line:find('^Recent commits') then
			recent_line = i
		elseif line:find('… 7 more', 1, true) then
			more_line = i
		end
	end
	assert(unpushed_line and vim.fn.foldclosed(unpushed_line) == unpushed_line, 'Unpushed > 10 should start folded')
	assert(recent_line and vim.fn.foldclosed(recent_line) == -1, 'Recent commits should start expanded')

	-- Expand `… 7 more` row with <CR>.
	assert(more_line)
	api.nvim_win_set_cursor(0, { more_line, 0 })
	vim.cmd 'normal \r'
	local expanded_text = buf_text(rbuf)
	assert(not expanded_text:find('… 7 more', 1, true), 'expanding truncation row should reveal remaining items')
	assert(expanded_text:find('space name 你好.txt', 1, true))
	assert(expanded_text:find('nl\\nname.txt', 1, true))

	-- 6. Inline diffs, staged hunk matching-line visit, badges, o/gO/O, yy, refresh & state preservation.
	local diff_repo = temp .. '/diff_repo'
	vim.fn.mkdir(diff_repo, 'p')
	git(diff_repo, 'init', '-b', 'main')
	local initial_lines = { 'l1', 'l2', 'l3', 'l4', 'l5', 'l6' }
	vim.fn.writefile(initial_lines, diff_repo .. '/app.lua')
	vim.fn.writefile({ 'ren' }, diff_repo .. '/old.lua')
	vim.fn.writefile({ 'del' }, diff_repo .. '/del.lua')
	vim.fn.writefile({ 'typ' }, diff_repo .. '/typ.lua')
	local bf = assert(io.open(diff_repo .. '/bin.dat', 'wb'))
	bf:write 'a\0b\0c'
	bf:close()
	git(diff_repo, 'add', '.')
	git(diff_repo, 'commit', '-m', 'base')

	-- Stage a change on line 4 of app.lua and a rename.
	local staged_lines = { 'l1', 'l2', 'l3', 'l4 STAGED', 'l5', 'l6' }
	vim.fn.writefile(staged_lines, diff_repo .. '/app.lua')
	git(diff_repo, 'add', 'app.lua')
	git(diff_repo, 'mv', 'old.lua', 'new.lua')
	-- Unstaged edits: delete, typechange, binary.
	vim.fn.delete(diff_repo .. '/del.lua')
	vim.fn.delete(diff_repo .. '/typ.lua')
	vim.uv.fs_symlink('app.lua', diff_repo .. '/typ.lua')
	local bf2 = assert(io.open(diff_repo .. '/bin.dat', 'wb'))
	bf2:write 'x\0y\0z\0w'
	bf2:close()

	-- Configure normal window options before opening Status to verify restoration.
	local win_before = api.nvim_get_current_win()
	local norm_buf = api.nvim_create_buf(true, false)
	api.nvim_win_set_buf(win_before, norm_buf)
	vim.wo[win_before].number = true
	vim.wo[win_before].relativenumber = true
	vim.wo[win_before].signcolumn = 'yes:2'
	vim.wo[win_before].wrap = true
	vim.wo[win_before].foldexpr = '0'

	assert(wait_status(diff_repo, { dir = diff_repo }))
	local dbuf = api.nvim_get_current_buf()
	assert(not vim.wo[win_before].number and not vim.wo[win_before].wrap)
	local dtext = buf_text(dbuf)
	assert(dtext:find('renamed', 1, true) and dtext:find('old.lua -> new.lua', 1, true))
	assert(dtext:find('deleted', 1, true))
	assert(dtext:find('typechange', 1, true))
	assert(dtext:find('binary', 1, true))

	-- Find staged app.lua line and expand inline diff with <Tab>.
	local staged_app_line
	for i, line in ipairs(api.nvim_buf_get_lines(dbuf, 0, -1, false)) do
		if line:find('app.lua', 1, true) then
			staged_app_line = i
			break
		end
	end
	assert(staged_app_line)
	local pre_expand_line = api.nvim_buf_get_lines(dbuf, staged_app_line - 1, staged_app_line, false)[1]
	api.nvim_win_set_cursor(0, { staged_app_line, 0 })
	api.nvim_feedkeys(vim.keycode '<Tab>', 'xt', false)
	assert(
		vim.wait(5000, function()
			return buf_text(dbuf):find('+l4 STAGED', 1, true) ~= nil
		end),
		'inline diff failed to expand on <Tab>'
	)

	-- Pressing <Tab> again collapses back to the exact pre-expand row and highlights.
	api.nvim_win_set_cursor(0, { staged_app_line, 0 })
	api.nvim_feedkeys(vim.keycode '<Tab>', 'xt', false)
	assert(not buf_text(dbuf):find('+l4 STAGED', 1, true), 'second <Tab> must collapse inline diff')
	assert(vim.fn.foldclosed(staged_app_line) == -1, 'collapsed file row must not leave a closed fold')
	local collapsed_line = api.nvim_buf_get_lines(dbuf, staged_app_line - 1, staged_app_line, false)[1]
	assert(collapsed_line == pre_expand_line, 'collapsed file row text must match pre-expand')
	local row_ns = assert(require('better_git.buffer').state(dbuf)).ns
	local marks = api.nvim_buf_get_extmarks(
		dbuf,
		row_ns,
		{ staged_app_line - 1, 0 },
		{ staged_app_line - 1, -1 },
		{ details = true }
	)
	local seen_hl = {}
	for _, mark in ipairs(marks) do
		seen_hl[mark[4].hl_group] = true
	end
	assert(seen_hl.BetterGitFileModified and seen_hl.BetterGitFilePath, vim.inspect(seen_hl))

	-- Third <Tab> re-expands immediately from cache.
	api.nvim_feedkeys(vim.keycode '<Tab>', 'xt', false)
	assert(buf_text(dbuf):find('+l4 STAGED', 1, true) ~= nil, 'third <Tab> must re-expand from cache')

	-- Verify cursor & expanded diff survive refresh (gr / FocusGained).
	local staged_plus_line
	for i, line in ipairs(api.nvim_buf_get_lines(dbuf, 0, -1, false)) do
		if line:find('+l4 STAGED', 1, true) then
			staged_plus_line = i
			break
		end
	end
	assert(staged_plus_line)
	api.nvim_win_set_cursor(0, { staged_plus_line, 0 })
	local st_obj = status.state(diff_repo)
	api.nvim_exec_autocmds('FocusGained', {})
	assert(
		vim.wait(5000, function()
			return st_obj.data ~= nil and buf_text(dbuf):find('+l4 STAGED', 1, true) ~= nil
		end)
	)
	assert(api.nvim_buf_get_lines(dbuf, api.nvim_win_get_cursor(0)[1] - 1, api.nvim_win_get_cursor(0)[1], false)[1]:find('+l4 STAGED', 1, true))

	-- Verify Debounced BufWritePost inside repo refreshes, outside is ignored.
	local before_gen = st_obj.generation
	local ext_file = temp .. '/outside_write.txt'
	vim.fn.writefile({ 'ext' }, ext_file)
	api.nvim_exec_autocmds('BufWritePost', { pattern = ext_file })
	vim.wait(250, function()
		return false
	end, 25)
	assert(st_obj.generation == before_gen, 'external BufWritePost must be ignored')

	local inner_file = diff_repo .. '/inside_write.txt'
	vim.fn.writefile({ 'inner' }, inner_file)
	local inner_buf = vim.fn.bufadd(inner_file)
	vim.fn.bufload(inner_buf)
	api.nvim_exec_autocmds('BufWritePost', { buffer = inner_buf })
	assert(
		vim.wait(2000, function()
			return st_obj.generation > before_gen
		end),
		'repo BufWritePost must trigger debounced refresh'
	)

	-- Verify <CR> on staged hunk line visits editable worktree file at line 4.
	api.nvim_set_current_buf(dbuf)
	for i, line in ipairs(api.nvim_buf_get_lines(dbuf, 0, -1, false)) do
		if line:find('+l4 STAGED', 1, true) then
			api.nvim_win_set_cursor(0, { i, 0 })
			break
		end
	end
	vim.cmd 'normal \r'
	assert(api.nvim_buf_get_name(0) == realpath(diff_repo) .. '/app.lua')
	assert(api.nvim_win_get_cursor(0)[1] == 4, 'staged hunk <CR> must jump to matching line 4')
	local function assert_normal_win_opts(label)
		local w = api.nvim_get_current_win()
		assert(vim.wo[w].number == true, label .. ': number must be restored')
		assert(vim.wo[w].relativenumber == true, label .. ': relativenumber must be restored')
		assert(vim.wo[w].signcolumn == 'yes:2', label .. ': signcolumn must be restored')
		assert(vim.wo[w].wrap == true, label .. ': wrap must be restored')
		assert(vim.wo[w].foldexpr == '0', label .. ': foldexpr must be restored')
	end
	assert_normal_win_opts '<CR>'

	-- Verify o (split), gO (vsplit), O (tab) from Status restore normal window options.
	api.nvim_set_current_buf(dbuf)
	local w0 = #api.nvim_list_wins()
	vim.cmd 'normal o'
	assert(#api.nvim_list_wins() == w0 + 1)
	assert(api.nvim_buf_get_name(0) == realpath(diff_repo) .. '/app.lua')
	assert_normal_win_opts 'o'
	api.nvim_win_close(0, true)

	api.nvim_set_current_buf(dbuf)
	vim.cmd 'normal gO'
	assert(#api.nvim_list_wins() == w0 + 1)
	assert_normal_win_opts 'gO'
	api.nvim_win_close(0, true)

	local t0 = #api.nvim_list_tabpages()
	api.nvim_set_current_buf(dbuf)
	vim.cmd 'normal O'
	assert(#api.nvim_list_tabpages() == t0 + 1)
	assert_normal_win_opts 'O'
	api.nvim_win_close(0, true)

	-- Verify yy copies raw path / commit full hash.
	api.nvim_set_current_buf(dbuf)
	for i, line in ipairs(api.nvim_buf_get_lines(dbuf, 0, -1, false)) do
		if line:find('app.lua', 1, true) then
			api.nvim_win_set_cursor(0, { i, 0 })
			break
		end
	end
	vim.cmd 'normal yy'
	assert(vim.fn.getreg '"' == 'app.lua')

	-- Verify <S-Tab> cycles visibility levels (level 1 collapses sections).
	local sec_closed = false
	for _ = 1, 4 do
		if sec_closed then
			break
		end
		api.nvim_feedkeys(vim.keycode '<S-Tab>', 'xt', false)
		vim.wait(100, function()
			return false
		end, 20)
		for i, line in ipairs(api.nvim_buf_get_lines(dbuf, 0, -1, false)) do
			if line:find('^Staged changes') and vim.fn.foldclosed(i) == i then
				sec_closed = true
			end
		end
	end
	assert(sec_closed, '<S-Tab> cycle must collapse sections at headings level')

	-- Verify ? popup lists every Status buffer mapping.
	local qm
	for _, m in ipairs(api.nvim_buf_get_keymap(dbuf, 'n')) do
		if m.lhs == '?' then
			qm = m
		end
	end
	assert(qm and qm.callback)
	qm.callback()
	local htext = buf_text(0)
	for _, key in ipairs { '<Tab>', '<S-Tab>', ']]', '[[', ']c', '[c', '<CR>', 'o', 'gO', 'O', 'gr', 'yy', '$', 'q' } do
		assert(htext:find(key, 1, true), 'Status ? help missing ' .. key)
	end
	api.nvim_win_close(0, true)

	-- Verify $ opens per-repository Process log.
	vim.cmd 'normal $'
	assert(vim.bo.filetype == 'bettergitprocess')
	assert(api.nvim_buf_get_name(0) == 'bettergit://' .. realpath(diff_repo) .. '/Process')

	-- Verify q closes Process log and returns to Status (preserving Better Git options).
	vim.cmd 'normal q'
	assert(api.nvim_get_current_buf() == dbuf)
	assert(not vim.wo.number and not vim.wo.wrap, 'returning to Status must keep Better Git options')

	-- Verify q from Status back to normal buffer restores original window options.
	vim.cmd 'normal q'
	assert(api.nvim_get_current_buf() == norm_buf)
	assert_normal_win_opts 'Status -> $ -> q -> q'
	assert(wait_status(diff_repo, { dir = diff_repo }))
	dbuf = api.nvim_get_current_buf()

	-- Verify yy on a Recent commits row copies the full 40-char commit hash.
	local head_oid = git(diff_repo, 'rev-parse', 'HEAD')
	local commit_line
	for i, line in ipairs(api.nvim_buf_get_lines(dbuf, 0, -1, false)) do
		if line:find('base', 1, true) and line:find(head_oid:sub(1, 7), 1, true) then
			commit_line = i
			break
		end
	end
	assert(commit_line, 'recent commit row missing')
	api.nvim_win_set_cursor(0, { commit_line, 0 })
	vim.cmd 'normal yy'
	assert(vim.fn.getreg '"' == head_oid, 'yy on commit must copy full hash')

	-- Verify gr is mapped with nowait and triggers refresh.
	local gr_map
	for _, m in ipairs(api.nvim_buf_get_keymap(dbuf, 'n')) do
		if m.lhs == 'gr' then
			gr_map = m
		end
	end
	assert(gr_map and gr_map.nowait == 1)

	-- Verify conflict badge and single-row submodule in Status buffer.
	local cs_repo = temp .. '/cs_repo'
	local sub_src = temp .. '/sub_src'
	vim.fn.mkdir(cs_repo, 'p')
	vim.fn.mkdir(sub_src, 'p')
	git(sub_src, 'init', '-b', 'main')
	vim.fn.writefile({ 's1' }, sub_src .. '/s.txt')
	git(sub_src, 'add', '.')
	git(sub_src, 'commit', '-m', 'sub init')

	git(cs_repo, 'init', '-b', 'main')
	vim.fn.writefile({ 'base' }, cs_repo .. '/c.txt')
	git(cs_repo, 'add', '.')
	git(cs_repo, 'commit', '-m', 'base')
	git(cs_repo, '-c', 'protocol.file.allow=always', 'submodule', 'add', sub_src, 'vendor/sub')
	git(cs_repo, 'commit', '-m', 'add sub')
	git(cs_repo, 'checkout', '-b', 'side')
	vim.fn.writefile({ 'side' }, cs_repo .. '/c.txt')
	git(cs_repo, 'commit', '-am', 'side edit')
	git(cs_repo, 'checkout', 'main')
	vim.fn.writefile({ 'main' }, cs_repo .. '/c.txt')
	git(cs_repo, 'commit', '-am', 'main edit')
	local merge = vim.system({ 'git', '-C', cs_repo, 'merge', 'side' }, { text = true }):wait()
	assert(merge.code ~= 0)
	vim.fn.writefile({ 's2' }, sub_src .. '/s.txt')
	git(sub_src, 'commit', '-am', 'sub edit')
	git(cs_repo .. '/vendor/sub', 'fetch', sub_src, 'main')
	git(cs_repo .. '/vendor/sub', 'checkout', 'FETCH_HEAD')

	assert(wait_status(cs_repo, { dir = cs_repo }))
	local cs_text = buf_text(0)
	assert(cs_text:find('conflict', 1, true) and cs_text:find('c.txt', 1, true), 'conflict badge missing')
	assert(cs_text:find('submodule', 1, true) and cs_text:find('vendor/sub', 1, true), 'submodule row missing')
	-- Pressing <Tab> on submodule row must stay a single row (no inline diff).
	for i, line in ipairs(api.nvim_buf_get_lines(0, 0, -1, false)) do
		if line:find('vendor/sub', 1, true) then
			api.nvim_win_set_cursor(0, { i, 0 })
			break
		end
	end
	local count_before = api.nvim_buf_line_count(0)
	api.nvim_feedkeys(vim.keycode '<Tab>', 'xt', false)
	vim.wait(150, function()
		return false
	end, 20)
	assert(api.nvim_buf_line_count(0) == count_before, 'submodule must remain a single row')
end, debug.traceback)

vim.fn.delete(temp, 'rf')
if not ok then
	io.stderr:write(err .. '\n')
	vim.cmd 'cquit'
end
print 'PASS: better_git Status discovery, reuse, splits, git init, and bare repo'
vim.cmd 'qa!'
