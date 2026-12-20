vim.opt.rtp:prepend(vim.fn.getcwd())
local api = vim.api

local function run_tests()
	local highlights = require 'better_git.highlights'
	local view = require 'better_git.view'
	local word_diff = require 'better_git.word_diff'
	local jobs = require 'better_git.jobs'
	local status = require 'better_git.status'
	local inspect = require 'better_git.inspect'
	local revision = require 'better_git.revision'
	local diff_mod = require 'better_git.diff'
	local refs_mod = require 'better_git.refs'

	local function wait(fn, msg)
		assert(vim.wait(6000, fn), msg or 'Timed out')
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

	local function get_extmarks(buf)
		return api.nvim_buf_get_extmarks(buf, view.ns, 0, -1, { details = true })
	end

	local function has_hl(marks, row0, group)
		for _, m in ipairs(marks) do
			if m[2] == row0 then
				local d = m[4]
				if d.hl_group == group or d.line_hl_group == group then
					return true
				end
				if d.virt_text then
					for _, chunk in ipairs(d.virt_text) do
						if chunk[2] == group then
							return true
						end
					end
				end
			end
		end
		return false
	end

	local function span_text(buf, marks, row0, group)
		local line = api.nvim_buf_get_lines(buf, row0, row0 + 1, false)[1]
		local out = {}
		for _, m in ipairs(marks) do
			if m[2] == row0 and m[4].hl_group == group and m[4].end_col then
				table.insert(out, line:sub(m[3] + 1, m[4].end_col))
			end
		end
		return out
	end

	-- 1. Highlights setup & ColorScheme re-application
	highlights.setup()
	local expected_groups = {
		'BetterGitHeaderKey',
		'BetterGitBranch',
		'BetterGitRemote',
		'BetterGitTag',
		'BetterGitHash',
		'BetterGitAhead',
		'BetterGitBehind',
		'BetterGitSectionHeading',
		'BetterGitFileModified',
		'BetterGitFileAdded',
		'BetterGitFileDeleted',
		'BetterGitFileRenamed',
		'BetterGitFileUntracked',
		'BetterGitFileConflict',
		'BetterGitHunkHeader',
		'BetterGitDiffAdd',
		'BetterGitDiffDelete',
		'BetterGitDiffAddHighlight',
		'BetterGitDiffDeleteHighlight',
		'BetterGitDiffContext',
		'BetterGitGraph1',
		'BetterGitGraph2',
		'BetterGitGraph3',
		'BetterGitGraph4',
		'BetterGitGraph5',
		'BetterGitGraph6',
		'BetterGitAuthor',
		'BetterGitDate',
		'BetterGitStash',
		'BetterGitProcessRunning',
		'BetterGitProcessDone',
		'BetterGitProcessFailed',
		'BetterGitBlameAge1',
		'BetterGitBlameAge2',
		'BetterGitBlameAge3',
		'BetterGitBlameAge4',
		'BetterGitBlameUncommitted',
		'BetterGitBlameHeading',
	}
	for _, g in ipairs(expected_groups) do
		assert(next(api.nvim_get_hl(0, { name = g, link = true })) ~= nil, 'Missing highlight group: ' .. g)
	end
	api.nvim_set_hl(0, 'BetterGitBranch', {})
	assert(next(api.nvim_get_hl(0, { name = 'BetterGitBranch', link = true })) == nil)
	vim.cmd 'colorscheme habamax'
	for _, g in ipairs(expected_groups) do
		assert(
			next(api.nvim_get_hl(0, { name = g, link = true })) ~= nil,
			'ColorScheme did not re-establish group: ' .. g
		)
	end
	api.nvim_set_hl(0, 'BetterGitBranch', { fg = 0xff0000 })
	api.nvim_exec_autocmds('ColorScheme', { pattern = 'habamax' })
	assert(api.nvim_get_hl(0, { name = 'BetterGitBranch', link = true }).fg == 0xff0000)
	api.nvim_set_hl(0, 'BetterGitBranch', {})
	highlights.setup()

	-- 2. view.render() spans (clamping, invalid skip) & virt_text
	local test_repo = { root = vim.fn.getcwd(), common = vim.fn.getcwd() }
	local tv = view.open(test_repo, 'RenderTest')
	view.render(tv, {
		{
			text = 'hello world',
			hl = 'BetterGitDiffContext',
			spans = {
				{ -5, 5, 'BetterGitBranch' },
				{ 6, 999, 'BetterGitHash' },
				{ 8, 8, 'BetterGitTag' },
				{ 9, 4, 'BetterGitTag' },
			},
			virt_text = { { 'right', 'BetterGitDate' } },
			virt_text_pos = 'right_align',
		},
		{
			text = 'second',
			virt_text = { { 'eol-note', 'Comment' } },
		},
	})
	local marks = get_extmarks(tv.buf)
	assert(vim.deep_equal(span_text(tv.buf, marks, 0, 'BetterGitBranch'), { 'hello' }))
	assert(vim.deep_equal(span_text(tv.buf, marks, 0, 'BetterGitHash'), { 'world' }))
	assert(#span_text(tv.buf, marks, 0, 'BetterGitTag') == 0)
	local virt_found = {}
	for _, m in ipairs(marks) do
		if m[4].virt_text then
			virt_found[m[2]] = { text = m[4].virt_text[1][1], pos = m[4].virt_text_pos }
		end
	end
	assert(virt_found[0].text == 'right' and virt_found[0].pos == 'right_align')
	assert(virt_found[1].text == 'eol-note' and virt_found[1].pos == 'eol')
	tv.back()

	-- 3. word_diff tests
	local old_r, new_r = word_diff.pair_spans('local x = foo(a)', 'local y = foo(a, b)')
	assert(#old_r == 1 and ('local x = foo(a)'):sub(old_r[1][1] + 1, old_r[1][2]) == 'x')
	assert(#new_r == 2 and ('local y = foo(a, b)'):sub(new_r[1][1] + 1, new_r[1][2]) == 'y')
	assert(('local y = foo(a, b)'):sub(new_r[2][1] + 1, new_r[2][2]) == ', b')

	local hunk_spans = word_diff.refine_hunk({
		' context',
		'-local alpha = 1',
		'+local beta = 1',
		'-removed only',
		'+added a',
		'+added b',
	}, 6, true)
	assert(hunk_spans[2] and hunk_spans[2][1][1] == 13 and hunk_spans[2][1][2] == 18)
	assert(hunk_spans[2][1][3] == 'BetterGitDiffDeleteHighlight')
	assert(hunk_spans[3] and hunk_spans[3][1][1] == 13 and hunk_spans[3][1][2] == 17)
	assert(hunk_spans[3][1][3] == 'BetterGitDiffAddHighlight')
	assert(hunk_spans[4] == nil and hunk_spans[5] == nil and hunk_spans[6] == nil)

	assert(next(word_diff.refine_hunk({ '-local alpha = 1', '+local beta = 1' }, 6, false)) == nil)

	local long_a = '-' .. ('a'):rep(513)
	local long_b = '+' .. ('b'):rep(513)
	assert(next(word_diff.refine_hunk({ long_a, long_b }, 0, true)) == nil, 'Long lines must skip refinement')

	local big_block = {}
	for i = 1, 21 do
		big_block[i] = '-old ' .. i
		big_block[21 + i] = '+new ' .. i
	end
	assert(next(word_diff.refine_hunk(big_block, 0, true)) == nil, 'Oversized block must skip refinement')

	local wd_line = 'prefix [-old word-]{+new word+} suffix'
	local wd_spans = word_diff.parse_word_diff_line(wd_line)
	assert(#wd_spans == 2)
	assert(wd_line:sub(wd_spans[1][1] + 1, wd_spans[1][2]) == '[-old word-]')
	assert(wd_spans[1][3] == 'BetterGitDiffDelete')
	assert(wd_line:sub(wd_spans[2][1] + 1, wd_spans[2][2]) == '{+new word+}')
	assert(wd_spans[2][3] == 'BetterGitDiffAdd')

	-- 4. view.source filetype detection preserving view.buffers and keymaps
	local bv = view.source(test_repo, 'Blob', 'local x = 1\nreturn x\n', nil, { path = 'foo.lua' })
	assert(vim.bo[bv.buf].filetype == 'lua', 'Expected lua filetype, got ' .. vim.bo[bv.buf].filetype)
	assert(view.buffers[bv.buf] == bv, 'view.buffers lost entry after filetype detection')
	assert(vim.bo[bv.buf].readonly == true)
	assert(next(vim.fn.maparg('q', 'n', false, true)) ~= nil, 'q keymap lost after filetype detection')
	bv.back()
	local binv = view.source(test_repo, 'Blob', '\0\1\2', nil, { path = 'foo.lua' })
	assert(vim.bo[binv.buf].filetype == 'bettergit', 'Binary blob should not set lua filetype')
	binv.back()

	-- Build rich temporary git repos for Status, Diff, Log, Refs, Revision, Process
	local root = vim.fn.tempname()
	vim.fn.mkdir(root, 'p')
	local function git(cwd, ...)
		local argv = {
			'git',
			'-C',
			cwd,
			'-c',
			'user.name=Visual Tester',
			'-c',
			'user.email=vt@example.test',
			'-c',
			'commit.gpgsign=false',
		}
		vim.list_extend(argv, { ... })
		local res = vim.system(argv):wait()
		assert(res.code == 0, res.stderr)
		return vim.trim(res.stdout)
	end

	git(root, 'init', '--bare', '-b', 'main', 'upstream.git')
	git(root, 'init', '--bare', '-b', 'main', 'pushremote.git')
	git(root, 'clone', '-q', 'upstream.git', 'work')
	local work = root .. '/work'
	git(work, 'remote', 'add', 'fork', root .. '/pushremote.git')
	git(work, 'config', 'remote.pushDefault', 'fork')

	vim.fn.writefile({ 'local value = 1', 'local keep = true', 'return value' }, work .. '/app.lua')
	vim.fn.writefile({ 'remove me' }, work .. '/gone.txt')
	vim.fn.writefile({ 'rename me' }, work .. '/oldname.txt')
	git(work, 'add', '.')
	git(work, 'commit', '-qm', 'initial commit')
	git(work, 'push', '-qu', 'origin', 'main')
	git(work, 'push', '-q', 'fork', 'main')

	-- Advance pushremote.git ahead of HEAD (Unpulled from pushRemote) via a peer clone
	git(root, 'clone', '-q', 'pushremote.git', 'peer_push')
	vim.fn.writefile({ 'peer push commit' }, root .. '/peer_push/peer.txt')
	git(root .. '/peer_push', 'add', 'peer.txt')
	git(root .. '/peer_push', 'commit', '-qm', 'unpulled push commit')
	git(root .. '/peer_push', 'push', '-q', 'origin', 'main')

	-- Advance upstream.git ahead of HEAD (Incoming) via another clone
	git(root, 'clone', '-q', 'upstream.git', 'peer_up')
	vim.fn.writefile({ 'peer upstream commit' }, root .. '/peer_up/up.txt')
	git(root .. '/peer_up', 'add', 'up.txt')
	git(root .. '/peer_up', 'commit', '-qm', 'unpulled upstream commit')
	git(root .. '/peer_up', 'push', '-q', 'origin', 'main')

	git(work, 'fetch', '-q', 'origin')
	git(work, 'fetch', '-q', 'fork')

	-- Create local commits (Outgoing / Unpushed to pushRemote) + tag + shelved ref + stash + distinct committer + notes
	vim.fn.writefile({ 'local value = 2', 'local keep = true', 'return value' }, work .. '/app.lua')
	git(work, 'add', 'app.lua')
	local res_committer = vim.system({
		'git',
		'-C',
		work,
		'-c',
		'user.name=Author Person',
		'-c',
		'user.email=author@example.test',
		'-c',
		'commit.gpgsign=false',
		'commit',
		'-qm',
		'author vs committer',
	}, {
		env = {
			GIT_COMMITTER_NAME = 'Committer Person',
			GIT_COMMITTER_EMAIL = 'committer@example.test',
			GIT_AUTHOR_DATE = '2026-01-01T10:00:00+0000',
			GIT_COMMITTER_DATE = '2026-01-02T12:00:00+0000',
		},
	}):wait()
	assert(res_committer.code == 0, res_committer.stderr)
	local tip_oid = git(work, 'rev-parse', 'HEAD')
	git(work, 'notes', 'add', '-m', 'Review note line 1\nReview note line 2', tip_oid)
	git(work, 'tag', 'v1.0', tip_oid)
	git(work, 'update-ref', 'refs/shelved/archived-feat', tip_oid)

	-- Create stash
	vim.fn.writefile({ 'stashed edit' }, work .. '/app.lua')
	git(work, 'stash', 'push', '-qm', 'wip stash')

	-- Create Staged, Unstaged, Untracked changes
	git(work, 'rm', '-q', 'gone.txt')
	git(work, 'mv', 'oldname.txt', 'newname.txt')
	vim.fn.writefile({ 'local value = 42', 'local keep = true', 'return value' }, work .. '/app.lua')
	vim.fn.writefile({ 'untracked' }, work .. '/scratch.txt')

	require('better_git').setup()

	local done, failure
	jobs.start(function()
		local ok, err = pcall(function()
			local repo = assert(status.discover(work))

			-- 5. Status view test
			local sv = status.open(repo)
			wait(function()
				return find_line('Unpulled from fork/main', sv.buf) and find_line('Unpushed to fork/main', sv.buf)
			end, 'Status did not show push-remote Unpulled/Unpushed sections')

			local smarks = get_extmarks(sv.buf)
			local head_row = assert(find_line('Head ', sv.buf))
			local head_text = api.nvim_buf_get_lines(sv.buf, head_row - 1, head_row, false)[1]
			assert(head_text:find('author vs committer', 1, true), 'Head line missing commit summary: ' .. head_text)
			assert(has_hl(smarks, head_row - 1, 'BetterGitHeaderKey'))
			assert(has_hl(smarks, head_row - 1, 'BetterGitBranch'))
			assert(has_hl(smarks, head_row - 1, 'BetterGitHash'))

			local up_row = assert(find_line('Upstream ', sv.buf))
			local up_text = api.nvim_buf_get_lines(sv.buf, up_row - 1, up_row, false)[1]
			assert(up_text:find('unpulled upstream commit', 1, true), 'Upstream missing summary: ' .. up_text)
			assert(has_hl(smarks, up_row - 1, 'BetterGitRemote'))
			assert(has_hl(smarks, up_row - 1, 'BetterGitAhead'))
			assert(has_hl(smarks, up_row - 1, 'BetterGitBehind'))

			local push_row = assert(find_line('Push to ', sv.buf))
			assert(has_hl(smarks, push_row - 1, 'BetterGitHeaderKey'))
			assert(has_hl(smarks, push_row - 1, 'BetterGitRemote'))

			-- Check file badges (including Staged A)
			vim.fn.writefile({ 'new staged' }, work .. '/staged_new.lua')
			git(work, 'add', 'staged_new.lua')
			status.refresh(sv)
			wait(function()
				return find_line('A  staged_new.lua', sv.buf)
			end, 'Missing staged A file')
			smarks = get_extmarks(sv.buf)
			local add_row = assert(find_line('A  staged_new.lua', sv.buf))
			local untracked_row = assert(find_line('?  scratch.txt', sv.buf))
			local del_row = assert(find_line('D  gone.txt', sv.buf))
			local ren_row = assert(find_line('R  oldname.txt -> newname.txt', sv.buf))
			local mod_row = assert(find_line('M  app.lua', sv.buf))
			assert(has_hl(smarks, add_row - 1, 'BetterGitFileAdded'))
			assert(has_hl(smarks, untracked_row - 1, 'BetterGitFileUntracked'))
			assert(has_hl(smarks, del_row - 1, 'BetterGitFileDeleted'))
			assert(has_hl(smarks, ren_row - 1, 'BetterGitFileRenamed'))
			assert(has_hl(smarks, mod_row - 1, 'BetterGitFileModified'))
			git(work, 'reset', '-q', 'HEAD', '--', 'staged_new.lua')
			vim.fn.delete(work .. '/staged_new.lua')

			-- Expand app.lua and verify hunk header + word-diff refinement
			api.nvim_win_set_cursor(0, { mod_row, 0 })
			keys '<Tab>'
			wait(function()
				return find_line('+local value = 42', sv.buf)
			end, 'Status failed to expand app.lua')
			smarks = get_extmarks(sv.buf)
			local hunk_row = assert(find_line('@@', sv.buf))
			local old_line_row = assert(find_line('-local value = 2', sv.buf))
			local new_line_row = assert(find_line('+local value = 42', sv.buf))
			assert(has_hl(smarks, hunk_row - 1, 'BetterGitHunkHeader'))
			assert(has_hl(smarks, old_line_row - 1, 'BetterGitDiffDelete'))
			assert(has_hl(smarks, new_line_row - 1, 'BetterGitDiffAdd'))
			assert(vim.deep_equal(span_text(sv.buf, smarks, old_line_row - 1, 'BetterGitDiffDeleteHighlight'), { '2' }))
			assert(vim.deep_equal(span_text(sv.buf, smarks, new_line_row - 1, 'BetterGitDiffAddHighlight'), { '42' }))

			sv.toggle_refine()
			local no_refine_marks = get_extmarks(sv.buf)
			assert(not has_hl(no_refine_marks, new_line_row - 1, 'BetterGitDiffAddHighlight'))
			sv.toggle_refine()

			-- Unfold Stashes & verify BetterGitStash
			local stash_hdr = assert(find_line('Stashes (1)', sv.buf))
			api.nvim_win_set_cursor(0, { stash_hdr, 0 })
			keys '<Tab>'
			local stash_row = assert(find_line('stash@{0}', sv.buf))
			smarks = get_extmarks(sv.buf)
			assert(has_hl(smarks, stash_row - 1, 'BetterGitHash'))
			assert(has_hl(smarks, stash_row - 1, 'BetterGitStash'))
			sv.back()

			-- 6. Diff view test (standard inline + --word-diff=plain + diffstat bars)
			local dv = diff_mod.open(repo, { 'diff', '--', 'app.lua' })
			local dmarks = get_extmarks(dv.buf)
			local stat_row = assert(find_line('app.lua |', dv.buf))
			local dg_row = assert(find_line('diff --git', dv.buf))
			local dh_row = assert(find_line('@@', dv.buf))
			local d_old = assert(find_line('-local value = 2', dv.buf))
			local d_new = assert(find_line('+local value = 42', dv.buf))
			assert(has_hl(dmarks, stat_row - 1, 'BetterGitFileAdded'))
			assert(has_hl(dmarks, stat_row - 1, 'BetterGitFileDeleted'))
			assert(has_hl(dmarks, dg_row - 1, 'BetterGitSectionHeading'))
			assert(has_hl(dmarks, dh_row - 1, 'BetterGitHunkHeader'))
			assert(vim.deep_equal(span_text(dv.buf, dmarks, d_old - 1, 'BetterGitDiffDeleteHighlight'), { '2' }))
			assert(vim.deep_equal(span_text(dv.buf, dmarks, d_new - 1, 'BetterGitDiffAddHighlight'), { '42' }))

			-- Toggle to --word-diff=plain
			keys 'w'
			wait(function()
				return find_line('[-2-]{+42+}', dv.buf)
			end, 'w did not switch to --word-diff=plain')
			local wd_row = assert(find_line('[-2-]{+42+}', dv.buf))
			dmarks = get_extmarks(dv.buf)
			assert(vim.deep_equal(span_text(dv.buf, dmarks, wd_row - 1, 'BetterGitDiffDelete'), { '[-2-]' }))
			assert(vim.deep_equal(span_text(dv.buf, dmarks, wd_row - 1, 'BetterGitDiffAdd'), { '{+42+}' }))

			-- Toggle to plain (inline disabled) then back to inline
			keys 'w'
			wait(function()
				return find_line('+local value = 42', dv.buf)
			end, 'w did not exit word-diff')
			d_new = assert(find_line('+local value = 42', dv.buf))
			dmarks = get_extmarks(dv.buf)
			assert(not has_hl(dmarks, d_new - 1, 'BetterGitDiffAddHighlight'), 'Plain mode should disable inline spans')
			keys 'w'
			wait(function()
				return has_hl(get_extmarks(dv.buf), d_new - 1, 'BetterGitDiffAddHighlight')
			end, 'w cycle did not re-enable inline spans')
			dv.back()

			-- 7. Log view test (graph, refs, reflog, -L trace, margins, age, cycle/toggle)
			local lv = inspect.log(repo, { '--graph', '--all' })
			local lmarks = get_extmarks(lv.buf)
			local tip_row = assert(find_line('HEAD -> main', lv.buf))
			local up_log_row = assert(find_line('origin/main', lv.buf))
			assert(has_hl(lmarks, tip_row - 1, 'BetterGitGraph1'))
			assert(has_hl(lmarks, tip_row - 1, 'BetterGitHash'))
			assert(has_hl(lmarks, tip_row - 1, 'BetterGitBranch'))
			assert(has_hl(lmarks, tip_row - 1, 'BetterGitTag'))
			assert(has_hl(lmarks, up_log_row - 1, 'BetterGitRemote'))

			-- Check right_align virt_text margin
			local function margin_text(row0)
				for _, m in ipairs(get_extmarks(lv.buf)) do
					if m[2] == row0 and m[4].virt_text and m[4].virt_text_pos == 'right_align' then
						local parts = {}
						for _, ch in ipairs(m[4].virt_text) do
							table.insert(parts, ch[1])
						end
						return table.concat(parts)
					end
				end
			end
			local m_initial = assert(margin_text(tip_row - 1), 'Missing right_align margin')
			assert(m_initial:find('Author Person', 1, true), m_initial)
			assert(has_hl(get_extmarks(lv.buf), tip_row - 1, 'BetterGitAuthor'))
			assert(has_hl(get_extmarks(lv.buf), tip_row - 1, 'BetterGitDate'))

			-- Cycle margin styles: author+age -> author+date -> age -> author -> hidden -> author+age
			lv.log 'cycle-margin-style'
			local m_ad = assert(margin_text(tip_row - 1))
			assert(m_ad:find('2026%-01%-01'), 'Expected YYYY-MM-DD in author+date: ' .. m_ad)
			lv.log 'cycle-margin-style'
			local m_age = assert(margin_text(tip_row - 1))
			assert(not m_age:find('Author Person', 1, true), 'age style should hide author: ' .. m_age)
			lv.log 'cycle-margin-style'
			local m_author = assert(margin_text(tip_row - 1))
			assert(m_author == 'Author Person', 'author style mismatch: ' .. m_author)
			lv.log 'cycle-margin-style'
			assert(margin_text(tip_row - 1) == nil, 'hidden style should remove virt_text')
			lv.log 'cycle-margin-style'
			assert(margin_text(tip_row - 1) == m_initial, 'cycle did not wrap back to author+age')

			-- Distinguish toggle-margin-details vs toggle-margin
			lv.log 'toggle-margin-details'
			local m_full = assert(margin_text(tip_row - 1))
			assert(m_full:find('2026%-01%-01 10:00:00'), 'toggle-margin-details should show full ISO date: ' .. m_full)
			lv.log 'toggle-margin'
			assert(margin_text(tip_row - 1) == nil, 'toggle-margin should hide margin')
			lv.log 'toggle-margin'
			assert(margin_text(tip_row - 1) == m_full, 'toggle-margin should restore margin preserving details')
			lv.log 'toggle-margin-details'
			assert(margin_text(tip_row - 1) == m_initial)
			lv.back()

			-- Reflog selector highlighting
			local rlv = inspect.log(repo, { '-g', 'HEAD' })
			local rlmarks = get_extmarks(rlv.buf)
			local rl_row = assert(find_line('HEAD@{0}', rlv.buf))
			assert(has_hl(rlmarks, rl_row - 1, 'BetterGitStash'))
			rlv.back()

			-- -L trace patch highlighting without trailing 4-space margins
			local tlv = inspect.log(repo, { '-L', '1,1:app.lua', 'HEAD' })
			local tmarks = get_extmarks(tlv.buf)
			local t_hunk = assert(find_line('@@', tlv.buf))
			local t_add = assert(find_line('+local value = 2', tlv.buf))
			local t_add_line = api.nvim_buf_get_lines(tlv.buf, t_add - 1, t_add, false)[1]
			assert(
				t_add_line == '+local value = 2',
				'Trace patch line must not have trailing margin spaces: ' .. vim.inspect(t_add_line)
			)
			assert(has_hl(tmarks, t_hunk - 1, 'BetterGitHunkHeader'))
			assert(has_hl(tmarks, t_add - 1, 'BetterGitDiffAdd'))
			tlv.back()

			-- 8. Refs view test
			local refv = refs_mod.open({ repo = repo }, 'HEAD', 'Branches and tags')
			local rmarks = get_extmarks(refv.buf)
			local sec_local = assert(find_line('v Local branches', refv.buf))
			local sec_remote = assert(find_line('v Remote branches', refv.buf))
			local sec_tags = assert(find_line('v Tags', refv.buf))
			local sec_shelved = assert(find_line('v Shelved', refv.buf))
			assert(has_hl(rmarks, sec_local - 1, 'BetterGitSectionHeading'))
			local main_ref_row = assert(find_line('  * refs/heads/main', refv.buf))
			local main_ref_text = api.nvim_buf_get_lines(refv.buf, main_ref_row - 1, main_ref_row, false)[1]
			assert(main_ref_text:find('author vs committer', 1, true), 'Refs row missing commit subject')
			assert(has_hl(rmarks, main_ref_row - 1, 'BetterGitBranch'))
			assert(has_hl(rmarks, main_ref_row - 1, 'BetterGitHash'))
			assert(has_hl(rmarks, main_ref_row - 1, 'BetterGitRemote'))
			assert(has_hl(rmarks, main_ref_row - 1, 'BetterGitBehind'))
			local tag_ref_row = assert(find_line('refs/tags/v1.0', refv.buf))
			assert(has_hl(rmarks, tag_ref_row - 1, 'BetterGitTag'))
			local shelved_ref_row = assert(find_line('refs/shelved/archived-feat', refv.buf))
			assert(has_hl(rmarks, shelved_ref_row - 1, 'BetterGitStash'))
			assert(sec_remote > sec_local and sec_tags > sec_remote and sec_shelved > sec_tags)
			-- Fold Tags section with <Tab>
			api.nvim_win_set_cursor(0, { sec_tags, 0 })
			keys '<Tab>'
			assert(find_line('> Tags', refv.buf) and not find_line('refs/tags/v1.0', refv.buf))
			keys '<Tab>'
			assert(find_line('v Tags', refv.buf) and find_line('refs/tags/v1.0', refv.buf))
			refv.back()

			-- 9. Revision view test (enriched header, committer, notes, diffstat, hunk folding, 1-4 levels, word-diff)
			local rv = revision.open(repo, tip_oid)
			local rvmarks = get_extmarks(rv.buf)
			assert(find_line('Committer  Committer Person <committer@example.test>', rv.buf))
			assert(find_line('CommitDate', rv.buf))
			assert(find_line('Refs  ', rv.buf))
			assert(find_line('Notes', rv.buf) and find_line('Review note line 1', rv.buf))
			local files_row = assert(find_line('Files (1)  +1 -1', rv.buf))
			assert(has_hl(rvmarks, files_row - 1, 'BetterGitSectionHeading'))
			assert(has_hl(rvmarks, files_row - 1, 'BetterGitFileAdded'))
			assert(has_hl(rvmarks, files_row - 1, 'BetterGitFileDeleted'))

			-- Visibility levels 1..4
			keys '1'
			assert(find_line('> Files (1)', rv.buf) and not find_line('app.lua', rv.buf))
			keys '2'
			assert(
				find_line('v Files (1)', rv.buf)
					and find_line('> M  app.lua', rv.buf)
					and not find_line('@@', rv.buf)
			)
			keys '3'
			wait(function()
				return find_line('> @@', rv.buf)
			end, 'Level 3 did not expand file hunks')
			assert(
				find_line('v M  app.lua', rv.buf)
					and find_line('> @@', rv.buf)
					and not find_line('+local value = 2', rv.buf)
			)
			keys '4'
			wait(function()
				return find_line('+local value = 2', rv.buf)
			end, 'Level 4 did not expand hunk lines')
			assert(find_line('v @@', rv.buf) and find_line('+local value = 2', rv.buf))

			rvmarks = get_extmarks(rv.buf)
			local rv_old = assert(find_line('-local value = 1', rv.buf))
			local rv_new = assert(find_line('+local value = 2', rv.buf))
			assert(vim.deep_equal(span_text(rv.buf, rvmarks, rv_old - 1, 'BetterGitDiffDeleteHighlight'), { '1' }))
			assert(vim.deep_equal(span_text(rv.buf, rvmarks, rv_new - 1, 'BetterGitDiffAddHighlight'), { '2' }))

			-- Per-hunk <Tab> folding
			local rv_hunk = assert(find_line('v @@', rv.buf))
			api.nvim_win_set_cursor(0, { rv_hunk, 0 })
			keys '<Tab>'
			assert(find_line('> @@', rv.buf) and not find_line('+local value = 2', rv.buf))
			keys '<Tab>'
			assert(find_line('v @@', rv.buf) and find_line('+local value = 2', rv.buf))
			rv.back()

			-- 9b. Revision hides Committer when identical to Author
			local initial_oid = git(work, 'rev-list', '--max-parents=0', 'HEAD')
			local rv_init = revision.open(repo, initial_oid)
			assert(not find_line('Committer  ', rv_init.buf), 'Committer should be omitted when same as Author')
			assert(find_line('(root commit)', rv_init.buf))
			rv_init.back()

			-- 9c. Blob & Compare receive syntax filetype from opts.path
			local blob_lua = revision.blob(repo, 'HEAD', 'app.lua')
			assert(vim.bo[blob_lua.buf].filetype == 'lua')
			blob_lua.back()
			require('better_git.compare').open(repo, 'app.lua', { 'HEAD', 'WORKTREE' })
			local cmp_tab = api.nvim_get_current_tabpage()
			for _, w in ipairs(api.nvim_tabpage_list_wins(cmp_tab)) do
				assert(vim.bo[api.nvim_win_get_buf(w)].filetype == 'lua', 'Compare pane missing lua filetype')
			end
			keys 'q'

			-- 9d. Relative age formatting (5m, 2h, 3d, 4w, 1y) in Log margin
			local age_repo_dir = root .. '/age_repo'
			vim.fn.mkdir(age_repo_dir, 'p')
			git(age_repo_dir, 'init', '-q')
			local now = os.time()
			local ages = {
				{ ago = 5 * 60 + 10, expect = '5m' },
				{ ago = 2 * 3600 + 10, expect = '2h' },
				{ ago = 3 * 86400 + 10, expect = '3d' },
				{ ago = 28 * 86400 + 10, expect = '4w' },
				{ ago = 400 * 86400, expect = '1y' },
			}
			for idx = #ages, 1, -1 do
				local ts_str = tostring(now - ages[idx].ago) .. ' +0000'
				vim.fn.writefile({ 'v' .. idx }, age_repo_dir .. '/f.txt')
				git(age_repo_dir, 'add', 'f.txt')
				local r_age = vim.system({
					'git',
					'-C',
					age_repo_dir,
					'-c',
					'user.name=Age',
					'-c',
					'user.email=age@test',
					'-c',
					'commit.gpgsign=false',
					'commit',
					'-qm',
					'age-' .. ages[idx].expect,
				}, { env = { GIT_AUTHOR_DATE = ts_str, GIT_COMMITTER_DATE = ts_str } }):wait()
				assert(r_age.code == 0, r_age.stderr)
			end
			local age_repo = assert(status.discover(age_repo_dir))
			local age_lv = inspect.log(age_repo, {})
			local age_marks = get_extmarks(age_lv.buf)
			for _, item in ipairs(ages) do
				local row_i = assert(find_line('age-' .. item.expect, age_lv.buf))
				local found_age = false
				for _, m in ipairs(age_marks) do
					if m[2] == row_i - 1 and m[4].virt_text then
						for _, ch in ipairs(m[4].virt_text) do
							if ch[1] == item.expect then
								found_age = true
							end
						end
					end
				end
				assert(found_age, 'Expected relative age ' .. item.expect .. ' on row ' .. row_i)
			end
			age_lv.back()

			-- 9e. Conflict badge + conflict pane filetype
			local conf_dir = root .. '/conf_repo'
			vim.fn.mkdir(conf_dir, 'p')
			git(conf_dir, 'init', '-q', '-b', 'main')
			vim.fn.writefile({ 'return 1' }, conf_dir .. '/mod.lua')
			git(conf_dir, 'add', 'mod.lua')
			git(conf_dir, 'commit', '-qm', 'base')
			git(conf_dir, 'switch', '-qc', 'side')
			vim.fn.writefile({ 'return 2' }, conf_dir .. '/mod.lua')
			git(conf_dir, 'commit', '-qam', 'side')
			git(conf_dir, 'switch', '-q', 'main')
			vim.fn.writefile({ 'return 3' }, conf_dir .. '/mod.lua')
			git(conf_dir, 'commit', '-qam', 'main')
			local merge_res = vim.system({ 'git', '-C', conf_dir, 'merge', 'side' }):wait()
			assert(merge_res.code ~= 0)
			local conf_repo = assert(status.discover(conf_dir))
			local conf_sv = status.open(conf_repo)
			wait(function()
				return find_line('Conflicts (1)', conf_sv.buf)
			end, 'Missing Conflicts section')
			local conf_row = assert(find_line('UU  mod.lua', conf_sv.buf))
			assert(has_hl(get_extmarks(conf_sv.buf), conf_row - 1, 'BetterGitFileConflict'))
			inspect.conflict(conf_repo, 'mod.lua')
			local ctab = api.nvim_get_current_tabpage()
			local side_count = 0
			for _, w in ipairs(api.nvim_tabpage_list_wins(ctab)) do
				local b = api.nvim_win_get_buf(w)
				if view.buffers[b] then
					side_count = side_count + 1
					assert(vim.bo[b].filetype == 'lua', 'Conflict side pane missing lua filetype')
				end
			end
			assert(side_count == 2)
			vim.cmd.tabclose { bang = true }
			conf_sv.back()

			-- 10. Process view elapsed duration & state badges
			jobs.git(repo, { 'rev-parse', 'HEAD' }, { log = true })
			pcall(jobs.git, repo, { 'rev-parse', '--verify', 'no-such-ref-xyz' }, { log = true })
			inspect.process(repo)
			local pbuf = api.nvim_get_current_buf()
			local pmarks = get_extmarks(pbuf)
			local fin_row, fin_text = find_line('FINISHED', pbuf)
			local fail_row, fail_text = find_line('FAILED', pbuf)
			assert(fin_row and (fin_text:match '%d+ms' or fin_text:match '%d+%.%ds'), 'Missing duration: ' .. fin_text)
			assert(
				fail_row and (fail_text:match '%d+ms' or fail_text:match '%d+%.%ds'),
				'Missing duration: ' .. fail_text
			)
			assert(has_hl(pmarks, fin_row - 1, 'BetterGitProcessDone'))
			assert(has_hl(pmarks, fail_row - 1, 'BetterGitProcessFailed'))
			keys 'q'
		end)
		done, failure = true, not ok and err
	end)
	wait(function()
		return done
	end, 'Visual tests timed out')
	vim.fn.delete(root, 'rf')
	assert(not failure, failure)
end

local ok, err = xpcall(run_tests, debug.traceback)
if not ok then
	io.stderr:write(tostring(err) .. '\n')
	vim.cmd 'cquit 1'
end
print 'Better Git visuals, highlights, word-diff, syntax and layouts passed'
