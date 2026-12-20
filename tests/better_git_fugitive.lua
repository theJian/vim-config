vim.opt.rtp:prepend(vim.fn.getcwd())

local api = vim.api
local fugitive = require 'better_git.fugitive'
local jobs = require 'better_git.jobs'
local status = require 'better_git.status'
local view = require 'better_git.view'

local function wait(fn, msg)
	assert(vim.wait(6000, fn), msg or 'Timed out waiting for condition')
end

local function keys(s)
	api.nvim_feedkeys(vim.keycode(s), 'mx', false)
end

local function git_run(dir, ...)
	local res = vim.system({
		'git',
		'-C',
		dir,
		'-c',
		'user.name=Test User',
		'-c',
		'user.email=test@localhost',
		'-c',
		'commit.gpgsign=false',
		...,
	}):wait()
	return res
end

local function git(dir, ...)
	local res = git_run(dir, ...)
	assert(res.code == 0, res.stderr ~= '' and res.stderr or res.stdout)
	return res.stdout
end

local function write_bytes(path, bytes)
	vim.fn.mkdir(vim.fs.dirname(path), 'p')
	local f = assert(io.open(path, 'wb'))
	assert(f:write(bytes))
	assert(f:close())
end

local function read_bytes(path)
	local f = assert(io.open(path, 'rb'))
	local data = assert(f:read '*a')
	assert(f:close())
	return data
end

