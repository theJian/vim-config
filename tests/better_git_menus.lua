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
