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
	assert(git_ffi.diff_file(dir, req, function(d, e)
		value, err, done = d, e, true
	end))
	assert(
		vim.wait(5000, function()
			return done
		end),
		'diff_file timed out'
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

	-- 8. Pure renames and rename-with-modifications.
	local ren_repo = temp .. '/ren_repo'
	vim.fn.mkdir(ren_repo, 'p')
	git(ren_repo, 'init', '-b', 'main')
	local ren_base = {}
	for i = 1, 16 do
		ren_base[i] = ('row %02d'):format(i)
	end
	local ren_base_text = table.concat(ren_base, '\n') .. '\n'
	write_bytes(ren_repo .. '/old.txt', ren_base_text)
	git(ren_repo, 'add', 'old.txt')
	git(ren_repo, 'commit', '-m', 'base')

	-- Pure rename (0 hunks): hunk selection fails; whole_file emits rename headers.
	git(ren_repo, 'mv', 'old.txt', 'new.txt')
	local pure_ren = fetch_diff(ren_repo, { path = 'new.txt', old_path = 'old.txt', staged = true })
	assert(pure_ren.status == 'renamed' and pure_ren.old_path == 'old.txt' and #pure_ren.hunks == 0)
	local pr_nil, pr_err = patch.build(pure_ren, { direction = 'unstage', hunk_index = 1 })
	assert(pr_nil == nil and pr_err == 'No textual hunks available')

	local pr_full, pr_fe = patch.build(pure_ren, { direction = 'unstage', whole_file = true })
	assert(not pr_fe and pr_full:find('rename from old.txt\nrename to new.txt\n', 1, true))
	apply_patch(ren_repo, pr_full, { '--cached', '--reverse' })
	assert(git_show_index(ren_repo, 'old.txt') == ren_base_text)
	local show_new_gone = vim.system({ 'git', '-C', ren_repo, 'show', ':new.txt' }, { text = true }):wait()
	assert(show_new_gone.code ~= 0)

	-- Pure rename + unstaged edit: discard_staged restores old.txt with unstaged edit intact.
	git(ren_repo, 'reset', '-q', '--hard', 'HEAD')
	vim.fn.delete(ren_repo .. '/new.txt')
	git(ren_repo, 'mv', 'old.txt', 'new.txt')
	local ren_wt = vim.deepcopy(ren_base)
	ren_wt[1] = 'row 01 UNSTAGED'
	local ren_wt_text = table.concat(ren_wt, '\n') .. '\n'
	write_bytes(ren_repo .. '/new.txt', ren_wt_text)
	local pure_ren_mixed = fetch_diff(ren_repo, { path = 'new.txt', old_path = 'old.txt', staged = true })
	local pr_disc, pr_de = patch.build(pure_ren_mixed, { direction = 'discard_staged', whole_file = true })
	assert(not pr_de and pr_disc:find('rename from old.txt\nrename to new.txt\n', 1, true))
	apply_patch(ren_repo, pr_disc, { '--reverse', '--cached', '--check' })
	apply_patch(ren_repo, pr_disc, { '--reverse', '--check' })
	apply_patch(ren_repo, pr_disc, { '--reverse', '--cached' })
	apply_patch(ren_repo, pr_disc, { '--reverse' })
	assert(git_show_index(ren_repo, 'old.txt') == ren_base_text)
	assert(read_bytes(ren_repo .. '/old.txt') == ren_wt_text)
	assert(vim.fn.filereadable(ren_repo .. '/new.txt') == 0)

	-- Rename with modifications (2 hunks): staged partial unstage, staged partial
	-- discard_staged, staged full unstage, and forward partial stage of a rename diff.
	git(ren_repo, 'reset', '-q', '--hard', 'HEAD')
	local ren_mod = vim.deepcopy(ren_base)
	ren_mod[1] = 'row 01 MOD'
	ren_mod[16] = 'row 16 MOD'
	local ren_mod_text = table.concat(ren_mod, '\n') .. '\n'
	vim.fn.rename(ren_repo .. '/old.txt', ren_repo .. '/new.txt')
	write_bytes(ren_repo .. '/new.txt', ren_mod_text)
	git(ren_repo, 'add', '-A')

	local staged_ren = fetch_diff(ren_repo, { path = 'new.txt', old_path = 'old.txt', staged = true })
	assert(staged_ren.status == 'renamed' and #staged_ren.hunks == 2)

	-- Partial forward stage of a rename diff (e.g. from diff/stash/commit callers).
	git(ren_repo, 'reset', '-q', 'HEAD')
	local p_ren_stage1, rs1_e = patch.build(staged_ren, { direction = 'stage', hunk_index = 1 })
	assert(not rs1_e and p_ren_stage1:find('rename from old.txt\nrename to new.txt\n', 1, true))
	apply_patch(ren_repo, p_ren_stage1, { '--cached' })
	local idx_ren1 = git_show_index(ren_repo, 'new.txt')
	assert(idx_ren1:find('row 01 MOD\n', 1, true) and idx_ren1:find('row 16\n', 1, true))
	assert(not idx_ren1:find('row 16 MOD', 1, true))

	-- Stage both hunks, then partial unstage hunk 1 (must keep rename intact).
	git(ren_repo, 'add', '-A')
	staged_ren = fetch_diff(ren_repo, { path = 'new.txt', old_path = 'old.txt', staged = true })
	assert(staged_ren.status == 'renamed' and #staged_ren.hunks == 2)
	local p_ren_un1, ru1_e = patch.build(staged_ren, { direction = 'unstage', hunk_index = 1 })
	assert(not ru1_e and not p_ren_un1:find('rename from', 1, true))
	assert(p_ren_un1:find('diff --git a/new.txt b/new.txt\n', 1, true))
	apply_patch(ren_repo, p_ren_un1, { '--cached', '--reverse' })
	local idx_ren_after_un1 = git_show_index(ren_repo, 'new.txt')
	assert(idx_ren_after_un1:find('^row 01\n') and idx_ren_after_un1:find('row 16 MOD\n', 1, true))

	-- Re-stage both hunks, then partial discard_staged hunk 1 (must keep rename intact).
	git(ren_repo, 'add', '-A')
	staged_ren = fetch_diff(ren_repo, { path = 'new.txt', old_path = 'old.txt', staged = true })
	local p_ren_ds1, rd1_e = patch.build(staged_ren, { direction = 'discard_staged', hunk_index = 1 })
	assert(not rd1_e and not p_ren_ds1:find('rename from', 1, true))
	apply_patch(ren_repo, p_ren_ds1, { '--reverse', '--index' })
	local idx_ren_ds1 = git_show_index(ren_repo, 'new.txt')
	local wt_ren_ds1 = read_bytes(ren_repo .. '/new.txt')
	assert(idx_ren_ds1:find('^row 01\n') and idx_ren_ds1:find('row 16 MOD\n', 1, true))
	assert(wt_ren_ds1:find('^row 01\n') and wt_ren_ds1:find('row 16 MOD\n', 1, true))

	-- Full unstage of modified rename restores old.txt in index and removes new.txt from index.
	staged_ren = fetch_diff(ren_repo, { path = 'new.txt', old_path = 'old.txt', staged = true })
	local p_ren_un_all, rua_e = patch.build(staged_ren, { direction = 'unstage', whole_file = true })
	assert(not rua_e and p_ren_un_all:find('rename from old.txt\nrename to new.txt\n', 1, true))
	apply_patch(ren_repo, p_ren_un_all, { '--cached', '--reverse' })
	assert(git_show_index(ren_repo, 'old.txt') == ren_base_text)
	local show_new_un = vim.system({ 'git', '-C', ren_repo, 'show', ':new.txt' }, { text = true }):wait()
	assert(show_new_un.code ~= 0)

	-- 9. Reverse/discard new-file and untracked-file cases with real git apply.
	local new_repo = temp .. '/new_discard'
	vim.fn.mkdir(new_repo, 'p')
	git(new_repo, 'init', '-b', 'main')
	write_bytes(new_repo .. '/seed.txt', 'seed\n')
	git(new_repo, 'add', 'seed.txt')
	git(new_repo, 'commit', '-m', 'seed')

	-- Staged new file full unstage: forward `new file mode` + `--cached --reverse`.
	write_bytes(new_repo .. '/added.txt', 'a1\na2\na3\n')
	git(new_repo, 'add', 'added.txt')
	local sn_full = fetch_diff(new_repo, { path = 'added.txt', staged = true })
	local p_sn_un, snu_e = patch.build(sn_full, { direction = 'unstage', whole_file = true })
	assert(not snu_e and p_sn_un:find('new file mode', 1, true))
	apply_patch(new_repo, p_sn_un, { '--cached', '--reverse' })
	local show_added_un = vim.system({ 'git', '-C', new_repo, 'show', ':added.txt' }, { text = true }):wait()
	assert(show_added_un.code ~= 0)
	assert(read_bytes(new_repo .. '/added.txt') == 'a1\na2\na3\n')

	-- Staged new file full discard_staged: forward `new file mode` + `--reverse --index`.
	git(new_repo, 'add', 'added.txt')
	sn_full = fetch_diff(new_repo, { path = 'added.txt', staged = true })
	local p_sn_ds, snd_e = patch.build(sn_full, { direction = 'discard_staged', whole_file = true })
	assert(not snd_e and p_sn_ds:find('new file mode', 1, true))
	apply_patch(new_repo, p_sn_ds, { '--reverse', '--index' })
	local show_added_ds = vim.system({ 'git', '-C', new_repo, 'show', ':added.txt' }, { text = true }):wait()
	assert(show_added_ds.code ~= 0)
	assert(vim.fn.filereadable(new_repo .. '/added.txt') == 0)

	-- Untracked file full discard_unstaged: forward `new file mode` + `--reverse` deletes file.
	write_bytes(new_repo .. '/untr_full.txt', 'u1\nu2\n')
	local uf = fetch_diff(new_repo, { path = 'untr_full.txt', untracked = true })
	local p_uf, uf_e = patch.build(uf, { direction = 'discard_unstaged', whole_file = true })
	assert(not uf_e and p_uf:find('new file mode', 1, true))
	apply_patch(new_repo, p_uf, { '--reverse' })
	assert(vim.fn.filereadable(new_repo .. '/untr_full.txt') == 0)

	-- Untracked file partial discard_unstaged: omits `new file mode`, removes only selected line.
	write_bytes(new_repo .. '/untr_part.txt', 'u1\nu2\nu3\n')
	local up = fetch_diff(new_repo, { path = 'untr_part.txt', untracked = true })
	local p_up, up_e = patch.build(up, {
		direction = 'discard_unstaged',
		selected_lines = { [1] = { [2] = true } },
	})
	assert(not up_e and not p_up:find('new file mode', 1, true))
	apply_patch(new_repo, p_up, { '--reverse' })
	assert(read_bytes(new_repo .. '/untr_part.txt') == 'u1\nu3\n')

	-- 10. context_lines = 0 pure insertions and pure deletions (exact line positions).
	local z0 = temp .. '/zero_ctx'
	vim.fn.mkdir(z0, 'p')
	git(z0, 'init', '-b', 'main')
	local z0_base = 'L1\nL2\nL3\nL4\nL5\n'
	write_bytes(z0 .. '/f.txt', z0_base)
	git(z0, 'add', 'f.txt')
	git(z0, 'commit', '-m', 'base')

	local function reset_z0()
		git(z0, 'reset', '-q', '--hard', 'HEAD')
	end

	-- Pure insertion in middle (+X after L2).
	local ins_mid = 'L1\nL2\nX\nL3\nL4\nL5\n'
	write_bytes(z0 .. '/f.txt', ins_mid)
	local d_im = fetch_diff(z0, { path = 'f.txt', context_lines = 0 })
	local p_im_s = assert(patch.build(d_im, { direction = 'stage', hunk_index = 1 }))
	apply_patch(z0, p_im_s, { '--cached' })
	assert(git_show_index(z0, 'f.txt') == ins_mid, 'ins_mid stage mismatch')
	local ds_im = fetch_diff(z0, { path = 'f.txt', staged = true, context_lines = 0 })
	local p_im_u = assert(patch.build(ds_im, { direction = 'unstage', hunk_index = 1 }))
	apply_patch(z0, p_im_u, { '--cached', '--reverse' })
	assert(git_show_index(z0, 'f.txt') == z0_base, 'ins_mid unstage mismatch')
	local p_im_d = assert(patch.build(d_im, { direction = 'discard_unstaged', hunk_index = 1 }))
	apply_patch(z0, p_im_d, { '--reverse' })
	assert(read_bytes(z0 .. '/f.txt') == z0_base, 'ins_mid discard mismatch')

	-- Pure insertion at line 1 (+X0 before L1).
	reset_z0()
	local ins_top = 'X0\nL1\nL2\nL3\nL4\nL5\n'
	write_bytes(z0 .. '/f.txt', ins_top)
	local d_it = fetch_diff(z0, { path = 'f.txt', context_lines = 0 })
	apply_patch(z0, assert(patch.build(d_it, { direction = 'stage', hunk_index = 1 })), { '--cached' })
	assert(git_show_index(z0, 'f.txt') == ins_top, 'ins_top stage mismatch')
	local ds_it = fetch_diff(z0, { path = 'f.txt', staged = true, context_lines = 0 })
	apply_patch(z0, assert(patch.build(ds_it, { direction = 'unstage', hunk_index = 1 })), { '--cached', '--reverse' })
	assert(git_show_index(z0, 'f.txt') == z0_base, 'ins_top unstage mismatch')
	apply_patch(z0, assert(patch.build(d_it, { direction = 'discard_unstaged', hunk_index = 1 })), { '--reverse' })
	assert(read_bytes(z0 .. '/f.txt') == z0_base, 'ins_top discard mismatch')

	-- Pure deletion in middle (-L3).
	reset_z0()
	local del_mid = 'L1\nL2\nL4\nL5\n'
	write_bytes(z0 .. '/f.txt', del_mid)
	local d_dm = fetch_diff(z0, { path = 'f.txt', context_lines = 0 })
	apply_patch(z0, assert(patch.build(d_dm, { direction = 'stage', hunk_index = 1 })), { '--cached' })
	assert(git_show_index(z0, 'f.txt') == del_mid, 'del_mid stage mismatch')
	local ds_dm = fetch_diff(z0, { path = 'f.txt', staged = true, context_lines = 0 })
	apply_patch(z0, assert(patch.build(ds_dm, { direction = 'unstage', hunk_index = 1 })), { '--cached', '--reverse' })
	assert(git_show_index(z0, 'f.txt') == z0_base, 'del_mid unstage mismatch')
	apply_patch(z0, assert(patch.build(d_dm, { direction = 'discard_unstaged', hunk_index = 1 })), { '--reverse' })
	assert(read_bytes(z0 .. '/f.txt') == z0_base, 'del_mid discard mismatch')

	-- Pure deletion at line 1 (-L1).
	reset_z0()
	local del_top = 'L2\nL3\nL4\nL5\n'
	write_bytes(z0 .. '/f.txt', del_top)
	local d_dt = fetch_diff(z0, { path = 'f.txt', context_lines = 0 })
	apply_patch(z0, assert(patch.build(d_dt, { direction = 'stage', hunk_index = 1 })), { '--cached' })
	assert(git_show_index(z0, 'f.txt') == del_top, 'del_top stage mismatch')
	local ds_dt = fetch_diff(z0, { path = 'f.txt', staged = true, context_lines = 0 })
	apply_patch(z0, assert(patch.build(ds_dt, { direction = 'unstage', hunk_index = 1 })), { '--cached', '--reverse' })
	assert(git_show_index(z0, 'f.txt') == z0_base, 'del_top unstage mismatch')
	apply_patch(z0, assert(patch.build(d_dt, { direction = 'discard_unstaged', hunk_index = 1 })), { '--reverse' })
	assert(read_bytes(z0 .. '/f.txt') == z0_base, 'del_top discard mismatch')

	-- Multi-hunk pure insertions (+X1 after L1, +X2 after L4).
	reset_z0()
	local ins2 = 'L1\nX1\nL2\nL3\nL4\nX2\nL5\n'
	write_bytes(z0 .. '/f.txt', ins2)
	local d_i2 = fetch_diff(z0, { path = 'f.txt', context_lines = 0 })
	assert(#d_i2.hunks == 2)
	apply_patch(z0, assert(patch.build(d_i2, { direction = 'stage', whole_file = true })), { '--cached' })
	assert(git_show_index(z0, 'f.txt') == ins2, 'ins2 full stage mismatch')
	local ds_i2 = fetch_diff(z0, { path = 'f.txt', staged = true, context_lines = 0 })
	apply_patch(z0, assert(patch.build(ds_i2, { direction = 'unstage', whole_file = true })), { '--cached', '--reverse' })
	assert(git_show_index(z0, 'f.txt') == z0_base, 'ins2 full unstage mismatch')
	apply_patch(z0, assert(patch.build(d_i2, { direction = 'stage', hunk_index = 2 })), { '--cached' })
	assert(git_show_index(z0, 'f.txt') == 'L1\nL2\nL3\nL4\nX2\nL5\n', 'ins2 hunk 2 stage mismatch')

	-- Multi-hunk pure deletions (-L2 and -L4).
	reset_z0()
	write_bytes(z0 .. '/f.txt', 'L1\nL3\nL5\n')
	local d_d2 = fetch_diff(z0, { path = 'f.txt', context_lines = 0 })
	assert(#d_d2.hunks == 2)
	apply_patch(z0, assert(patch.build(d_d2, { direction = 'discard_unstaged', whole_file = true })), { '--reverse' })
	assert(read_bytes(z0 .. '/f.txt') == z0_base, 'del2 full discard mismatch')

	-- Mixed multi-hunk (+X0 at line 1 and -L4): reverse unstage hunk 2 only.
	reset_z0()
	write_bytes(z0 .. '/f.txt', 'X0\nL1\nL2\nL3\nL5\n')
	git(z0, 'add', 'f.txt')
	local ds_mix = fetch_diff(z0, { path = 'f.txt', staged = true, context_lines = 0 })
	assert(#ds_mix.hunks == 2)
	apply_patch(z0, assert(patch.build(ds_mix, { direction = 'unstage', hunk_index = 2 })), { '--cached', '--reverse' })
	assert(git_show_index(z0, 'f.txt') == 'X0\nL1\nL2\nL3\nL4\nL5\n', 'mixed hunk 2 unstage mismatch')

	-- Mixed replacement hunk (-L2, +X) narrowed to a single selected line at ctx=0.
	reset_z0()
	write_bytes(z0 .. '/f.txt', 'L1\nX\nL3\nL4\nL5\n')
	local d_rep = fetch_diff(z0, { path = 'f.txt', context_lines = 0 })
	local del_idx, add_idx
	for i, dl in ipairs(d_rep.hunks[1].lines) do
		if dl.origin == '-' then
			del_idx = i
		elseif dl.origin == '+' then
			add_idx = i
		end
	end
	assert(del_idx and add_idx)
	apply_patch(
		z0,
		assert(patch.build(d_rep, { direction = 'stage', selected_lines = { [1] = { [del_idx] = true } } })),
		{ '--cached' }
	)
	assert(git_show_index(z0, 'f.txt') == 'L1\nL3\nL4\nL5\n', 'narrowed del stage mismatch')
	git(z0, 'add', 'f.txt')
	local ds_rep = fetch_diff(z0, { path = 'f.txt', staged = true, context_lines = 0 })
	local sadd_idx
	for i, dl in ipairs(ds_rep.hunks[1].lines) do
		if dl.origin == '+' then
			sadd_idx = i
		end
	end
	assert(sadd_idx)
	apply_patch(
		z0,
		assert(patch.build(ds_rep, { direction = 'unstage', selected_lines = { [1] = { [sadd_idx] = true } } })),
		{ '--cached', '--reverse' }
	)
	assert(git_show_index(z0, 'f.txt') == 'L1\nL3\nL4\nL5\n', 'narrowed add unstage mismatch')

	-- 11. Truncated diffs must be refused instead of emitting partial/incomplete patches.
	local trunc_repo = temp .. '/trunc_repo'
	vim.fn.mkdir(trunc_repo, 'p')
	git(trunc_repo, 'init', '-b', 'main')
	write_bytes(trunc_repo .. '/seed.txt', 'seed\n')
	git(trunc_repo, 'add', 'seed.txt')
	git(trunc_repo, 'commit', '-m', 'seed')

	local many_lines = {}
	for i = 1, 30 do
		many_lines[i] = ('truncated line %02d payload'):format(i)
	end
	local many_text = table.concat(many_lines, '\n') .. '\n'

	-- Untracked truncated diff.
	write_bytes(trunc_repo .. '/big_new.txt', many_text)
	local d_tu = fetch_diff(trunc_repo, { path = 'big_new.txt', untracked = true, max_bytes = 64 })
	assert(d_tu.truncated == true, 'expected truncated untracked diff')
	local p_tu1, e_tu1 = patch.build(d_tu, { direction = 'stage', hunk_index = 1 })
	assert(p_tu1 == nil and e_tu1 and e_tu1:find('truncated', 1, true))
	local p_tu2, e_tu2 = patch.build(d_tu, { direction = 'stage', whole_file = true })
	assert(p_tu2 == nil and e_tu2 and e_tu2:find('truncated', 1, true))

	-- Tracked truncated diff (unstaged stage and staged discard_staged).
	write_bytes(trunc_repo .. '/big_tracked.txt', 'base\n')
	git(trunc_repo, 'add', 'big_tracked.txt')
	git(trunc_repo, 'commit', '-m', 'add big_tracked')
	write_bytes(trunc_repo .. '/big_tracked.txt', many_text)
	local d_tt = fetch_diff(trunc_repo, { path = 'big_tracked.txt', staged = false, max_bytes = 64 })
	assert(d_tt.truncated == true, 'expected truncated tracked diff')
	local p_tt1, e_tt1 = patch.build(d_tt, { direction = 'stage', hunk_index = 1 })
	assert(p_tt1 == nil and e_tt1 and e_tt1:find('truncated', 1, true))
	git(trunc_repo, 'add', 'big_tracked.txt')
	local d_ts = fetch_diff(trunc_repo, { path = 'big_tracked.txt', staged = true, max_bytes = 64 })
	assert(d_ts.truncated == true, 'expected truncated staged diff')
	local p_ts1, e_ts1 = patch.build(d_ts, { direction = 'discard_staged', whole_file = true })
	assert(p_ts1 == nil and e_ts1 and e_ts1:find('truncated', 1, true))

	-- 12. Mode-only changes and modified files with mode changes.
	local mode_repo = temp .. '/mode_repo'
	vim.fn.mkdir(mode_repo, 'p')
	git(mode_repo, 'init', '-b', 'main')
	local sh_base = '#!/bin/sh\necho 1\necho 2\necho 3\necho 4\necho 5\necho 6\necho 7\necho 8\n'
	write_bytes(mode_repo .. '/s.sh', sh_base)
	git(mode_repo, 'add', 's.sh')
	git(mode_repo, 'commit', '-m', 'base')

	-- Mode-only staged change + unstaged text edit.
	assert(vim.uv.fs_chmod(mode_repo .. '/s.sh', tonumber('755', 8)))
	git(mode_repo, 'add', 's.sh')
	local sh_unstaged = '#!/bin/sh\necho 1\necho 2\necho 3\necho 4\necho 5\necho 6\necho 7\necho 8 UNSTAGED\n'
	write_bytes(mode_repo .. '/s.sh', sh_unstaged)
	local d_mo = fetch_diff(mode_repo, { path = 's.sh', staged = true })
	assert(d_mo.mode_only == true and #d_mo.hunks == 0)
	local p_mo_h, e_mo_h = patch.build(d_mo, { direction = 'discard_staged', hunk_index = 1 })
	assert(p_mo_h == nil and e_mo_h == 'No textual hunks available')
	local p_mo, e_mo = patch.build(d_mo, { direction = 'discard_staged', whole_file = true })
	assert(not e_mo and p_mo:find('old mode 100644\nnew mode 100755\n', 1, true))
	apply_patch(mode_repo, p_mo, { '--reverse', '--cached', '--check' })
	apply_patch(mode_repo, p_mo, { '--reverse', '--check' })
	apply_patch(mode_repo, p_mo, { '--reverse', '--cached' })
	apply_patch(mode_repo, p_mo, { '--reverse' })
	assert(git(mode_repo, 'ls-files', '-s', 's.sh'):find('^100644 '))
	local st_mo = assert(vim.uv.fs_stat(mode_repo .. '/s.sh'))
	assert(bit.band(st_mo.mode, tonumber('111', 8)) == 0, 'worktree file must be non-executable')
	assert(read_bytes(mode_repo .. '/s.sh') == sh_unstaged)

	-- Modified file + chmod + non-overlapping unstaged edit.
	git(mode_repo, 'reset', '-q', '--hard', 'HEAD')
	assert(vim.uv.fs_chmod(mode_repo .. '/s.sh', tonumber('755', 8)))
	local sh_staged = '#!/bin/sh\necho 1 STAGED\necho 2\necho 3\necho 4\necho 5\necho 6\necho 7\necho 8\n'
	write_bytes(mode_repo .. '/s.sh', sh_staged)
	git(mode_repo, 'add', 's.sh')
	local sh_both = '#!/bin/sh\necho 1 STAGED\necho 2\necho 3\necho 4\necho 5\necho 6\necho 7\necho 8 UNSTAGED\n'
	write_bytes(mode_repo .. '/s.sh', sh_both)
	local d_mc = fetch_diff(mode_repo, { path = 's.sh', staged = true })
	assert(#d_mc.hunks == 1 and d_mc.old_mode == tonumber('100644', 8) and d_mc.new_mode == tonumber('100755', 8))
	local p_mc_part, e_mc_part = patch.build(d_mc, { direction = 'discard_staged', hunk_index = 1 })
	assert(not e_mc_part and not p_mc_part:find('old mode', 1, true))
	local p_mc, e_mc = patch.build(d_mc, { direction = 'discard_staged', whole_file = true })
	assert(not e_mc and p_mc:find('old mode 100644\nnew mode 100755\n', 1, true))
	apply_patch(mode_repo, p_mc, { '--reverse', '--cached', '--check' })
	apply_patch(mode_repo, p_mc, { '--reverse', '--check' })
	apply_patch(mode_repo, p_mc, { '--reverse', '--cached' })
	apply_patch(mode_repo, p_mc, { '--reverse' })
	assert(git(mode_repo, 'ls-files', '-s', 's.sh'):find('^100644 '))
	local st_mc = assert(vim.uv.fs_stat(mode_repo .. '/s.sh'))
	assert(bit.band(st_mc.mode, tonumber('111', 8)) == 0, 'worktree file must be non-executable')
	assert(git_show_index(mode_repo, 's.sh') == sh_base)
	assert(read_bytes(mode_repo .. '/s.sh') == sh_unstaged)
end, debug.traceback)

vim.fn.delete(temp, 'rf')
if not ok then
	io.stderr:write(err .. '\n')
	vim.cmd 'cquit'
end
print 'PASS: better_git.patch (context 0/1/3, multi-hunk, CRLF, no-EOF-newline, untracked, deletion, dash paths, discard_staged, renames, reverse new/untracked)'
vim.cmd 'qa!'