local function run_tests()
	local root = vim.fn.tempname() .. ' fug_suite'
	local repo_dir = root .. '/repo space'
	vim.fn.mkdir(repo_dir, 'p')

	local orig_notify = vim.notify
	local alerts = {}
	vim.notify = function(msg, lvl)
		table.insert(alerts, { msg = tostring(msg), lvl = lvl })
	end
	local orig_select = vim.ui.select
	local orig_input = vim.ui.input

	require('better_git').setup()
	-- Verify idempotent setup().
	fugitive.setup()

	git(repo_dir, 'init', '-q', '-b', 'main')
	git(repo_dir, 'config', 'core.autocrlf', 'false')

	-- Seed initial commits and files.
	write_bytes(repo_dir .. '/src/app.lua', 'local a = 1\nlocal b = 2\nlocal c = 3\nlocal d = 4\n')
	write_bytes(repo_dir .. '/exec.sh', '#!/bin/sh\necho v1\n')
	assert(vim.uv.fs_chmod(repo_dir .. '/exec.sh', tonumber('755', 8)))
	write_bytes(repo_dir .. '/crlf "file".txt', 'alpha\r\nbeta')
	git(repo_dir, 'add', '--', 'src/app.lua', 'exec.sh', 'crlf "file".txt')
	git(repo_dir, 'commit', '-qm', 'initial commit')
	local commit1 = vim.trim(git(repo_dir, 'rev-parse', 'HEAD'))

	write_bytes(repo_dir .. '/src/app.lua', 'local a = 10\nlocal b = 2\nlocal c = 30\nlocal d = 4\n')
	write_bytes(repo_dir .. '/notes.txt', 'hello needle one\nsecond line\n')
	git(repo_dir, 'add', '--', 'src/app.lua', 'notes.txt')
	git(repo_dir, 'commit', '-qm', 'second commit')
	local commit2 = vim.trim(git(repo_dir, 'rev-parse', 'HEAD'))

	local repo
	jobs.start(function()
		repo = assert(status.discover(repo_dir))
	end)
	wait(function()
		return repo ~= nil
	end, 'status.discover failed')

	-- 1. Exported URI helpers & spec expansion
	local sample_uri = fugitive.object_uri(repo, ':0:src/app.lua')
	local parsed = assert(fugitive.parse_uri(sample_uri))
	assert(parsed.gitdir == repo.gitdir and parsed.spec == ':0:src/app.lua')
	assert(fugitive.parse_uri('file:///tmp/foo') == nil)

	assert(fugitive.resolve_spec(repo, ':0:%', 'src/app.lua') == ':0:src/app.lua')
	assert(fugitive.resolve_spec(repo, ':%', 'src/app.lua') == ':0:src/app.lua')
	assert(fugitive.resolve_spec(repo, 'HEAD:%', 'src/app.lua') == 'HEAD:src/app.lua')
	assert(fugitive.resolve_spec(repo, commit1 .. ':%', 'src/app.lua') == commit1 .. ':src/app.lua')
	assert(fugitive.resolve_spec(repo, '//0/src/app.lua') == ':0:src/app.lua')
	assert(fugitive.resolve_spec(repo, ':src/app.lua') == ':0:src/app.lua')
	local wt_spec, wt_kind = fugitive.resolve_spec(repo, '%', 'src/app.lua')
	assert(wt_spec == 'src/app.lua' and wt_kind == 'worktree')

	-- 2. Object URI :0:<path> read & atomic write, 100755, CRLF/noeol, 0-byte, BetterGitChanged, stale & binary
	local changed_events = 0
	local ch_au = api.nvim_create_autocmd('User', {
		pattern = 'BetterGitChanged',
		callback = function()
			changed_events = changed_events + 1
		end,
	})

	-- 2a. Executable 100755 preservation + BetterGitChanged + subsequent write + stale detection
	vim.cmd.edit(vim.fn.fnameescape(fugitive.object_uri(repo, ':0:exec.sh')))
	local exec_buf = api.nvim_get_current_buf()
	assert(vim.bo[exec_buf].buftype == 'acwrite' and vim.bo[exec_buf].modifiable and not vim.bo[exec_buf].readonly)
	assert(vim.bo[exec_buf].filetype == 'sh', 'Expected sh filetype, got ' .. vim.bo[exec_buf].filetype)
	api.nvim_buf_set_lines(exec_buf, 1, 2, false, { 'echo v2' })
	local ev_before = changed_events
	vim.cmd.write()
	wait(function()
		return not vim.bo[exec_buf].modified and changed_events > ev_before
	end, 'exec.sh index write did not complete')
	assert(git(repo_dir, 'show', ':exec.sh') == '#!/bin/sh\necho v2\n')
	assert(git(repo_dir, 'ls-files', '--stage', '--', 'exec.sh'):match '^100755 ', 'Lost 100755 mode')
	-- Subsequent :w write must succeed
	api.nvim_buf_set_lines(exec_buf, 1, 2, false, { 'echo v3' })
	vim.cmd.write()
	wait(function()
		return not vim.bo[exec_buf].modified
	end, 'Second write to :0:exec.sh failed')
	assert(git(repo_dir, 'show', ':exec.sh') == '#!/bin/sh\necho v3\n')
	-- External index modification triggers stale check
	write_bytes(repo_dir .. '/exec.sh', '#!/bin/sh\necho external\n')
	git(repo_dir, 'add', '--', 'exec.sh')
	alerts = {}
	api.nvim_buf_set_lines(exec_buf, 1, 2, false, { 'echo stale' })
	vim.cmd.write()
	wait(function()
		for _, a in ipairs(alerts) do
			if a.msg:find('Index entry changed', 1, true) then
				return true
			end
		end
	end, 'Expected stale index error notification')
	assert(vim.bo[exec_buf].modified and git(repo_dir, 'show', ':exec.sh') == '#!/bin/sh\necho external\n')
	api.nvim_buf_delete(exec_buf, { force = true })

	-- 2b. CRLF + noeol + 0-byte write + newly staged untracked 100755 file
	vim.cmd.edit(vim.fn.fnameescape(fugitive.object_uri(repo, ':0:crlf "file".txt')))
	local crlf_buf = api.nvim_get_current_buf()
	assert(vim.bo[crlf_buf].fileformat == 'dos' and not vim.bo[crlf_buf].endofline)
	api.nvim_buf_set_lines(crlf_buf, 1, 2, false, { 'gamma' })
	vim.cmd.write()
	wait(function()
		return not vim.bo[crlf_buf].modified
	end, 'CRLF index write failed')
	assert(git(repo_dir, 'show', ':crlf "file".txt') == 'alpha\r\ngamma')
	api.nvim_buf_set_lines(crlf_buf, 0, -1, false, { '' })
	vim.bo[crlf_buf].endofline = false
	vim.cmd.write()
	wait(function()
		return not vim.bo[crlf_buf].modified
	end, '0-byte index write failed')
	assert(git(repo_dir, 'show', ':crlf "file".txt') == '')
	api.nvim_buf_delete(crlf_buf, { force = true })

	-- Untracked 100755 opened as :0:<path> and staged
	write_bytes(repo_dir .. '/new_exec.sh', '#!/bin/sh\necho new\n')
	assert(vim.uv.fs_chmod(repo_dir .. '/new_exec.sh', tonumber('755', 8)))
	vim.cmd.edit(vim.fn.fnameescape(fugitive.object_uri(repo, ':0:new_exec.sh')))
	local new_exec_buf = api.nvim_get_current_buf()
	api.nvim_buf_set_lines(new_exec_buf, 0, -1, false, { '#!/bin/sh', 'echo staged' })
	vim.bo[new_exec_buf].endofline = true
	vim.cmd.write()
	wait(function()
		return not vim.bo[new_exec_buf].modified
	end, 'New untracked 100755 stage failed')
	assert(git(repo_dir, 'ls-files', '--stage', '--', 'new_exec.sh'):match '^100755 ')
	assert(git(repo_dir, 'show', ':new_exec.sh') == '#!/bin/sh\necho staged\n')
	api.nvim_buf_delete(new_exec_buf, { force = true })

	-- Binary rejection on :0:<path>
	write_bytes(repo_dir .. '/bin.dat', 'a\0b\0c')
	git(repo_dir, 'add', '--', 'bin.dat')
	local ok_bin = pcall(vim.cmd.edit, vim.fn.fnameescape(fugitive.object_uri(repo, ':0:bin.dat')))
	assert(not ok_bin, 'Expected binary :0: edit to fail cleanly')
	git(repo_dir, 'reset', '-q', 'HEAD', '--', 'exec.sh', 'crlf "file".txt', 'new_exec.sh', 'bin.dat')
	git(repo_dir, 'checkout', '--', 'exec.sh', 'crlf "file".txt')
	vim.fn.delete(repo_dir .. '/new_exec.sh')
	vim.fn.delete(repo_dir .. '/bin.dat')

	-- 2c. Historical blob <rev>:<path> + winbar + filetype
	vim.cmd.edit(vim.fn.fnameescape(fugitive.object_uri(repo, commit1 .. ':src/app.lua')))
	local hist_buf = api.nvim_get_current_buf()
	assert(vim.bo[hist_buf].buftype == 'nofile' and not vim.bo[hist_buf].modifiable and vim.bo[hist_buf].readonly)
	assert(vim.bo[hist_buf].filetype == 'lua')
	assert(vim.wo.winbar:find('src/app.lua', 1, true))
	assert(api.nvim_buf_get_lines(hist_buf, 0, -1, false)[1] == 'local a = 1')

	-- 2d. Browsable tree buffer <rev>^{tree} & <rev>:<subdir>/, <CR> descend, - ascend to parent tree & Revision
	vim.cmd.edit(vim.fn.fnameescape(fugitive.object_uri(repo, 'HEAD^{tree}')))
	local tree_buf = api.nvim_get_current_buf()
	assert(not vim.bo[tree_buf].modifiable and vim.bo[tree_buf].readonly)
	local src_line
	for i, l in ipairs(api.nvim_buf_get_lines(tree_buf, 0, -1, false)) do
		if l:find('src/', 1, true) then
			src_line = i
			break
		end
	end
	assert(src_line, 'Missing src/ entry in root tree')
	api.nvim_win_set_cursor(0, { src_line, 0 })
	keys '<CR>'
	assert(api.nvim_buf_get_name(0):find('//HEAD:src', 1, true), 'Did not descend into src/')
	local app_line
	for i, l in ipairs(api.nvim_buf_get_lines(0, 0, -1, false)) do
		if l:find('app.lua', 1, true) then
			app_line = i
			break
		end
	end
	assert(app_line, 'Missing app.lua inside src/ tree')
	api.nvim_win_set_cursor(0, { app_line, 0 })
	keys '<CR>'
	assert(api.nvim_buf_get_name(0):find('//HEAD:src/app.lua', 1, true))
	assert(api.nvim_buf_get_lines(0, 0, -1, false)[1] == 'local a = 10')

	-- Open subdir with trailing slash, ascend with -, then - from root tree opens Revision view
	vim.cmd.edit(vim.fn.fnameescape(fugitive.object_uri(repo, 'HEAD:src/')))
	assert(api.nvim_buf_get_lines(0, 1, 2, false)[1]:find('app.lua', 1, true))
	keys '-'
	assert(api.nvim_buf_get_name(0):find('//HEAD:', 1, true) and not api.nvim_buf_get_name(0):find('src', 1, true))
	keys '-'
	wait(function()
		local v = view.buffers[api.nvim_get_current_buf()]
		return v and v.title == 'Revision' and #v.rows > 0
	end, 'Pressing - at root tree did not open Revision view')
	keys 'q'

	-- Direct better-git-object://<gitdir>//<commit> opens Revision view
	vim.cmd.edit(vim.fn.fnameescape(fugitive.object_uri(repo, commit1)))
	wait(function()
		local v = view.buffers[api.nvim_get_current_buf()]
		return v and v.title == 'Revision' and v.rev == commit1 and #v.rows > 0
	end, 'Commit object URI did not open Revision view')
	keys 'q'

	-- 3. :Gedit / :Gsplit / :Gvsplit / :Gtabedit
	vim.cmd.edit(vim.fn.fnameescape(repo_dir .. '/src/app.lua'))
	local main_win = api.nvim_get_current_win()
	vim.cmd 'Gedit :0:%'
	assert(api.nvim_buf_get_name(0):find('//:0:src/app.lua', 1, true) and vim.bo.buftype == 'acwrite')
	vim.cmd 'Gedit %'
	assert(api.nvim_buf_get_name(0):find('src/app.lua', 1, true) and vim.bo.buftype == '')
	vim.cmd 'Gsplit HEAD:%'
	assert(#api.nvim_tabpage_list_wins(0) == 2 and api.nvim_buf_get_name(0):find('//HEAD:src/app.lua', 1, true))
	vim.cmd.close()
	vim.cmd 'Gvsplit HEAD~1:src/app.lua'
	assert(#api.nvim_tabpage_list_wins(0) == 2 and api.nvim_buf_get_lines(0, 0, -1, false)[1] == 'local a = 1')
	vim.cmd.close()
	vim.cmd('Gtabedit ' .. commit1)
	wait(function()
		local v = view.buffers[api.nvim_get_current_buf()]
		return v and v.title == 'Revision' and #v.rows > 0 and #api.nvim_list_tabpages() == 2
	end, 'Gtabedit commit failed')
	vim.cmd 'tabclose!'
	api.nvim_set_current_win(main_win)
	-- Empty :Gedit -> Status view
	vim.cmd 'Gedit'
	wait(function()
		local v = view.buffers[api.nvim_get_current_buf()]
		return v and v.status
	end, 'Empty :Gedit did not open Status')
	keys 'q'

	-- 4. :Gdiffsplit / :Gvdiffsplit / :Ghdiffsplit + live :diffput/:w + clean diffoff
	vim.cmd.edit(vim.fn.fnameescape(repo_dir .. '/src/app.lua'))
	write_bytes(repo_dir .. '/src/app.lua', 'local a = 999\nlocal b = 2\nlocal c = 30\nlocal d = 4\n')
	vim.cmd 'edit!'
	vim.cmd 'Gdiffsplit'
	assert(#api.nvim_tabpage_list_wins(0) == 2, 'Expected 2 diff windows')
	local idx_win, wt_win
	for _, w in ipairs(api.nvim_tabpage_list_wins(0)) do
		assert(vim.wo[w].diff, 'Expected diff mode on both split windows')
		local b = api.nvim_win_get_buf(w)
		if vim.bo[b].buftype == 'acwrite' then
			idx_win = w
		elseif vim.bo[b].buftype == '' then
			wt_win = w
		end
	end
	assert(idx_win and wt_win, 'Expected live worktree and writable :0: index panes')
	api.nvim_set_current_win(wt_win)
	api.nvim_win_set_cursor(wt_win, { 1, 0 })
	vim.cmd 'diffput'
	api.nvim_set_current_win(idx_win)
	vim.cmd.write()
	wait(function()
		return not vim.bo[api.nvim_win_get_buf(idx_win)].modified
	end, ':diffput + :w on :0: index failed')
	assert(git(repo_dir, 'show', ':src/app.lua'):match '^local a = 999\n')
	-- Close index split -> diffoff automatically clears worktree diff
	api.nvim_win_close(idx_win, false)
	wait(function()
		return api.nvim_get_current_win() == wt_win and not vim.wo[wt_win].diff
	end, 'Closing Gdiffsplit window did not run diffoff')

	-- :Gvdiffsplit HEAD~1 & :Ghdiffsplit HEAD
	vim.cmd 'Gvdiffsplit HEAD~1'
	assert(#api.nvim_tabpage_list_wins(0) == 2)
	local has_ro = false
	for _, w in ipairs(api.nvim_tabpage_list_wins(0)) do
		local b = api.nvim_win_get_buf(w)
		if api.nvim_buf_get_name(b):find('//HEAD~1:src/app.lua', 1, true) then
			has_ro = true
			assert(vim.bo[b].readonly and vim.wo[w].diff)
		end
	end
	assert(has_ro, 'Missing read-only HEAD~1 pane')
	fugitive.diffoff()
	for _, w in ipairs(api.nvim_tabpage_list_wins(0)) do
		if w ~= wt_win then
			api.nvim_win_close(w, true)
		end
	end
	vim.cmd 'Ghdiffsplit HEAD'
	assert(#api.nvim_tabpage_list_wins(0) == 2)
	local pos1 = api.nvim_win_get_position(api.nvim_tabpage_list_wins(0)[1])
	local pos2 = api.nvim_win_get_position(api.nvim_tabpage_list_wins(0)[2])
	assert(pos1[1] ~= pos2[1], 'Ghdiffsplit must create a horizontal split')
	for _, w in ipairs(api.nvim_tabpage_list_wins(0)) do
		if w ~= wt_win then
			api.nvim_win_close(w, true)
		end
	end
	git(repo_dir, 'reset', '-q', 'HEAD', '--', 'src/app.lua')
	git(repo_dir, 'checkout', '--', 'src/app.lua')
	vim.cmd 'edit!'

	-- 5. Conflict stages :1:, :2:, :3: & Automatic 3-way :Gdiffsplit & :Git mergetool
	git(repo_dir, 'switch', '-qc', 'side-branch')
	write_bytes(repo_dir .. '/conflict.txt', 'base\ntheirs line\n')
	git(repo_dir, 'add', 'conflict.txt')
	git(repo_dir, 'commit', '-qm', 'theirs conflict')
	git(repo_dir, 'switch', '-q', 'main')
	write_bytes(repo_dir .. '/conflict.txt', 'base\nours line\n')
	git(repo_dir, 'add', 'conflict.txt')
	git(repo_dir, 'commit', '-qm', 'ours conflict')
	-- Create common ancestor first for stage 1:
	git(repo_dir, 'reset', '--hard', commit2)
	git(repo_dir, 'branch', '-D', 'side-branch')
	write_bytes(repo_dir .. '/conflict.txt', 'ancestor\nshared\n')
	git(repo_dir, 'add', 'conflict.txt')
	git(repo_dir, 'commit', '-qm', 'conflict base')
	git(repo_dir, 'switch', '-qc', 'theirs-br')
	write_bytes(repo_dir .. '/conflict.txt', 'theirs-top\nshared\n')
	git(repo_dir, 'add', 'conflict.txt')
	git(repo_dir, 'commit', '-qm', 'theirs change')
	git(repo_dir, 'switch', '-q', 'main')
	write_bytes(repo_dir .. '/conflict.txt', 'ours-top\nshared\n')
	git(repo_dir, 'add', 'conflict.txt')
	git(repo_dir, 'commit', '-qm', 'ours change')
	local merge_res = git_run(repo_dir, 'merge', 'theirs-br')
	assert(merge_res.code == 1, 'Expected merge conflict')

	-- Read-only :1:, :2:, :3:
	for stage, expected in pairs { ['1'] = 'ancestor', ['2'] = 'ours-top', ['3'] = 'theirs-top' } do
		vim.cmd.edit(vim.fn.fnameescape(fugitive.object_uri(repo, ':' .. stage .. ':conflict.txt')))
		local sb = api.nvim_get_current_buf()
		assert(vim.bo[sb].buftype == 'nofile' and not vim.bo[sb].modifiable and vim.bo[sb].readonly)
		assert(api.nvim_buf_get_lines(sb, 0, -1, false)[1] == expected)
		api.nvim_buf_delete(sb, { force = true })
	end
	local ok_missing = pcall(vim.cmd.edit, vim.fn.fnameescape(fugitive.object_uri(repo, ':2:notes.txt')))
	assert(not ok_missing, 'Expected error when conflict stage is absent')

	-- Automatic 3-way conflict split on :Gdiffsplit
	vim.cmd.edit(vim.fn.fnameescape(repo_dir .. '/conflict.txt'))
	local c_wt_win = api.nvim_get_current_win()
	vim.cmd 'Gdiffsplit'
	assert(#api.nvim_tabpage_list_wins(0) == 3, 'Expected 3-way conflict split')
	local seen_2, seen_3, seen_wt = false, false, false
	for _, w in ipairs(api.nvim_tabpage_list_wins(0)) do
		assert(vim.wo[w].diff)
		local b = api.nvim_win_get_buf(w)
		local bname = api.nvim_buf_get_name(b)
		if bname:find('//:2:conflict.txt', 1, true) then
			seen_2 = true
			assert(vim.bo[b].readonly)
		elseif bname:find('//:3:conflict.txt', 1, true) then
			seen_3 = true
			assert(vim.bo[b].readonly)
		elseif w == c_wt_win then
			seen_wt = true
			assert(vim.bo[b].modifiable and vim.bo[b].buftype == '')
		end
	end
	assert(seen_2 and seen_3 and seen_wt, 'Missing one of 3-way conflict panes')
	-- Also test :Gread --ours / --theirs + :undo on conflict buffer
	api.nvim_set_current_win(c_wt_win)
	local pre_gread = api.nvim_buf_get_lines(0, 0, -1, false)
	vim.cmd 'Gread --ours'
	assert(api.nvim_buf_get_lines(0, 0, -1, false)[1] == 'ours-top')
	vim.cmd 'undo'
	assert(vim.deep_equal(api.nvim_buf_get_lines(0, 0, -1, false), pre_gread), ':undo after :Gread failed')
	vim.cmd 'Gread --theirs'
	assert(api.nvim_buf_get_lines(0, 0, -1, false)[1] == 'theirs-top')
	vim.cmd 'undo'
	assert(vim.deep_equal(api.nvim_buf_get_lines(0, 0, -1, false), pre_gread))
	for _, w in ipairs(api.nvim_tabpage_list_wins(0)) do
		if w ~= c_wt_win then
			api.nvim_win_close(w, true)
		end
	end
	wait(function()
		return not vim.wo[c_wt_win].diff
	end)

	-- :Git mergetool opens BetterGitResolve conflict tab
	vim.cmd 'Git mergetool'
	wait(function()
		return vim.fn.exists ':BetterGitResolve' == 2 and #api.nvim_list_tabpages() == 2
	end, ':Git mergetool did not open native conflict resolver')
	vim.cmd 'tabclose!'
	git(repo_dir, 'merge', '--abort')
	git(repo_dir, 'branch', '-D', 'theirs-br')
	git(repo_dir, 'reset', '--hard', '-q', commit2)
	vim.cmd.edit(vim.fn.fnameescape(repo_dir .. '/src/app.lua'))

	-- 6. Upgraded compare.lua live WORKTREE check
	jobs.start(function()
		require('better_git.compare').open(repo, 'src/app.lua', { 'HEAD', 'INDEX', 'WORKTREE' }, true)
	end)
	wait(function()
		return #api.nvim_tabpage_list_wins(0) == 3
	end, 'compare.open did not open')
	local cmp_tab = api.nvim_get_current_tabpage()
	local cmp_wt_buf, cmp_wt_win
	for _, w in ipairs(api.nvim_tabpage_list_wins(cmp_tab)) do
		local b = api.nvim_win_get_buf(w)
		if vim.bo[b].buftype == '' then
			cmp_wt_buf, cmp_wt_win = b, w
		end
	end
	assert(cmp_wt_buf and vim.bo[cmp_wt_buf].modifiable, 'compare.lua WORKTREE pane must be live editable')
	api.nvim_set_current_win(cmp_wt_win)
	local disk_before = read_bytes(repo_dir .. '/src/app.lua')
	api.nvim_buf_set_lines(cmp_wt_buf, 0, 1, false, { 'local a = 555' })
	assert(read_bytes(repo_dir .. '/src/app.lua') == disk_before, 'Unsaved WORKTREE edit touched disk')
	vim.ui.select = function(_, _, cb)
		cb 'Keep editing'
	end
	keys 'q'
	vim.wait(50)
	assert(api.nvim_get_current_tabpage() == cmp_tab, 'Keep editing should keep compare open')
	vim.ui.select = function(_, _, cb)
		cb 'Close without saving'
	end
	keys 'q'
	wait(function()
		return not api.nvim_tabpage_is_valid(cmp_tab)
	end, 'Close without saving failed')
	api.nvim_buf_call(cmp_wt_buf, function()
		vim.cmd 'silent! edit!'
	end)
	vim.ui.select = orig_select

	-- 7. :Gread (from :0: and HEAD~1) + :undo preservation
	vim.cmd.edit(vim.fn.fnameescape(repo_dir .. '/src/app.lua'))
	write_bytes(repo_dir .. '/src/app.lua', 'local a = 111\nlocal b = 2\nlocal c = 30\nlocal d = 4\n')
	vim.cmd 'edit!'
	api.nvim_buf_set_lines(0, 0, 1, false, { 'local a = 222' })
	vim.cmd 'Gread'
	assert(api.nvim_buf_get_lines(0, 0, 1, false)[1] == 'local a = 10', ':Gread from index failed')
	vim.cmd 'undo'
	assert(api.nvim_buf_get_lines(0, 0, 1, false)[1] == 'local a = 222', ':undo did not restore exact draft text')
	vim.cmd 'Gread HEAD~1'
	assert(api.nvim_buf_get_lines(0, 0, 1, false)[1] == 'local a = 1')
	vim.cmd 'undo'
	assert(api.nvim_buf_get_lines(0, 0, 1, false)[1] == 'local a = 222')
	git(repo_dir, 'checkout', '--', 'src/app.lua')
	vim.cmd 'edit!'

	-- 8. :Gwrite & :Gwq (worktree + index + split close)
	api.nvim_buf_set_lines(0, 0, 1, false, { 'local a = 77' })
	vim.cmd 'Gwrite'
	wait(function()
		return not jobs.is_locked(repo)
			and not vim.bo.modified
			and git(repo_dir, 'show', ':src/app.lua'):match '^local a = 77\n'
	end, ':Gwrite on worktree failed')
	vim.cmd 'Gsplit :0:%'
	local split_idx_buf = api.nvim_get_current_buf()
	assert(vim.bo[split_idx_buf].buftype == 'acwrite' and #api.nvim_tabpage_list_wins(0) == 2)
	api.nvim_buf_set_lines(split_idx_buf, 0, 1, false, { 'local a = 88' })
	vim.cmd 'Gwq'
	wait(function()
		return not jobs.is_locked(repo)
			and #api.nvim_tabpage_list_wins(0) == 1
			and git(repo_dir, 'show', ':src/app.lua'):match '^local a = 88\n'
	end, ':Gwq on :0: failed to write and close window')
	-- Also test :Gwq on worktree split
	vim.cmd 'vsplit'
	api.nvim_buf_set_lines(0, 0, 1, false, { 'local a = 89' })
	vim.cmd 'Gwq'
	wait(function()
		return not jobs.is_locked(repo)
			and #api.nvim_tabpage_list_wins(0) == 1
			and git(repo_dir, 'show', ':src/app.lua'):match '^local a = 89\n'
	end, ':Gwq on worktree failed to stage and close window')
	git(repo_dir, 'reset', '-q', 'HEAD', '--', 'src/app.lua')
	git(repo_dir, 'checkout', '--', 'src/app.lua')
	vim.cmd 'edit!'

	-- 9. :GRename & :GMove + old ghost buffer wiped
	local old_app_buf = api.nvim_get_current_buf()
	vim.cmd 'GRename renamed.lua'
	wait(function()
		return not jobs.is_locked(repo) and api.nvim_buf_get_name(0):find('src/renamed.lua', 1, true) ~= nil
	end, ':GRename inside subdir failed')
	assert(not api.nvim_buf_is_valid(old_app_buf), 'Old buffer leaked after :GRename')
	assert(vim.uv.fs_lstat(repo_dir .. '/src/app.lua') == nil)
	assert(vim.uv.fs_lstat(repo_dir .. '/src/renamed.lua') ~= nil)

	local renamed_buf = api.nvim_get_current_buf()
	vim.cmd 'GMove moved_dir/app.lua'
	wait(function()
		return not jobs.is_locked(repo) and api.nvim_buf_get_name(0):find('moved_dir/app.lua', 1, true) ~= nil
	end, ':GMove across dirs failed')
	assert(not api.nvim_buf_is_valid(renamed_buf), 'Old buffer leaked after :GMove')
	-- Move back to src/app.lua and reset index
	vim.cmd 'GMove src/app.lua'
	wait(function()
		return not jobs.is_locked(repo) and api.nvim_buf_get_name(0):find('src/app.lua', 1, true) ~= nil
	end)
	git(repo_dir, 'reset', '-q', 'HEAD')

	-- 10. :GDelete / :GRemove / :GUnlink
	write_bytes(repo_dir .. '/temp_tracked.txt', 'track me\n')
	git(repo_dir, 'add', 'temp_tracked.txt')
	git(repo_dir, 'commit', '-qm', 'add temp_tracked')
	vim.cmd.edit(vim.fn.fnameescape(repo_dir .. '/temp_tracked.txt'))
	local td_buf = api.nvim_get_current_buf()
	api.nvim_buf_set_lines(td_buf, 0, 1, false, { 'dirty' })
	local ok_dirty_del = pcall(vim.cmd, 'GDelete')
	assert(not ok_dirty_del, ':GDelete must reject dirty buffer without !')
	vim.cmd 'GDelete!'
	wait(function()
		return not jobs.is_locked(repo)
			and not api.nvim_buf_is_valid(td_buf)
			and vim.uv.fs_lstat(repo_dir .. '/temp_tracked.txt') == nil
	end, ':GDelete! failed on sole window')
	assert(#api.nvim_list_wins() >= 1, 'Sole window crashed on :GDelete!')

	write_bytes(repo_dir .. '/untracked_del.txt', 'bye\n')
	vim.cmd.edit(vim.fn.fnameescape(repo_dir .. '/untracked_del.txt'))
	local ut_buf = api.nvim_get_current_buf()
	vim.cmd 'GUnlink'
	wait(function()
		return not jobs.is_locked(repo)
			and not api.nvim_buf_is_valid(ut_buf)
			and vim.uv.fs_lstat(repo_dir .. '/untracked_del.txt') == nil
	end, ':GUnlink failed on untracked file')
	git(repo_dir, 'reset', '--hard', '-q', 'HEAD~1')

	-- 11. :Ggrep & :Glgrep
	vim.cmd.edit(vim.fn.fnameescape(repo_dir .. '/src/app.lua'))
	vim.cmd 'Ggrep needle'
	local qf = vim.fn.getqflist()
	assert(#qf == 1 and qf[1].lnum == 1 and qf[1].col == 7 and qf[1].text:find('needle', 1, true))
	assert(api.nvim_buf_get_name(qf[1].bufnr):find('notes.txt', 1, true))
	assert(vim.fn.getqflist({ winid = 0 }).winid > 0, 'Expected :copen on :Ggrep')
	vim.cmd 'cclose'

	vim.cmd 'Ggrep! needle'
	assert(vim.fn.getqflist({ winid = 0 }).winid == 0, ':Ggrep! should not open quickfix window')

	vim.cmd.edit(vim.fn.fnameescape(repo_dir .. '/notes.txt'))
	vim.cmd 'Glgrep second'
	local ll = vim.fn.getloclist(0)
	assert(#ll == 1 and ll[1].lnum == 2 and ll[1].col == 1 and ll[1].text:find('second', 1, true))
	assert(vim.fn.getloclist(0, { winid = 0 }).winid > 0, 'Expected :lopen on :Glgrep')
	vim.cmd 'lclose'

	-- 12. :[range]Gclog & :[range]Gllog
	vim.cmd.edit(vim.fn.fnameescape(repo_dir .. '/src/app.lua'))
	vim.cmd 'Gclog'
	local clog_qf = vim.fn.getqflist()
	assert(#clog_qf == 2, 'Expected 2 repo commit log entries, got ' .. #clog_qf)
	assert(clog_qf[1].text:match '^%x+ %(.+ %d%d%d%d%-%d%d%-%d%d%) ')
	local first_uri = api.nvim_buf_get_name(clog_qf[1].bufnr)
	assert(first_uri:find('//' .. commit2, 1, true))
	vim.cmd 'cclose'
	vim.cmd 'cc 1'
	wait(function()
		local v = view.buffers[api.nvim_get_current_buf()]
		return v and v.title == 'Revision' and v.rev == commit2 and #v.rows > 0
	end, 'Opening commit entry from :Gclog did not open Revision view')
	keys 'q'

	-- Line-range -L history & opening entry via :cc / :cnext
	vim.cmd.edit(vim.fn.fnameescape(repo_dir .. '/src/app.lua'))
	vim.cmd '1,3Gclog'
	local range_qf = vim.fn.getqflist()
	assert(#range_qf == 2, 'Expected 2 -L line-range commits for src/app.lua')
	local range_uri = api.nvim_buf_get_name(range_qf[2].bufnr)
	assert(range_uri:find(':' .. 'src/app.lua', 1, true), 'Expected <oid>:src/app.lua in range :Gclog')
	vim.cmd 'cclose'
	vim.cmd 'cc 2'
	assert(api.nvim_buf_get_name(0):find(commit1 .. ':src/app.lua', 1, true))
	assert(api.nvim_buf_get_lines(0, 0, 1, false)[1] == 'local a = 1')

	vim.cmd.edit(vim.fn.fnameescape(repo_dir .. '/src/app.lua'))
	vim.cmd '1,2Gllog'
	local llog = vim.fn.getloclist(0)
	assert(#llog >= 2)
	vim.cmd 'lclose'

	-- File-scoped :Gclog -- <path> without -L
	vim.cmd 'Gclog -- notes.txt'
	local notes_qf = vim.fn.getqflist()
	assert(#notes_qf == 1 and api.nvim_buf_get_name(notes_qf[1].bufnr):find(commit2 .. ':notes.txt', 1, true))
	vim.cmd 'cclose'

	-- 13. :Git / :G routing, literal_pathspecs=false, editor bridge, arbitrary commands, --paginate/bang, completion
	vim.cmd.edit(vim.fn.fnameescape(repo_dir .. '/src/app.lua'))

	-- Completion checks
	local sub_comp = vim.fn.getcompletion('Git co', 'cmdline')
	assert(vim.list_contains(sub_comp, 'commit') and vim.list_contains(sub_comp, 'config'))
	local opt_comp = vim.fn.getcompletion('Git commit --', 'cmdline')
	assert(vim.list_contains(opt_comp, '--amend'))
	local ref_comp = vim.fn.getcompletion('Git checkout ', 'cmdline')
	assert(vim.list_contains(ref_comp, 'main'))

	-- :Git (status), :tab Git, :Git blame, :Git diff, :Git log, :Git reflog, :Git show
	vim.cmd 'tab Git'
	wait(function()
		local v = view.buffers[api.nvim_get_current_buf()]
		return v and v.status and #api.nvim_list_tabpages() == 2
	end, ':tab Git failed')
	vim.cmd 'tabclose!'

	vim.cmd 'Git blame'
	wait(function()
		local v = view.buffers[api.nvim_get_current_buf()]
		return v and v.title == 'Blame'
	end, ':Git blame failed')
	keys 'q'

	write_bytes(repo_dir .. '/src/app.lua', 'local a = 10\nlocal b = 2\nlocal c = 30\nlocal d = 5\n')
	vim.cmd 'Git diff'
	wait(function()
		local v = view.buffers[api.nvim_get_current_buf()]
		return v and v.title == 'Diff'
	end, ':Git diff failed')
	keys 'q'

	vim.cmd 'Git log -n 2'
	wait(function()
		local v = view.buffers[api.nvim_get_current_buf()]
		return v and v.title == 'Log'
	end, ':Git log failed')
	keys 'q'

	vim.cmd 'G reflog'
	wait(function()
		local v = view.buffers[api.nvim_get_current_buf()]
		return v and v.title == 'Log'
	end, ':G reflog failed')
	keys 'q'

	vim.cmd('Git show ' .. commit1)
	wait(function()
		local v = view.buffers[api.nvim_get_current_buf()]
		return v and v.title == 'Revision' and v.rev == commit1 and #v.rows > 0
	end, ':Git show <commit> failed')
	keys 'q'

	vim.cmd('Git show ' .. commit1 .. ':src/app.lua')
	wait(function()
		return api.nvim_buf_get_name(0):find(commit1 .. ':src/app.lua', 1, true) ~= nil
	end, ':Git show <rev>:<path> failed')
	assert(api.nvim_buf_get_lines(0, 0, 1, false)[1] == 'local a = 1')
	vim.cmd.edit(vim.fn.fnameescape(repo_dir .. '/src/app.lua'))

	vim.cmd 'Gvsplit'
	wait(function()
		local v = view.buffers[api.nvim_get_current_buf()]
		return v and v.status and #api.nvim_tabpage_list_wins(0) == 2
	end, 'Empty :Gvsplit failed')
	keys 'q'

	-- literal_pathspecs = false glob add + editor bridge on :Git commit
	write_bytes(repo_dir .. '/glob1.txt', 'g1\n')
	write_bytes(repo_dir .. '/glob2.txt', 'g2\n')
	vim.cmd 'Git add *.txt'
	wait(function()
		local staged = git(repo_dir, 'diff', '--cached', '--name-only')
		return not jobs.is_locked(repo) and staged:find('glob1.txt', 1, true) and staged:find('glob2.txt', 1, true)
	end, ':Git add *.txt glob failed')

	git(repo_dir, 'config', 'user.name', 'Test User')
	git(repo_dir, 'config', 'user.email', 'test@localhost')
	vim.cmd 'Git commit'
	wait(function()
		return vim.bo.filetype == 'gitcommit'
	end, ':Git commit did not open gitcommit editor bridge')
	api.nvim_buf_set_lines(0, 0, 1, false, { 'feat: committed via :Git editor bridge' })
	keys '<C-c><C-c>'
	wait(function()
		return not jobs.is_locked(repo)
			and vim.trim(git(repo_dir, 'log', '-1', '--format=%s')) == 'feat: committed via :Git editor bridge'
	end, ':Git commit editor bridge did not finish commit')

	-- Arbitrary write (:Git checkout -b), read (:Git rev-parse HEAD, multi-line text, --paginate, bang)
	local ev_co = changed_events
	vim.cmd 'Git checkout -b topic-test'
	wait(function()
		return not jobs.is_locked(repo)
			and vim.trim(git(repo_dir, 'branch', '--show-current')) == 'topic-test'
			and changed_events > ev_co
	end, ':Git checkout -b failed')

	alerts = {}
	vim.cmd 'Git rev-parse --short HEAD'
	wait(function()
		return #alerts > 0
	end, ':Git rev-parse did not emit output')

	vim.cmd 'Git --paginate for-each-ref'
	wait(function()
		local v = view.buffers[api.nvim_get_current_buf()]
		return v and vim.startswith(v.title, 'Git:')
	end, ':Git --paginate multi-line output failed')
	keys 'q'

	vim.cmd 'Git config bettergit.testval ok'
	wait(function()
		return not jobs.is_locked(repo)
			and vim.trim(git_run(repo_dir, 'config', '--get', 'bettergit.testval').stdout) == 'ok'
	end, ':Git config write failed')

	vim.cmd 'Git! rev-parse --verify nonexistent-ref-check'
	vim.wait(100)

	api.nvim_del_autocmd(ch_au)
	vim.notify = orig_notify
	vim.ui.select = orig_select
	vim.ui.input = orig_input
	vim.fn.delete(root, 'rf')
end

local ok, err = xpcall(run_tests, debug.traceback)
if not ok then
	io.stderr:write(tostring(err) .. '\n')
	vim.cmd 'cquit 1'
end
print 'Better Git Milestone 5a Fugitive commands, object URIs, live diffsplits & quickfix passed'
