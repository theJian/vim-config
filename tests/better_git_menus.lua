vim.opt.rtp:prepend(vim.fn.getcwd())
local api = vim.api

local function run_tests()
	local state_home = vim.fn.tempname()
	vim.fn.mkdir(state_home, 'p')
	vim.env.XDG_STATE_HOME = state_home

	local root = vim.fn.tempname()
	vim.fn.mkdir(root, 'p')

	local branch_mod = require 'better_git.branch'
	local commands = require 'better_git.commands'
	local config = require 'better_git.config'
	local diff_mod = require 'better_git.diff'
	local inspect = require 'better_git.inspect'
	local jobs = require 'better_git.jobs'
	local status = require 'better_git.status'
	local views = require 'better_git.view'

	local function git(dir, ...)
		local argv = {
			'git',
			'-C',
			dir,
			'-c',
			'user.name=Menu Tester',
			'-c',
			'user.email=menu@example.test',
			'-c',
			'commit.gpgsign=false',
		}
		vim.list_extend(argv, { ... })
		local r = vim.system(argv):wait()
		assert(r.code == 0, r.stderr)
		return vim.trim(r.stdout)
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

	-- 1. jobs.split_args, jobs.join_args, and literal_pathspecs = false
	do
		local parsed = assert(jobs.split_args [[commit -m 'hello "world" $HOME' --author="A \"B\" \\ \$" a\ b "" '']])
		assert(
			vim.deep_equal(parsed, { 'commit', '-m', 'hello "world" $HOME', '--author=A "B" \\ $', 'a b', '', '' }),
			vim.inspect(parsed)
		)
		assert(vim.deep_equal(assert(jobs.split_args '   \t\n  '), {}))
		local bad1, err1 = jobs.split_args "unclosed 'quote"
		assert(not bad1 and err1:find('single quote', 1, true))
		local bad2, err2 = jobs.split_args 'unclosed "quote'
		assert(not bad2 and err2:find('double quote', 1, true))
		local bad3, err3 = jobs.split_args 'trailing\\'
		assert(not bad3 and err3:find('backslash', 1, true))

		local sample = { 'log', '--', '*.lua', "it's a test", '', '$var' }
		assert(vim.deep_equal(assert(jobs.split_args(jobs.join_args(sample))), sample))
	end

	-- Build bare origin and primary work repo
	git(root, 'init', '--bare', '-b', 'main', 'origin.git')
	git(root, 'clone', '-q', 'origin.git', 'work')
	local work = root .. '/work'
	git(work, 'config', 'user.name', 'Menu Tester')
	git(work, 'config', 'user.email', 'menu@example.test')
	git(work, 'config', 'commit.gpgsign', 'false')
	vim.fn.mkdir(work .. '/src', 'p')
	vim.fn.mkdir(work .. '/sub', 'p')
	vim.fn.writefile({ 'return 1' }, work .. '/src/a.lua')
	vim.fn.writefile({ 'keep' }, work .. '/src/b.txt')
	vim.fn.writefile({ 'temp' }, work .. '/removed.txt')
	git(work, 'add', '.')
	git(work, 'commit', '-qm', 'initial commit')
	local c1 = git(work, 'rev-parse', 'HEAD')

	vim.fn.writefile({ 'return 2', '-dashflag' }, work .. '/src/a.lua')
	git(work, 'rm', '-q', 'removed.txt')
	git(work, 'add', 'src/a.lua')
	git(work, 'commit', '-qm', 'add -dash commit')
	local c2 = git(work, 'rev-parse', 'HEAD')

	git(work, 'commit', '--allow-empty', '-qm', 'third commit')
	local c3 = git(work, 'rev-parse', 'HEAD')
	git(work, 'push', '-qu', 'origin', 'main')

	-- Create a remote-only branch origin/feature via a peer clone
	git(root, 'clone', '-q', 'origin.git', 'peer')
	local peer = root .. '/peer'
	git(peer, 'switch', '-qc', 'feature')
	vim.fn.writefile({ 'feature work' }, peer .. '/feat.lua')
	git(peer, 'add', 'feat.lua')
	git(peer, 'commit', '-qm', 'feature commit')
	git(peer, 'push', '-qu', 'origin', 'feature')
	git(work, 'fetch', '-q', 'origin')

	-- 2. Verify catalog uniqueness (actions + options + no -T option collision)
	do
		local action_names = {}
		for _, f in ipairs(require 'better_git.catalog') do
			local used_keys = {}
			for _, a in ipairs(vim.list_slice(f, 3)) do
				assert((not action_names[a[2]] or a[3] == 'link') and not used_keys[a[1]], 'dup action: ' .. a[2])
				if a[3] ~= 'link' then
					action_names[a[2]] = true
				end
				used_keys[a[1]] = true
			end
			local used_opt_keys, used_opt_flags = {}, {}
			for _, opt in ipairs(f.options or {}) do
				assert(opt[1] ~= '-T' and opt[1] ~= 'D', 'reserved option key in ' .. f[2])
				assert(not used_opt_keys[opt[1]] and not used_opt_flags[opt[2]], 'dup option in ' .. f[2])
				used_opt_keys[opt[1]] = true
				used_opt_flags[opt[2]] = true
			end
		end
	end

	local done, failure
	jobs.start(function()
		local ok, err = pcall(function()
			local repo = assert(status.discover(work))
			local v = { repo = repo }

			-- 3. literal_pathspecs = false vs true
			local lit = jobs.git(repo, { 'ls-files', '--', 'src/*.lua' }).stdout
			assert(lit == '', 'Expected literal pathspec to find nothing, got ' .. lit)
			local glob = jobs.git(repo, { 'ls-files', '--', 'src/*.lua' }, { literal_pathspecs = false }).stdout
			assert(vim.trim(glob) == 'src/a.lua', 'Expected glob pathspec to match src/a.lua, got ' .. glob)

			-- 4. nowait on ? menu, auto-sized height, wide multi-column vs narrow single-column + WinResized
			local saved_cols, saved_lines = vim.o.columns, vim.o.lines
			vim.o.columns = 120
			vim.o.lines = 48
			commands.menu(v)
			local q_map = vim.fn.maparg('c', 'n', false, true)
			assert(q_map.nowait == 1, 'Expected nowait = 1 on wide ? menu keymaps')
			keys '<Esc>'

			commands.menu(v, commands.families.Commit)
			local menu_win = api.nvim_get_current_win()
			local menu_buf = api.nvim_get_current_buf()
			local wide_lines = api.nvim_buf_get_lines(menu_buf, 0, -1, false)
			local expected_h = math.min(#wide_lines + 1, math.max(12, math.floor(vim.o.lines * 0.5)))
			assert(
				api.nvim_win_get_height(menu_win) == expected_h,
				('Expected height %d, got %d'):format(expected_h, api.nvim_win_get_height(menu_win))
			)
			local _, multi_row_text = assert(find_line('commit-alter', menu_buf))
			assert(
				multi_row_text:find('commit-reword', 1, true) or multi_row_text:find('commit-amend', 1, true),
				'Expected multi-column commit row at width 120: ' .. multi_row_text
			)

			-- Test <Right> / <Left> / <CR> in wide family grid
			local grid_line = assert(find_line('commit-alter', menu_buf))
			api.nvim_win_set_cursor(menu_win, { grid_line, 0 })
			keys '<Right>'
			local pos_right = api.nvim_win_get_cursor(menu_win)
			assert(pos_right[2] > 0, 'Expected <Right> to move into column 2')
			keys '<Left>'
			assert(api.nvim_win_get_cursor(menu_win)[2] == 0, 'Expected <Left> to move back to column 1')
			local _, amend_row_text = assert(find_line('commit-amend', menu_buf))
			local col2_start = assert(
				amend_row_text:find 'commit%-amend'
					and math.floor((amend_row_text:find('commit-amend', 1, true) - 1) / math.floor(120 / 2))
			)
			assert(col2_start == 1)

			-- Narrow resize triggers single-column fallback via WinResized and preserves -s toggle
			vim.cmd 'rightbelow vnew'
			local side_win = api.nvim_get_current_win()
			api.nvim_set_current_win(menu_win)
			vim.cmd 'vertical resize 40'
			api.nvim_exec_autocmds('WinResized', {})
			local _, narrow_txt = assert(find_line('commit-alter', menu_buf))
			assert(
				not narrow_txt:find('commit-amend', 1, true),
				'Expected single-column fallback at width 40: ' .. narrow_txt
			)
			keys '-s'
			assert(find_line('[x] --signoff', menu_buf), 'Expected -s toggle at narrow width')
			keys '-s'
			assert(find_line('[ ] --signoff', menu_buf))
			keys '<Esc>'
			if api.nvim_win_is_valid(side_win) then
				api.nvim_win_close(side_win, true)
			end
			-- Verify <CR> on column 2 cell invokes the action in wide family grid
			commands.menu(v, commands.families.Diff)
			local diff_menu_win = api.nvim_get_current_win()
			local diff_menu_buf = api.nvim_get_current_buf()
			local dgrid = assert(find_line('diff-paths', diff_menu_buf))
			api.nvim_win_set_cursor(diff_menu_win, { dgrid, 0 })
			keys '<Right><CR>'
			wait(function()
				local cur = views.buffers[api.nvim_get_current_buf()]
				return cur and cur.title == 'Log'
					or cur and cur.title == 'Status'
					or cur and cur.title == 'Diff'
					or vim.bo.filetype ~= 'bettergitmenu'
			end, 'Wide family grid <CR> in column 2 did not dispatch')
			local cur_v = views.buffers[api.nvim_get_current_buf()]
			if cur_v and cur_v.back then
				cur_v.back()
			elseif vim.bo.filetype == 'bettergitmenu' then
				keys '<Esc>'
			end
			vim.o.columns, vim.o.lines = saved_cols, saved_lines

			-- 5. D defaults save and reset (on Commit and gD on Branch)
			vim.o.columns = 100
			commands.menu(v, commands.families.Commit)
			keys '-s'
			assert(find_line('[x] --signoff', 0))
			vim.ui.select = function(items, _, cb)
				assert(vim.list_contains(items, 'Save defaults') and vim.list_contains(items, 'Reset defaults'))
				cb 'Save defaults'
			end
			keys 'D'
			wait(function()
				return config.options(repo.root, 'Commit')['--signoff'] == true
			end, 'Defaults were not persisted')
			keys '-s'
			assert(find_line('[ ] --signoff', 0))
			vim.ui.select = function(_, _, cb)
				cb 'Reset defaults'
			end
			keys 'D'
			wait(function()
				return config.options(repo.root, 'Commit')['--signoff'] == nil
			end, 'Defaults were not reset')
			keys '<Esc>'

			-- Branch uses D for checkout-detached and gD for defaults
			commands.menu(v, commands.families.Branch)
			assert(find_line(' D    checkout-detached', 0) and find_line(' gD   Save or reset defaults', 0))
			vim.ui.select = function(items, _, cb)
				assert(vim.list_contains(items, 'Save defaults'))
				cb 'Save defaults'
			end
			keys 'gD'
			keys '<Esc>'
			config.reset(repo.root, 'Branch')
			config.reset(repo.root, 'Commit')
			vim.o.columns = saved_cols

			-- 6. approve() Cancel inside prompt_scope reopens menu vs outside returns quietly
			local prompt_calls = {}
			vim.ui.select = function(items, opts, cb)
				table.insert(prompt_calls, opts.prompt)
				if opts.prompt:find('Choose revision', 1, true) then
					cb 'HEAD'
				elseif vim.list_contains(items, 'Cancel') then
					cb 'Cancel'
				else
					cb(nil)
				end
			end
			commands.menu(v, commands.families.Reset)
			keys 'h'
			wait(function()
				return #prompt_calls >= 2 and vim.bo.filetype == 'bettergitmenu' and find_line('Reset', 0) ~= nil
			end, 'approve() Cancel inside prompt_scope did not reopen menu')
			keys '<Esc>'
			assert(vim.bo.filetype ~= 'bettergitmenu')

			prompt_calls = {}
			commands.run(v, 'reset-hard')
			assert(
				#prompt_calls == 2 and vim.bo.filetype ~= 'bettergitmenu',
				'approve() Cancel outside prompt_scope should return quietly'
			)

			-- 7. Live refresh on menu + stopped ApplyMailbox (Patches) & Bisect + unavailable guards
			git(work, 'switch', '--detach', '-q', 'HEAD')
			-- v.repo still claims branch == 'main', operation == 'Clean'
			commands.menu(v, commands.families.Commit)
			assert(find_line('(detached)', 0), 'Menu did not refresh detached HEAD state')
			keys '<Esc>'
			git(work, 'switch', '-q', 'main')

			-- Create conflicting patch to enter ApplyMailbox state
			git(work, 'switch', '-qc', 'patch-side', c1)
			vim.fn.writefile({ 'conflicting patch line' }, work .. '/src/a.lua')
			git(work, 'add', 'src/a.lua')
			git(work, 'commit', '-qm', 'patch conflict')
			local patch_data = git(work, 'format-patch', '-1', '--stdout', 'HEAD')
			git(work, 'switch', '-q', 'main')
			git(work, 'branch', '-D', 'patch-side')
			vim.system({ 'git', '-C', work, 'am' }, { stdin = patch_data }):wait()

			-- Note v.repo is still stale ('Clean'); opening Patches menu refreshes it live
			commands.menu(v, commands.families.Patches)
			assert(find_line(' m    am-continue', 0), 'Stopped Patches missing m am-continue')
			assert(find_line(' s    am-skip', 0), 'Stopped Patches missing s am-skip')
			assert(find_line(' a    am-abort', 0), 'Stopped Patches missing a am-abort')
			assert(find_line('am-apply  [operation in progress: ApplyMailbox]', 0), 'am-apply not guarded')
			keys '<Esc>'

			local ok_merge, err_merge = pcall(commands.run, v, 'merge-plain')
			assert(not ok_merge and tostring(err_merge):find('ApplyMailbox', 1, true))
			local ok_commit, err_commit = pcall(commands.run, v, 'commit-create')
			assert(not ok_commit and tostring(err_commit):find('ApplyMailbox', 1, true))

			vim.ui.select = function(items, _, cb)
				assert(vim.list_contains(items, 'Run'))
				cb 'Run'
			end
			commands.run(v, 'am-abort')
			assert(status.discover(work).operation == 'Clean')

			-- Bisect unavailable guards when Clean vs active Bisect
			commands.menu(v, commands.families.Bisect)
			assert(find_line('bisect-good  [no bisect in progress]', 0))
			assert(not find_line('bisect-start  [', 0))
			keys '<Esc>'
			local ok_bg, err_bg = pcall(commands.run, v, 'bisect-good')
			assert(not ok_bg and tostring(err_bg):find('no bisect in progress', 1, true))

			git(work, 'bisect', 'start', c3, c1)
			commands.menu(v, commands.families.Bisect)
			assert(find_line('bisect-start  [bisect in progress]', 0))
			assert(find_line('bisect-run  [bisect in progress]', 0))
			assert(not find_line('bisect-good  [', 0))
			keys '<Esc>'
			git(work, 'bisect', 'reset')

			-- 8. Inline Git config rows in b C and M C
			commands.menu(v, commands.families.Branch, true, 'branch-configure')
			assert(find_line('branch-set-upstream', 0) and not find_line('branch-force-delete', 0))
			assert(find_line('branch.main.remote = origin', 0) and find_line('pull.rebase =', 0))
			vim.ui.input = function(_, cb)
				cb ''
			end
			keys 'r'
			wait(function()
				return find_line('branch.main.remote = (unset)', 0) ~= nil
			end, 'branch.main.remote did not unset live')
			vim.ui.input = function(_, cb)
				cb 'origin'
			end
			keys 'r'
			wait(function()
				return find_line('branch.main.remote = origin', 0) ~= nil
			end, 'branch.main.remote did not update live')
			assert(git(work, 'config', '--get', 'branch.main.remote') == 'origin')
			vim.ui.select = function(items, _, cb)
				assert(vim.list_contains(items, 'merges'))
				cb 'merges'
			end
			keys 'b'
			wait(function()
				return find_line('branch.main.rebase = merges', 0) ~= nil
			end, 'branch.main.rebase did not update live')
			assert(git(work, 'config', '--get', 'branch.main.rebase') == 'merges')
			vim.ui.select = function(_, _, cb)
				cb 'unset'
			end
			keys 'b'
			wait(function()
				return find_line('branch.main.rebase = (unset)', 0) ~= nil
			end, 'branch.main.rebase did not unset')
			keys '<Esc>'

			-- Detached HEAD inside b C
			git(work, 'switch', '--detach', '-q', 'HEAD')
			commands.menu(v, commands.families.Branch, true, 'branch-configure')
			assert(find_line('HEAD is detached', 0))
			keys '<Esc>'
			git(work, 'switch', '-q', 'main')

			-- M C inline config
			commands.menu(v, commands.families.Remote, true, 'remote-configure')
			assert(find_line('remote.pushDefault =', 0) and find_line('remote.origin.tagOpt =', 0))
			vim.ui.input = function(_, cb)
				cb 'origin'
			end
			keys 'p'
			wait(function()
				return find_line('remote.pushDefault = origin', 0) ~= nil
			end, 'remote.pushDefault did not update live')
			assert(git(work, 'config', '--get', 'remote.pushDefault') == 'origin')
			vim.ui.input = function(_, cb)
				cb ''
			end
			keys 'p'
			wait(function()
				return find_line('remote.pushDefault = (unset)', 0) ~= nil
			end)
			vim.ui.select = function(_, _, cb)
				cb '--no-tags'
			end
			keys 't'
			wait(function()
				return find_line('remote.origin.tagOpt = --no-tags', 0) ~= nil
			end)
			vim.ui.select = function(_, _, cb)
				cb 'unset'
			end
			keys 't'
			wait(function()
				return find_line('remote.origin.tagOpt = (unset)', 0) ~= nil
			end)
			keys '<Esc>'

			-- 9. Option filtering & formatting (merge-preview, Rebase autosquash, Log options, Diff --stat)
			commands.menu(v, commands.families.Merge)
			keys '-n-s-u'
			keys '<Esc>'
			vim.ui.select = function(_, _, cb)
				cb 'HEAD'
			end
			commands.run(v, 'merge-preview')
			local mp_view = views.buffers[api.nvim_get_current_buf()]
			assert(mp_view and mp_view.title == 'Diff')
			assert(
				not mp_view.rows[1].text:find('--no-ff', 1, true) and not mp_view.rows[1].text:find('--squash', 1, true)
			)
			mp_view.back()
			commands.menu(v, commands.families.Merge)
			keys '-n-s-u'
			keys '<Esc>'

			-- Rebase --autosquash auto-injects -i on rebase-onto without duplicating -i on rebase-autosquash
			commands.menu(v, commands.families.Rebase)
			keys '-a'
			keys '<Esc>'
			local captured_git_args
			local orig_git = jobs.git
			jobs.git = function(r_arg, gargs, gopts)
				if gargs[1] == 'rebase' then
					captured_git_args = vim.deepcopy(gargs)
					return { code = 0, stdout = '', stderr = '' }
				end
				return orig_git(r_arg, gargs, gopts)
			end
			vim.ui.select = function(items, opts, cb)
				if opts.prompt:find('Choose revision', 1, true) then
					cb 'HEAD~1'
				elseif vim.list_contains(items, 'Run') then
					cb 'Run'
				end
			end
			commands.run(v, 'rebase-onto')
			assert(
				captured_git_args[1] == 'rebase'
					and captured_git_args[2] == '-i'
					and captured_git_args[3] == '--autosquash',
				vim.inspect(captured_git_args)
			)
			commands.run(v, 'rebase-autosquash')
			local i_count, a_count = 0, 0
			for _, tok in ipairs(captured_git_args) do
				if tok == '-i' then
					i_count = i_count + 1
				elseif tok == '--autosquash' then
					a_count = a_count + 1
				end
			end
			assert(i_count == 1 and a_count == 1, vim.inspect(captured_git_args))
			jobs.git = orig_git
			commands.menu(v, commands.families.Rebase)
			keys '-a'
			keys '<Esc>'

			-- Log options: --max-count=1, --stat, -S (no =), --order=topo, --paths
			commands.menu(v, commands.families.Log)
			local log_inputs = { '1', '-dashflag', 'topo', 'src/a.lua' }
			vim.ui.input = function(_, cb)
				cb(table.remove(log_inputs, 1))
			end
			keys '-n'
			keys '-s'
			keys '-S'
			keys '-o'
			keys '-P'
			wait(function()
				return #log_inputs == 0 and find_line('[x] --paths=src/a.lua', 0) ~= nil
			end, 'Log options did not update')
			keys '<Esc>'
			commands.run(v, 'log-current')
			local lv = views.buffers[api.nvim_get_current_buf()]
			assert(lv.title == 'Log' and lv.rows[1].oid == c2, 'Expected -S-dashflag to match c2')
			assert(find_line('src/a.lua |', lv.buf), 'Expected --stat output in log')
			local commit_rows = 0
			for _, row in ipairs(lv.rows) do
				if row.oid then
					commit_rows = commit_rows + 1
				end
			end
			assert(commit_rows == 1, 'Expected --max-count=1 to limit to 1 commit, got ' .. commit_rows)
			lv.back()

			-- Log cherries with Log options still enabled must not fail on invalid cherry flags
			vim.ui.select = function(_, _, cb)
				cb 'HEAD~2'
			end
			commands.run(v, 'cherries')
			local chv = views.buffers[api.nvim_get_current_buf()]
			assert(chv.title == 'cherries')
			chv.back()

			-- Clear Log options
			commands.menu(v, commands.families.Log)
			vim.ui.input = function(_, cb)
				cb ''
			end
			keys '-n-s-S-o-P'
			wait(function()
				return find_line('[ ] --paths', 0) ~= nil and find_line('[ ] --max-count', 0) ~= nil
			end, 'Log options did not clear')
			keys '<Esc>'

			-- Diff --stat stat-only render and --paths filter
			vim.fn.writefile({ 'return 3', '-dashflag' }, work .. '/src/a.lua')
			vim.fn.writefile({ 'changed b' }, work .. '/src/b.txt')
			commands.menu(v, commands.families.Diff)
			keys '-s'
			keys '<Esc>'
			commands.run(v, 'diff-unstaged')
			local dv = views.buffers[api.nvim_get_current_buf()]
			assert(dv.title == 'Diff')
			assert(find_line('src/a.lua |', dv.buf))
			assert(not find_line('diff --git', dv.buf), 'Expected stat-only diff without patch')
			assert(not dv.rows[1].text:find '--stat.*--stat', 'Duplicate --stat in command row')
			dv.back()
			commands.menu(v, commands.families.Diff)
			vim.ui.input = function(_, cb)
				cb 'src/a.lua'
			end
			keys '-s'
			keys '-P'
			wait(function()
				return find_line('[x] --paths=src/a.lua', 0) ~= nil
			end)
			keys '<Esc>'
			commands.run(v, 'diff-unstaged')
			local dv2 = views.buffers[api.nvim_get_current_buf()]
			assert(
				find_line('src/a.lua', dv2.buf) and not find_line('src/b.txt', dv2.buf),
				'Expected --paths filter on diff'
			)
			dv2.back()
			commands.menu(v, commands.families.Diff)
			vim.ui.input = function(_, cb)
				cb ''
			end
			keys '-P'
			wait(function()
				return find_line('[ ] --paths', 0) ~= nil
			end)
			keys '<Esc>'
			git(work, 'checkout', '--', 'src/a.lua', 'src/b.txt')

			-- commit-squash uses --no-edit --squash, tag-release forwards Tag options, push-with-lease forwards Push options
			assert(commands.actions['commit-squash'].action[4] == 'commit --no-edit --squash $revision')
			commands.menu(v, commands.families.Tag)
			vim.ui.input = function(_, cb)
				cb 'Custom release note'
			end
			keys '-f-m'
			wait(function()
				return find_line('[x] --message=Custom release note', 0) ~= nil
			end)
			keys '<Esc>'
			local tag_answers_sel = { 'Annotated' }
			local tag_answers_in = { 'v-menu-tag', nil }
			vim.ui.select = function(_, _, cb)
				cb(table.remove(tag_answers_sel, 1))
			end
			vim.ui.input = function(opts, cb)
				local ans = table.remove(tag_answers_in, 1)
				if ans == nil then
					assert(
						opts.default == 'Custom release note',
						'Expected Tag --message prefill, got ' .. tostring(opts.default)
					)
					cb(opts.default)
				else
					cb(ans)
				end
			end
			commands.run(v, 'tag-release')
			assert(git(work, 'tag', '-l', 'v-menu-tag') == 'v-menu-tag')
			commands.menu(v, commands.families.Tag)
			vim.ui.input = function(_, cb)
				cb ''
			end
			keys '-f-m'
			wait(function()
				return find_line('[ ] --message', 0) ~= nil
			end)
			keys '<Esc>'

			commands.menu(v, commands.families.Push)
			keys '-n'
			keys '<Esc>'
			vim.ui.select = function(items, opts, cb)
				if opts.prompt:find('Remote', 1, true) then
					cb 'origin'
				elseif opts.prompt:find('Destination', 1, true) then
					cb 'main'
				else
					assert(opts.prompt:find('--dry-run', 1, true), 'push-with-lease did not forward Push --dry-run')
					cb 'Run'
				end
			end
			commands.run(v, 'push-with-lease')
			commands.menu(v, commands.families.Push)
			keys '-n'
			keys '<Esc>'

			-- 10. Detached HEAD guard across branch-dependent commands
			git(work, 'switch', '--detach', '-q', 'HEAD')
			for _, action_name in ipairs {
				'push-current',
				'fetch-from-pushremote',
				'push-current-to-upstream',
				'branch-set-push-remote',
				'reflog-current',
				'merge-absorb',
				'cherry-spinoff',
				'cherry-donate',
			} do
				local ok_det, err_det = pcall(commands.run, v, action_name)
				assert(
					not ok_det and tostring(err_det):find('HEAD is detached', 1, true),
					action_name .. ' did not guard detached HEAD: ' .. tostring(err_det)
				)
			end
			git(work, 'switch', '-q', 'main')

			-- 11. Blank stash $message omits -m
			vim.fn.writefile({ 'unstaged stash change' }, work .. '/src/a.lua')
			vim.ui.input = function(_, cb)
				cb ''
			end
			commands.run(v, 'stash-both')
			assert(git(work, 'stash', 'list'):find('WIP on main:', 1, true), 'Blank stash did not create default WIP')
			git(work, 'stash', 'drop', '-q')

			-- 12. Leading '-' in search patterns (log-grep, log-author, log-pickaxe)
			vim.ui.input = function(_, cb)
				cb '-dash'
			end
			commands.run(v, 'log-grep')
			local lgv = views.buffers[api.nvim_get_current_buf()]
			assert(lgv.rows[1] and lgv.rows[1].oid == c2, 'log-grep with leading dash failed')
			lgv.back()

			vim.ui.input = function(_, cb)
				cb '-dashflag'
			end
			commands.run(v, 'log-pickaxe')
			local lpv = views.buffers[api.nvim_get_current_buf()]
			assert(lpv.rows[1] and lpv.rows[1].oid == c2, 'log-pickaxe with leading dash failed')
			lpv.back()

			vim.ui.input = function(_, cb)
				cb '-no-such-author'
			end
			commands.run(v, 'log-author')
			local lav = views.buffers[api.nvim_get_current_buf()]
			assert(lav.title == 'Log')
			lav.back()

			-- 13. Recent 30 commits in $revision picker
			vim.ui.select = function(items, opts, cb)
				assert(opts.format_item, 'Expected format_item on ref picker')
				local picked
				for _, item in ipairs(items) do
					if type(item) == 'string' and item:find(c1, 1, true) then
						assert(opts.format_item(item):find('initial commit', 1, true))
						picked = item
						break
					end
				end
				assert(picked, 'Recent commit missing from revision picker')
				cb(picked)
			end
			commands.run(v, 'show-commit')
			local rev_view = views.buffers[api.nvim_get_current_buf()]
			assert(rev_view.title == 'Revision' and rev_view.rev == c1)
			rev_view.back()

			-- 14. Shell-style git-command (literal_pathspecs=false), JSON fallback, bisect-run multi-token, and Process r replay
			vim.ui.input = function(opts, cb)
				assert(opts.prompt:find('Git command: git ', 1, true))
				cb 'ls-files -- src/*.lua'
			end
			vim.ui.select = function(_, _, cb)
				cb 'Run'
			end
			commands.run(v, 'git-command')
			local out_view = views.buffers[api.nvim_get_current_buf()]
			assert(out_view.title == 'Output' and find_line('src/a.lua', out_view.buf))
			out_view.back()

			-- JSON fallback on git-command
			vim.ui.input = function(_, cb)
				cb '["status","-s"]'
			end
			commands.run(v, 'git-command')
			local out_json = views.buffers[api.nvim_get_current_buf()]
			assert(out_json.title == 'Output')
			out_json.back()

			-- bisect-run multi-token command via split_args
			local orig_git_bisect = jobs.git
			local captured_bisect
			jobs.git = function(r_arg, gargs, gopts)
				if gargs[1] == 'bisect' then
					captured_bisect = vim.deepcopy(gargs)
					return { code = 0, stdout = '', stderr = '' }
				end
				return orig_git_bisect(r_arg, gargs, gopts)
			end
			vim.ui.input = function(_, cb)
				cb 'sh -c "test -f src/a.lua"'
			end
			vim.ui.select = function(_, opts, cb)
				assert(opts.prompt:find('bisect run sh -c test -f src/a.lua', 1, true), opts.prompt)
				cb 'Run'
			end
			commands.run(v, 'bisect-run')
			jobs.git = orig_git_bisect
			assert(
				vim.deep_equal(captured_bisect, { 'bisect', 'run', 'sh', '-c', 'test -f src/a.lua' }),
				vim.inspect(captured_bisect)
			)

			-- Process r replay (shell-style and JSON fallback)
			inspect.process(repo)
			local proc_buf = api.nvim_get_current_buf()
			assert(find_line('FINISHED', proc_buf))
			local replay_i = assert(find_line('status -s', proc_buf) or find_line('ls-files', proc_buf))
			api.nvim_win_set_cursor(0, { replay_i, 0 })
			vim.ui.input = function(opts, cb)
				assert(opts.prompt:find('Review Git command:', 1, true))
				cb 'commit --allow-empty -m "replayed shell"'
			end
			vim.ui.select = function(_, _, cb)
				cb 'Run'
			end
			keys 'r'
			wait(function()
				return git(work, 'log', '-1', '--format=%s') == 'replayed shell'
			end, 'Process r shell-style replay failed')
			vim.ui.input = function(_, cb)
				cb '["commit","--allow-empty","-m","replayed json"]'
			end
			keys 'r'
			wait(function()
				return git(work, 'log', '-1', '--format=%s') == 'replayed json'
			end, 'Process r JSON replay failed')
			keys 'q'

			-- 15. sparse-edit-patterns acwrite buffer
			commands.run(v, 'sparse-edit-patterns')
			local sp_buf = api.nvim_get_current_buf()
			assert(vim.bo[sp_buf].buftype == 'acwrite' and vim.wo.winbar ~= '')
			api.nvim_buf_set_lines(sp_buf, 0, -1, false, { 'src' })
			vim.cmd.write()
			wait(function()
				return not vim.bo[sp_buf].modified
			end, 'sparse-edit-patterns write did not finish')
			assert(git(work, 'sparse-checkout', 'list') == 'src')
			keys 'q'
			git(work, 'sparse-checkout', 'disable')

			-- 16. Cursor-aware multi-target ignore & show-commit-removing-file
			local global_ignore = root .. '/global_ignore'
			git(work, 'config', 'core.excludesFile', global_ignore)
			local v_sub = { repo = repo, path = 'sub/demo.log' }
			local function test_ignore(target_match, pattern_pick)
				vim.ui.select = function(items, _, cb)
					for _, item in ipairs(items) do
						local label = type(item) == 'table' and item.label or item
						if label:find(target_match, 1, true) then
							return cb(item)
						end
						if item == pattern_pick then
							return cb(item)
						end
					end
					error('Missing ignore choice: ' .. target_match .. ' / ' .. pattern_pick)
				end
				commands.run(v_sub, 'ignore')
			end
			test_ignore('.gitignore', '*.log')
			assert(vim.fn.readfile(work .. '/.gitignore')[1] == '*.log')
			test_ignore('sub/.gitignore', '/demo.log')
			assert(vim.fn.readfile(work .. '/sub/.gitignore')[1] == '/demo.log')
			test_ignore('.git/info/exclude', '/sub/demo.log')
			assert(table.concat(vim.fn.readfile(work .. '/.git/info/exclude'), '\n'):find('/sub/demo.log', 1, true))
			test_ignore('Global (', '*.log')
			assert(vim.fn.readfile(global_ignore)[1] == '*.log')

			-- Cursor-aware show-commit-removing-file + blank fallback from deleted history
			local v_del = { repo = repo, path = 'removed.txt' }
			vim.ui.input = function(opts, cb)
				assert(opts.default == 'removed.txt', 'Expected prefilled removed path')
				cb(opts.default)
			end
			commands.run(v_del, 'show-commit-removing-file')
			local del_rev = views.buffers[api.nvim_get_current_buf()]
			assert(del_rev.title == 'Revision' and del_rev.rev == c2)
			del_rev.back()

			vim.ui.select = function(items, _, cb)
				assert(vim.list_contains(items, 'removed.txt'))
				cb 'removed.txt'
			end
			commands.run(v, 'show-commit-removing-file')
			local del_rev2 = views.buffers[api.nvim_get_current_buf()]
			assert(del_rev2.title == 'Revision' and del_rev2.rev == c2)
			del_rev2.back()

			-- 17. branch.checkout DWIM remote-tracking local branch creation + collision handling
			vim.ui.select = function(items, _, cb)
				assert(vim.list_contains(items, 'Create local tracking branch feature'))
				cb 'Create local tracking branch feature'
			end
			branch_mod.checkout(repo, 'refs/remotes/origin/feature')
			assert(git(work, 'symbolic-ref', '--short', 'HEAD') == 'feature')
			assert(git(work, 'rev-parse', '--abbrev-ref', '@{upstream}') == 'origin/feature')

			-- Collision: feature already exists locally -> create branch with new name
			git(work, 'switch', '-q', 'main')
			vim.ui.select = function(items, _, cb)
				assert(vim.list_contains(items, 'Create branch with new name...'))
				cb 'Create branch with new name...'
			end
			vim.ui.input = function(_, cb)
				cb 'feature-copy'
			end
			branch_mod.checkout(repo, 'refs/remotes/origin/feature')
			assert(git(work, 'symbolic-ref', '--short', 'HEAD') == 'feature-copy')
			assert(git(work, 'rev-parse', '--abbrev-ref', '@{upstream}') == 'origin/feature')

			-- 18. init.lua clone --depth= / --branch= dedupe
			local clone_dest = root .. '/deduped_clone'
			local clone_steps = { 'Set depth', 'Set depth', 'Set branch', 'Set branch', 'Clone now' }
			local clone_inputs = {
				origin_url = root .. '/origin.git',
				dest = clone_dest,
				depths = { '2', '1' },
				branches = { 'feature', 'main' },
			}
			local input_seq = { clone_inputs.origin_url, clone_inputs.dest, '2', '1', 'feature', 'main' }
			vim.ui.select = function(items, _, cb)
				local want = table.remove(clone_steps, 1)
				assert(vim.list_contains(items, want), vim.inspect { want, items })
				cb(want)
			end
			vim.ui.input = function(_, cb)
				cb(table.remove(input_seq, 1))
			end
			require('better_git').create 'clone'
			assert(#clone_steps == 0 and #input_seq == 0)
			local clone_hist = jobs.history { common = clone_dest }
			assert(#clone_hist > 0 and clone_hist[1].command:find('--depth=1', 1, true), clone_hist[1].command)
			assert(not clone_hist[1].command:find('--depth=2', 1, true), clone_hist[1].command)
			assert(clone_hist[1].command:find('--branch=main', 1, true), clone_hist[1].command)
			assert(not clone_hist[1].command:find('--branch=feature', 1, true), clone_hist[1].command)

			-- 19. Milestone 3b — Direct Actions Across All Views
			require('better_git').setup()
			local refs_mod = require 'better_git.refs'
			local rev_mod = require 'better_git.revision'

			local function with_error_capture(fn)
				local errors = {}
				local orig_notify = vim.notify
				vim.notify = function(msg, lvl)
					if lvl == vim.log.levels.ERROR then
						table.insert(errors, tostring(msg))
					end
				end
				local ok_call, call_err = pcall(fn, errors)
				vim.notify = orig_notify
				assert(ok_call, call_err)
				return errors
			end

			local m3_root = root .. '/m3b'
			vim.fn.mkdir(m3_root, 'p')
			git(m3_root, 'init', '--bare', '-b', 'main', 'submod.git')
			git(m3_root, 'clone', '-q', 'submod.git', 'submod_src')
			local sm_src = m3_root .. '/submod_src'
			git(sm_src, 'config', 'user.name', 'Menu Tester')
			git(sm_src, 'config', 'user.email', 'menu@example.test')
			vim.fn.writefile({ 'sub v1' }, sm_src .. '/sub.txt')
			git(sm_src, 'add', 'sub.txt')
			git(sm_src, 'commit', '-qm', 'sub init')
			git(sm_src, 'push', '-qu', 'origin', 'main')

			git(m3_root, 'init', '-q', '-b', 'main', 'repo')
			local m3 = m3_root .. '/repo'
			git(m3, 'config', 'user.name', 'Menu Tester')
			git(m3, 'config', 'user.email', 'menu@example.test')
			git(m3, 'config', 'commit.gpgsign', 'false')
			git(m3, 'config', 'protocol.file.allow', 'always')
			vim.fn.mkdir(m3 .. '/src', 'p')
			vim.fn.mkdir(m3 .. '/dir', 'p')
			local base_lines = {}
			for idx = 1, 20 do
				base_lines[idx] = 'line ' .. idx
			end
			base_lines[6] = '  keep_ws'
			vim.fn.writefile(base_lines, m3 .. '/src/a.lua')
			vim.fn.writefile({ 'space file line 1', 'space file line 2' }, m3 .. '/dir/space file.lua')
			vim.fn.writefile({ 'other 1' }, m3 .. '/other.txt')
			vim.fn.writefile({ 'rename old 1', 'rename old 2' }, m3 .. '/old_name.lua')
			git(m3, 'add', '.')
			git(m3, 'commit', '-qm', 'm3 base')
			local m3_c1 = git(m3, 'rev-parse', 'HEAD')

			git(m3, 'mv', 'old_name.lua', 'new_name.lua')
			vim.fn.writefile({ 'rename new 1', 'rename old 2' }, m3 .. '/new_name.lua')
			vim.fn.writefile({ 'other 1', 'other 2' }, m3 .. '/other.txt')
			git(m3, 'add', '.')
			git(m3, 'commit', '-qm', 'm3 second')
			local m3_c2 = git(m3, 'rev-parse', 'HEAD')
			git(m3, 'branch', 'topic-ref', m3_c1)
			git(m3, 'tag', 'v1.2.3', m3_c2)
			local m3_repo = assert(status.discover(m3))

			-- 19a. Uniform prefix bindings & operands across Log, References, Revision, Diff
			do
				-- Log: m toggles margin (does not open Merge), b opens Branch menu and offers cursor OID
				local lv = inspect.log(m3_repo, {})
				local c1_line = assert(find_line(m3_c1:sub(1, 10), lv.buf))
				api.nvim_win_set_cursor(0, { c1_line, 0 })
				keys 'm'
				assert(
					vim.bo.filetype == 'bettergit' and lv.margin_options.margin == false,
					'Log m did not toggle margin'
				)
				keys 'm'
				assert(lv.margin_options.margin == true)
				local picked_rev_items
				vim.ui.select = function(items, opts, cb)
					if opts.prompt:find('Choose revision', 1, true) then
						picked_rev_items = items
						cb(items[1])
					else
						cb(nil)
					end
				end
				vim.ui.input = function(_, cb)
					cb 'from-log'
				end
				keys 'bn'
				wait(function()
					return picked_rev_items ~= nil and git(m3, 'branch', '--list', 'from-log') ~= ''
				end, 'Log b -> branch-create did not work on cursor OID')
				assert(picked_rev_items[1] == m3_c1, 'Expected cursor OID first, got ' .. tostring(picked_rev_items[1]))
				git(m3, 'branch', '-D', 'from-log')
				lv.back()

				-- References: f/l/d keep local behavior; b/t pre-offer stripped branch/tag name; c opens Commit menu
				local rv = refs_mod.open({ repo = m3_repo }, 'HEAD', 'Hidden')
				-- f filters locally (collides with Fetch), l opens Log, d opens Diff
				vim.ui.input = function(_, cb)
					cb 'topic-ref'
				end
				keys 'f'
				wait(function()
					return find_line('refs/heads/topic-ref', rv.buf) and not find_line('refs/tags/v1.2.3', rv.buf)
				end, 'Refs f local filter failed')
				vim.ui.input = function(_, cb)
					cb ''
				end
				keys 'f'
				wait(function()
					return find_line('refs/tags/v1.2.3', rv.buf)
				end, 'Refs f clear failed')

				local topic_row = assert(find_line('refs/heads/topic-ref', rv.buf))
				api.nvim_win_set_cursor(0, { topic_row, 0 })
				keys 'l'
				wait(function()
					local cur = views.buffers[api.nvim_get_current_buf()]
					return cur and cur.title == 'Log' and cur.rows[1] and cur.rows[1].oid == m3_c1
				end, 'Refs l did not open branch log')
				views.buffers[api.nvim_get_current_buf()].back()
				assert(api.nvim_get_current_buf() == rv.buf)

				keys 'd'
				wait(function()
					local cur = views.buffers[api.nvim_get_current_buf()]
					return cur and cur.title == 'Diff'
				end, 'Refs d did not open diff')
				views.buffers[api.nvim_get_current_buf()].back()

				api.nvim_win_set_cursor(0, { topic_row, 0 })
				local branch_items
				vim.ui.select = function(items, opts, cb)
					if opts.prompt:find('Choose branch', 1, true) then
						branch_items = items
						cb(items[1])
					elseif vim.list_contains(items, 'Run') then
						cb 'Run'
					end
				end
				keys 'bk'
				wait(function()
					return branch_items ~= nil and git(m3, 'branch', '--list', 'topic-ref') == ''
				end, 'Refs b k did not delete branch with pre-stripped initial')
				assert(
					branch_items[1] == 'topic-ref',
					'Expected stripped branch name first, got ' .. tostring(branch_items[1])
				)

				local tag_row = assert(find_line('refs/tags/v1.2.3', rv.buf))
				api.nvim_win_set_cursor(0, { tag_row, 0 })
				local tag_items
				vim.ui.select = function(items, opts, cb)
					if opts.prompt:find('Choose tag', 1, true) then
						tag_items = items
						cb(items[1])
					elseif vim.list_contains(items, 'Run') then
						cb 'Run'
					end
				end
				keys 'tk'
				wait(function()
					return tag_items ~= nil and git(m3, 'tag', '-l', 'v1.2.3') == ''
				end, 'Refs t k did not delete tag with pre-stripped initial')
				assert(tag_items[1] == 'v1.2.3', 'Expected stripped tag name first, got ' .. tostring(tag_items[1]))

				-- c opens Commit menu from References
				keys 'c'
				assert(vim.bo.filetype == 'bettergitmenu' and find_line('commit-create', 0))
				keys '<Esc>'
				rv.back()

				-- Revision: a/R/Y/p remain intact while b/t/r menus open and pre-offer v.rev
				local revv = rev_mod.open(m3_repo, m3_c2)
				vim.fn.setreg('"', '')
				api.nvim_win_set_cursor(0, { assert(find_line('other.txt', revv.buf)), 0 })
				keys 'Y'
				wait(function()
					return vim.fn.getreg('"'):find('+other 2', 1, true)
				end, 'Revision Y failed')
				keys 'b'
				assert(vim.bo.filetype == 'bettergitmenu' and find_line('branch-create', 0))
				keys '<Esc>'
				keys 't'
				assert(vim.bo.filetype == 'bettergitmenu' and find_line('tag-create', 0))
				keys '<Esc>'
				keys 'r'
				assert(vim.bo.filetype == 'bettergitmenu' and find_line('rebase-onto', 0))
				keys '<Esc>'
				local rev_items
				vim.ui.input = function(_, cb)
					cb 'rev-branch'
				end
				vim.ui.select = function(items, opts, cb)
					if opts.prompt:find('Choose revision', 1, true) then
						rev_items = items
						cb(items[1])
					end
				end
				keys 'bn'
				wait(function()
					return rev_items ~= nil and git(m3, 'branch', '--list', 'rev-branch') ~= ''
				end, 'Revision b n did not use v.rev')
				assert(rev_items[1] == m3_c2)
				git(m3, 'branch', '-D', 'rev-branch')
				revv.back()
			end

			-- 19b. Status +/-/0 diff context, w ignore-whitespace, and -w guard + recovery
			do
				local ed_lines = vim.list_slice(base_lines)
				ed_lines[2] = 'line 2 edited'
				ed_lines[6] = 'keep_ws' -- whitespace-only change
				ed_lines[14] = 'line 14 edited'
				vim.fn.writefile(ed_lines, m3 .. '/src/a.lua')

				local sv = status.open(assert(status.discover(m3)))
				wait(function()
					return find_line('src/a.lua', sv.buf)
				end, 'Status did not show src/a.lua')
				api.nvim_win_set_cursor(0, { assert(find_line('src/a.lua', sv.buf)), 0 })
				keys '<Tab>'
				wait(function()
					return find_line('+line 2 edited', sv.buf) and find_line('+line 14 edited', sv.buf)
				end, 'Status did not expand src/a.lua')

				-- Count initial hunks at -U3 (line 2 & line 6 form hunk 1, line 14 forms hunk 2)
				local function count_hunks(buf)
					local n = 0
					for _, l in ipairs(api.nvim_buf_get_lines(buf, 0, -1, false)) do
						if l:find('@@', 1, true) then
							n = n + 1
						end
					end
					return n
				end
				assert(count_hunks(sv.buf) == 2, 'Expected 2 hunks at -U3')

				-- + expands context to -U6, merging the two hunks into 1
				keys '+'
				wait(function()
					return sv.context == 6 and find_line('Diff       -U6', sv.buf) and count_hunks(sv.buf) == 1
				end, '+ did not increase context and re-render')

				-- 0 resets context to 3
				keys '0'
				wait(function()
					return sv.context == 3 and not find_line('Diff       ', sv.buf) and count_hunks(sv.buf) == 2
				end, '0 did not reset context to 3')

				-- - reduces context to 0 (line 2, line 6, line 11 become 3 separate hunks)
				keys '-'
				wait(function()
					return sv.context == 0 and find_line('Diff       -U0', sv.buf) and count_hunks(sv.buf) == 3
				end, '- did not reduce context to 0')

				-- Staging a hunk at -U0 works cleanly via --unidiff-zero
				local hunk1_row = assert(find_line('@@', sv.buf))
				api.nvim_win_set_cursor(0, { hunk1_row, 0 })
				keys 's'
				wait(function()
					return find_line('Staged (1)', sv.buf)
				end, 'Staging hunk at -U0 failed')
				assert(git(m3, 'show', ':src/a.lua'):find('line 2 edited', 1, true))
				-- Unstage back
				git(m3, 'reset', '-q', 'HEAD', '--', 'src/a.lua')
				status.refresh(sv)
				wait(function()
					return not find_line('Staged (1)', sv.buf)
				end, 'Unstage did not clear Staged section')
				keys '0'
				wait(function()
					return sv.context == 3 and count_hunks(sv.buf) == 2
				end, '0 did not restore 2 hunks')

				-- w toggles ignore-whitespace: hides keep_ws change & blocks partial/patch mutations
				keys 'w'
				wait(function()
					return sv.ignore_whitespace
						and find_line('Diff       -w', sv.buf)
						and not find_line('+keep_ws', sv.buf)
				end, 'w did not hide whitespace-only diff')

				local errs = with_error_capture(function(errors)
					local add2 = assert(find_line('+line 2 edited', sv.buf))
					api.nvim_win_set_cursor(0, { add2, 0 })
					keys 's'
					wait(function()
						return #errors >= 1
					end, 'Hunk stage was not blocked under -w')
					assert(errors[#errors]:find('Disable ignore-whitespace (w)', 1, true), errors[#errors])
				end)
				assert(#errs >= 1)

				-- Whole-file stage works under -w, and Staged discard / apply / reverse are blocked under -w
				local unstaged_file = assert(find_line('M  src/a.lua', sv.buf))
				api.nvim_win_set_cursor(0, { unstaged_file, 0 })
				keys 's'
				wait(function()
					return find_line('Staged (1)', sv.buf)
				end, 'Whole-file stage failed under -w')

				local errs2 = with_error_capture(function(errors)
					local staged_file = assert(find_line('M  src/a.lua', sv.buf))
					api.nvim_win_set_cursor(0, { staged_file, 0 })
					keys 'x'
					wait(function()
						return #errors >= 1
					end, 'Staged file discard was not blocked under -w')
					assert(errors[#errors]:find('Disable ignore-whitespace (w)', 1, true))
					keys 'a'
					wait(function()
						return #errors >= 2
					end, 'Staged file apply was not blocked under -w')
					assert(errors[#errors]:find('Disable ignore-whitespace (w)', 1, true))
					keys 'R'
					wait(function()
						return #errors >= 3
					end, 'Staged file reverse was not blocked under -w')
					assert(errors[#errors]:find('Disable ignore-whitespace (w)', 1, true))
				end)
				assert(#errs2 >= 3)

				-- Whole-file unstage works under -w
				api.nvim_win_set_cursor(0, { assert(find_line('M  src/a.lua', sv.buf)), 0 })
				keys 'u'
				wait(function()
					return not find_line('Staged (1)', sv.buf)
				end, 'Whole-file unstage failed under -w')

				-- Toggle w off and verify hunk staging recovers cleanly
				keys 'w'
				wait(function()
					return not sv.ignore_whitespace and find_line('+keep_ws', sv.buf)
				end, 'Toggling w off did not restore whitespace diff')
				api.nvim_win_set_cursor(0, { assert(find_line('+line 2 edited', sv.buf)), 0 })
				keys 's'
				wait(function()
					return find_line('Staged (1)', sv.buf)
				end, 'Hunk stage did not recover after disabling -w')

				sv.back()
				git(m3, 'reset', '--hard', '-q', 'HEAD')
			end

			-- 19c. Status Stashes direct a/p/x + z menu integration
			do
				vim.fn.writefile({ 'stash one' }, m3 .. '/other.txt')
				git(m3, 'stash', 'push', '-qm', 'older stash')
				vim.fn.writefile({ 'stash two' }, m3 .. '/other.txt')
				git(m3, 'stash', 'push', '-qm', 'newer stash')

				local sv = status.open(assert(status.discover(m3)))
				wait(function()
					return find_line('Stashes (2)', sv.buf)
				end, 'Missing Stashes (2)')
				api.nvim_win_set_cursor(0, { assert(find_line('Stashes (2)', sv.buf)), 0 })
				keys '<Tab>'
				wait(function()
					return find_line('stash@{1}', sv.buf)
				end, 'Status stash@{1} did not expand')

				-- z v on stash@{1} directly opens Revision for older stash without Stash chooser
				api.nvim_win_set_cursor(0, { assert(find_line('stash@{1}', sv.buf)), 0 })
				keys 'zv'
				wait(function()
					local cur = views.buffers[api.nvim_get_current_buf()]
					return cur and cur.title == 'Revision' and find_line('older stash', cur.buf)
				end, 'z v on Status stash row did not open older stash revision')
				views.buffers[api.nvim_get_current_buf()].back()

				-- a applies stash@{1} without dropping it
				api.nvim_win_set_cursor(0, { assert(find_line('stash@{1}', sv.buf)), 0 })
				keys 'a'
				wait(function()
					return not jobs.is_locked(m3_repo)
						and vim.fn.readfile(m3 .. '/other.txt')[1] == 'stash one'
						and find_line('Unstaged (1)', sv.buf)
				end, 'Status stash a did not apply stash@{1}')
				assert(git(m3, 'stash', 'list'):find('stash@{1}', 1, true), 'a should keep stash')
				git(m3, 'reset', '--hard', '-q', 'HEAD')
				status.refresh(sv)
				wait(function()
					return not find_line('Unstaged (', sv.buf)
				end, 'Reset did not clear Unstaged after apply')

				-- p pops stash@{1}
				api.nvim_win_set_cursor(0, { assert(find_line('stash@{1}', sv.buf)), 0 })
				keys 'p'
				wait(function()
					return not jobs.is_locked(m3_repo)
						and vim.fn.readfile(m3 .. '/other.txt')[1] == 'stash one'
						and not find_line('stash@{1}', sv.buf)
				end, 'Status stash p did not pop stash@{1}')
				git(m3, 'reset', '--hard', '-q', 'HEAD')
				status.refresh(sv)
				wait(function()
					return not find_line('Unstaged (', sv.buf)
				end, 'Reset did not clear Unstaged after pop')

				-- x drops stash@{0} with confirmation
				vim.ui.select = function(items, opts, cb)
					assert(opts.prompt:find('Drop stash@{0}', 1, true) and vim.list_contains(items, 'Confirm'))
					cb 'Confirm'
				end
				api.nvim_win_set_cursor(0, { assert(find_line('stash@{0}', sv.buf)), 0 })
				keys 'x'
				wait(function()
					return not jobs.is_locked(m3_repo)
						and not find_line('Stashes (', sv.buf)
						and git(m3, 'stash', 'list') == ''
				end, 'Status stash x did not drop stash@{0}')
				sv.back()
			end

			-- 19d. Diff view: <Tab> fold persistence, ]s/[s, <CR>/o/O, multi-path f, direct s/u/x/a/R + guards
			do
				local ed_a = vim.list_slice(base_lines)
				ed_a[2] = 'diff line 2'
				ed_a[14] = 'diff line 14'
				vim.fn.writefile(ed_a, m3 .. '/src/a.lua')
				vim.fn.writefile({ 'space file line 1', 'space file edited' }, m3 .. '/dir/space file.lua')
				vim.fn.writefile({ 'other 1', 'other 2', 'other 3' }, m3 .. '/other.txt')

				local dv = diff_mod.open(assert(status.discover(m3)), { 'diff' })
				assert(find_line('v Diffstat', dv.buf))
				assert(find_line('src/a.lua', dv.buf))
				assert(find_line('dir/space file.lua |', dv.buf))
				assert(find_line('other.txt', dv.buf))

				-- ]s / [s navigation across Diffstat, diff --git, and @@ hunks
				api.nvim_win_set_cursor(0, { 1, 0 })
				keys ']s'
				assert(api.nvim_get_current_line():find('Diffstat', 1, true), 'First ]s should land on Diffstat')
				keys ']s'
				assert(api.nvim_get_current_line():find('diff --git', 1, true), 'Second ]s should land on first file')
				local first_file_line = api.nvim_win_get_cursor(0)[1]
				keys ']s'
				assert(
					api.nvim_get_current_line():find('diff --git', 1, true)
						and api.nvim_win_get_cursor(0)[1] > first_file_line,
					'Third ]s should jump to second file'
				)
				keys '[s'
				assert(api.nvim_win_get_cursor(0)[1] == first_file_line, '[s did not jump back to first file')

				-- Jump into hunk 1 of src/a.lua and use ]s / [s across sibling hunks
				local a_hdr = assert(find_line('diff --git a/src/a.lua', dv.buf))
				local h1
				for i = a_hdr + 1, api.nvim_buf_line_count(dv.buf) do
					if api.nvim_buf_get_lines(dv.buf, i - 1, i, false)[1]:find('@@', 1, true) then
						h1 = i
						break
					end
				end
				assert(h1)
				api.nvim_win_set_cursor(0, { h1 + 1, 0 })
				keys ']s'
				assert(api.nvim_get_current_line():find('@@', 1, true) and api.nvim_win_get_cursor(0)[1] > h1)
				keys '[s'
				assert(api.nvim_win_get_cursor(0)[1] == h1)

				-- <Tab> folds hunk, file, and Diffstat, and persists across refresh (gr)
				keys '<Tab>'
				assert(not find_line('+diff line 2', dv.buf), 'Hunk did not fold')
				keys '<Tab>'
				assert(find_line('+diff line 2', dv.buf), 'Hunk did not unfold')
				local other_hdr = assert(find_line('diff --git a/other.txt', dv.buf))
				api.nvim_win_set_cursor(0, { other_hdr, 0 })
				keys '<Tab>'
				assert(not find_line('+other 3', dv.buf), 'File did not fold')
				keys 'gr'
				assert(not find_line('+other 3', dv.buf), 'Folded file did not persist across refresh')
				api.nvim_win_set_cursor(0, { assert(find_line('> diff --git a/other.txt', dv.buf)), 0 })
				keys '<Tab>'
				assert(find_line('+other 3', dv.buf), 'File did not unfold')

				-- <Tab> folds Diffstat too
				local ds_hdr = assert(find_line('v Diffstat', dv.buf))
				api.nvim_win_set_cursor(0, { ds_hdr, 0 })
				keys '<Tab>'
				assert(find_line('> Diffstat', dv.buf) and not find_line('dir/space file.lua |', dv.buf))
				keys '<Tab>'
				assert(find_line('v Diffstat', dv.buf) and find_line('dir/space file.lua |', dv.buf))

				-- + / - / 0 adjust context in Diff view
				keys '+'
				wait(function()
					return dv.rows[1].text:find('--unified=6', 1, true)
				end, 'Diff + did not set --unified=6')
				keys '-'
				wait(function()
					return dv.rows[1].text:find('--unified=3', 1, true)
				end, 'Diff - did not set --unified=3')
				keys '-'
				wait(function()
					return dv.rows[1].text:find('--unified=0', 1, true)
				end, 'Diff - did not set --unified=0')
				keys '0'
				wait(function()
					return dv.rows[1].text:find('--unified=3', 1, true)
				end, 'Diff 0 did not reset --unified=3')

				-- Diffstat <CR> jumps to file section in Diff buffer
				local stat_space = assert(find_line('dir/space file.lua |', dv.buf))
				api.nvim_win_set_cursor(0, { stat_space, 0 })
				keys '<CR>'
				assert(api.nvim_get_current_line():find('diff --git a/dir/space file.lua', 1, true))

				-- <CR> / o / O on patch content line jumps to exact worktree target line
				local sp_add = assert(find_line('+space file edited', dv.buf))
				api.nvim_win_set_cursor(0, { sp_add, 0 })
				keys 'o'
				assert(
					vim.fs.basename(api.nvim_buf_get_name(0)) == 'space file.lua'
						and api.nvim_win_get_cursor(0)[1] == 2,
					'o did not jump to exact target line 2'
				)
				vim.cmd.close { bang = true }
				assert(api.nvim_get_current_buf() == dv.buf)
				keys 'O'
				assert(
					#api.nvim_list_tabpages() == 2
						and vim.fs.basename(api.nvim_buf_get_name(0)) == 'space file.lua'
						and api.nvim_win_get_cursor(0)[1] == 2
				)
				vim.cmd.tabclose { bang = true }

				-- Multi-path f filter using jobs.split_args
				vim.ui.input = function(opts, cb)
					assert(opts.prompt:find('Filter by path(s)', 1, true))
					cb 'src/a.lua "dir/space file.lua"'
				end
				keys 'f'
				wait(function()
					return find_line('src/a.lua', dv.buf)
						and find_line('dir/space file.lua |', dv.buf)
						and not find_line('other.txt', dv.buf)
				end, 'Multi-path f filter failed')

				-- Direct prefix binding c/b on Diff view works while f/w/+/-/0 keep local behavior
				keys 'c'
				assert(vim.bo.filetype == 'bettergitmenu' and find_line('commit-create', 0))
				keys '<Esc>'
				keys 'b'
				assert(vim.bo.filetype == 'bettergitmenu' and find_line('branch-create', 0))
				keys '<Esc>'

				-- Clear f filter with empty input
				vim.ui.input = function(opts, cb)
					assert(opts.default:find('space file.lua', 1, true))
					cb ''
				end
				keys 'f'
				wait(function()
					return find_line('other.txt', dv.buf)
				end, 'Clearing f filter failed')

				-- Guard: w (word-diff) blocks s/u/x/a/R
				keys 'w'
				wait(function()
					return find_line('{+diff+} line 2', dv.buf)
				end, 'Diff w did not enter word-diff')
				local wd_errs = with_error_capture(function(errors)
					api.nvim_win_set_cursor(0, { assert(find_line('{+diff+} line 2', dv.buf)), 0 })
					keys 's'
					wait(function()
						return #errors >= 1
					end, 'Word-diff stage was not blocked')
					assert(errors[#errors]:find('Disable word-diff', 1, true))
				end)
				assert(#wd_errs >= 1)
				keys 'ww' -- cycle word -> plain -> inline
				wait(function()
					return find_line('+diff line 2', dv.buf)
				end, 'Diff ww did not exit word-diff')

				-- Guard: u is refused on unstaged diff
				local u_errs = with_error_capture(function(errors)
					api.nvim_win_set_cursor(0, { assert(find_line('+diff line 2', dv.buf)), 0 })
					keys 'u'
					wait(function()
						return #errors >= 1
					end, 'Unstage was not blocked on unstaged diff')
					assert(errors[#errors]:find('staged diffs', 1, true))
				end)
				assert(#u_errs >= 1)

				-- Stage Visual line selection (+diff line 2) and hunk (+diff line 14) directly in unstaged Diff
				api.nvim_win_set_cursor(0, { assert(find_line('+diff line 2', dv.buf)), 0 })
				keys 'Vs'
				wait(function()
					return not jobs.is_locked(m3_repo)
						and not find_line('+diff line 2', dv.buf)
						and git(m3, 'show', ':src/a.lua'):find('diff line 2', 1, true)
				end, 'Visual line stage in Diff failed')

				api.nvim_win_set_cursor(0, { assert(find_line('+diff line 14', dv.buf)), 0 })
				keys 's'
				wait(function()
					return not jobs.is_locked(m3_repo)
						and not find_line('+diff line 14', dv.buf)
						and git(m3, 'show', ':src/a.lua'):find('diff line 14', 1, true)
				end, 'Hunk stage in Diff failed')

				-- Discard unstaged hunk (+other 3) directly in unstaged Diff
				vim.ui.select = function(items, _, cb)
					assert(vim.list_contains(items, 'Confirm'))
					cb 'Confirm'
				end
				api.nvim_win_set_cursor(0, { assert(find_line('+other 3', dv.buf)), 0 })
				keys 'x'
				wait(function()
					return not jobs.is_locked(m3_repo)
						and not find_line('+other 3', dv.buf)
						and #vim.fn.readfile(m3 .. '/other.txt') == 2
				end, 'Unstaged hunk discard in Diff failed')
				dv.back()

				-- Staged Diff: u unstages, x discards staged cleanly
				local sdv = diff_mod.open(assert(status.discover(m3)), { 'diff', '--cached' })
				api.nvim_win_set_cursor(0, { assert(find_line('+diff line 2', sdv.buf)), 0 })
				keys 'Vu'
				wait(function()
					return not jobs.is_locked(m3_repo)
						and not find_line('+diff line 2', sdv.buf)
						and not git(m3, 'show', ':src/a.lua'):find('diff line 2', 1, true)
				end, 'Visual line unstage in staged Diff failed')

				vim.ui.select = function(items, _, cb)
					assert(vim.list_contains(items, 'Confirm'))
					cb 'Confirm'
				end
				api.nvim_win_set_cursor(0, { assert(find_line('+diff line 14', sdv.buf)), 0 })
				keys 'x'
				wait(function()
					return not jobs.is_locked(m3_repo)
						and not find_line('+diff line 14', sdv.buf)
						and not git(m3, 'show', ':src/a.lua'):find('diff line 14', 1, true)
						and not table.concat(vim.fn.readfile(m3 .. '/src/a.lua'), '\n'):find('diff line 14', 1, true)
				end, 'Staged hunk discard in staged Diff failed')
				sdv.back()
				git(m3, 'reset', '--hard', '-q', 'HEAD')

				-- Commit range Diff: <CR> on - line of renamed file opens old commit blob; a/R apply & reverse cleanly
				local cdv = diff_mod.open(assert(status.discover(m3)), { 'diff', m3_c1 .. '..' .. m3_c2 })
				local del_ren = assert(find_line('-rename old 1', cdv.buf))
				api.nvim_win_set_cursor(0, { del_ren, 0 })
				keys '<CR>'
				wait(function()
					local cur = views.buffers[api.nvim_get_current_buf()]
					return cur and cur.title == 'Blob' and cur.path == 'old_name.lua' and cur.rev == m3_c1
				end, 'Commit diff - line on renamed file did not open old blob')
				views.buffers[api.nvim_get_current_buf()].back()

				-- R reverses hunk on other.txt (+other 2) from worktree, then a re-applies it
				vim.ui.select = function(items, _, cb)
					cb(vim.list_contains(items, 'Reverse') and 'Reverse' or 'Apply')
				end
				api.nvim_win_set_cursor(0, { assert(find_line('+other 2', cdv.buf)), 0 })
				keys 'R'
				wait(function()
					return not jobs.is_locked(m3_repo) and #vim.fn.readfile(m3 .. '/other.txt') == 1
				end, 'Diff R did not reverse commit hunk from worktree')
				keys 'a'
				wait(function()
					return not jobs.is_locked(m3_repo) and #vim.fn.readfile(m3 .. '/other.txt') == 2
				end, 'Diff a did not apply commit hunk to worktree')
				cdv.back()

				-- --stat-only Diff <CR> on diffstat row opens target file in current window
				local statv = diff_mod.open(assert(status.discover(m3)), { 'diff', '--stat', m3_c1 .. '..' .. m3_c2 })
				local stat_other = assert(find_line('other.txt', statv.buf))
				api.nvim_win_set_cursor(0, { stat_other, 0 })
				keys '<CR>'
				wait(function()
					return vim.fs.basename(api.nvim_buf_get_name(0)) == 'other.txt'
				end, 'Stat-only Diff <CR> did not open target file')
				api.nvim_buf_delete(api.nvim_get_current_buf(), { force = true })
				if api.nvim_buf_is_valid(statv.buf) then
					api.nvim_buf_delete(statv.buf, { force = true })
				end
			end

			-- 19e. Stashes view: gr, a, p, x, b
			do
				vim.fn.writefile({ 'sv1' }, m3 .. '/other.txt')
				git(m3, 'stash', 'push', '-qm', 'sview 1')
				vim.fn.writefile({ 'sv2' }, m3 .. '/other.txt')
				git(m3, 'stash', 'push', '-qm', 'sview 2')
				local stv = inspect.stashes(assert(status.discover(m3)))
				wait(function()
					return find_line('sview 2', stv.buf) and find_line('sview 1', stv.buf)
				end, 'Stashes view did not list initial stashes')
				-- Add a third stash externally and verify gr picks it up
				vim.fn.writefile({ 'sv3' }, m3 .. '/other.txt')
				git(m3, 'stash', 'push', '-qm', 'sview 3')
				keys 'gr'
				wait(function()
					return find_line('sview 3', stv.buf)
				end, 'Stashes gr did not refresh')

				-- a applies sview 3
				api.nvim_win_set_cursor(0, { assert(find_line('sview 3', stv.buf)), 0 })
				keys 'a'
				wait(function()
					return not jobs.is_locked(m3_repo) and vim.fn.readfile(m3 .. '/other.txt')[1] == 'sv3'
				end, 'Stashes a failed')
				git(m3, 'reset', '--hard', '-q', 'HEAD')

				-- p pops sview 3
				api.nvim_win_set_cursor(0, { assert(find_line('sview 3', stv.buf)), 0 })
				keys 'p'
				wait(function()
					return not jobs.is_locked(m3_repo)
						and vim.fn.readfile(m3 .. '/other.txt')[1] == 'sv3'
						and not find_line('sview 3', stv.buf)
				end, 'Stashes p failed')
				git(m3, 'reset', '--hard', '-q', 'HEAD')

				-- x drops sview 2
				vim.ui.select = function(items, _, cb)
					assert(vim.list_contains(items, 'Confirm'))
					cb 'Confirm'
				end
				api.nvim_win_set_cursor(0, { assert(find_line('sview 2', stv.buf)), 0 })
				keys 'x'
				wait(function()
					return not jobs.is_locked(m3_repo) and not find_line('sview 2', stv.buf)
				end, 'Stashes x failed')

				-- b branches from remaining stash sview 1
				vim.ui.input = function(_, cb)
					cb 'stash-branched'
				end
				api.nvim_win_set_cursor(0, { assert(find_line('sview 1', stv.buf)), 0 })
				keys 'b'
				wait(function()
					return not jobs.is_locked(m3_repo)
						and git(m3, 'symbolic-ref', '--short', 'HEAD') == 'stash-branched'
						and vim.fn.readfile(m3 .. '/other.txt')[1] == 'sv1'
						and git(m3, 'stash', 'list') == ''
				end, 'Stashes b failed')
				stv.back()
				git(m3, 'reset', '--hard', '-q', 'HEAD')
				git(m3, 'switch', '-q', 'main')
				git(m3, 'branch', '-D', 'stash-branched')
			end

			-- 19f. Worktrees view: gr, a, l, u, x, p
			do
				local wt_dir = m3_root .. '/wt_linked'
				local wt_gone = m3_root .. '/wt_gone'
				local wtv = inspect.worktrees(assert(status.discover(m3)))
				assert(find_line(m3, wtv.buf))

				vim.ui.select = function(items, _, cb)
					assert(vim.list_contains(items, 'New branch'))
					cb 'New branch'
				end
				local wt_inputs = { wt_dir, 'wt-branch', 'HEAD' }
				vim.ui.input = function(_, cb)
					cb(table.remove(wt_inputs, 1))
				end
				keys 'a'
				wait(function()
					return not jobs.is_locked(m3_repo)
						and #wt_inputs == 0
						and find_line(wt_dir, wtv.buf)
						and find_line('wt-branch', wtv.buf)
				end, 'Worktrees a failed')

				api.nvim_win_set_cursor(0, { assert(find_line(wt_dir, wtv.buf)), 0 })
				keys 'l'
				wait(function()
					return not jobs.is_locked(m3_repo) and find_line('[locked]', wtv.buf)
				end, 'Worktrees l failed')
				keys 'u'
				wait(function()
					return not jobs.is_locked(m3_repo) and not find_line('[locked]', wtv.buf)
				end, 'Worktrees u failed')

				vim.ui.select = function(items, _, cb)
					assert(vim.list_contains(items, 'Confirm'))
					cb 'Confirm'
				end
				keys 'x'
				wait(function()
					return not jobs.is_locked(m3_repo) and not find_line(wt_dir, wtv.buf)
				end, 'Worktrees x failed')

				-- Create a stale worktree externally, refresh via gr, then prune via p
				git(m3, 'worktree', 'add', '-b', 'wt-stale', wt_gone, 'HEAD')
				vim.fn.delete(wt_gone, 'rf')
				keys 'gr'
				wait(function()
					return find_line(wt_gone, wtv.buf) and find_line('[prunable]', wtv.buf)
				end, 'Worktrees gr did not show [prunable]')
				vim.ui.select = function(items, _, cb)
					assert(vim.list_contains(items, 'Confirm'))
					cb 'Confirm'
				end
				keys 'p'
				wait(function()
					return not jobs.is_locked(m3_repo) and not find_line(wt_gone, wtv.buf)
				end, 'Worktrees p failed')
				wtv.back()
				git(m3, 'branch', '-D', 'wt-branch', 'wt-stale')
			end

			-- 19g. Submodules view: d, i, u, s, f, gr, <CR>
			do
				git(
					m3,
					'-c',
					'protocol.file.allow=always',
					'submodule',
					'add',
					'-q',
					m3_root .. '/submod.git',
					'mods/sub'
				)
				git(m3, 'commit', '-qm', 'add submodule')
				local modv = inspect.modules(assert(status.discover(m3)))
				wait(function()
					return find_line('mods/sub', modv.buf) and find_line('recorded', modv.buf)
				end, 'Submodules view did not load recorded submodule')

				-- d deinits submodule
				vim.ui.select = function(items, _, cb)
					assert(vim.list_contains(items, 'Confirm'))
					cb 'Confirm'
				end
				api.nvim_win_set_cursor(0, { assert(find_line('mods/sub', modv.buf)), 0 })
				keys 'd'
				wait(function()
					return not jobs.is_locked(m3_repo) and find_line('uninitialized', modv.buf)
				end, 'Submodules d failed')

				-- i inits, u updates back to recorded
				keys 'i'
				wait(function()
					return not jobs.is_locked(m3_repo) and git(m3, 'config', '--get', 'submodule.mods/sub.url') ~= ''
				end, 'Submodules i failed')
				keys 'u'
				wait(function()
					return not jobs.is_locked(m3_repo) and find_line('recorded', modv.buf)
				end, 'Submodules u failed')

				-- s syncs
				git(m3, 'config', 'submodule.mods/sub.url', m3_root .. '/stale.git')
				keys 's'
				wait(function()
					return not jobs.is_locked(m3_repo)
						and git(m3, 'config', '--get', 'submodule.mods/sub.url'):find('submod.git', 1, true)
				end, 'Submodules s failed')
				-- Advance upstream submodule and f fetches it
				vim.fn.writefile({ 'sub v2' }, sm_src .. '/sub.txt')
				git(sm_src, 'add', 'sub.txt')
				git(sm_src, 'commit', '-qm', 'sub v2')
				git(sm_src, 'push', '-q', 'origin', 'main')
				local sub_upstream_tip = git(sm_src, 'rev-parse', 'HEAD')
				keys 'f'
				wait(function()
					return not jobs.is_locked { common = m3 .. '/mods/sub' }
						and git(m3 .. '/mods/sub', 'rev-parse', 'origin/main') == sub_upstream_tip
				end, 'Submodules f failed')

				-- gr refreshes (verifying dirty submodule badge) and <CR> opens submodule status
				vim.fn.writefile({ 'sub dirty' }, m3 .. '/mods/sub/sub.txt')
				keys 'gr'
				wait(function()
					return find_line('[modified]', modv.buf)
				end, 'Submodules gr did not refresh [modified]')
				keys '<CR>'
				wait(function()
					local cur = views.buffers[api.nvim_get_current_buf()]
					return cur and cur.title == 'Status' and cur.repo.root:find('mods/sub', 1, true)
				end, 'Submodules <CR> did not open submodule Status')
				views.buffers[api.nvim_get_current_buf()].back()
				modv.back()
				git(m3 .. '/mods/sub', 'reset', '--hard', '-q', 'HEAD')
			end
		end)
		done, failure = true, not ok and err
	end)
	wait(function()
		return done
	end, 'better_git_menus timed out')
	vim.fn.delete(root, 'rf')
	vim.fn.delete(state_home, 'rf')
	assert(not failure, failure)
end

local ok, err = xpcall(run_tests, debug.traceback)
if not ok then
	io.stderr:write(tostring(err) .. '\n')
	vim.cmd 'cquit 1'
end
print 'Better Git transient menus, options, inline config and operand safety passed'
