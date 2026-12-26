-- Exercise the generic structured Rust/git2 primitives exported through
-- `ffi.git` (`discover`, `head`, `changes`, `stashes`, `revwalk`, `diff_file`)
-- against isolated temporary repositories.
-- Run after cargo build --release:
--   /usr/local/bin/nvim --headless -u NONE -i NONE -l tests/ffi_git_ops.lua
vim.opt.rtp:prepend(vim.fn.getcwd())

vim.env.GIT_CONFIG_GLOBAL = '/dev/null'
vim.env.GIT_CONFIG_SYSTEM = '/dev/null'
vim.env.GIT_AUTHOR_NAME = 'Test'
vim.env.GIT_AUTHOR_EMAIL = 'test@example.com'
vim.env.GIT_COMMITTER_NAME = 'Test'
vim.env.GIT_COMMITTER_EMAIL = 'test@example.com'

local git_ffi = require 'ffi.git'
local temp = vim.fn.tempname()
vim.fn.mkdir(temp, 'p')

local function git(dir, ...)
	local args = { 'git', '-C', dir, '-c', 'commit.gpgsign=false' }
	vim.list_extend(args, { ... })
	local result = vim.system(args, { text = true }):wait()
	assert(result.code == 0, ('git %s failed: %s'):format(table.concat({ ... }, ' '), result.stderr))
	return vim.trim(result.stdout)
end

local function write_bytes(path, content)
	local f = assert(io.open(path, 'wb'))
	f:write(content)
	f:close()
end

