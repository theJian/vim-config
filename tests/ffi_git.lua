-- Check the compiled ABI and public asynchronous Lua API without loading configured
-- plugins. Git fixtures stay in temporary repositories.
-- Run after cargo build --release with nvim --headless -u NONE -i NONE -l tests/ffi_git.lua.
vim.opt.rtp:prepend(vim.fn.getcwd())
local ffi = require 'ffi'
local ffi_git = require 'ffi.git'
local loader = require 'ffi.loader'
local temp = vim.fn.tempname()
vim.fn.mkdir(temp, 'p')
local function git(dir, ...)
	local args = { 'git', '-C', dir }
	vim.list_extend(args, { ... })
	local result = vim.system(args, { text = true }):wait()
	assert(result.code == 0, result.stderr)
	return vim.trim(result.stdout)
end
local function branch(dir, expected, failing)
	local done
	local queued, err = ffi_git.branch(dir, function(name, diagnostic)
		assert(not vim.in_fast_event(), 'callback must run on the main loop')
		assert(name == expected, ('expected %q, got %q'):format(expected, name))
		assert((diagnostic ~= nil) == (failing == true), diagnostic)
		done = true
	end)
	assert(queued, err)
	assert(
		vim.wait(5000, function()
			return done
		end),
		'branch callback timed out'
	)
end
local function status(dir, expected)
	local done, result
	local queued, err = ffi_git.status(dir, function(value, diagnostic)
		assert(not vim.in_fast_event(), 'status callback must run on the main loop')
		if expected then
			assert(not diagnostic, diagnostic)
			assert(vim.deep_equal(value, expected), vim.inspect { expected = expected, actual = value })
		else
			assert(value == nil and diagnostic, 'failed status must return nil and a diagnostic')
		end
		result, done = value, true
	end)
	assert(queued, err)
	assert(
		vim.wait(5000, function()
			return done
		end),
		'status callback timed out'
	)
	return result
end
local function expected_status(name, tracked, untracked, ahead, behind, conflicts)
	return {
		branch = name,
		tracked = tracked or 0,
		untracked = untracked or 0,
		ahead = ahead or 0,
		behind = behind or 0,
		conflicts = conflicts or 0,
	}
