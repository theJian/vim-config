-- Unit tests for the reusable, context-independent patch builder
-- (`lua/better_git/patch.lua`). Applies generated patches with real `git apply`
-- against isolated temporary repositories.
-- Run after cargo build --release:
--   nvim --headless -u NONE -i NONE -l tests/better_git_patch.lua
vim.opt.rtp:prepend(vim.fn.getcwd())

vim.env.GIT_CONFIG_GLOBAL = '/dev/null'
vim.env.GIT_CONFIG_SYSTEM = '/dev/null'
vim.env.GIT_AUTHOR_NAME = 'Test'
vim.env.GIT_AUTHOR_EMAIL = 'test@example.com'
vim.env.GIT_COMMITTER_NAME = 'Test'
vim.env.GIT_COMMITTER_EMAIL = 'test@example.com'

local patch = require 'better_git.patch'
assert(package.loaded['better_git.status'] == nil, 'patch.lua must not depend on better_git.status')
local git_ffi = require 'ffi.git'

local temp = vim.fn.tempname()
vim.fn.mkdir(temp, 'p')

local function git(dir, ...)
	local args = { 'git', '-C', dir, '-c', 'commit.gpgsign=false' }
	vim.list_extend(args, { ... })
	local r = vim.system(args, { text = true }):wait()
	assert(r.code == 0, ('git %s failed: %s'):format(table.concat({ ... }, ' '), r.stderr))
	return r.stdout
end

