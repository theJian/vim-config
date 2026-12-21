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

	-- 14. Milestone 5b — Multi-style Blame (gutter, virtual, eol, monolithic), age buckets, --contents -, nav, actions
	do
		local blame_mod = require 'better_git.blame'
		local blame_dir = root .. '/blame_repo'
		vim.fn.mkdir(blame_dir, 'p')
		git(blame_dir, 'init', '-q', '-b', 'main')

		local function git_dated(ago_sec, msg)
			local ts = tostring(os.time() - ago_sec) .. ' +0000'
			local argv = {
				'git',
				'-C',
				blame_dir,
				'-c',
				'user.name=Blame Tester',
				'-c',
				'user.email=blame@localhost',
				'-c',
				'commit.gpgsign=false',
				'commit',
				'-qm',
				msg,
			}
			local res = vim.system(argv, { env = { GIT_AUTHOR_DATE = ts, GIT_COMMITTER_DATE = ts } }):wait()
			assert(res.code == 0, res.stderr)
			return vim.trim(git(blame_dir, 'rev-parse', 'HEAD'))
		end

		-- Commit 1 (400 days ago -> Age4): lines 1..3 + 6..7
		write_bytes(
			blame_dir .. '/multi.lua',
			table.concat({
				'local line1 = 1',
				'local line2 = 2',
				'local line3 = 3',
				'local temp4 = 4',
				'local temp5 = 5',
				'local line6 = 6',
				'local line7 = 7',
				'local moveme = 8',
				'',
			}, '\n')
		)
		git(blame_dir, 'add', 'multi.lua')
		local c_age4 = git_dated(400 * 86400, 'c1 oldest')

		-- Commit 2 (40 days ago -> Age3): lines 4..5
		write_bytes(
			blame_dir .. '/multi.lua',
			table.concat({
				'local line1 = 1',
				'local line2 = 2',
				'local line3 = 3',
				'local mid4 = 4',
				'local mid5 = 5',
				'local line6 = 6',
				'local line7 = 7',
				'local moveme = 8',
				'',
			}, '\n')
		)
		git(blame_dir, 'add', 'multi.lua')
		local c_age3 = git_dated(40 * 86400, 'c2 middle')

		-- Commit 3 (10 days ago -> Age2): add whitespace-only tweak on line 2 & move line 8 to line 9
		write_bytes(
			blame_dir .. '/multi.lua',
			table.concat({
				'local line1 = 1',
				'local line2  =  2',
				'local line3 = 3',
				'local mid4 = 4',
				'local mid5 = 5',
				'local line6 = 6',
				'local line7 = 7',
				'local recent8 = 88',
				'local moveme = 8',
				'',
			}, '\n')
		)
		git(blame_dir, 'add', 'multi.lua')
		local c_age2 = git_dated(10 * 86400, 'c3 recent-ish')

		-- Commit 4 (1 hour ago -> Age1): touch line 8
		write_bytes(
			blame_dir .. '/multi.lua',
			table.concat({
				'local line1 = 1',
				'local line2  =  2',
				'local line3 = 3',
				'local mid4 = 4',
				'local mid5 = 5',
				'local line6 = 6',
				'local line7 = 7',
				'local recent8 = 99',
				'local moveme = 8',
				'',
			}, '\n')
		)
		git(blame_dir, 'add', 'multi.lua')
		local c_age1 = git_dated(3600, 'c4 brand new')

		local brepo
		jobs.start(function()
			brepo = assert(status.discover(blame_dir))
		end)
		wait(function()
			return brepo ~= nil
		end, 'blame_repo discover failed')

		vim.cmd 'silent! only'
		vim.cmd 'filetype on'
		vim.cmd.edit(vim.fn.fnameescape(blame_dir .. '/multi.lua'))
		local src_buf = api.nvim_get_current_buf()
		local src_win = api.nvim_get_current_win()
		assert(vim.bo[src_buf].filetype == 'lua')
		-- Save a buffer-local mapping on 'c' to verify clean save & restore on quit.
		local sentinel_ran = false
		vim.keymap.set('n', 'c', function()
			sentinel_ran = true
		end, { buffer = src_buf })

		-- Open default :Git blame -> gutter style
		vim.cmd 'Git blame'
		wait(function()
			local v = view.buffers[api.nvim_get_current_buf()]
			return v and v.title == 'Blame' and #api.nvim_tabpage_list_wins(0) == 2
		end, 'Default :Git blame did not open gutter split')

		local gutter_win = api.nvim_get_current_win()
		local bv = assert(view.buffers[api.nvim_get_current_buf()])
		assert(gutter_win ~= src_win)
		assert(vim.wo[gutter_win].scrollbind and vim.wo[gutter_win].cursorbind and not vim.wo[gutter_win].wrap)
		assert(vim.wo[src_win].scrollbind and vim.wo[src_win].cursorbind and not vim.wo[src_win].wrap)
		assert(api.nvim_win_get_position(gutter_win)[2] < api.nvim_win_get_position(src_win)[2], 'Gutter must be left')

		-- Verify continuation bar '  │' and age buckets Age1..4
		local g_lines = api.nvim_buf_get_lines(bv.buf, 0, -1, false)
		assert(g_lines[1]:find(c_age4:sub(1, 8), 1, true), 'Line 1 missing short oid: ' .. g_lines[1])
		assert(g_lines[5] == '  │', 'Expected continuation bar on chunk line 2, got: ' .. vim.inspect(g_lines[5]))
		local g_marks = api.nvim_buf_get_extmarks(bv.buf, view.ns, 0, -1, { details = true })
		local seen_ages = {}
		for _, m in ipairs(g_marks) do
			if m[4].hl_group and vim.startswith(m[4].hl_group, 'BetterGitBlameAge') then
				seen_ages[m[4].hl_group] = true
			end
		end
		for i = 1, 4 do
			assert(seen_ages['BetterGitBlameAge' .. i], 'Missing BetterGitBlameAge' .. i)
		end

		-- Toggle -w (ignore whitespace): line 2 returns from c_age2 to c_age4!
		assert(g_lines[2]:find(c_age2:sub(1, 8), 1, true), 'Expected c_age2 on line 2 before -w')
		keys '-w'
		wait(function()
			local cur_lines = api.nvim_buf_get_lines(bv.buf, 0, -1, false)
			return cur_lines[2] == '  │' and cur_lines[3] == '  │' and bv.rows[2].oid == c_age4
		end, '-w did not re-attribute whitespace line to c_age4')

		-- Now with lines 1..3 = c_age4, 4..5 = c_age3, 6..7 = c_age4: test ]c / [c / ]s / [s chunk-start navigation!
		api.nvim_win_set_cursor(gutter_win, { 1, 0 })
		keys ']c'
		assert(api.nvim_win_get_cursor(gutter_win)[1] == 4, ']c from line 1 must land on line 4')
		api.nvim_win_set_cursor(gutter_win, { 5, 0 })
		keys ']c'
		assert(api.nvim_win_get_cursor(gutter_win)[1] == 6, ']c from line 5 must land on line 6')
		keys '[c'
		assert(api.nvim_win_get_cursor(gutter_win)[1] == 4, '[c from line 6 must land on chunk start line 4, not 5')
		api.nvim_win_set_cursor(gutter_win, { 5, 0 })
		keys '[c'
		assert(api.nvim_win_get_cursor(gutter_win)[1] == 1, '[c from line 5 must land on chunk start line 1, not 3')
		keys ']s'
		assert(api.nvim_win_get_cursor(gutter_win)[1] == 6, ']s from c_age4 chunk 1 must land on c_age4 chunk 2 (line 6)')
		api.nvim_win_set_cursor(gutter_win, { 7, 0 })
		keys '[s'
		assert(api.nvim_win_get_cursor(gutter_win)[1] == 1, '[s from line 7 must land on c_age4 chunk 1 start (line 1)')

		-- Toggle -M (move detection) & toggle -w back off
		keys '-M'
		wait(function()
			return vim.wo[gutter_win].winbar:find('%-M') ~= nil
		end, '-M did not update winbar')
		keys '-M'
		wait(function()
			return not vim.wo[gutter_win].winbar:find('%-M')
		end, 'Toggling -M off failed')
		keys '-w'
		wait(function()
			return bv.rows[2].oid == c_age2
		end, 'Toggling -w off failed')

		-- Unsaved in-memory modification + --contents - attribution
		api.nvim_buf_set_lines(src_buf, 0, 1, false, { 'local line1 = 999' })
		assert(vim.bo[src_buf].modified)
		-- Re-run blame via -w -> line 1 attributed to 00000000
		keys '-w'
		wait(function()
			return bv.rows[1].oid:match '^0+$' ~= nil
		end, 'Unsaved edit not attributed to 00000000 via --contents -')
		local uncomm_line = api.nvim_buf_get_lines(bv.buf, 0, 1, false)[1]
		assert(
			uncomm_line:find('00000000', 1, true) and uncomm_line:find('Uncommitted', 1, true),
			'Unexpected uncommitted gutter line: ' .. uncomm_line
		)
		api.nvim_buf_call(src_buf, function()
			vim.cmd 'silent! undo'
		end)
		vim.bo[src_buf].modified = false
		keys '-w'
		wait(function()
			return bv.rows[1].oid == c_age4 and not vim.wo[gutter_win].winbar:find('%-w')
		end, 'Toggling -w off after undo failed')

		-- Toggle A / m (author/age) and C (hash) in gutter
		local before_toggle = api.nvim_buf_get_lines(bv.buf, 0, 1, false)[1]
		keys 'A'
		local no_author = api.nvim_buf_get_lines(bv.buf, 0, 1, false)[1]
		assert(not no_author:find('Blame Tester', 1, true))
		keys 'A'
		assert(api.nvim_buf_get_lines(bv.buf, 0, 1, false)[1] == before_toggle)
		keys 'm'
		local no_author_m = api.nvim_buf_get_lines(bv.buf, 0, 1, false)[1]
		assert(not no_author_m:find('Blame Tester', 1, true), 'm did not hide author/date column')
		assert(no_author_m == no_author, 'm did not match A toggle output')
		keys 'm'
		assert(api.nvim_buf_get_lines(bv.buf, 0, 1, false)[1] == before_toggle, 'm did not restore author/date column')
		keys 'C'
		local no_hash = api.nvim_buf_get_lines(bv.buf, 0, 1, false)[1]
		assert(not no_hash:find(c_age4:sub(1, 8), 1, true))
		keys 'C'
		assert(api.nvim_buf_get_lines(bv.buf, 0, 1, false)[1] == before_toggle)

		-- Cycle styles: gutter -> virtual -> eol -> monolithic -> gutter
		keys 'c'
		assert(#api.nvim_tabpage_list_wins(0) == 1 and api.nvim_get_current_buf() == src_buf)
		assert(not vim.wo[src_win].scrollbind and not vim.wo[src_win].cursorbind)
		local blame_ns = api.nvim_get_namespaces().better_git_blame
		local virt_marks = api.nvim_buf_get_extmarks(src_buf, blame_ns, 0, -1, { details = true })
		assert(#virt_marks > 0 and virt_marks[1][4].virt_lines ~= nil, 'virtual style missing virt_lines_above')
		-- Verify ]c / [c and :BetterGit do blame-* work in virtual style
		api.nvim_win_set_cursor(src_win, { 1, 0 })
		keys ']c'
		assert(api.nvim_win_get_cursor(src_win)[1] == 2)
		vim.cmd 'BetterGit do blame-next-chunk'
		assert(api.nvim_win_get_cursor(src_win)[1] == 3)

		keys 'c' -- cycle: virtual -> eol
		assert(api.nvim_get_current_buf() == src_buf)
		local eol_marks = api.nvim_buf_get_extmarks(src_buf, blame_ns, 0, -1, { details = true })
		assert(#eol_marks > 0 and eol_marks[1][4].virt_text_pos == 'eol', 'eol style missing eol virt_text')

		keys 'c' -- eol -> monolithic
		local mono_v = view.buffers[api.nvim_get_current_buf()]
		assert(mono_v and mono_v.title == 'Blame' and #api.nvim_tabpage_list_wins(0) == 1)
		local mono_l1 = api.nvim_buf_get_lines(mono_v.buf, 0, 1, false)[1]
		assert(mono_l1:find(c_age4:sub(1, 10), 1, true) and mono_l1:find('local line1 = 1', 1, true))

		-- Actions in monolithic: -C flag, yy, D, o (split), O (tab), <CR>
		keys '-C'
		wait(function()
			return vim.wo.winbar:find('%-C') ~= nil
		end, '-C did not update winbar')
		keys '-C'
		wait(function()
			return not vim.wo.winbar:find('%-C')
		end, 'Toggling -C off failed')
		api.nvim_win_set_cursor(0, { 8, 0 })
		keys 'yy'
		assert(vim.fn.getreg '"' == c_age1)
		keys 'D'
		wait(function()
			local dv = view.buffers[api.nvim_get_current_buf()]
			return dv and dv.title == 'Diff'
		end, 'Blame D did not open Diff')
		keys 'q'
		assert(view.buffers[api.nvim_get_current_buf()] == mono_v)

		keys 'o'
		wait(function()
			local rv = view.buffers[api.nvim_get_current_buf()]
			return rv and rv.title == 'Revision' and rv.rev == c_age1 and #api.nvim_tabpage_list_wins(0) == 2
		end, 'Blame o did not open split Revision')
		keys 'q'
		assert(#api.nvim_tabpage_list_wins(0) == 1 and view.buffers[api.nvim_get_current_buf()] == mono_v)

		keys 'O'
		wait(function()
			local rv = view.buffers[api.nvim_get_current_buf()]
			return rv and rv.title == 'Revision' and rv.rev == c_age1 and #api.nvim_list_tabpages() == 2
		end, 'Blame O did not open tab Revision')
		keys 'q'
		assert(#api.nvim_list_tabpages() == 1 and view.buffers[api.nvim_get_current_buf()] == mono_v)

		keys '<CR>'
		wait(function()
			local rv = view.buffers[api.nvim_get_current_buf()]
			return rv and rv.title == 'Revision' and rv.rev == c_age1
		end, 'Blame <CR> did not open Revision')
		keys 'q'
		assert(view.buffers[api.nvim_get_current_buf()] == mono_v)

		keys 'c' -- monolithic -> gutter
		assert(#api.nvim_tabpage_list_wins(0) == 2)
		gutter_win = api.nvim_get_current_win()

		-- Parent reblame with p, -, and ~ preserving gutter style!
		-- Commit chain (oldest -> newest): c_age4 -> c_age3 -> c_age2 -> c_age1.
		api.nvim_win_set_cursor(gutter_win, { 8, 0 }) -- line 8 is c_age1 (previous = c_age2)
		keys 'p'
		wait(function()
			local cur = view.buffers[api.nvim_get_current_buf()]
			return cur and cur.title == 'Blame' and cur.rev == c_age2 and #api.nvim_tabpage_list_wins(0) == 2
		end, 'Blame p did not reblame previous revision in gutter style')

		-- Now at c_age2, line 2 was modified in c_age2 (previous = c_age3) -> test '-'
		api.nvim_win_set_cursor(0, { 2, 0 })
		keys '-'
		wait(function()
			local cur = view.buffers[api.nvim_get_current_buf()]
			return cur and cur.title == 'Blame' and cur.rev == c_age3
		end, 'Blame - did not reblame previous revision')

		-- Test '~' from c_age3 -> rev~1 = c_age4
		api.nvim_win_set_cursor(0, { 4, 0 })
		keys '~'
		wait(function()
			local cur = view.buffers[api.nvim_get_current_buf()]
			return cur and cur.title == 'Blame' and cur.rev == c_age4
		end, 'Blame ~ did not reblame rev~1')

		-- Quit blame with q -> restores original src_buf, closes gutter, clears scrollbind/cursorbind & restores 'c' map!
		keys 'q'
		assert(#api.nvim_tabpage_list_wins(0) == 1)
		assert(api.nvim_get_current_buf() == src_buf)
		assert(not vim.wo[src_win].scrollbind and not vim.wo[src_win].cursorbind)
		assert(#api.nvim_buf_get_extmarks(src_buf, blame_ns, 0, -1, {}) == 0)
		assert(blame_mod.for_buf(src_buf) == nil)
		keys 'c'
		assert(sentinel_ran, 'Original buffer-local mapping on source buffer was not restored on quit')

		-- Verify --reverse removal 'survives  ' exact 10-char column alignment!
		local rem_v
		jobs.start(function()
			rem_v = blame_mod.open(brepo, 'multi.lua', c_age4 .. '..' .. c_age1, true, 1, true)
		end)
		wait(function()
			return rem_v ~= nil and #rem_v.rows > 0
		end, 'Removal blame open failed')
		local rem_lines = api.nvim_buf_get_lines(rem_v.buf, 0, -1, false)
		local s_prefix = rem_lines[1]:sub(1, 10)
		local c_prefix = rem_lines[2]:sub(1, 10)
		assert(s_prefix == 'survives  ', 'Expected exact 10-char survives alignment, got: ' .. vim.inspect(s_prefix))
		assert(#s_prefix == #c_prefix and rem_lines[1]:sub(11, 12) == '  ' and rem_lines[2]:sub(11, 12) == '  ')
		rem_v.back()
		api.nvim_buf_delete(src_buf, { force = true })
	end

	-- 15. Milestone 5b — Forge URL parsing, :GBrowse / :GBrowse!, browse_hosts, go view binding, :BetterGit do browse
	do
		local browse = require 'better_git.browse'
		local config = require 'better_git.config'

		-- 15a. All 6 forge families (SSH & HTTPS, subgroups, custom ports, Azure variants)
		local p_gh = browse.parse_remote 'git@github.com:neovim/neovim.git'
		assert(p_gh.forge == 'github' and p_gh.base == 'https://github.com/neovim/neovim')
		assert(
			browse.build_url {
				base = p_gh.base,
				forge = 'github',
				kind = 'blob',
				rev = 'main',
				path = 'src/a b.lua',
				line1 = 10,
				line2 = 20,
			} == 'https://github.com/neovim/neovim/blob/main/src/a%20b.lua#L10-L20'
		)
		assert(
			browse.build_url { base = p_gh.base, forge = 'github', kind = 'commit', oid = 'deadbeef' }
				== 'https://github.com/neovim/neovim/commit/deadbeef'
		)
		assert(
			browse.build_url { base = p_gh.base, forge = 'github', kind = 'tree', rev = 'main', path = 'src' }
				== 'https://github.com/neovim/neovim/tree/main/src'
		)

		local p_gl = browse.parse_remote 'ssh://git@gitlab.com:2222/org/sub1/sub2/proj.git'
		assert(
			p_gl.forge == 'gitlab'
				and p_gl.base == 'https://gitlab.com/org/sub1/sub2/proj'
				and p_gl.path == 'org/sub1/sub2/proj'
		)
		assert(
			browse.build_url {
				base = p_gl.base,
				forge = 'gitlab',
				kind = 'blob',
				rev = 'main',
				path = 'lib/mod.lua',
				line1 = 5,
				line2 = 9,
			} == 'https://gitlab.com/org/sub1/sub2/proj/-/blob/main/lib/mod.lua#L5-9'
		)
		assert(
			browse.build_url { base = p_gl.base, forge = 'gitlab', kind = 'commit', oid = 'abc1234' }
				== 'https://gitlab.com/org/sub1/sub2/proj/-/commit/abc1234'
		)
		assert(
			browse.build_url { base = p_gl.base, forge = 'gitlab', kind = 'tree', rev = 'main' }
				== 'https://gitlab.com/org/sub1/sub2/proj/-/tree/main'
		)

		local p_bb = browse.parse_remote 'https://user@bitbucket.org/team/repo.git'
		assert(p_bb.forge == 'bitbucket' and p_bb.base == 'https://bitbucket.org/team/repo')
		assert(
			browse.build_url {
				base = p_bb.base,
				forge = 'bitbucket',
				kind = 'blob',
				rev = 'main',
				path = 'f.lua',
				line1 = 3,
				line2 = 7,
			} == 'https://bitbucket.org/team/repo/src/main/f.lua#lines-3:7'
		)
		assert(
			browse.build_url { base = p_bb.base, forge = 'bitbucket', kind = 'commit', oid = 'cafebabe' }
				== 'https://bitbucket.org/team/repo/commits/cafebabe'
		)

		local p_cb = browse.parse_remote 'git@codeberg.org:owner/project.git'
		assert(p_cb.forge == 'gitea' and p_cb.base == 'https://codeberg.org/owner/project')
		assert(
			browse.build_url {
				base = p_cb.base,
				forge = 'gitea',
				kind = 'blob',
				oid = '0123abcd',
				path = 'a.lua',
				line1 = 2,
				line2 = 4,
			} == 'https://codeberg.org/owner/project/src/commit/0123abcd/a.lua#L2-L4'
		)
		assert(
			browse.build_url { base = p_cb.base, forge = 'gitea', kind = 'blob', rev = 'main', path = 'a.lua', line1 = 2 }
				== 'https://codeberg.org/owner/project/src/branch/main/a.lua#L2'
		)
		assert(
			browse.build_url { base = p_cb.base, forge = 'gitea', kind = 'commit', oid = '0123abcd' }
				== 'https://codeberg.org/owner/project/commit/0123abcd'
		)

		local p_sr = browse.parse_remote 'git@git.sr.ht:~user/dotfiles'
		assert(p_sr.forge == 'sourcehut' and p_sr.base == 'https://git.sr.ht/~user/dotfiles')
		assert(
			browse.build_url {
				base = p_sr.base,
				forge = 'sourcehut',
				kind = 'blob',
				rev = 'main',
				path = 'init.lua',
				line1 = 12,
				line2 = 15,
			} == 'https://git.sr.ht/~user/dotfiles/tree/main/item/init.lua#L12-15'
		)
		assert(
			browse.build_url { base = p_sr.base, forge = 'sourcehut', kind = 'commit', oid = 'beef1234' }
				== 'https://git.sr.ht/~user/dotfiles/commit/beef1234'
		)

		local p_az1 = browse.parse_remote 'https://dev.azure.com/myorg/myproj/_git/myrepo'
		local p_az2 = browse.parse_remote 'git@ssh.dev.azure.com:v3/myorg/myproj/myrepo'
		local p_az3 = browse.parse_remote 'https://myorg.visualstudio.com/myproj/_git/myrepo'
		assert(p_az1.forge == 'azure' and p_az1.base == 'https://dev.azure.com/myorg/myproj/_git/myrepo')
		assert(p_az2.forge == 'azure' and p_az2.base == 'https://dev.azure.com/myorg/myproj/_git/myrepo')
		assert(p_az3.forge == 'azure' and p_az3.base == 'https://myorg.visualstudio.com/myproj/_git/myrepo')
		assert(
			browse.build_url {
				base = p_az1.base,
				forge = 'azure',
				kind = 'blob',
				oid = 'abcdef01',
				path = 'dir/file.lua',
				line1 = 4,
				line2 = 8,
			}
				== 'https://dev.azure.com/myorg/myproj/_git/myrepo?path=/dir/file.lua&version=GCabcdef01&line=4&lineEnd=8&lineStartColumn=1&lineEndColumn=1'
		)
		assert(
			browse.build_url { base = p_az3.base, forge = 'azure', kind = 'commit', oid = 'abcdef01' }
				== 'https://myorg.visualstudio.com/myproj/_git/myrepo/commit/abcdef01'
		)

		-- 15b. :1,2GBrowse! & :GBrowse + custom browse_hosts (preset & callback) + go view binding
		local orig_ui_open = vim.ui.open
		local opened_urls = {}
		vim.ui.open = function(url)
			table.insert(opened_urls, url)
			return true
		end

		git(repo_dir, 'remote', 'add', 'origin', 'git@github.com:acme/demo.git')
		vim.cmd.edit(vim.fn.fnameescape(repo_dir .. '/src/app.lua'))
		vim.fn.setreg('"', '')
		vim.fn.setreg('+', '')
		alerts = {}
		vim.cmd '1,2GBrowse!'
		assert(#opened_urls == 0, ':GBrowse! must not call vim.ui.open')
		local branch_now = vim.trim(git(repo_dir, 'branch', '--show-current'))
		local expected_range_url = 'https://github.com/acme/demo/blob/' .. branch_now .. '/src/app.lua#L1-L2'
		assert(vim.fn.getreg '"' == expected_range_url, 'Expected " register URL, got: ' .. vim.fn.getreg '"')
		assert(vim.fn.getreg '+' == expected_range_url, 'Expected + register URL, got: ' .. vim.fn.getreg '+')
		assert(alerts[#alerts] and alerts[#alerts].msg:find('Copied URL:', 1, true))

		vim.cmd 'GBrowse'
		assert(opened_urls[#opened_urls] == 'https://github.com/acme/demo/blob/' .. branch_now .. '/src/app.lua')

		-- Custom browse_hosts preset and callback
		require('better_git').setup {
			browse_hosts = {
				['git.corp.local'] = 'gitlab',
				['custom.host'] = function(ctx)
					return ctx.base .. '/custom/' .. (ctx.oid or ctx.rev or '') .. '/' .. (ctx.path or '')
				end,
			},
		}
		assert(config.browse_hosts['git.corp.local'] == 'gitlab')
		git(repo_dir, 'remote', 'set-url', 'origin', 'git@git.corp.local:team/sub/app.git')
		vim.cmd '1,3GBrowse!'
		assert(
			vim.fn.getreg '"' == 'https://git.corp.local/team/sub/app/-/blob/' .. branch_now .. '/src/app.lua#L1-3'
		)
		git(repo_dir, 'remote', 'set-url', 'origin', 'https://custom.host/org/app.git')
		vim.cmd 'GBrowse!'
		local head_oid = vim.trim(git(repo_dir, 'rev-parse', 'HEAD'))
		assert(vim.fn.getreg '"' == 'https://custom.host/org/app/custom/' .. head_oid .. '/src/app.lua')

		-- Test go across Status, Revision, Log, References + :BetterGit do browse
		git(repo_dir, 'remote', 'set-url', 'origin', 'git@github.com:acme/demo.git')
		opened_urls = {}
		local sv
		jobs.start(function()
			sv = status.open(assert(status.discover(repo_dir)))
		end)
		wait(function()
			return sv and sv.buf and api.nvim_buf_get_lines(sv.buf, 0, -1, false)[1]:find('Worktree', 1, true)
		end, 'Status open failed for go check')
		api.nvim_win_set_cursor(0, { 1, 0 })
		keys 'go'
		wait(function()
			return #opened_urls == 1
		end, 'Status go did not open URL')
		assert(opened_urls[1] == 'https://github.com/acme/demo/tree/' .. branch_now)
		sv.back()

		local lv
		jobs.start(function()
			lv = require('better_git.inspect').log(repo, {})
		end)
		wait(function()
			return lv and #lv.rows > 0 and lv.rows[1].oid ~= nil
		end, 'Log open failed for go check')
		api.nvim_win_set_cursor(0, { 1, 0 })
		keys 'go'
		wait(function()
			return #opened_urls == 2
		end, 'Log go did not open commit URL')
		assert(opened_urls[2] == 'https://github.com/acme/demo/commit/' .. lv.rows[1].oid)
		lv.back()

		local revv
		jobs.start(function()
			revv = require('better_git.revision').open(repo, commit1)
		end)
		wait(function()
			return revv and #revv.rows > 0
		end, 'Revision open failed for go check')
		api.nvim_win_set_cursor(0, { 1, 0 })
		keys 'go'
		wait(function()
			return #opened_urls == 3
		end, 'Revision go did not open commit URL')
		assert(opened_urls[3] == 'https://github.com/acme/demo/commit/' .. commit1)
		revv.back()

		local refsv
		jobs.start(function()
			refsv = require('better_git.refs').open { repo = repo }
		end)
		wait(function()
			if not refsv then
				return false
			end
			for _, row in ipairs(refsv.rows) do
				if row.ref == 'refs/heads/' .. branch_now then
					return true
				end
			end
		end, 'Refs open failed for go check')
		for idx, row in ipairs(refsv.rows) do
			if row.ref == 'refs/heads/' .. branch_now then
				api.nvim_win_set_cursor(0, { idx, 0 })
				break
			end
		end
		keys 'go'
		wait(function()
			return #opened_urls == 4
		end, 'References go did not open branch URL')
		assert(opened_urls[4] == 'https://github.com/acme/demo/tree/' .. branch_now)
		refsv.back()

		-- :BetterGit do browse + visual <Plug>(better-git-browse) from normal file buffer
		vim.cmd.edit(vim.fn.fnameescape(repo_dir .. '/src/app.lua'))
		vim.cmd 'BetterGit do browse'
		wait(function()
			return #opened_urls == 5
		end, ':BetterGit do browse failed')
		assert(opened_urls[5] == 'https://github.com/acme/demo/blob/' .. branch_now .. '/src/app.lua')
		api.nvim_win_set_cursor(0, { 1, 0 })
		keys 'Vj<Plug>(better-git-browse)'
		assert(
			opened_urls[6] == 'https://github.com/acme/demo/blob/' .. branch_now .. '/src/app.lua#L1-L2',
			'Visual <Plug>(better-git-browse) failed: ' .. tostring(opened_urls[6])
		)

		vim.ui.open = orig_ui_open
		config.configure { browse_hosts = {} }
		git(repo_dir, 'remote', 'remove', 'origin')
	end

	-- 16. Milestone 5b — <Plug>(better-git-*) mappings & vim-fugitive complete removal
	do
		for _, plug in ipairs {
			'<Plug>(better-git-status)',
			'<Plug>(better-git-file)',
			'<Plug>(better-git-dispatch)',
			'<Plug>(better-git-blame)',
			'<Plug>(better-git-diff)',
			'<Plug>(better-git-browse)',
		} do
			assert(next(vim.fn.maparg(plug, 'n', false, true)) ~= nil, 'Missing normal Plug: ' .. plug)
		end
		assert(next(vim.fn.maparg('<Plug>(better-git-browse)', 'x', false, true)) ~= nil, 'Missing visual Plug browse')
		assert(next(vim.fn.maparg('<leader>g', 'n', false, true)) == nil, 'better_git must never bind <leader>g')
		vim.cmd.edit(vim.fn.fnameescape(repo_dir .. '/src/app.lua'))
		local plug_wt_win = api.nvim_get_current_win()
		keys '<Plug>(better-git-diff)'
		assert(#api.nvim_tabpage_list_wins(0) == 2 and vim.wo[plug_wt_win].diff, '<Plug>(better-git-diff) failed')
		for _, w in ipairs(api.nvim_tabpage_list_wins(0)) do
			if w ~= plug_wt_win then
				api.nvim_win_close(w, true)
			end
		end
		wait(function()
			return not vim.wo[plug_wt_win].diff
		end)
		assert(vim.uv.fs_stat(vim.fn.getcwd() .. '/after/plugin/fugitive.lua') == nil, 'after/plugin/fugitive.lua exists')
		local lock = vim.json.decode(table.concat(vim.fn.readfile(vim.fn.getcwd() .. '/nvim-pack-lock.json'), '\n'))
		assert(lock and lock.plugins and lock.plugins['vim-fugitive'] == nil, 'vim-fugitive still in nvim-pack-lock.json')
	end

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
print 'Better Git Milestone 5a/5b Fugitive replacement, multi-style blame, :GBrowse & Plugs passed'