local function await_call(fn, ...)
	local done, value, err
	local args = { ... }
	args[#args + 1] = function(v, e)
		assert(not vim.in_fast_event(), 'callback must run on main loop')
		value, err, done = v, e, true
	end
	local queued, qerr = fn(unpack(args))
	assert(queued, qerr)
	assert(
		vim.wait(5000, function()
			return done
		end),
		'native worker timed out'
	)
	return value, err
end

local function find_entry(list, path)
	for _, item in ipairs(list) do
		if item.path == path then
			return item
		end
	end
end

local function realpath(path)
	return (vim.uv.fs_realpath(path) or path):gsub('/+$', '')
end

local ok, err = xpcall(function()
	-- 1. Non-repository fails cleanly.
	local outside = temp .. '/outside'
	vim.fn.mkdir(outside, 'p')
	local d_out, d_err = await_call(git_ffi.discover, outside)
	assert(d_out == nil and type(d_err) == 'string', 'outside dir must fail discover')

	-- 2. Bare repository discovery, head, and empty changes.
	local bare = temp .. '/bare.git'
	vim.fn.mkdir(bare, 'p')
	git(bare, 'init', '--bare', '-b', 'main')
	local bare_info, bare_err = await_call(git_ffi.discover, bare)
	assert(not bare_err and bare_info.bare == true and bare_info.root == realpath(bare))
	local bare_head, bh_err = await_call(git_ffi.head, bare)
	assert(not bh_err and bare_head.bare == true)
	assert(bare_head.head.kind == 'unborn' and bare_head.head.name == 'main')
	local bare_changes, bc_err = await_call(git_ffi.changes, bare)
	assert(not bc_err and #bare_changes.untracked == 0 and #bare_changes.unstaged == 0 and #bare_changes.staged == 0)

	-- 3. Unborn branch, nested discovery, and first commit.
	local repo = temp .. '/repo'
	vim.fn.mkdir(repo .. '/nested/sub', 'p')
	git(repo, 'init', '-b', 'main')
	local unborn, u_err = await_call(git_ffi.head, repo)
	assert(not u_err and unborn.head.kind == 'unborn' and unborn.head.name == 'main')
	assert(unborn.upstream == nil and unborn.push == nil)

	write_bytes(repo .. '/base.txt', 'line 1\nline 2\nline 3\n')
	write_bytes(repo .. '/rename-me.txt', 'rename body\nline two\nline three\n')
	write_bytes(repo .. '/delete-me.txt', 'bye\n')
	write_bytes(repo .. '/type.txt', 'regular file\n')
	write_bytes(repo .. '/bin.dat', 'a\0b\0c\0')
	git(repo, 'add', '.')
	local unborn_diff, ud_err = await_call(git_ffi.diff_file, repo, { path = 'base.txt', staged = true })
	assert(not ud_err and unborn_diff.status == 'new' and #unborn_diff.hunks == 1)
	assert(unborn_diff.old_path == nil)
	assert(unborn_diff.hunks[1].lines[1].origin == '+')
	assert(unborn_diff.hunks[1].lines[1].old_lineno == nil)
	assert(unborn_diff.hunks[1].lines[1].new_lineno == 1)
	git(repo, 'commit', '-m', 'initial commit')

	local nested_info, ni_err = await_call(git_ffi.discover, repo .. '/nested/sub')
	assert(not ni_err and nested_info.root == realpath(repo) and nested_info.bare == false)

	-- 4. Linked worktree discovery.
	local linked = temp .. '/linked'
	git(repo, 'worktree', 'add', '-b', 'wt-branch', linked)
	local wt_info, wt_err = await_call(git_ffi.discover, linked)
	assert(not wt_err and wt_info.root == realpath(linked) and wt_info.bare == false)

	-- 5. Dirty tree: modified, renamed, deleted, typechange, binary, tricky paths, stash.
	write_bytes(repo .. '/base.txt', 'line 1\nline 2 changed\nline 3\n')
	git(repo, 'add', 'base.txt')
	write_bytes(repo .. '/base.txt', 'line 1\nline 2 changed\nline 3 unstaged\n')
	git(repo, 'mv', 'rename-me.txt', 'renamed.txt')
	vim.fn.delete(repo .. '/delete-me.txt')
	vim.fn.delete(repo .. '/type.txt')
	vim.uv.fs_symlink('base.txt', repo .. '/type.txt')
	write_bytes(repo .. '/bin.dat', 'x\0y\0z\0w\0')

	local space_name = 'dir with space/file 你好.txt'
	local nl_name = 'line\nbreak.txt'
	vim.fn.mkdir(repo .. '/dir with space', 'p')
	write_bytes(repo .. '/' .. space_name, 'hello unicode\n')
	write_bytes(repo .. '/' .. nl_name, 'newline path\n')
	git(repo, 'add', space_name, nl_name)
	write_bytes(repo .. '/' .. space_name, 'hello unicode edited\n')
	write_bytes(repo .. '/' .. nl_name, 'newline path edited\n')
	write_bytes(repo .. '/untracked.txt', 'new\n')

	local h, h_err = await_call(git_ffi.head, repo)
	assert(not h_err, h_err)
	assert(h.head.kind == 'branch' and h.head.name == 'main' and h.head.subject == 'initial commit')
	local ch, ch_err = await_call(git_ffi.changes, repo)
	assert(not ch_err, ch_err)
	assert(find_entry(ch.untracked, 'untracked.txt'))

	local staged_base = find_entry(ch.staged, 'base.txt')
	assert(staged_base and staged_base.status == 'modified' and staged_base.old_path == nil)
	local unstaged_base = find_entry(ch.unstaged, 'base.txt')
	assert(unstaged_base and unstaged_base.status == 'modified')

	local renamed = find_entry(ch.staged, 'renamed.txt')
	assert(renamed and renamed.status == 'renamed' and renamed.old_path == 'rename-me.txt')
	local deleted = find_entry(ch.unstaged, 'delete-me.txt')
	assert(deleted and deleted.status == 'deleted')
	local typechanged = find_entry(ch.unstaged, 'type.txt')
	assert(typechanged and typechanged.status == 'typechange')
	local bin_entry = find_entry(ch.unstaged, 'bin.dat')
	assert(bin_entry and bin_entry.binary == true)
	assert(find_entry(ch.unstaged, space_name))
	assert(find_entry(ch.unstaged, nl_name))

	-- Diff file on tricky paths, binary, rename, and byte truncation.
	local sp_diff, sp_err = await_call(git_ffi.diff_file, repo, { path = space_name, staged = false })
	assert(not sp_err and #sp_diff.hunks == 1 and sp_diff.binary == false)
	local nl_diff, nl_err = await_call(git_ffi.diff_file, repo, { path = nl_name, staged = false })
	assert(not nl_err and #nl_diff.hunks == 1 and nl_diff.path == nl_name)
	local bin_diff, bd_err = await_call(git_ffi.diff_file, repo, { path = 'bin.dat', staged = false })
	assert(not bd_err and bin_diff.binary == true and #bin_diff.hunks == 0)
	local ren_diff, rd_err =
		await_call(git_ffi.diff_file, repo, { path = 'renamed.txt', old_path = 'rename-me.txt', staged = true })
	assert(not rd_err and ren_diff.status == 'renamed' and ren_diff.old_path == 'rename-me.txt')

	-- Byte-bounded large diff.
	local big = {}
	for i = 1, 500 do
		big[i] = ('line %04d ' .. string.rep('x', 80)):format(i)
	end
	write_bytes(repo .. '/big.txt', table.concat(big, '\n') .. '\n')
	git(repo, 'add', 'big.txt')
	local big_diff, big_err = await_call(git_ffi.diff_file, repo, { path = 'big.txt', staged = true, max_bytes = 2048 })
	assert(not big_err and big_diff.truncated == true and big_diff.total_lines > 0 and big_diff.total_lines < 500)

	-- Full large diff (> 16 KiB) without retry or truncation.
	local full_diff, full_err = await_call(git_ffi.diff_file, repo, { path = 'big.txt', staged = true })
	assert(not full_err and full_diff.truncated == false and full_diff.total_lines == 500)
	assert(#full_diff.hunks == 1 and #full_diff.hunks[1].lines == 500)
	assert(full_diff.hunks[1].lines[500].new_lineno == 500)

	-- Long string (> 255 bytes) exercises MessagePack str16 encoding.
	local long_line = string.rep('z', 300)
	write_bytes(repo .. '/long-line.txt', long_line .. '\n')
	git(repo, 'add', 'long-line.txt')
	local long_diff, long_err = await_call(git_ffi.diff_file, repo, { path = 'long-line.txt', staged = true })
	assert(not long_err and long_diff.hunks[1].lines[1].content == long_line)

	-- Deleted line has nil new_lineno.
	local del_diff, del_err = await_call(git_ffi.diff_file, repo, { path = 'delete-me.txt', staged = false })
	assert(not del_err and del_diff.status == 'deleted' and #del_diff.hunks == 1)
	assert(del_diff.hunks[1].lines[1].origin == '-')
	assert(del_diff.hunks[1].lines[1].old_lineno == 1)
	assert(del_diff.hunks[1].lines[1].new_lineno == nil)

	-- Stashes.
	git(repo, 'stash', 'push', '-u', '-m', 'wip stash')
	local stashes, st_err = await_call(git_ffi.stashes, repo)
	assert(not st_err and #stashes == 1 and stashes[1].message:find('wip stash', 1, true))

	-- 6. Submodule entry (using local file transport).
	local sub_src = temp .. '/sub_src'
	vim.fn.mkdir(sub_src, 'p')
	git(sub_src, 'init', '-b', 'main')
	write_bytes(sub_src .. '/sub.txt', 'sub1\n')
	git(sub_src, 'add', '.')
	git(sub_src, 'commit', '-m', 'sub init')
	git(repo, '-c', 'protocol.file.allow=always', 'submodule', 'add', sub_src, 'deps/sub')
	git(repo, 'commit', '-m', 'add submodule')
	write_bytes(sub_src .. '/sub.txt', 'sub2\n')
	git(sub_src, 'add', '.')
	git(sub_src, 'commit', '-m', 'sub second')
	git(repo .. '/deps/sub', 'fetch', sub_src, 'main')
	git(repo .. '/deps/sub', 'checkout', 'FETCH_HEAD')
	local sm_ch, sm_err = await_call(git_ffi.changes, repo)
	assert(not sm_err)
	local sm_entry = find_entry(sm_ch.unstaged, 'deps/sub')
	assert(sm_entry and sm_entry.submodule == true, 'submodule entry missing or unmarked')
	local sm_diff, smd_err = await_call(git_ffi.diff_file, repo, { path = 'deps/sub', staged = false })
	assert(not smd_err and sm_diff.submodule == true)
	git(repo, 'reset', '--hard', 'HEAD')
	git(repo, 'submodule', 'update', '--init', '--force')

	-- 7. Upstream ahead/behind, distinct push target, revwalk, conflict, detached HEAD.
	local remote_dir = temp .. '/remote.git'
	local fork_dir = temp .. '/fork.git'
	git(temp, 'init', '--bare', '-b', 'main', remote_dir)
	git(temp, 'init', '--bare', '-b', 'main', fork_dir)
	git(repo, 'remote', 'add', 'origin', remote_dir)
	git(repo, 'remote', 'add', 'fork', fork_dir)
	git(repo, 'push', '-u', 'origin', 'main')
	git(repo, 'push', 'fork', 'main')
	git(repo, 'config', 'branch.main.pushRemote', 'fork')
	write_bytes(repo .. '/ahead.txt', 'local\n')
	git(repo, 'add', 'ahead.txt')
	git(repo, 'commit', '-m', 'local ahead')

	local other = temp .. '/other'
	git(temp, 'clone', remote_dir, other)
	write_bytes(other .. '/ahead.txt', 'remote\n')
	git(other, 'add', 'ahead.txt')
	git(other, 'commit', '-m', 'remote ahead')
	git(other, 'push', 'origin', 'main')
	git(repo, 'fetch', 'origin')

	local div, div_err = await_call(git_ffi.head, repo)
	assert(not div_err)
	assert(div.upstream ~= nil and div.upstream.name == 'origin/main')
	assert(div.upstream.ahead == 1 and div.upstream.behind == 1)
	assert(div.push ~= nil and div.push.name == 'fork/main')

	local unpushed, up_err =
		await_call(git_ffi.revwalk, repo, { include = div.head.oid, exclude = div.upstream.oid, limit = 10 })
	assert(not up_err and #unpushed == 1 and unpushed[1].subject == 'local ahead')
	local unpulled, down_err =
		await_call(git_ffi.revwalk, repo, { include = div.upstream.oid, exclude = div.head.oid, limit = 10 })
	assert(not down_err and #unpulled == 1 and unpulled[1].subject == 'remote ahead')
	local recent, rec_err = await_call(git_ffi.revwalk, repo, { limit = 2 })
	assert(not rec_err and #recent == 2 and recent[1].subject == 'local ahead')

	-- Conflict.
	local merge = vim.system({ 'git', '-C', repo, 'merge', 'origin/main' }, { text = true }):wait()
	assert(merge.code ~= 0)
	local cch, cch_err = await_call(git_ffi.changes, repo)
	assert(not cch_err)
	local conflict_entry = find_entry(cch.unstaged, 'ahead.txt')
	assert(conflict_entry and conflict_entry.status == 'conflict')
	git(repo, 'merge', '--abort')

	-- Detached HEAD.
	git(repo, 'checkout', '--detach')
	local det, det_err = await_call(git_ffi.head, repo)
	assert(not det_err and det.head.kind == 'detached' and #det.head.short_oid >= 7)

	-- 8. Large changes list (> 4 KiB) transfers cleanly without retries.
	local many_dir = temp .. '/many'
	vim.fn.mkdir(many_dir, 'p')
	git(many_dir, 'init', '-b', 'main')
	for i = 1, 260 do
		write_bytes(('%s/untracked-file-%04d-padding.txt'):format(many_dir, i), 'x')
	end
	local many_ch, many_err = await_call(git_ffi.changes, many_dir)
	assert(not many_err and #many_ch.untracked == 260, 'expected 260 untracked entries')

	-- 9. Concurrent calls across primitives.
	local completed = 0
	for _ = 1, 12 do
		assert(git_ffi.head(repo, function(v, e)
			assert(not e and v.head.kind == 'detached')
			completed = completed + 1
		end))
	end
	assert(
		vim.wait(5000, function()
			return completed == 12
		end),
		'concurrent head calls timed out'
	)

	-- 10. diff_file_v1 and file_fingerprint_v1 (CRLF, no-EOF-newline, context, mode-only, untracked).
	local v1_repo = temp .. '/v1_repo'
	vim.fn.mkdir(v1_repo .. '/udir', 'p')
	git(v1_repo, 'init', '-b', 'main')
	write_bytes(v1_repo .. '/crlf.txt', 'a\r\nb\r\nc\r\n')
	write_bytes(v1_repo .. '/noeol.txt', 'first\nsecond')
	write_bytes(v1_repo .. '/ctx.txt', 'l1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\nl9\n')
	write_bytes(v1_repo .. '/mode.sh', '#!/bin/sh\necho hi\n')
	git(v1_repo, 'add', '.')
	git(v1_repo, 'commit', '-m', 'v1 base')

	-- CRLF modification preserving explicit eol == '\r\n'.
	write_bytes(v1_repo .. '/crlf.txt', 'a\r\nb MOD\r\nc\r\n')
	local crlf_d, crlf_e = await_call(git_ffi.diff_file_v1, v1_repo, { path = 'crlf.txt', staged = false })
	assert(not crlf_e and #crlf_d.hunks == 1)
	assert(crlf_d.hunks[1].lines[1].content == 'a' and crlf_d.hunks[1].lines[1].eol == '\r\n')
	assert(crlf_d.hunks[1].lines[2].origin == '-' and crlf_d.hunks[1].lines[2].eol == '\r\n')
	assert(crlf_d.hunks[1].lines[3].origin == '+' and crlf_d.hunks[1].lines[3].content == 'b MOD')
	assert(crlf_d.hunks[1].lines[3].eol == '\r\n')
	assert(crlf_d.fingerprint and crlf_d.fingerprint.workdir_oid and crlf_d.fingerprint.index_oid)

	-- No-trailing-newline carries eol == '' and drops synthetic EOF marker lines.
	write_bytes(v1_repo .. '/noeol.txt', 'first\nsecond MOD')
	local ne_d, ne_e = await_call(git_ffi.diff_file_v1, v1_repo, { path = 'noeol.txt', staged = false })
	assert(not ne_e and #ne_d.hunks == 1 and #ne_d.hunks[1].lines == 3)
	assert(ne_d.hunks[1].lines[2].origin == '-' and ne_d.hunks[1].lines[2].eol == '')
	assert(ne_d.hunks[1].lines[3].origin == '+' and ne_d.hunks[1].lines[3].eol == '')

	-- Context sizes 0, 1, 3.
	write_bytes(v1_repo .. '/ctx.txt', 'l1\nl2\nl3\nl4\nl5 EDIT\nl6\nl7\nl8\nl9\n')
	local c0, c0e = await_call(git_ffi.diff_file_v1, v1_repo, { path = 'ctx.txt', context_lines = 0 })
	local c1, c1e = await_call(git_ffi.diff_file_v1, v1_repo, { path = 'ctx.txt', context_lines = 1 })
	local c3, c3e = await_call(git_ffi.diff_file_v1, v1_repo, { path = 'ctx.txt', context_lines = 3 })
	assert(not c0e and not c1e and not c3e)
	assert(#c0.hunks[1].lines == 2, 'context=0 must contain only -/+ lines')
	assert(#c1.hunks[1].lines == 4, 'context=1 must include 1 line on each side')
	assert(#c3.hunks[1].lines == 8, 'context=3 must include 3 lines on each side')

	-- Fingerprint detects workdir byte edit, mode change, and index change.
	local fp0, fp0e = await_call(git_ffi.file_fingerprint_v1, v1_repo, 'ctx.txt')
	assert(not fp0e and fp0.workdir_oid == c3.fingerprint.workdir_oid and fp0.index_oid == c3.fingerprint.index_oid)
	write_bytes(v1_repo .. '/ctx.txt', 'l1\nl2\nl3\nl4\nl5 EDIT2\nl6\nl7\nl8\nl9\n')
	local fp1, fp1e = await_call(git_ffi.file_fingerprint_v1, v1_repo, 'ctx.txt')
	assert(not fp1e and fp1.workdir_oid ~= fp0.workdir_oid and fp1.index_oid == fp0.index_oid)
	git(v1_repo, 'add', 'ctx.txt')
	local fp2, fp2e = await_call(git_ffi.file_fingerprint_v1, v1_repo, 'ctx.txt')
	assert(not fp2e and fp2.index_oid == fp1.workdir_oid and fp2.index_oid ~= fp1.index_oid)

	-- Mode-only change.
	vim.uv.fs_chmod(v1_repo .. '/mode.sh', tonumber('755', 8))
	local md, mde = await_call(git_ffi.diff_file_v1, v1_repo, { path = 'mode.sh', staged = false })
	assert(not mde and md.mode_only == true and md.old_mode == tonumber('100644', 8) and md.new_mode == tonumber('100755', 8))
	assert(#md.hunks == 0)

	-- Untracked text, binary, symlink, and directory diffs.
	write_bytes(v1_repo .. '/u_text.txt', 'one\r\ntwo\nthree')
	write_bytes(v1_repo .. '/u_bin.dat', 'a\0b\0c')
	vim.uv.fs_symlink('ctx.txt', v1_repo .. '/u_link')
	write_bytes(v1_repo .. '/udir/inner.txt', 'hi\n')

	local ut, ute = await_call(git_ffi.diff_file_v1, v1_repo, { path = 'u_text.txt', untracked = true })
	assert(not ute and ut.untracked == true and ut.status == 'new' and #ut.hunks == 1)
	assert(ut.hunks[1].old_start == 0 and ut.hunks[1].new_start == 1 and ut.hunks[1].new_lines == 3)
	assert(ut.hunks[1].lines[1].content == 'one' and ut.hunks[1].lines[1].eol == '\r\n')
	assert(ut.hunks[1].lines[2].content == 'two' and ut.hunks[1].lines[2].eol == '\n')
	assert(ut.hunks[1].lines[3].content == 'three' and ut.hunks[1].lines[3].eol == '')

	local ub, ube = await_call(git_ffi.diff_file_v1, v1_repo, { path = 'u_bin.dat', untracked = true })
	assert(not ube and ub.binary == true and #ub.hunks == 0)
	local ul, ule = await_call(git_ffi.diff_file_v1, v1_repo, { path = 'u_link', untracked = true })
	assert(not ule and ul.is_symlink == true and #ul.hunks == 0)
	local ud, ude = await_call(git_ffi.diff_file_v1, v1_repo, { path = 'udir', untracked = true })
	assert(not ude and ud.is_dir == true and #ud.hunks == 0)

	-- 11. Batched native git2 index staging and unstaging (unborn, deletions, renames, dash paths, >200 batch).
	local unborn_stage = temp .. '/unborn_stage'
	vim.fn.mkdir(unborn_stage, 'p')
	git(unborn_stage, 'init', '-b', 'main')
	write_bytes(unborn_stage .. '/a.txt', 'hello\n')
	write_bytes(unborn_stage .. '/-dash.txt', 'dash\n')
	local sr1, se1 = await_call(git_ffi.stage_paths_v1, unborn_stage, { 'a.txt', '-dash.txt' })
	assert(not se1 and sr1.ok and sr1.count == 2)
	local ch_u1 = await_call(git_ffi.changes, unborn_stage)
	assert(#ch_u1.staged == 2 and #ch_u1.untracked == 0)
	local ur1, ue1 = await_call(git_ffi.unstage_paths_v1, unborn_stage, { '-dash.txt' })
	assert(not ue1 and ur1.ok and ur1.count == 1)
	local ch_u2 = await_call(git_ffi.changes, unborn_stage)
	assert(#ch_u2.staged == 1 and ch_u2.staged[1].path == 'a.txt')
	assert(#ch_u2.untracked == 1 and ch_u2.untracked[1].path == '-dash.txt')
	local ua1, uae1 = await_call(git_ffi.unstage_all_v1, unborn_stage)
	assert(not uae1 and ua1.ok and ua1.count == 1)
	local ch_u3 = await_call(git_ffi.changes, unborn_stage)
	assert(#ch_u3.staged == 0 and #ch_u3.untracked == 2)

	-- Commit, then test deletion, rename, symlink, binary, stage_all, and >200 batch.
	git(unborn_stage, 'add', '--', 'a.txt', '-dash.txt')
	git(unborn_stage, 'commit', '-m', 'seed')
	write_bytes(unborn_stage .. '/keep.txt', 'k\n')
	write_bytes(unborn_stage .. '/del.txt', 'd\n')
	write_bytes(unborn_stage .. '/old.txt', 'rename body line 1\nline 2\nline 3\n')
	git(unborn_stage, 'add', '.')
	git(unborn_stage, 'commit', '-m', 'more')

	vim.fn.delete(unborn_stage .. '/del.txt')
	vim.fn.rename(unborn_stage .. '/old.txt', unborn_stage .. '/new.txt')
	vim.uv.fs_symlink('keep.txt', unborn_stage .. '/link')
	write_bytes(unborn_stage .. '/bin.dat', 'x\0y\0z')
	local sr2, se2 = await_call(
		git_ffi.stage_paths_v1,
		unborn_stage,
		{ 'del.txt', 'old.txt', 'new.txt', 'link', 'bin.dat' }
	)
	assert(not se2 and sr2.ok and sr2.count == 5)
	local ch_s2 = await_call(git_ffi.changes, unborn_stage)
	assert(find_entry(ch_s2.staged, 'del.txt').status == 'deleted')
	assert(find_entry(ch_s2.staged, 'new.txt').status == 'renamed')
	assert(find_entry(ch_s2.staged, 'link'))
	assert(find_entry(ch_s2.staged, 'bin.dat').binary == true)

	-- Unstage rename restores old.txt and removes new.txt from index.
	local ur2, ue2 = await_call(git_ffi.unstage_paths_v1, unborn_stage, { 'old.txt', 'new.txt' })
	assert(not ue2 and ur2.ok)
	local ch_s3 = await_call(git_ffi.changes, unborn_stage)
	assert(not find_entry(ch_s3.staged, 'new.txt'))
	assert(not find_entry(ch_s3.staged, 'old.txt'))

	-- Unstage all resets index to HEAD.
	local ua2, uae2 = await_call(git_ffi.unstage_all_v1, unborn_stage)
	assert(not uae2 and ua2.ok and ua2.count >= 1)
	local ch_s4 = await_call(git_ffi.changes, unborn_stage)
	assert(#ch_s4.staged == 0)

	-- stage_all_v1 stages everything including >200 files.
	local batch_dir = temp .. '/batch_dir'
	vim.fn.mkdir(batch_dir, 'p')
	git(batch_dir, 'init', '-b', 'main')
	local many_paths = {}
	for i = 1, 220 do
		local rel = ('f_%03d.txt'):format(i)
		write_bytes(batch_dir .. '/' .. rel, 'v' .. i .. '\n')
		many_paths[i] = rel
	end
	local sr_many, se_many = await_call(git_ffi.stage_paths_v1, batch_dir, many_paths)
	assert(not se_many and sr_many.ok and sr_many.count == 220)
	local ch_many = await_call(git_ffi.changes, batch_dir)
	assert(#ch_many.staged == 220 and #ch_many.untracked == 0)
	local ua_many, uae_many = await_call(git_ffi.unstage_all_v1, batch_dir)
	assert(not uae_many and ua_many.ok and ua_many.count == 220)
	local sa_many, sae_many = await_call(git_ffi.stage_all_v1, batch_dir)
	assert(not sae_many and sa_many.ok and sa_many.count == 220)

	-- Conflict resolution via stage_paths_v1.
	write_bytes(unborn_stage .. '/conflict.txt', 'base\n')
	git(unborn_stage, 'add', 'conflict.txt')
	git(unborn_stage, 'commit', '-m', 'conflict base')
	git(unborn_stage, 'checkout', '-b', 'other')
	write_bytes(unborn_stage .. '/conflict.txt', 'other\n')
	git(unborn_stage, 'commit', '-am', 'other edit')
	git(unborn_stage, 'checkout', 'main')
	write_bytes(unborn_stage .. '/conflict.txt', 'main\n')
	git(unborn_stage, 'commit', '-am', 'main edit')
	local cm = vim.system({ 'git', '-C', unborn_stage, 'merge', 'other' }, { text = true }):wait()
	assert(cm.code ~= 0)
	write_bytes(unborn_stage .. '/conflict.txt', 'resolved\n')
	local sc, sce = await_call(git_ffi.stage_paths_v1, unborn_stage, { 'conflict.txt' })
	assert(not sce and sc.ok and sc.count == 1)
	local ch_c = await_call(git_ffi.changes, unborn_stage)
	assert(not find_entry(ch_c.unstaged, 'conflict.txt'))
	assert(find_entry(ch_c.staged, 'conflict.txt'))

	-- Argument validation.
	assert(not pcall(git_ffi.discover, repo .. '\0bad', function() end))
	assert(not pcall(git_ffi.revwalk, repo, { include = 'a\0b' }, function() end))
	assert(not pcall(git_ffi.diff_file, repo, { path = 'a\0b' }, function() end))

	-- Destructor safely ignores null and empty FfiBuf; null input returns -1.
	local ffi = require 'ffi'
	local lib = ffi.load(require('ffi.loader').path)
	lib.ffi_git_free(nil)
	local empty = ffi.new 'FfiBuf[1]'
	lib.ffi_git_free(empty)
	assert(lib.ffi_git_discover(nil, empty) == -1)
	assert(empty[0].ptr == nil and tonumber(empty[0].len) == 0)
end, debug.traceback)

vim.fn.delete(temp, 'rf')
if not ok then
	io.stderr:write(err .. '\n')
	vim.cmd 'cquit'
end
print 'PASS: ffi.git structured primitives (discover, head, changes, stashes, revwalk, diff_file)'
vim.cmd 'qa!'