local function apply_patch(dir, patch_bytes, extra_args)
	local args = { 'git', '-C', dir, 'apply', '--unidiff-zero' }
	vim.list_extend(args, extra_args or {})
	args[#args + 1] = '-'
	local r = vim.system(args, { stdin = patch_bytes, text = false }):wait()
	assert(
		r.code == 0,
		('git apply %s failed:\n%s\nPATCH:\n%s'):format(
			table.concat(extra_args or {}, ' '),
			r.stderr or '',
			patch_bytes
		)
	)
end

local function write_bytes(p, s)
	local f = assert(io.open(p, 'wb'))
	f:write(s)
	f:close()
end

local function read_bytes(p)
	local f = assert(io.open(p, 'rb'))
	local s = f:read '*a'
	f:close()
	return s
end

local function git_show_index(dir, rel)
	local r = vim.system({ 'git', '-C', dir, 'show', ':' .. rel }, { text = false }):wait()
	assert(r.code == 0, 'git show :' .. rel .. ' failed: ' .. (r.stderr or ''))
	return r.stdout
end

local function fetch_diff(dir, req)
	local done, value, err
	assert(git_ffi.diff_file_v1(dir, req, function(d, e)
		value, err, done = d, e, true
	end))
	assert(
		vim.wait(5000, function()
			return done
		end),
		'diff_file_v1 timed out'
	)
	assert(not err, err)
	return value
end

local function find_line_idx(hunk, pattern)
	for i = 1, #hunk.lines do
		local dl = hunk.lines[i]
		if (dl.origin == '+' or dl.origin == '-') and dl.content:find(pattern, 1, true) then
			return i
		end
	end
end

local ok, err = xpcall(function()
	-- 1. Context independence (0, 1, 3) + multi-hunk partial staging, unstaging, discarding.
	for _, ctx in ipairs { 0, 1, 3 } do
		local repo = temp .. '/ctx_' .. ctx
		vim.fn.mkdir(repo, 'p')
		git(repo, 'init', '-b', 'main')
		local base = {}
		for i = 1, 16 do
			base[i] = ('line %02d'):format(i)
		end
		write_bytes(repo .. '/app.txt', table.concat(base, '\n') .. '\n')
		git(repo, 'add', 'app.txt')
		git(repo, 'commit', '-m', 'base')

		local edited = vim.deepcopy(base)
		edited[1] = 'line 01 TOP'
		edited[2] = 'line 02 ALSO'
		edited[16] = 'line 16 BOT'
		write_bytes(repo .. '/app.txt', table.concat(edited, '\n') .. '\n')

		local diff = fetch_diff(repo, { path = 'app.txt', context_lines = ctx })
		assert(#diff.hunks == 2, 'expected 2 hunks at ctx=' .. ctx)

		-- Stage only line 1 change (-line 01, +line 01 TOP) from hunk 1.
		local l_old1 = assert(find_line_idx(diff.hunks[1], 'line 01'))
		local sel_first = { [1] = {} }
		for i, dl in ipairs(diff.hunks[1].lines) do
			if (dl.origin == '-' or dl.origin == '+') and dl.content:find('line 01', 1, true) then
				sel_first[1][i] = true
			end
		end
		assert(l_old1)
		local p_stage, pe = patch.build(diff, { direction = 'stage', selected_lines = sel_first })
		assert(not pe and p_stage)
		apply_patch(repo, p_stage, { '--cached' })
		local idx_after = git_show_index(repo, 'app.txt')
		assert(idx_after:find('line 01 TOP\nline 02\n', 1, true), 'ctx=' .. ctx .. ': ' .. idx_after)
		assert(idx_after:find('line 16\n', 1, true))
		assert(not idx_after:find('line 16 BOT', 1, true))

		-- Unstage the staged change back out of the index.
		local sdiff = fetch_diff(repo, { path = 'app.txt', staged = true, context_lines = ctx })
		local p_unstage, ue = patch.build(sdiff, { direction = 'unstage', hunk_index = 1 })
		assert(not ue and p_unstage)
		apply_patch(repo, p_unstage, { '--cached', '--reverse' })
		assert(git_show_index(repo, 'app.txt') == table.concat(base, '\n') .. '\n')

		-- Stage hunk 2 only, leaving line 1/2 edits unstaged.
		local p_h2, h2e = patch.build(diff, { direction = 'stage', hunk_index = 2 })
		assert(not h2e and p_h2)
		apply_patch(repo, p_h2, { '--cached' })
		local idx_h2 = git_show_index(repo, 'app.txt')
		assert(idx_h2:find('line 01\n', 1, true) and idx_h2:find('line 16 BOT\n', 1, true))

		-- Discard only hunk 1 in worktree, leaving hunk 2 staged and intact.
		local wdiff = fetch_diff(repo, { path = 'app.txt', staged = false, context_lines = ctx })
		local p_disc, de = patch.build(wdiff, { direction = 'discard_unstaged', hunk_index = 1 })
		assert(not de and p_disc)
		apply_patch(repo, p_disc, { '--reverse' })
		local wt_after = read_bytes(repo .. '/app.txt')
		assert(wt_after:find('line 01\nline 02\n', 1, true) and wt_after:find('line 16 BOT\n', 1, true))

		-- Selecting only context lines yields error when ctx > 0.
		if ctx > 0 then
			local ctx_idx
			for i, dl in ipairs(wdiff.hunks[1].lines) do
				if dl.origin == ' ' then
					ctx_idx = i
					break
				end
			end
			if ctx_idx then
				local p_nil, p_err = patch.build(wdiff, {
					direction = 'stage',
					selected_lines = { [1] = { [ctx_idx] = true } },
				})
				assert(p_nil == nil and p_err == 'No changed lines selected')
			end
		end
	end

	-- 2. CRLF preservation (exact \r\n bytes).
	local crlf_repo = temp .. '/crlf_repo'
	vim.fn.mkdir(crlf_repo, 'p')
	git(crlf_repo, 'init', '-b', 'main')
	write_bytes(crlf_repo .. '/win.txt', 'a\r\nb\r\nc\r\n')
	git(crlf_repo, 'add', 'win.txt')
	git(crlf_repo, 'commit', '-m', 'base')
	write_bytes(crlf_repo .. '/win.txt', 'a\r\nb EDIT\r\nc\r\n')
	local crlf_diff = fetch_diff(crlf_repo, { path = 'win.txt', context_lines = 1 })
	local p_crlf, ce = patch.build(crlf_diff, { direction = 'stage', hunk_index = 1 })
	assert(not ce and p_crlf)
	apply_patch(crlf_repo, p_crlf, { '--cached' })
	assert(git_show_index(crlf_repo, 'win.txt') == 'a\r\nb EDIT\r\nc\r\n')

	-- 3. No-trailing-newline: modify last line, add newline, remove newline.
	local noeol = temp .. '/noeol_repo'
	vim.fn.mkdir(noeol, 'p')
	git(noeol, 'init', '-b', 'main')
	write_bytes(noeol .. '/f.txt', 'one\ntwo')
	git(noeol, 'add', 'f.txt')
	git(noeol, 'commit', '-m', 'base')

	write_bytes(noeol .. '/f.txt', 'one\ntwo MOD')
	local d1 = fetch_diff(noeol, { path = 'f.txt' })
	local p1, e1 = patch.build(d1, { direction = 'stage', hunk_index = 1 })
	assert(not e1 and p1:find('\\ No newline at end of file', 1, true))
	apply_patch(noeol, p1, { '--cached' })
	assert(git_show_index(noeol, 'f.txt') == 'one\ntwo MOD')

	write_bytes(noeol .. '/f.txt', 'one\ntwo MOD\n')
	local d2 = fetch_diff(noeol, { path = 'f.txt' })
	local p2, e2 = patch.build(d2, { direction = 'stage', hunk_index = 1 })
	assert(not e2)
	apply_patch(noeol, p2, { '--cached' })
	assert(git_show_index(noeol, 'f.txt') == 'one\ntwo MOD\n')

	write_bytes(noeol .. '/f.txt', 'one\ntwo MOD')
	local d3 = fetch_diff(noeol, { path = 'f.txt' })
	local p3, e3 = patch.build(d3, { direction = 'stage', hunk_index = 1 })
	assert(not e3)
	apply_patch(noeol, p3, { '--cached' })
	assert(git_show_index(noeol, 'f.txt') == 'one\ntwo MOD')

	-- 4. Untracked new file partial staging & staged new file partial unstaging.
	write_bytes(noeol .. '/brand-new.txt', 'n1\nn2\nn3\n')
	local ud = fetch_diff(noeol, { path = 'brand-new.txt', untracked = true })
	local pu, uerr = patch.build(ud, {
		direction = 'stage',
		selected_lines = { [1] = { [1] = true, [3] = true } },
	})
	assert(not uerr and pu:find('new file mode', 1, true))
	apply_patch(noeol, pu, { '--cached' })
	assert(git_show_index(noeol, 'brand-new.txt') == 'n1\nn3\n')

	local sn = fetch_diff(noeol, { path = 'brand-new.txt', staged = true })
	local pus, puse = patch.build(sn, {
		direction = 'unstage',
		selected_lines = { [1] = { [2] = true } },
	})
	assert(not puse and not pus:find('new file mode', 1, true))
	apply_patch(noeol, pus, { '--cached', '--reverse' })
	assert(git_show_index(noeol, 'brand-new.txt') == 'n1\n')

	-- 5. Full deletion and partial deletion.
	write_bytes(noeol .. '/del.txt', 'd1\nd2\nd3\n')
	git(noeol, 'add', 'del.txt')
	git(noeol, 'commit', '-m', 'add del')
	vim.fn.delete(noeol .. '/del.txt')
	local dd = fetch_diff(noeol, { path = 'del.txt' })
	local pd_part, pd_pe = patch.build(dd, {
		direction = 'stage',
		selected_lines = { [1] = { [2] = true } },
	})
	assert(not pd_pe and not pd_part:find('deleted file mode', 1, true))
	apply_patch(noeol, pd_part, { '--cached' })
	assert(git_show_index(noeol, 'del.txt') == 'd1\nd3\n')

	local dd_rem = fetch_diff(noeol, { path = 'del.txt' })
	local pd_full, pd_fe = patch.build(dd_rem, { direction = 'stage', hunk_index = 1 })
	assert(not pd_fe and pd_full:find('deleted file mode', 1, true))
	apply_patch(noeol, pd_full, { '--cached' })
	local show_del = vim.system({ 'git', '-C', noeol, 'show', ':del.txt' }, { text = true }):wait()
	assert(show_del.code ~= 0)

	-- 6. Paths starting with '-' and containing spaces.
	local dash_name = '-leading dash.txt'
	write_bytes(noeol .. '/' .. dash_name, 'alpha\nbeta\n')
	git(noeol, 'add', '--', dash_name)
	git(noeol, 'commit', '-m', 'dash')
	write_bytes(noeol .. '/' .. dash_name, 'alpha\nbeta MOD\n')
	local dash_d = fetch_diff(noeol, { path = dash_name })
	local p_dash, d_err = patch.build(dash_d, { direction = 'stage', hunk_index = 1 })
	assert(not d_err and p_dash)
	apply_patch(noeol, p_dash, { '--cached' })
	assert(git_show_index(noeol, dash_name) == 'alpha\nbeta MOD\n')

	-- 7. discard_staged: --reverse --index on staged-only; --cached + worktree when non-overlapping unstaged edits exist.
	local stg = temp .. '/discard_staged'
	vim.fn.mkdir(stg, 'p')
	git(stg, 'init', '-b', 'main')
	write_bytes(stg .. '/both.txt', '1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n')
	write_bytes(stg .. '/only_staged.txt', 'a\nb\nc\n')
	git(stg, 'add', '.')
	git(stg, 'commit', '-m', 'base')
	write_bytes(stg .. '/only_staged.txt', 'a\nb STAGED\nc\n')
	git(stg, 'add', 'only_staged.txt')
	local osd = fetch_diff(stg, { path = 'only_staged.txt', staged = true })
	local p_os, os_e = patch.build(osd, { direction = 'discard_staged', hunk_index = 1 })
	assert(not os_e and p_os)
	apply_patch(stg, p_os, { '--reverse', '--index' })
	assert(git_show_index(stg, 'only_staged.txt') == 'a\nb\nc\n')
	assert(read_bytes(stg .. '/only_staged.txt') == 'a\nb\nc\n')

	write_bytes(stg .. '/both.txt', '1 STAGED\n2\n3\n4\n5\n6\n7\n8\n9\n10\n')
	git(stg, 'add', 'both.txt')
	write_bytes(stg .. '/both.txt', '1 STAGED\n2\n3\n4\n5\n6\n7\n8\n9\n10 UNSTAGED\n')
	local bs = fetch_diff(stg, { path = 'both.txt', staged = true })
	local p_ds, ds_e = patch.build(bs, { direction = 'discard_staged', whole_file = true })
	assert(not ds_e and p_ds)
	apply_patch(stg, p_ds, { '--reverse', '--cached', '--check' })
	apply_patch(stg, p_ds, { '--reverse', '--check' })
	apply_patch(stg, p_ds, { '--reverse', '--cached' })
	apply_patch(stg, p_ds, { '--reverse' })
	assert(git_show_index(stg, 'both.txt'):find('^1\n2\n'))
	local wt_both = read_bytes(stg .. '/both.txt')
	assert(wt_both:find('^1\n2\n') and wt_both:find('10 UNSTAGED\n', 1, true))
end, debug.traceback)

vim.fn.delete(temp, 'rf')
if not ok then
	io.stderr:write(err .. '\n')
	vim.cmd 'cquit'
end
print 'PASS: better_git.patch (context 0/1/3, multi-hunk, CRLF, no-EOF-newline, untracked, deletion, dash paths, discard_staged)'
vim.cmd 'qa!'