end
local ok, err = xpcall(function()
	local repo = temp .. '/repo'
	local outside = temp .. '/outside'
	vim.fn.mkdir(repo, 'p')
	vim.fn.mkdir(outside, 'p')
	git(repo, 'init', '-b', 'native-test')
	branch(repo, '', true)
	status(repo, expected_status 'native-test')
	branch(outside, '', true)
	status(outside)
	git(repo, '-c', 'user.name=Test', '-c', 'user.email=test@example.com', 'commit', '--allow-empty', '-m', 'initial')
	branch(repo, 'native-test')
	vim.fn.mkdir(repo .. '/nested/deep', 'p')
	branch(repo .. '/nested/deep', 'native-test')
	status(repo .. '/nested/deep', expected_status 'native-test')
	git(repo, 'checkout', '-b', 'feature/你好')
	branch(repo, 'feature/你好')
	status(repo, expected_status 'feature/你好')
	local long_branch = ('segment/'):rep(40) .. 'end'
	git(repo, 'checkout', '-b', long_branch)
	branch(repo, long_branch)
	status(repo, expected_status(long_branch))
	git(repo, 'worktree', 'add', '-b', 'linked-test', temp .. '/linked')
	branch(temp .. '/linked', 'linked-test')
	status(temp .. '/linked', expected_status 'linked-test')
	git(repo, 'checkout', '--detach')
	git(repo, 'config', 'core.abbrev', '7')
	local short = git(repo, 'rev-parse', '--short=7', 'HEAD')
	branch(repo, short)
	status(repo, expected_status(short))
	git(repo, 'config', 'core.abbrev', '12')
	short = git(repo, 'rev-parse', '--short', 'HEAD')
	branch(repo, short)
	local completed = 0
	for _ = 1, 16 do
		assert(ffi_git.branch(repo, function(name, diagnostic)
			assert(name == short and not diagnostic)
			completed = completed + 1
		end))
	end
	assert(
		vim.wait(5000, function()
			return completed == 16
		end),
		'concurrent callbacks timed out'
	)
	local lib, load_error = loader.load()
	assert(lib, load_error)
	local small = ffi.new('char[1]', 42)
	assert(lib.ffi_git_branch(repo, small, 1) == -2)
	assert(small[0] == 42, 'insufficient capacity wrote output')
	assert(lib.ffi_git_branch(repo, small, 0) == -2)
	assert(lib.ffi_git_branch(nil, small, 1) == -1)
	assert(lib.ffi_git_branch(repo, nil, 1) == -1)
	local exact = ffi.new('char[?]', #short + 1)
	assert(lib.ffi_git_branch(repo, exact, #short + 1) == #short)
	assert(ffi.string(exact) == short and exact[#short] == 0)
	local counts = ffi.new 'FfiGitCounts[1]'
	counts[0].tracked = 42
	assert(lib.ffi_git_status(repo, small, 1, counts) == -2)
	assert(small[0] == 42 and counts[0].tracked == 42, 'small buffer wrote status output')
	assert(lib.ffi_git_status(repo, small, 0, counts) == -2)
	assert(lib.ffi_git_status(nil, small, 1, counts) == -1)
	assert(lib.ffi_git_status(repo, nil, 1, counts) == -1)
	assert(lib.ffi_git_status(repo, small, 1, nil) == -1)
	assert(lib.ffi_git_status(outside, small, 1, counts) == -1)
	assert(small[0] == 42 and counts[0].tracked == 42, 'failed lookup wrote status output')
	assert(lib.ffi_git_status(repo, exact, #short + 1, counts) == #short)
	assert(ffi.string(exact) == short and exact[#short] == 0 and counts[0].tracked == 0)
	assert(not pcall(ffi_git.branch, repo .. '\0ignored', function() end))
	assert(not pcall(ffi_git.branch, repo, false))
	assert(not pcall(ffi_git.status, repo .. '\0ignored', function() end))
	assert(not pcall(ffi_git.status, repo, false))
	local sentinel = ffi.new('uint8_t[1]', 42)
	local required = tonumber(lib.ffi_git_snapshot_v1(repo, sentinel, 1))
	assert(required > 1 and sentinel[0] == 42)
	local snapshot = ffi.new('uint8_t[?]', required)
	assert(lib.ffi_git_snapshot_v1(repo, snapshot, required) == required)
	assert(vim.split(ffi.string(snapshot, required), '\0', { plain = true })[1] == vim.uv.fs_realpath(repo))
	assert(lib.ffi_git_read_v1(repo, 'commit', 'HEAD', '', 0, nil, 0) == -1)
	local size = tonumber(lib.ffi_git_read_v1(repo, 'commit', 'missing-ref', '', 0, sentinel, 1))
	assert(size > 1 and sentinel[0] == 42)
	local bad = ffi.new('uint8_t[?]', size)
	assert(lib.ffi_git_read_v1(repo, 'commit', 'missing-ref', '', 0, bad, size) == size and bad[0] == 0)
	local name = 'line\nbreak-' .. (jit.os == 'Linux' and string.char(255) or 'bytes')
	local bytes = ('abc\0\r\n'):rep(16000)
	local fp = assert(io.open(repo .. '/' .. name, 'wb'))
	assert(fp:write(bytes))
	assert(fp:close())
	git(repo, 'add', '--', name)
	local read = require 'ffi.git_read'
	assert(not pcall(read, repo, 'blob', ':index', name .. '\0suffix', 0, function() end))
	completed = 0
	for _ = 1, 4 do
		read(repo, 'blob', ':index', name, 0, function(result, failure)
			assert(result == bytes and not failure and not vim.in_fast_event(), failure)
			completed = completed + 1
		end)
	end
	assert(
		vim.wait(5000, function()
			return completed == 4
		end),
		'Concurrent resized reads timed out'
	)
	-- File counts cover the entire worktree, with staged/unstaged files counted once.
	local changes = temp .. '/changes'
	vim.fn.mkdir(changes, 'p')
	git(changes, 'init', '-b', 'changes')
	git(changes, 'config', 'user.name', 'Test')
	git(changes, 'config', 'user.email', 'test@example.com')
	vim.fn.writefile({ '*.ignored' }, changes .. '/.gitignore')
	vim.fn.writefile({ 'base' }, changes .. '/modified.txt')
	vim.fn.writefile({ 'delete' }, changes .. '/deleted.txt')
	vim.fn.writefile({ 'rename' }, changes .. '/renamed.txt')
	git(changes, 'add', '.')
	git(changes, 'commit', '-m', 'base')
	status(changes, expected_status 'changes')
	vim.fn.writefile({ 'staged' }, changes .. '/modified.txt')
	vim.fn.writefile({ 'added' }, changes .. '/added.txt')
	git(changes, 'add', '.')
	vim.fn.writefile({ 'staged and unstaged' }, changes .. '/modified.txt')
	vim.fn.delete(changes .. '/deleted.txt')
	git(changes, 'mv', 'renamed.txt', 'new-name.txt')
	vim.fn.mkdir(changes .. '/new/nested', 'p')
	vim.fn.writefile({ 'a' }, changes .. '/new/a.txt')
	vim.fn.writefile({ 'b' }, changes .. '/new/nested/b.txt')
	vim.fn.writefile({ 'ignored' }, changes .. '/new/c.ignored')
	status(changes .. '/new/nested', expected_status('changes', 4, 2))
	git(changes, 'add', '.')
	status(changes, expected_status('changes', 6))
	git(changes, 'commit', '-m', 'all changes')
	status(changes, expected_status 'changes')
	git(changes, 'rm', 'added.txt')
	vim.fn.writefile({ 'recreated after staged deletion' }, changes .. '/added.txt')
	status(changes, expected_status('changes', 1))
	git(changes, 'reset', '--hard', 'HEAD')
	-- Local branches make deterministic upstream fixtures without any network access.
	git(changes, 'branch', 'upstream')
	git(changes, 'branch', '--set-upstream-to=upstream')
	status(changes, expected_status 'changes')
	vim.fn.writefile({ 'local' }, changes .. '/modified.txt')
	git(changes, 'commit', '-am', 'local change')
	status(changes, expected_status('changes', 0, 0, 1))
	git(changes, 'checkout', 'upstream')
	vim.fn.writefile({ 'upstream' }, changes .. '/modified.txt')
	git(changes, 'commit', '-am', 'upstream change')
	git(changes, 'checkout', 'changes')
	status(changes, expected_status('changes', 0, 0, 1, 1))
	local merge = vim.system({ 'git', '-C', changes, 'merge', 'upstream' }, { text = true }):wait()
	assert(merge.code == 1, merge.stderr)
	status(changes, expected_status('changes', 0, 0, 1, 1, 1))
	git(changes, 'merge', '--abort')
	git(changes, 'reset', '--hard', 'upstream~1')
	status(changes, expected_status('changes', 0, 0, 0, 1))
	git(changes, 'branch', '--unset-upstream')
	status(changes, expected_status 'changes')
	-- Verify snapshot Recent commits sorting, author timestamp in commit reads, and detached HEAD upstream isolation.
	local review_repo = temp .. '/review'
	vim.fn.mkdir(review_repo, 'p')
	git(review_repo, 'init', '-b', 'main')
	git(review_repo, 'config', 'user.name', 'Test')
	git(review_repo, 'config', 'user.email', 'test@example.com')
	local function timed_commit(msg, author_ts, committer_ts)
		local res = vim.system({ 'git', '-C', review_repo, 'commit', '--allow-empty', '-m', msg }, {
			env = {
				GIT_AUTHOR_DATE = author_ts .. ' +0000',
				GIT_COMMITTER_DATE = committer_ts .. ' +0000',
			},
			text = true,
		}):wait()
		assert(res.code == 0, res.stderr)
		return git(review_repo, 'rev-parse', 'HEAD')
	end
	local c1 = timed_commit('first', 1700000100, 1700000150)
	local c2 = timed_commit('second', 1700000200, 1700000300)
	local c3 = timed_commit('third', 1700000300, 1700000500)
	git(review_repo, 'branch', 'side', c1)
	git(review_repo, 'checkout', 'side')
	local c4_older = timed_commit('older-side', 1700000050, 1700000050)
	git(review_repo, 'checkout', 'main')
	local merge_res = vim.system({ 'git', '-C', review_repo, 'merge', '--no-ff', '-m', 'merge-newest', 'side' }, {
		env = {
			GIT_AUTHOR_DATE = '1700000800 +0000',
			GIT_COMMITTER_DATE = '1700000800 +0000',
		},
		text = true,
	}):wait()
	assert(merge_res.code == 0, merge_res.stderr)
	local c5 = git(review_repo, 'rev-parse', 'HEAD')
	local read = require 'ffi.git_read'
	local commit_done, commit_raw
	read(review_repo, 'commit', c1, '', 0, function(res, diagnostic)
		assert(res and not diagnostic, diagnostic)
		commit_raw, commit_done = res, true
	end)
	assert(vim.wait(5000, function()
		return commit_done
	end))
	local commit_fields = vim.split(commit_raw, '\0', { plain = true })
	assert(commit_fields[4] == '1700000100', 'Expected author timestamp 1700000100, got ' .. tostring(commit_fields[4]))
	-- Ensure detached HEAD never matches a branch literally named "(detached)".
	git(review_repo, 'branch', '(detached)', c2)
	git(review_repo, 'branch', '--set-upstream-to=side', '(detached)')
	git(review_repo, 'checkout', '--detach', c5)
	local snap_done, snap_data
	require('ffi.git_snapshot')(review_repo, function(res, diagnostic)
		assert(res and not diagnostic, diagnostic)
		snap_data, snap_done = res, true
	end)
	assert(vim.wait(5000, function()
		return snap_done
	end))
	assert(snap_data.branch == '(detached)', 'Expected (detached), got ' .. tostring(snap_data.branch))
	assert(snap_data.upstream == '', 'Expected empty upstream on detached HEAD, got ' .. tostring(snap_data.upstream))
	local recent = {}
	for _, entry in ipairs(snap_data.entries) do
		if entry.layer == 'Recent commits' then
			table.insert(recent, entry.old)
		end
	end
	assert(
		vim.deep_equal(recent, { c5, c3, c2, c1, c4_older }),
		'Expected newest-first Recent commits: ' .. vim.inspect(recent)
	)
	completed = 0
	for _ = 1, 16 do
		assert(ffi_git.status(changes, function(value, diagnostic)
			assert(not diagnostic and vim.deep_equal(value, expected_status 'changes'))
			completed = completed + 1
		end))
	end
	assert(
		vim.wait(5000, function()
			return completed == 16
		end),
		'concurrent status callbacks timed out'
	)
	local function read_sync(dir, kind, rev, path, offset)
		local done, out, diag
		read(dir, kind, rev, path, offset, function(res, diagnostic)
			assert(not vim.in_fast_event(), 'read callback must run on main loop')
			out, diag, done = res, diagnostic, true
		end)
		assert(
			vim.wait(5000, function()
				return done
			end),
			'read timed out: ' .. kind
		)
		return out, diag
	end
	local function snapshot_sync(dir)
		local done, out, diag
		local snap = require 'ffi.git_snapshot'
		snap(dir, function(res, diagnostic)
			assert(not vim.in_fast_event(), 'snapshot callback must run on main loop')
			out, diag, done = res, diagnostic, true
		end)
		assert(
			vim.wait(5000, function()
				return done
			end),
			'snapshot timed out'
		)
		assert(out and not diag, diag)
		return out
	end
	-- Conflict stage blob reads (:0, :1, :2, :3).
	local conflict_repo = temp .. '/conflict-stages'
	vim.fn.mkdir(conflict_repo, 'p')
	git(conflict_repo, 'init', '-b', 'main')
	git(conflict_repo, 'config', 'user.name', 'Test')
	git(conflict_repo, 'config', 'user.email', 'test@example.com')
	vim.fn.writefile({ 'ancestor-content' }, conflict_repo .. '/conflict.txt')
	git(conflict_repo, 'add', 'conflict.txt')
	git(conflict_repo, 'commit', '-m', 'base')
	git(conflict_repo, 'checkout', '-b', 'theirs')
	vim.fn.writefile({ 'theirs-content' }, conflict_repo .. '/conflict.txt')
	git(conflict_repo, 'commit', '-am', 'theirs')
	git(conflict_repo, 'checkout', 'main')
	vim.fn.writefile({ 'ours-content' }, conflict_repo .. '/conflict.txt')
	git(conflict_repo, 'commit', '-am', 'ours')
	local conflict_merge = vim.system({ 'git', '-C', conflict_repo, 'merge', 'theirs' }, { text = true }):wait()
	assert(conflict_merge.code == 1, conflict_merge.stderr)
	local s1, d1 = read_sync(conflict_repo, 'blob', ':1', 'conflict.txt', 0)
	local s2, d2 = read_sync(conflict_repo, 'blob', ':2', 'conflict.txt', 0)
	local s3, d3 = read_sync(conflict_repo, 'blob', ':3', 'conflict.txt', 0)
	local s0, d0 = read_sync(conflict_repo, 'blob', ':0', 'conflict.txt', 0)
	local si, di = read_sync(conflict_repo, 'blob', ':index', 'conflict.txt', 0)
	assert(s1 == 'ancestor-content\n' and not d1, d1)
	assert(s2 == 'ours-content\n' and not d2, d2)
	assert(s3 == 'theirs-content\n' and not d3, d3)
	assert(s0 == nil and d0 and d0:find('Path absent from index', 1, true), tostring(d0))
	assert(si == nil and di and di:find('Path absent from index', 1, true), tostring(di))
	vim.fn.writefile({ 'resolved-content' }, conflict_repo .. '/conflict.txt')
	git(conflict_repo, 'add', 'conflict.txt')
	local r0, rd0 = read_sync(conflict_repo, 'blob', ':0', 'conflict.txt', 0)
	local ri, rdi = read_sync(conflict_repo, 'blob', ':index', 'conflict.txt', 0)
	local r1, rd1 = read_sync(conflict_repo, 'blob', ':1', 'conflict.txt', 0)
	assert(r0 == 'resolved-content\n' and not rd0, rd0)
	assert(ri == 'resolved-content\n' and not rdi, rdi)
	assert(r1 == nil and rd1 and rd1:find('Path absent from index', 1, true), tostring(rd1))

	-- Rich log reads (log_rich): timestamps, timezone offsets, decorations, detached HEAD, limit & offset.
	local rich_remote = temp .. '/rich-remote.git'
	local rich_repo = temp .. '/rich-repo'
	vim.fn.mkdir(rich_remote, 'p')
	vim.fn.mkdir(rich_repo, 'p')
	git(rich_remote, 'init', '--bare', '-b', 'main')
	git(rich_repo, 'init', '-b', 'main')
	git(rich_repo, 'config', 'user.name', 'Test')
	git(rich_repo, 'config', 'user.email', 'test@example.com')
	git(rich_repo, 'remote', 'add', 'origin', rich_remote)
	local function rich_commit(author, ts_with_tz, msg, file_body)
		vim.fn.writefile({ file_body }, rich_repo .. '/tracked.txt')
		git(rich_repo, 'add', 'tracked.txt')
		local res = vim.system({
			'git',
			'-C',
			rich_repo,
			'-c',
			'user.name=' .. author,
			'-c',
			'user.email=author@example.com',
			'commit',
			'-m',
			msg,
		}, {
			env = {
				GIT_AUTHOR_DATE = ts_with_tz,
				GIT_COMMITTER_DATE = ts_with_tz,
			},
			text = true,
		}):wait()
		assert(res.code == 0, res.stderr)
		return git(rich_repo, 'rev-parse', 'HEAD')
	end
	local r1_oid = rich_commit('Alice', '1700000100 -0500', 'first rich', 'v1')
	git(rich_repo, 'push', '-u', 'origin', 'main')
	git(rich_repo, 'symbolic-ref', 'refs/remotes/origin/HEAD', 'refs/remotes/origin/main')
	local r2_oid = rich_commit('Bob', '1700000200 +0530', 'second rich', 'v2')
	git(rich_repo, 'tag', 'lw-tag', r2_oid)
	git(rich_repo, 'branch', 'topic', r2_oid)
	local r3_oid = rich_commit('Carol', '1700000300 +0000', 'third rich', 'v3')
	git(rich_repo, 'tag', '-a', 'v1.0', '-m', 'annotated release', r3_oid)
	vim.fn.writefile({ 'stashed edit' }, rich_repo .. '/tracked.txt')
	git(rich_repo, 'stash', 'push', '-m', 'wip stash')
	local function parse_rich(raw)
		local fields = vim.split(raw, '\0', { plain = true })
		assert((#fields - 1) % 6 == 0, 'Unexpected log_rich field count: ' .. #fields)
		local items = {}
		for i = 1, #fields - 1, 6 do
			table.insert(items, {
				oid = fields[i],
				author = fields[i + 1],
				ts = fields[i + 2],
				offset = fields[i + 3],
				refs = fields[i + 4],
				summary = fields[i + 5],
			})
		end
		return items
	end
	local rich_all_raw, rich_err = read_sync(rich_repo, 'log_rich', 'HEAD', '10', 0)
	assert(rich_all_raw and not rich_err, rich_err)
	local rich_all = parse_rich(rich_all_raw)
	assert(#rich_all == 3, 'Expected 3 commits, got ' .. #rich_all)
	assert(
		rich_all[1].oid == r3_oid
			and rich_all[1].author == 'Carol'
			and rich_all[1].ts == '1700000300'
			and rich_all[1].offset == '0'
			and rich_all[1].refs == 'HEAD -> main, tag: v1.0'
			and rich_all[1].summary == 'third rich',
		vim.inspect(rich_all[1])
	)
	assert(
		rich_all[2].oid == r2_oid
			and rich_all[2].author == 'Bob'
			and rich_all[2].ts == '1700000200'
			and rich_all[2].offset == '330'
			and rich_all[2].refs == 'tag: lw-tag, topic'
			and rich_all[2].summary == 'second rich',
		vim.inspect(rich_all[2])
	)
	assert(
		rich_all[3].oid == r1_oid
			and rich_all[3].author == 'Alice'
			and rich_all[3].ts == '1700000100'
			and rich_all[3].offset == '-300'
			and rich_all[3].refs == 'origin/main'
			and rich_all[3].summary == 'first rich',
		vim.inspect(rich_all[3])
	)
	local page_limited = parse_rich(assert(read_sync(rich_repo, 'log_rich', 'HEAD', '2', 0)))
	assert(#page_limited == 2 and page_limited[1].oid == r3_oid and page_limited[2].oid == r2_oid)
	local page_offset = parse_rich(assert(read_sync(rich_repo, 'log_rich', 'HEAD', '2', 1)))
	assert(#page_offset == 2 and page_offset[1].oid == r2_oid and page_offset[2].oid == r1_oid)
	local stash_log = parse_rich(assert(read_sync(rich_repo, 'log_rich', 'refs/stash', '1', 0)))
	assert(#stash_log == 1 and stash_log[1].refs == 'refs/stash', vim.inspect(stash_log[1]))
	git(rich_repo, 'checkout', '--detach', r2_oid)
	local detached_log = parse_rich(assert(read_sync(rich_repo, 'log_rich', 'HEAD', '10', 0)))
	assert(
		detached_log[1].oid == r2_oid and detached_log[1].refs == 'HEAD, tag: lw-tag, topic',
		vim.inspect(detached_log[1])
	)
	git(rich_repo, 'checkout', 'main')

	-- status.showUntrackedFiles in ffi.git_snapshot (no / normal / all).
	local untracked_repo = temp .. '/untracked-cfg'
	vim.fn.mkdir(untracked_repo .. '/dir/sub', 'p')
	git(untracked_repo, 'init', '-b', 'main')
	git(untracked_repo, 'config', 'user.name', 'Test')
	git(untracked_repo, 'config', 'user.email', 'test@example.com')
	vim.fn.writefile({ 'base' }, untracked_repo .. '/base.txt')
	git(untracked_repo, 'add', 'base.txt')
	git(untracked_repo, 'commit', '-m', 'init')
	vim.fn.writefile({ 'top' }, untracked_repo .. '/top.txt')
	vim.fn.writefile({ 'deep' }, untracked_repo .. '/dir/sub/nested.txt')
	local function untracked_paths(snap)
		local paths = {}
		for _, entry in ipairs(snap.entries) do
			if entry.layer == 'Untracked' then
				table.insert(paths, entry.path)
			end
		end
		table.sort(paths)
		return paths
	end
	git(untracked_repo, 'config', 'status.showUntrackedFiles', 'no')
	assert(vim.deep_equal(untracked_paths(snapshot_sync(untracked_repo)), {}))
	git(untracked_repo, 'config', 'status.showUntrackedFiles', 'normal')
	assert(vim.deep_equal(untracked_paths(snapshot_sync(untracked_repo)), { 'dir/', 'top.txt' }))
	git(untracked_repo, 'config', 'status.showUntrackedFiles', 'all')
	assert(vim.deep_equal(untracked_paths(snapshot_sync(untracked_repo)), { 'dir/sub/nested.txt', 'top.txt' }))

	-- Single persistent worker reuse across 16 concurrent ffi.git_read / ffi.git_snapshot requests.
	local new_work_calls = 0
	local orig_new_work = vim.uv.new_work
	vim.uv.new_work = function(...)
		new_work_calls = new_work_calls + 1
		return orig_new_work(...)
	end
	package.loaded['ffi.git_read'] = nil
	package.loaded['ffi.git_snapshot'] = nil
	local pooled_read = require 'ffi.git_read'
	local pooled_snapshot = require 'ffi.git_snapshot'
	local pool_done = 0
	for _ = 1, 4 do
		pooled_read(rich_repo, 'blob', 'HEAD', 'tracked.txt', 0, function(res, diagnostic)
			assert(res == 'v3\n' and not diagnostic, diagnostic)
			pool_done = pool_done + 1
		end)
		pooled_read(rich_repo, 'commit', r3_oid, '', 0, function(res, diagnostic)
			assert(res and not diagnostic, diagnostic)
			pool_done = pool_done + 1
		end)
		pooled_read(rich_repo, 'log_rich', 'HEAD', '10', 0, function(res, diagnostic)
			assert(res and not diagnostic, diagnostic)
			pool_done = pool_done + 1
		end)
		pooled_snapshot(rich_repo, function(res, diagnostic)
			assert(res and not diagnostic, diagnostic)
			pool_done = pool_done + 1
		end)
	end
	assert(
		vim.wait(5000, function()
			return pool_done == 16
		end),
		'Pooled concurrent reads timed out'
	)
	vim.uv.new_work = orig_new_work
	assert(new_work_calls == 1, 'Expected single persistent worker, got ' .. tostring(new_work_calls))
	read = pooled_read

	-- Reload only the Lua modules to test cached load failure without unloading a library.
	local saved_path = vim.env.NVIM_NATIVE_LIBRARY
	vim.env.NVIM_NATIVE_LIBRARY = temp .. '/missing-library'
	package.loaded['ffi.git'], package.loaded['ffi.loader'] = nil, nil
	local imported, diagnostic = pcall(require, 'ffi.git')
	assert(not imported and diagnostic:find('cargo build --release', 1, true))
	local missing_loader = require 'ffi.loader'
	local missing, cached = missing_loader.load()
	assert(not missing and diagnostic:find(cached, 1, true))
	vim.env.NVIM_NATIVE_LIBRARY = saved_path
end, debug.traceback)
vim.fn.delete(temp, 'rf')
if not ok then
	io.stderr:write(err .. '\n')
	vim.cmd 'cquit'
end
print 'PASS: Rust ABI, ffi.git workers, Git fixtures, concurrency, and missing library'
vim.cmd 'qa!'
