vim.opt.rtp:prepend(vim.fn.getcwd())
local api = vim.api

local function run_tests()
	local state_home = vim.fn.tempname()
	vim.fn.mkdir(state_home, 'p')
	vim.env.XDG_STATE_HOME = state_home

	local root = vim.fn.tempname()
	vim.fn.mkdir(root, 'p')

	local commands = require 'better_git.commands'
	local config = require 'better_git.config'
	local inspect = require 'better_git.inspect'
	local jobs = require 'better_git.jobs'
	local patch_builder = require 'better_git.patch_builder'
	local refs_mod = require 'better_git.refs'
	local revision = require 'better_git.revision'
	local rewrite = require 'better_git.rewrite'
	local status = require 'better_git.status'
	local undo = require 'better_git.undo'
	local views = require 'better_git.view'

	local function git(dir, ...)
		local argv = {
			'git',
			'-C',
			dir,
			'-c',
			'user.name=Lazy Tester',
			'-c',
			'user.email=lazy@example.test',
			'-c',
			'commit.gpgsign=false',
		}
		vim.list_extend(argv, { ... })
		local res = vim.system(argv, { text = true }):wait()
		assert(res.code == 0, res.stderr)
		return vim.trim(res.stdout)
	end

	local function wait(fn, msg)
		assert(vim.wait(8000, fn), msg or 'Timed out')
	end

	local function keys(s)
		api.nvim_feedkeys(vim.keycode(s), 'mx', false)
	end

	local function find_line(pattern, buf)
		buf = buf or 0
		for i, text in ipairs(api.nvim_buf_get_lines(buf, 0, -1, false)) do
			if text:find(pattern, 1, true) then
				return i, text
			end
		end
	end

	local function has_virt(buf, row0, substr)
		for _, m in ipairs(api.nvim_buf_get_extmarks(buf, views.ns, 0, -1, { details = true })) do
			if m[2] == row0 and m[4].virt_text then
				for _, chunk in ipairs(m[4].virt_text) do
					if chunk[1]:find(substr, 1, true) then
						return true
					end
				end
			end
		end
		return false
	end

	require('better_git').setup()

	-- 1. Undo / Redo tests
	do
		local dir = root .. '/undo_repo'
		vim.fn.mkdir(dir, 'p')
		git(dir, 'init', '-q', '-b', 'main')
		git(dir, 'config', 'user.name', 'Lazy Tester')
		git(dir, 'config', 'user.email', 'lazy@example.test')
		git(dir, 'config', 'commit.gpgsign', 'false')

		vim.fn.writefile({ 'one' }, dir .. '/f.txt')
		git(dir, 'add', 'f.txt')
		git(dir, 'commit', '-qm', 'c1')
		local c1 = git(dir, 'rev-parse', 'HEAD')

		vim.fn.writefile({ 'two' }, dir .. '/f.txt')
		git(dir, 'add', 'f.txt')
		git(dir, 'commit', '-qm', 'c2')
		local c2 = git(dir, 'rev-parse', 'HEAD')

		git(dir, 'switch', '-qc', 'feat')
		vim.fn.writefile({ 'three' }, dir .. '/f.txt')
		git(dir, 'add', 'f.txt')
		git(dir, 'commit', '-qm', 'c3')
		local c3 = git(dir, 'rev-parse', 'HEAD')

		local done, failure
		jobs.start(function()
			local ok, err = pcall(function()
				local repo = assert(status.discover(dir))

				-- Dirty worktree guard (unstaged & staged)
				vim.fn.writefile({ 'dirty unstaged' }, dir .. '/f.txt')
				local ok_u1, err_u1 = pcall(undo.undo, repo)
				assert(
					not ok_u1 and tostring(err_u1):find('Refusing to undo/redo with uncommitted tracked or staged changes', 1, true),
					tostring(err_u1)
				)
				git(dir, 'add', 'f.txt')
				local ok_u2, err_u2 = pcall(undo.undo, repo)
				assert(
					not ok_u2 and tostring(err_u2):find('Refusing to undo/redo with uncommitted tracked or staged changes', 1, true),
					tostring(err_u2)
				)
				git(dir, 'reset', '-q', 'HEAD')
				git(dir, 'checkout', '--', 'f.txt')

				-- Cancel safety
				local prompts = {}
				vim.ui.select = function(items, opts, cb)
					table.insert(prompts, opts.prompt)
					assert(opts.prompt:find(c3:sub(1, 8), 1, true) and opts.prompt:find(c2:sub(1, 8), 1, true))
					assert(vim.list_contains(items, 'Cancel') and vim.list_contains(items, 'Undo'))
					cb 'Cancel'
				end
				undo.undo(repo)
				assert(git(dir, 'rev-parse', 'HEAD') == c3 and #prompts == 1)

				-- Open Status view and use gu / gU + :BetterGit do undo/redo
				local sv = status.open(repo)
				wait(function()
					return find_line('Head ', sv.buf)
				end, 'Status failed to open')

				-- Consecutive gu steps: C3 (feat) -> C2 (feat) -> C2 (main) -> C1 (main) without ping-ponging!
				vim.ui.select = function(items, _, cb)
					if vim.list_contains(items, 'Undo') then
						cb 'Undo'
					elseif vim.list_contains(items, 'Redo') then
						cb 'Redo'
					else
						cb(items[1])
					end
				end
				keys 'gu'
				wait(function()
					return git(dir, 'rev-parse', 'HEAD') == c2 and undo.redo_count(repo) == 1
				end, '1st gu did not move C3 -> C2')
				assert(git(dir, 'symbolic-ref', '--short', 'HEAD') == 'feat')

				keys 'gu'
				wait(function()
					return git(dir, 'symbolic-ref', '--short', 'HEAD') == 'main' and undo.redo_count(repo) == 2
				end, '2nd gu did not undo branch switch feat -> main')
				assert(git(dir, 'rev-parse', 'HEAD') == c2)

				-- Test :BetterGit do undo for C2 -> C1
				vim.cmd 'BetterGit do undo'
				wait(function()
					return git(dir, 'rev-parse', 'HEAD') == c1 and undo.redo_count(repo) == 3
				end, '3rd undo (:BetterGit do undo) did not move C2 -> C1')

				-- Redo C1 -> C2 -> switch feat -> C3
				keys 'gU'
				wait(function()
					return git(dir, 'rev-parse', 'HEAD') == c2 and undo.redo_count(repo) == 2
				end, '1st gU did not redo C1 -> C2')
				keys 'gU'
				wait(function()
					return git(dir, 'symbolic-ref', '--short', 'HEAD') == 'feat' and undo.redo_count(repo) == 1
				end, '2nd gU did not redo switch main -> feat')
				vim.cmd 'BetterGit do redo'
				wait(function()
					return git(dir, 'rev-parse', 'HEAD') == c3 and undo.redo_count(repo) == 0
				end, '3rd redo (:BetterGit do redo) did not redo C2 -> C3')

				-- Undo once, then externally mutate HEAD -> redo stack must clear!
				keys 'gu'
				wait(function()
					return git(dir, 'rev-parse', 'HEAD') == c2 and undo.redo_count(repo) == 1
				end)
				vim.fn.writefile({ 'diverge' }, dir .. '/diverge.txt')
				git(dir, 'add', 'diverge.txt')
				git(dir, 'commit', '-qm', 'c4 external')
				local ok_r, err_r = pcall(undo.redo, repo)
				assert(not ok_r and tostring(err_r):find('Nothing to redo', 1, true), tostring(err_r))
				assert(undo.redo_count(repo) == 0)

				-- Untracked file colliding with target commit must be safely protected
				local c4 = git(dir, 'rev-parse', 'HEAD')
				-- Undo c4 removes diverge.txt; re-add diverge.txt untracked after undo? No, commit a new file and test undo when untracked exists?
				-- Actually: delete diverge.txt in c5, then create untracked diverge.txt, then undo c5 -> reset --keep refuses to overwrite untracked!
				git(dir, 'rm', '-q', 'diverge.txt')
				git(dir, 'commit', '-qm', 'c5 remove diverge')
				vim.fn.writefile({ 'keep me untracked' }, dir .. '/diverge.txt')
				local ok_col, err_col = pcall(undo.undo, repo)
				assert(
					not ok_col and not tostring(err_col):find('Refusing to undo/redo', 1, true),
					'Expected git reset --keep collision error, got: ' .. tostring(err_col)
				)
				assert(vim.fn.readfile(dir .. '/diverge.txt')[1] == 'keep me untracked')
				assert(c4 ~= '')
				vim.fn.delete(dir .. '/diverge.txt')

				sv.back()
			end)
			done, failure = true, not ok and err
		end)
		wait(function()
			return done
		end, 'Undo/redo test timed out')
		assert(not failure, failure)
	end

	-- Cancelled timelines, linked worktrees and changes during confirmation.
	do
		local dir, linked = root .. '/preview', root .. '/linked'
		vim.fn.mkdir(dir, 'p')
		git(dir, 'init', '-q', '-b', 'main')
		git(dir, 'commit', '--allow-empty', '-qm', 'A')
		git(dir, 'commit', '--allow-empty', '-qm', 'B')
		local b = git(dir, 'rev-parse', 'HEAD')
		local original_select = vim.ui.select
		local done, failure
		jobs.start(function()
			local ok, err = pcall(function()
				local repo = assert(status.discover(dir))
				vim.ui.select = function(_, _, cb)
					cb 'Cancel'
				end
				undo.undo(repo)
				git(dir, 'commit', '--allow-empty', '-qm', 'C')
				local c = git(dir, 'rev-parse', 'HEAD')
				vim.ui.select = function(_, _, cb)
					cb 'Undo'
				end
				undo.undo(repo)
				assert(git(dir, 'rev-parse', 'HEAD') == b, 'Cancelled undo skipped B')

				git(dir, 'worktree', 'add', '-qb', 'linked', linked)
				local other = assert(status.discover(linked))
				assert(undo.redo_count(other) == 0, 'Linked worktree inherited redo history')
				git(linked, 'commit', '--allow-empty', '-qm', 'linked change')
				undo.undo(other)
				assert(git(linked, 'rev-parse', 'HEAD') == b and undo.redo_count(repo) == 1)

				-- Switching branches at the same commit must invalidate the redo preview.
				vim.ui.select = function(_, _, cb)
					git(dir, 'switch', '-qc', 'unrelated')
					cb 'Redo'
				end
				local redone, redo_err = pcall(undo.redo, repo)
				assert(not redone and tostring(redo_err):find('HEAD changed', 1, true), tostring(redo_err))
				assert(git(dir, 'branch', '--show-current') == 'unrelated')
				assert(git(dir, 'rev-parse', 'HEAD') == b and undo.redo_count(repo) == 0)

				-- Advancing HEAD on the same branch must also abort an undo.
				git(dir, 'reset', '--keep', c)
				local advanced
				vim.ui.select = function(_, _, cb)
					git(dir, 'commit', '--allow-empty', '-qm', 'D')
					advanced = git(dir, 'rev-parse', 'HEAD')
					cb 'Undo'
				end
				local undone, undo_err = pcall(undo.undo, repo)
				assert(not undone and tostring(undo_err):find('HEAD changed', 1, true), tostring(undo_err))
				assert(git(dir, 'rev-parse', 'HEAD') == advanced and undo.redo_count(repo) == 0)

				-- A moved checkout target must never turn a branch switch into a reset.
				git(dir, 'switch', '-q', 'main')
				vim.ui.select = function(_, _, cb)
					git(dir, 'branch', '-f', 'unrelated', c)
					cb 'Undo'
				end
				local switched, switch_err = pcall(undo.undo, repo)
				assert(not switched and tostring(switch_err):find('Target branch changed', 1, true), tostring(switch_err))
				assert(git(dir, 'branch', '--show-current') == 'main' and git(dir, 'rev-parse', 'HEAD') == b)
				assert(git(dir, 'rev-parse', 'unrelated') == c)
			end)
			done, failure = true, not ok and err
		end)
		wait(function()
			return done
		end, 'Undo preview test timed out')
		vim.ui.select = original_select
		assert(not failure, failure)
	end

	-- 2. Rewrite hardening (--autostash, rebase.updateRefs, rollback) & Log direct rewrite keys + Cherry-pick clipboard
	do
		local dir = root .. '/rewrite_repo'
		vim.fn.mkdir(dir, 'p')
		git(dir, 'init', '-q', '-b', 'main')
		git(dir, 'config', 'user.name', 'Lazy Tester')
		git(dir, 'config', 'user.email', 'lazy@example.test')
		git(dir, 'config', 'commit.gpgsign', 'false')
		git(dir, 'config', 'rebase.updateRefs', 'true')

		vim.fn.writefile({ 'alpha' }, dir .. '/a.txt')
		git(dir, 'add', 'a.txt')
		git(dir, 'commit', '-qm', 'c1')
		local c1 = git(dir, 'rev-parse', 'HEAD')

		vim.fn.writefile({ 'beta' }, dir .. '/b.txt')
		git(dir, 'add', 'b.txt')
		git(dir, 'commit', '-qm', 'c2')
		local c2 = git(dir, 'rev-parse', 'HEAD')
		git(dir, 'branch', 'stacked', c2)

		vim.fn.writefile({ 'gamma' }, dir .. '/c.txt')
		git(dir, 'add', 'c.txt')
		git(dir, 'commit', '-qm', 'c3')
		local c3 = git(dir, 'rev-parse', 'HEAD')

		vim.fn.writefile({ 'unstaged base' }, dir .. '/u.txt')
		git(dir, 'add', 'u.txt')
		git(dir, 'commit', '-qm', 'c4')

		-- Unstaged edit preserved via --autostash during instant fixup + stacked branch updated via rebase.updateRefs
		vim.fn.writefile({ 'unstaged preserved' }, dir .. '/u.txt')
		vim.fn.writefile({ 'beta updated' }, dir .. '/b.txt')
		git(dir, 'add', 'b.txt')

		local done, failure
		jobs.start(function()
			local ok, err = pcall(function()
				local repo = assert(status.discover(dir))
				vim.ui.select = function(items, _, cb)
					if vim.list_contains(items, 'Rewrite') then
						cb 'Rewrite'
					elseif vim.list_contains(items, 'Cherry-pick') then
						cb 'Cherry-pick'
					else
						cb(items[1])
					end
				end

				rewrite.run(repo, c2, 'fixup')
				assert(vim.fn.readfile(dir .. '/u.txt')[1] == 'unstaged preserved', '--autostash lost unstaged edit')
				local new_c2 = git(dir, 'rev-parse', 'HEAD~2')
				assert(git(dir, 'show', new_c2 .. ':b.txt') == 'beta updated')
				assert(git(dir, 'rev-parse', 'stacked') == new_c2, 'rebase.updateRefs did not update stacked branch')

				-- Rollback on conflicted instant fixup: temporary fixup! commit & rebase-merge must be cleaned up!
				git(dir, 'checkout', '--', 'u.txt')
				local orig_head = git(dir, 'rev-parse', 'HEAD')
				vim.fn.writefile({ 'conflicting alpha' }, dir .. '/a.txt')
				git(dir, 'add', 'a.txt')
				local old_msg = git(dir, 'log', '-1', '--format=%s', 'HEAD')
				-- Make c1->new_c2->c3 conflict by changing a.txt in c3 too first
				vim.fn.writefile({ 'alpha v2' }, dir .. '/a.txt')
				git(dir, 'add', 'a.txt')
				git(dir, 'commit', '-qm', 'c5 touch a')
				orig_head = git(dir, 'rev-parse', 'HEAD')
				vim.fn.writefile({ 'conflicting fixup' }, dir .. '/a.txt')
				git(dir, 'add', 'a.txt')
				local ok_rb, _ = pcall(rewrite.run, repo, c1, 'fixup')
				assert(not ok_rb, 'Expected conflicted instant fixup to fail')
				assert(git(dir, 'rev-parse', 'HEAD') == orig_head, 'Rollback did not restore HEAD after failed instant fixup')
				assert(
					vim.uv.fs_stat(repo.gitdir .. '/rebase-merge') == nil
						and vim.uv.fs_stat(repo.gitdir .. '/rebase-apply') == nil,
					'Rollback left rebase state behind'
				)
				assert(git(dir, 'diff', '--cached', '--name-only') == 'a.txt', 'Rollback lost staged changes')
				git(dir, 'reset', '--hard', 'HEAD')
				assert(old_msg ~= '' and c3 ~= '')

				-- Open Log view and exercise direct keys: <C-k>, <C-j>, s (squash_down), f (fixup_down), x (drop), r w (reword)
				local lv = inspect.log(repo, {})
				wait(function()
					return find_line('c5 touch a', lv.buf)
				end, 'Log did not load')

				-- Boundary checks on move
				local ok_up, err_up = pcall(rewrite.move, repo, git(dir, 'rev-parse', 'HEAD'), 'up')
				assert(not ok_up and tostring(err_up):find('Cannot move HEAD commit up', 1, true), tostring(err_up))
				local ok_dn, err_dn = pcall(rewrite.move, repo, c1, 'down')
				assert(not ok_dn and tostring(err_dn):find('Cannot move root commit down', 1, true), tostring(err_dn))

				-- <C-j> on c5 touch a (HEAD) moves it down below c4
				local r_c5 = assert(find_line('c5 touch a', lv.buf))
				api.nvim_win_set_cursor(0, { r_c5, 0 })
				keys '<C-j>'
				wait(function()
					return git(dir, 'log', '-1', '--format=%s', 'HEAD') == 'c4'
						and git(dir, 'log', '-1', '--format=%s', 'HEAD^') == 'c5 touch a'
						and find_line('c4', lv.buf) == 1
				end, '<C-j> move down + Log auto-refresh failed')

				-- <C-k> on c5 touch a (now HEAD^) moves it back up to HEAD
				local r_c5_new = assert(find_line('c5 touch a', lv.buf))
				api.nvim_win_set_cursor(0, { r_c5_new, 0 })
				keys '<C-k>'
				wait(function()
					return git(dir, 'log', '-1', '--format=%s', 'HEAD') == 'c5 touch a'
						and find_line('c5 touch a', lv.buf) == 1
				end, '<C-k> move up + Log auto-refresh failed')

				-- f (fixup_down) on c5 touch a folds into c4 keeping message 'c4'
				local r_top = assert(find_line('c5 touch a', lv.buf))
				api.nvim_win_set_cursor(0, { r_top, 0 })
				keys 'f'
				wait(function()
					return git(dir, 'log', '-1', '--format=%s', 'HEAD') == 'c4'
						and git(dir, 'show', 'HEAD:a.txt') == 'alpha v2'
						and find_line('c4', lv.buf) == 1
						and not find_line('c5 touch a', lv.buf)
				end, 'Log f fixup_down failed')

				-- Add two commits to test s (squash_down) and x (drop) and r w (reword)
				vim.fn.writefile({ 'sq1' }, dir .. '/sq1.txt')
				git(dir, 'add', 'sq1.txt')
				git(dir, 'commit', '-qm', 'sq_base')
				vim.fn.writefile({ 'sq2' }, dir .. '/sq2.txt')
				git(dir, 'add', 'sq2.txt')
				git(dir, 'commit', '-qm', 'sq_top')
				lv.log 'log-refresh'
				wait(function()
					return find_line('sq_top', lv.buf)
				end)

				local sq_row = assert(find_line('sq_top', lv.buf))
				api.nvim_win_set_cursor(0, { sq_row, 0 })
				local poll_msg = vim.uv.new_timer()
				poll_msg:start(
					20,
					20,
					vim.schedule_wrap(function()
						if vim.bo.filetype == 'gitcommit' then
							poll_msg:stop()
							poll_msg:close()
							api.nvim_buf_set_lines(0, 0, -1, false, { 'squashed_combo' })
							keys '<C-c><C-c>'
						end
					end)
				)
				keys 's'
				wait(function()
					return git(dir, 'log', '-1', '--format=%s', 'HEAD') == 'squashed_combo'
						and find_line('squashed_combo', lv.buf) == 1
				end, 'Log s squash_down failed')
				if not poll_msg:is_closing() then
					poll_msg:stop()
					poll_msg:close()
				end
				assert(git(dir, 'show', 'HEAD:sq1.txt') == 'sq1' and git(dir, 'show', 'HEAD:sq2.txt') == 'sq2')

				-- r w reword on HEAD in Log
				local reword_poll = vim.uv.new_timer()
				reword_poll:start(
					20,
					20,
					vim.schedule_wrap(function()
						if vim.bo.filetype == 'gitrebase' then
							keys '<C-c><C-c>'
						elseif vim.bo.filetype == 'gitcommit' then
							reword_poll:stop()
							reword_poll:close()
							api.nvim_buf_set_lines(0, 0, 1, false, { 'reworded_combo' })
							keys '<C-c><C-c>'
						end
					end)
				)
				api.nvim_win_set_cursor(0, { assert(find_line('squashed_combo', lv.buf)), 0 })
				keys 'rw'
				wait(function()
					return git(dir, 'log', '-1', '--format=%s', 'HEAD') == 'reworded_combo'
						and find_line('reworded_combo', lv.buf) == 1
				end, 'Log r w reword failed')
				if not reword_poll:is_closing() then
					reword_poll:stop()
					reword_poll:close()
				end

				-- x drop on HEAD in Log
				api.nvim_win_set_cursor(0, { assert(find_line('reworded_combo', lv.buf)), 0 })
				keys 'x'
				wait(function()
					return git(dir, 'log', '-1', '--format=%s', 'HEAD') == 'c4'
						and find_line('c4', lv.buf) == 1
						and not find_line('reworded_combo', lv.buf)
				end, 'Log x drop failed')

				-- Cherry-pick clipboard across Log & References (C Normal & Visual, [PICK] badge, oldest-first V, A x clear)
				git(dir, 'switch', '-qc', 'source_branch')
				-- Mark commits in REVERSE order (newest first) AND give newer commit an older timestamp to verify ancestry beats timestamps!
				local r1 = vim.system({
					'git',
					'-C',
					dir,
					'-c',
					'user.name=Lazy Tester',
					'-c',
					'user.email=lazy@example.test',
					'-c',
					'commit.gpgsign=false',
					'commit',
					'--allow-empty',
					'-qm',
					'pick_old',
				}, { env = { GIT_AUTHOR_DATE = '2026-02-01T00:00:00Z', GIT_COMMITTER_DATE = '2026-02-01T00:00:00Z' } }):wait()
				assert(r1.code == 0)
				vim.fn.writefile({ 'p1' }, dir .. '/pick_file.txt')
				git(dir, 'add', 'pick_file.txt')
				local r2 = vim.system({
					'git',
					'-C',
					dir,
					'-c',
					'user.name=Lazy Tester',
					'-c',
					'user.email=lazy@example.test',
					'-c',
					'commit.gpgsign=false',
					'commit',
					'-qm',
					'pick_mid',
				}, { env = { GIT_AUTHOR_DATE = '2026-02-02T00:00:00Z', GIT_COMMITTER_DATE = '2026-02-02T00:00:00Z' } }):wait()
				assert(r2.code == 0)
				vim.fn.writefile({ 'p1', 'p2' }, dir .. '/pick_file.txt')
				git(dir, 'add', 'pick_file.txt')
				local r3 = vim.system({
					'git',
					'-C',
					dir,
					'-c',
					'user.name=Lazy Tester',
					'-c',
					'user.email=lazy@example.test',
					'-c',
					'commit.gpgsign=false',
					'commit',
					'-qm',
					'pick_new_clockskew',
				}, { env = { GIT_AUTHOR_DATE = '2020-01-01T00:00:00Z', GIT_COMMITTER_DATE = '2020-01-01T00:00:00Z' } }):wait()
				assert(r3.code == 0)
				local p_new = git(dir, 'rev-parse', 'HEAD')
				local p_mid = git(dir, 'rev-parse', 'HEAD~1')

				git(dir, 'switch', '-q', 'main')
				lv.log 'log-refresh'
				-- Switch Log to --all so source_branch commits appear
				keys 'a'
				wait(function()
					return find_line('pick_new_clockskew', lv.buf) and find_line('pick_mid', lv.buf)
				end, 'Log --all did not show source_branch commits')

				-- Mark pick_new_clockskew FIRST, then pick_mid via Visual C (mark newest then older!)
				local r_pnew = assert(find_line('pick_new_clockskew', lv.buf))
				local r_pmid = assert(find_line('pick_mid', lv.buf))
				assert(r_pnew < r_pmid)
				api.nvim_win_set_cursor(0, { r_pnew, 0 })
				keys 'C'
				assert(has_virt(lv.buf, r_pnew - 1, '[PICK]'), 'Missing [PICK] badge after Normal C')
				api.nvim_win_set_cursor(0, { r_pmid, 0 })
				keys 'vC'
				assert(has_virt(lv.buf, r_pmid - 1, '[PICK]'), 'Missing [PICK] badge after Visual C')

				-- Open References view and verify [PICK] badge + toggle via C + paste via V + clear via A x
				local refv = refs_mod.open({ repo = repo })
				local src_ref_row = assert(find_line('refs/heads/source_branch', refv.buf))
				assert(has_virt(refv.buf, src_ref_row - 1, '[PICK]'), 'References missing [PICK] badge for source_branch')
				refv.back()

				-- Toggle off pick_new_clockskew via References then back on, and also test A x clear
				local rv_tmp = refs_mod.open({ repo = repo })
				api.nvim_win_set_cursor(0, { assert(find_line('refs/heads/source_branch', rv_tmp.buf)), 0 })
				keys 'C'
				wait(function()
					return not has_virt(
						rv_tmp.buf,
						assert(find_line('refs/heads/source_branch', rv_tmp.buf)) - 1,
						'[PICK]'
					)
				end, 'References C did not unmark')
				keys 'C'
				wait(function()
					return has_virt(
						rv_tmp.buf,
						assert(find_line('refs/heads/source_branch', rv_tmp.buf)) - 1,
						'[PICK]'
					)
				end, 'References C did not re-mark')
				-- Clear clipboard via A x
				keys 'Ax'
				wait(function()
					return not has_virt(
						rv_tmp.buf,
						assert(find_line('refs/heads/source_branch', rv_tmp.buf)) - 1,
						'[PICK]'
					)
				end, 'References A x did not clear')
				rv_tmp.back()

				-- Re-mark pick_new_clockskew then pick_mid (wrong order!) and paste with V on main
				api.nvim_win_set_cursor(0, { assert(find_line('pick_new_clockskew', lv.buf)), 0 })
				keys 'C'
				api.nvim_win_set_cursor(0, { assert(find_line('pick_mid', lv.buf)), 0 })
				keys 'C'
				assert(p_mid ~= p_new)
				keys 'V'
				wait(function()
					return git(dir, 'log', '-1', '--format=%s', 'HEAD') == 'pick_new_clockskew'
						and find_line('pick_new_clockskew', lv.buf) == 1
				end, 'V oldest-first cherry-pick did not finish')
				assert(git(dir, 'log', '-1', '--format=%s', 'HEAD^') == 'pick_mid', 'Wrong cherry-pick order')
				assert(git(dir, 'show', 'HEAD:pick_file.txt') == 'p1\np2')
				assert(not has_virt(lv.buf, assert(find_line('pick_mid', lv.buf)) - 1, '[PICK]'), 'Clipboard did not clear after V')

				lv.back()
			end)
			done, failure = true, not ok and err
		end)
		wait(function()
			return done
		end, 'Rewrite/Log/Cherry test timed out')
		assert(not failure, failure)
	end

	-- 3. Custom Patch Builder (<C-p> & m in Revision view)
	do
		local dir = root .. '/patch_builder_repo'
		vim.fn.mkdir(dir, 'p')
		git(dir, 'init', '-q', '-b', 'main')
		git(dir, 'config', 'user.name', 'Lazy Tester')
		git(dir, 'config', 'user.email', 'lazy@example.test')
		git(dir, 'config', 'commit.gpgsign', 'false')

		vim.fn.writefile({ 'line 1', 'ctx 1', 'ctx 2', 'ctx 3', 'ctx 4', 'line 3', 'line 4' }, dir .. '/alpha.txt')
		vim.fn.writefile({ 'beta 1' }, dir .. '/beta.txt')
		git(dir, 'add', '.')
		git(dir, 'commit', '-qm', 'base')
		local c_base = git(dir, 'rev-parse', 'HEAD')

		-- Target ancestor commit (will receive moved patch / also test source before dest)
		vim.fn.writefile({ 'dest 1' }, dir .. '/dest.txt')
		git(dir, 'add', 'dest.txt')
		git(dir, 'commit', '-qm', 'dest_commit')
		local c_dest = git(dir, 'rev-parse', 'HEAD')

		-- Source commit (author preserved as Custom Author)
		vim.fn.writefile(
			{ 'line 1', 'line 2 mod', 'ctx 1', 'ctx 2', 'ctx 3', 'ctx 4', 'line 3 mod', 'line 3 extra', 'line 4' },
			dir .. '/alpha.txt'
		)
		vim.fn.writefile({ 'beta 1', 'beta 2' }, dir .. '/beta.txt')
		git(dir, 'add', '.')
		local r_auth = vim.system({
			'git',
			'-C',
			dir,
			'-c',
			'user.name=Custom Author',
			'-c',
			'user.email=ca@example.test',
			'-c',
			'commit.gpgsign=false',
			'commit',
			'-qm',
			'source_commit',
		}):wait()
		assert(r_auth.code == 0, r_auth.stderr)
		local c_src = git(dir, 'rev-parse', 'HEAD')

		-- Descendant commit on top of source_commit
		vim.fn.writefile({ 'top 1' }, dir .. '/top.txt')
		git(dir, 'add', 'top.txt')
		git(dir, 'commit', '-qm', 'top_commit')

		local done, failure
		jobs.start(function()
			local ok, err = pcall(function()
				local repo = assert(status.discover(dir))
				local rv = revision.open(repo, c_src)
				wait(function()
					return find_line('alpha.txt', rv.buf) and find_line('beta.txt', rv.buf)
				end, 'Revision failed to open')

				-- Expand all hunks with '4'
				keys '4'
				wait(function()
					return find_line('+line 2 mod', rv.buf) and find_line('+beta 2', rv.buf)
				end, 'Level 4 did not expand hunks')

				-- Visual mark ONLY '+line 3 mod' inside multi-line hunk of alpha.txt
				local l3_row = assert(find_line('+line 3 mod', rv.buf))
				api.nvim_win_set_cursor(0, { l3_row, 0 })
				keys 'Vm'
				assert(has_virt(rv.buf, l3_row - 1, '[PATCH]'), 'Missing [PATCH] badge on visual-marked line')
				local alpha_row = assert(find_line('alpha.txt', rv.buf))
				assert(has_virt(rv.buf, alpha_row - 1, '[PATCH]'), 'Missing [PATCH] badge on parent file')

				-- Normal mark whole hunk/file beta.txt, then unmark it, then mark '+line 3 mod' too
				local beta_row = assert(find_line('beta.txt', rv.buf))
				api.nvim_win_set_cursor(0, { beta_row, 0 })
				keys 'm'
				assert(has_virt(rv.buf, beta_row - 1, '[PATCH]'))
				keys 'm'
				assert(not has_virt(rv.buf, beta_row - 1, '[PATCH]'))

				-- Test prompt when marking from a different commit (c_base) -> Cancel preserves old patch
				local rv_other = revision.open(repo, c_base)
				keys '4'
				wait(function()
					return find_line('+line 1', rv_other.buf)
				end)
				local replace_prompted = false
				vim.ui.select = function(items, opts, cb)
					assert(opts.prompt:find('Replace existing custom patch', 1, true))
					assert(vim.list_contains(items, 'Cancel'))
					replace_prompted = true
					cb 'Cancel'
				end
				api.nvim_win_set_cursor(0, { assert(find_line('alpha.txt', rv_other.buf)), 0 })
				keys 'm'
				wait(function()
					return replace_prompted
				end, 'Replace custom patch prompt did not appear')
				assert(patch_builder.has_file(repo, c_src, 'alpha.txt'))
				rv_other.back()

				-- 1. Inspect patch
				vim.ui.select = function(items, _, cb)
					if vim.list_contains(items, 'Inspect patch') then
						cb 'Inspect patch'
					else
						cb(items[1])
					end
				end
				keys '<C-p>'
				wait(function()
					local cur = views.buffers[api.nvim_get_current_buf()]
					return cur and cur.title == 'Custom patch'
				end, 'Inspect patch did not open')
				local pv = views.buffers[api.nvim_get_current_buf()]
				assert(
					pv.title == 'Custom patch'
						and find_line('+line 3 mod', pv.buf)
						and not find_line('+line 3 extra', pv.buf)
						and not find_line('+line 2 mod', pv.buf)
				)
				pv.back()

				-- Mark beta.txt file (whole hunk) for Apply / Reverse-apply test after Reset
				patch_builder.clear(repo)
				api.nvim_win_set_cursor(0, { assert(find_line('beta.txt', rv.buf)), 0 })
				keys 'm'
				-- Reverse-apply to worktree (removes beta 2 from worktree), then Apply to worktree (restores beta 2)
				vim.ui.select = function(items, _, cb)
					if vim.list_contains(items, 'Reverse-apply to worktree') then
						cb 'Reverse-apply to worktree'
					elseif vim.list_contains(items, 'Reverse') then
						cb 'Reverse'
					end
				end
				keys '<C-p>'
				wait(function()
					return not jobs.is_locked(repo)
						and table.concat(vim.fn.readfile(dir .. '/beta.txt'), '\n') == 'beta 1'
				end, 'Reverse-apply to worktree failed')

				vim.ui.select = function(items, _, cb)
					if vim.list_contains(items, 'Apply to worktree') then
						cb 'Apply to worktree'
					elseif vim.list_contains(items, 'Apply') then
						cb 'Apply'
					end
				end
				keys '<C-p>'
				wait(function()
					return not jobs.is_locked(repo)
						and table.concat(vim.fn.readfile(dir .. '/beta.txt'), '\n') == 'beta 1\nbeta 2'
				end, 'Apply to worktree failed')

				-- 8. Reset patch
				vim.ui.select = function(items, _, cb)
					cb 'Reset patch'
				end
				keys '<C-p>'
				wait(function()
					return not patch_builder.has_patch(repo)
				end, 'Reset patch failed')

				-- 5. Move to worktree (on ancestor c_src! drops beta.txt from c_src while leaving beta 2 unstaged in worktree!)
				api.nvim_win_set_cursor(0, { assert(find_line('beta.txt', rv.buf)), 0 })
				keys 'm'
				wait(function()
					return patch_builder.has_patch(repo)
				end, 'Move to worktree mark failed')
				vim.ui.select = function(items, _, cb)
					if vim.list_contains(items, 'Move to worktree') then
						cb 'Move to worktree'
					elseif vim.list_contains(items, 'Move') then
						cb 'Move'
					end
				end
				keys '<C-p>'
				wait(function()
					return not jobs.is_locked(repo)
						and not patch_builder.has_patch(repo)
						and git(dir, 'show', 'HEAD~:beta.txt') == 'beta 1'
						and not find_line('beta.txt', rv.buf)
						and find_line('alpha.txt', rv.buf) ~= nil
				end, 'Move to worktree failed')
				assert(git(dir, 'show', 'HEAD~:beta.txt') == 'beta 1', 'Move to worktree did not drop change from ancestor commit')
				assert(table.concat(vim.fn.readfile(dir .. '/beta.txt'), '\n') == 'beta 1\nbeta 2', 'Worktree did not retain moved diff')
				assert(git(dir, 'diff', '--name-only') == 'beta.txt')
				git(dir, 'checkout', '--', 'beta.txt')

				-- 6. Split into new commit (split +line 2 mod out of source_commit into split commit)
				-- First expand alpha.txt in updated rv
				keys '4'
				wait(function()
					return find_line('+line 2 mod', rv.buf)
				end)
				api.nvim_win_set_cursor(0, { assert(find_line('+line 2 mod', rv.buf)), 0 })
				keys 'Vm'
				vim.ui.select = function(items, _, cb)
					cb 'Split into new commit'
				end
				vim.ui.input = function(_, cb)
					cb 'split line 2 only'
				end
				local count_before = tonumber(git(dir, 'rev-list', '--count', 'HEAD'))
				keys '<C-p>'
				wait(function()
					return not jobs.is_locked(repo)
						and tonumber(git(dir, 'rev-list', '--count', 'HEAD')) == count_before + 1
						and not patch_builder.has_patch(repo)
				end, 'Split did not create new commit')
				-- HEAD is top_commit, HEAD~1 is split commit, HEAD~2 is remainder of source_commit!
				assert(git(dir, 'log', '-1', '--format=%s', 'HEAD~1') == 'split line 2 only')
				assert(git(dir, 'log', '-1', '--format=%an', 'HEAD~1') == 'Custom Author')
				assert(
					git(dir, 'show', 'HEAD~2:alpha.txt')
						== 'line 1\nctx 1\nctx 2\nctx 3\nctx 4\nline 3 mod\nline 3 extra\nline 4'
				)
				assert(
					git(dir, 'show', 'HEAD~1:alpha.txt')
						== 'line 1\nline 2 mod\nctx 1\nctx 2\nctx 3\nctx 4\nline 3 mod\nline 3 extra\nline 4'
				)

				-- 7a. Move to another commit (ancestor-before-source: move 'split line 2 only' from HEAD~1 back into dest_commit!)
				local split_oid = git(dir, 'rev-parse', 'HEAD~1')
				rv.back()
				local rv_split = revision.open(repo, split_oid)
				keys '4'
				wait(function()
					return find_line('+line 2 mod', rv_split.buf)
				end, 'rv_split level 4 did not expand')
				api.nvim_win_set_cursor(0, { assert(find_line('alpha.txt', rv_split.buf)), 0 })
				keys 'm'
				wait(function()
					return patch_builder.has_file(repo, split_oid, 'alpha.txt')
				end, 'rv_split m mark failed')
				vim.ui.select = function(items, opts, cb)
					if vim.list_contains(items, 'Move to another commit') then
						cb 'Move to another commit'
					elseif opts.prompt:find('Move patch to commit', 1, true) then
						local picked
						for _, item in ipairs(items) do
							if opts.format_item(item):find('dest_commit', 1, true) then
								picked = item
								break
							end
						end
						assert(picked, 'dest_commit missing from picker')
						cb(picked)
					elseif vim.list_contains(items, 'Move') then
						cb 'Move'
					end
				end
				keys '<C-p>'
				wait(function()
					return not jobs.is_locked(repo)
						and not patch_builder.has_patch(repo)
						and git(dir, 'show', 'HEAD~3:alpha.txt')
							== 'line 1\nline 2 mod\nctx 1\nctx 2\nctx 3\nctx 4\nline 3\nline 4'
				end, 'dest_commit did not receive moved patch')
				rv_split.back()

				-- 7b. Move to another commit (descendant-after-source: move dest.txt from dest_commit forward to top_commit HEAD!)
				local new_dest = git(dir, 'rev-parse', 'HEAD~3')
				local rv_dest = revision.open(repo, new_dest)
				keys '4'
				wait(function()
					return find_line('+dest 1', rv_dest.buf)
				end, 'rv_dest level 4 did not expand')
				api.nvim_win_set_cursor(0, { assert(find_line('dest.txt', rv_dest.buf)), 0 })
				keys 'm'
				wait(function()
					return patch_builder.has_file(repo, new_dest, 'dest.txt')
				end, 'rv_dest m mark failed')
				vim.ui.select = function(items, opts, cb)
					if vim.list_contains(items, 'Move to another commit') then
						cb 'Move to another commit'
					elseif opts.prompt:find('Move patch to commit', 1, true) then
						local picked
						for _, item in ipairs(items) do
							if opts.format_item(item):find('top_commit', 1, true) then
								picked = item
								break
							end
						end
						assert(picked)
						cb(picked)
					elseif vim.list_contains(items, 'Move') then
						cb 'Move'
					end
				end
				keys '<C-p>'
				wait(function()
					return not jobs.is_locked(repo)
						and not patch_builder.has_patch(repo)
						and pcall(git, dir, 'show', 'HEAD:dest.txt')
				end, 'Move to another commit (forward) failed')
				assert(git(dir, 'show', 'HEAD:dest.txt') == 'dest 1')
				assert(not pcall(git, dir, 'show', 'HEAD~3:dest.txt'), 'dest_commit still has dest.txt')

				-- 4. Drop from source commit (drop dest.txt from HEAD)
				rv_dest.back()
				local cur_head = git(dir, 'rev-parse', 'HEAD')
				local rv_head = revision.open(repo, cur_head)
				keys '4'
				wait(function()
					return find_line('+dest 1', rv_head.buf)
				end, 'rv_head level 4 did not expand')
				api.nvim_win_set_cursor(0, { assert(find_line('dest.txt', rv_head.buf)), 0 })
				keys 'm'
				wait(function()
					return patch_builder.has_file(repo, cur_head, 'dest.txt')
				end, 'rv_head m mark failed')
				vim.ui.select = function(items, _, cb)
					if vim.list_contains(items, 'Drop from source commit') then
						cb 'Drop from source commit'
					elseif vim.list_contains(items, 'Drop') then
						cb 'Drop'
					end
				end
				keys '<C-p>'
				wait(function()
					return not jobs.is_locked(repo)
						and not patch_builder.has_patch(repo)
						and not pcall(git, dir, 'show', 'HEAD:dest.txt')
				end, 'Drop from source commit did not remove dest.txt')
				rv_head.back()
				assert(c_dest ~= '')
			end)
			done, failure = true, not ok and err
		end)
		wait(function()
			return done
		end, 'Patch builder test timed out')
		assert(not failure, failure)
	end

	-- 4. Status g/ filter & ` directory tree + Log F live filter & |/a/P toggles
	do
		local dir = root .. '/filter_tree_repo'
		vim.fn.mkdir(dir .. '/src/nested', 'p')
		vim.fn.mkdir(dir .. '/docs', 'p')
		git(dir, 'init', '-q', '-b', 'main')
		git(dir, 'config', 'user.name', 'Lazy Tester')
		git(dir, 'config', 'user.email', 'lazy@example.test')
		git(dir, 'config', 'commit.gpgsign', 'false')

		vim.fn.writefile({ 'init' }, dir .. '/src/a.lua')
		vim.fn.writefile({ 'init' }, dir .. '/src/nested/b.lua')
		vim.fn.writefile({ 'doc' }, dir .. '/docs/guide.md')
		git(dir, 'add', '.')
		git(dir, 'commit', '-qm', 'initial alpha')

		git(dir, 'switch', '-qc', 'side')
		git(dir, 'commit', '--allow-empty', '-qm', 'side only commit')
		git(dir, 'switch', '-q', 'main')

		local res_alice = vim.system({
			'git',
			'-C',
			dir,
			'-c',
			'user.name=Alice Dev',
			'-c',
			'user.email=alice@example.test',
			'-c',
			'commit.gpgsign=false',
			'commit',
			'--allow-empty',
			'-qm',
			'feature: search target',
		}):wait()
		assert(res_alice.code == 0)
		vim.fn.writefile({ 'init', 'unique_pickaxe_token' }, dir .. '/src/a.lua')
		git(dir, 'add', 'src/a.lua')
		git(dir, 'commit', '-qm', 'modify a.lua')

		-- Worktree dirty files for Status tree & filter
		vim.fn.writefile({ 'modified a' }, dir .. '/src/a.lua')
		vim.fn.writefile({ 'modified b' }, dir .. '/src/nested/b.lua')
		vim.fn.writefile({ 'modified doc' }, dir .. '/docs/guide.md')

		local done, failure
		jobs.start(function()
			local ok, err = pcall(function()
				local repo = assert(status.discover(dir))
				local sv = status.open(repo)
				wait(function()
					return find_line('Unstaged (3)', sv.buf)
				end, 'Status did not show Unstaged (3)')

				-- Status F opens the Pull family menu
				keys 'F'
				wait(function()
					local cur = api.nvim_get_current_buf()
					return cur ~= sv.buf and find_line('Pull', cur) ~= nil
				end, 'Status F did not open Pull menu')
				local pull_buf = api.nvim_get_current_buf()
				assert(find_line('pull-from-upstream', pull_buf), 'Pull menu missing pull-from-upstream')
				keys 'q'
				wait(function()
					return api.nvim_get_current_buf() == sv.buf
				end, 'Closing Pull menu did not return to Status')

				-- Status g/ live substring filter
				vim.ui.input = function(_, cb)
					cb 'nested/'
				end
				keys 'g/'
				wait(function()
					return find_line('Filter     nested/', sv.buf) ~= nil
				end, 'Status g/ filter did not apply')
				assert(find_line('Unstaged (1/3)', sv.buf))
				assert(find_line('src/nested/b.lua', sv.buf) and not find_line('docs/guide.md', sv.buf))

				-- Clear filter
				vim.ui.input = function(_, cb)
					cb ''
				end
				keys 'g/'
				wait(function()
					return find_line('Unstaged (3)', sv.buf) ~= nil and not find_line('Filter     ', sv.buf)
				end, 'Status g/ filter did not clear')

				-- Status ` directory tree mode
				keys '`'
				assert(find_line('  v docs/', sv.buf) and find_line('  v src/', sv.buf) and find_line('    v nested/', sv.buf))
				-- Fold src/ with <Tab>
				local src_row = assert(find_line('  v src/', sv.buf))
				api.nvim_win_set_cursor(0, { src_row, 0 })
				keys '<Tab>'
				assert(find_line('  > src/', sv.buf) and not find_line('b.lua', sv.buf))
				-- Unfold with <CR>
				keys '<CR>'
				assert(find_line('  v src/', sv.buf) and find_line('b.lua', sv.buf))
				-- Stage entire src/ directory row (stages both src/a.lua and src/nested/b.lua!)
				api.nvim_win_set_cursor(0, { assert(find_line('  v src/', sv.buf)), 0 })
				keys 's'
				wait(function()
					return find_line('Staged (2)', sv.buf) and find_line('Unstaged (1)', sv.buf)
				end, 'Staging directory row failed')
				-- Toggle back to flat mode
				keys '`'
				assert(find_line('M  src/a.lua', sv.buf) and find_line('M  src/nested/b.lua', sv.buf))
				sv.back()

				-- Log F live filter menu & quick toggles | / a / P
				local lv = inspect.log(repo, {})
				wait(function()
					return find_line('modify a.lua', lv.buf)
				end)
				assert(not find_line('side only commit', lv.buf))

				-- Quick toggle 'a' (--all)
				keys 'a'
				wait(function()
					return find_line('side only commit', lv.buf)
				end, 'Log a toggle did not enable --all')
				assert(lv.filter_summary and lv.filter_summary:find('--all', 1, true))
				-- Quick toggle '|' (--graph)
				keys '|'
				wait(function()
					return lv.rows[1].text:match '^%*' ~= nil
				end, 'Log | toggle did not enable --graph')
				-- Quick toggle 'P' (--first-parent)
				keys 'P'
				wait(function()
					return lv.filter_summary and lv.filter_summary:find('--first-parent', 1, true) ~= nil
				end, 'Log P toggle did not enable --first-parent')
				keys 'P|a'
				wait(function()
					return not find_line('side only commit', lv.buf) and lv.filter_summary == nil
				end, 'Log quick toggles did not turn off')

				-- Verify native gg jumps to line 1 without enabling --graph
				assert(#lv.rows >= 2)
				api.nvim_win_set_cursor(0, { #lv.rows, 0 })
				keys 'gg'
				assert(api.nvim_win_get_cursor(0)[1] == 1, 'Log gg did not jump to line 1')
				assert(lv.filter_summary == nil, 'Log gg unexpectedly toggled a filter flag')

				-- F filter menu: --grep, --author, -S, --paths, Clear all filters
				vim.ui.select = function(_, _, cb)
					cb 'Grep message (--grep)'
				end
				vim.ui.input = function(_, cb)
					cb 'search target'
				end
				keys 'F'
				wait(function()
					return find_line('feature: search target', lv.buf) and not find_line('modify a.lua', lv.buf)
				end, 'Log F --grep failed')

				vim.ui.select = function(_, _, cb)
					cb 'Clear all filters'
				end
				keys 'F'
				wait(function()
					return find_line('modify a.lua', lv.buf)
				end, 'Log F Clear all filters failed')

				vim.ui.select = function(_, _, cb)
					cb 'Filter author (--author)'
				end
				vim.ui.input = function(_, cb)
					cb 'Alice Dev'
				end
				keys 'F'
				wait(function()
					return #lv.rows == 1 and find_line('feature: search target', lv.buf)
				end, 'Log F --author failed')

				vim.ui.select = function(_, _, cb)
					cb 'Clear all filters'
				end
				keys 'F'
				wait(function()
					return lv.filter_summary == nil and #lv.rows >= 3
				end, 'Log F Clear all filters before -S failed')
				vim.ui.select = function(_, _, cb)
					cb 'Pickaxe string (-S)'
				end
				vim.ui.input = function(_, cb)
					cb 'unique_pickaxe_token'
				end
				keys 'F'
				wait(function()
					return #lv.rows == 1 and find_line('modify a.lua', lv.buf)
				end, 'Log F -S failed')

				vim.ui.select = function(_, _, cb)
					cb 'Clear all filters'
				end
				keys 'F'
				wait(function()
					return lv.filter_summary == nil and #lv.rows >= 3
				end, 'Log F Clear all filters before -- failed')
				vim.ui.select = function(_, _, cb)
					cb 'Filter paths (--)'
				end
				vim.ui.input = function(_, cb)
					cb 'docs/guide.md'
				end
				keys 'F'
				wait(function()
					return #lv.rows == 1 and find_line('initial alpha', lv.buf)
				end, 'Log F --paths failed')

				lv.back()
			end)
			done, failure = true, not ok and err
		end)
		wait(function()
			return done
		end, 'Status/Log filter & tree test timed out')
		assert(not failure, failure)
	end

	-- 5. Declarative custom_commands (safe argv expansion, prompts, confirm, view key, :BetterGit do)
	do
		local dir = root .. '/custom_repo'
		vim.fn.mkdir(dir, 'p')
		git(dir, 'init', '-q', '-b', 'main')
		git(dir, 'config', 'user.name', 'Lazy Tester')
		git(dir, 'config', 'user.email', 'lazy@example.test')
		git(dir, 'config', 'commit.gpgsign', 'false')

		local odd_file = 'odd name; $(id) %s.txt'
		vim.fn.writefile({ 'initial' }, dir .. '/' .. odd_file)
		git(dir, 'add', odd_file)
		git(dir, 'commit', '-qm', 'odd commit')

		local pwn_marker = dir .. '/PWNED'
		config.configure {
			custom_commands = {
				{
					name = 'custom-inspect-safe',
					command = 'git show --stat --end-of-options {{rev}} --',
					key = 'K',
					context = 'log',
					kind = 'read',
				},
				{
					name = 'custom-safe-write',
					command = { 'git', 'commit', '--allow-empty', '-m', '{{Prompt.tag}}: {{Prompt.msg}} {{path}}' },
					key = 'K',
					context = 'status',
					kind = 'write',
					confirm = 'Confirm custom write {{Prompt.tag}}?',
					prompts = {
						{
							type = 'menu',
							key = 'tag',
							title = 'Tag prefix',
							options = { { name = 'Fix', value = 'fix' }, { name = 'Feat', value = 'feat' } },
						},
						{
							type = 'input',
							key = 'msg',
							title = 'Detail: ',
						},
					},
				},
			},
		}
		assert(vim.list_contains(commands.names(), 'custom-inspect-safe'))
		assert(vim.list_contains(commands.names(), 'custom-safe-write'))

		local done, failure
		jobs.start(function()
			local ok, err = pcall(function()
				local repo = assert(status.discover(dir))

				-- Verify Log bound key 'K' opens read view
				local lv = inspect.log(repo, {})
				wait(function()
					return find_line('odd commit', lv.buf)
				end)
				keys 'K'
				wait(function()
					local cur = views.buffers[api.nvim_get_current_buf()]
					return cur and cur.title == 'custom-inspect-safe'
				end, 'Custom command K in Log failed')
				local out_v = views.buffers[api.nvim_get_current_buf()]
				assert(find_line('odd commit', out_v.buf))
				out_v.back()
				lv.back()

				-- Verify Status bound key 'K' + :BetterGit do custom-safe-write with injection payload
				vim.fn.writefile({ 'changed' }, dir .. '/' .. odd_file)
				repo = assert(status.discover(dir))
				local sv = status.open(repo)
				wait(function()
					return find_line('Unstaged (1)', sv.buf)
				end)
				api.nvim_win_set_cursor(0, { assert(find_line(odd_file, sv.buf)), 0 })
				local payload = 'evil; touch ' .. pwn_marker .. ' && $(id) %1%s'
				vim.ui.select = function(items, opts, cb)
					if opts.prompt:find('Tag prefix', 1, true) then
						cb(items[2])
					elseif opts.prompt:find('Confirm custom write feat?', 1, true) then
						cb 'Run'
					end
				end
				vim.ui.input = function(_, cb)
					cb(payload)
				end
				keys 'K'
				wait(function()
					return not jobs.is_locked(repo)
						and git(dir, 'log', '-1', '--format=%s') == ('feat: ' .. payload .. ' ' .. odd_file)
				end, 'Custom write command via K failed')
				assert(vim.uv.fs_stat(pwn_marker) == nil, 'Shell injection executed!')
				assert(jobs.history(repo)[1].state == 'finished', 'Custom write missing from process history')

				-- Also verify :BetterGit do custom-safe-write from Status
				vim.ui.select = function(items, opts, cb)
					if opts.prompt:find('Tag prefix', 1, true) then
						cb(items[1])
					else
						cb 'Run'
					end
				end
				vim.ui.input = function(_, cb)
					cb 'via do'
				end
				vim.cmd 'BetterGit do custom-safe-write'
				wait(function()
					return not jobs.is_locked(repo)
						and vim.startswith(git(dir, 'log', '-1', '--format=%s'), 'fix: via do')
				end, ':BetterGit do custom-safe-write failed')

				sv.back()
			end)
			done, failure = true, not ok and err
		end)
		wait(function()
			return done
		end, 'Custom commands test timed out')
		assert(not failure, failure)
		config.configure { custom_commands = {} }
	end

	vim.fn.delete(root, 'rf')
	vim.fn.delete(state_home, 'rf')
end

local ok, err = xpcall(run_tests, debug.traceback)
if not ok then
	io.stderr:write(tostring(err) .. '\n')
	vim.cmd 'cquit 1'
end
print 'Better Git Lazygit power workflows passed'
