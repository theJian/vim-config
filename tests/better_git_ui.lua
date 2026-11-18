-- Run with an attached terminal: nvim -u NONE -i NONE -c 'luafile tests/better_git_ui.lua'
local api = vim.api
vim.opt.rtp:prepend(vim.fn.getcwd())
api.nvim_create_autocmd('VimEnter', {
	once = true,
	callback = function()
		require('better_git.jobs').start(function()
			local root = vim.fn.tempname()
			vim.fn.mkdir(root, 'p')
			local ok, err = pcall(function()
				assert(#api.nvim_list_uis() > 0, 'Attach a terminal for this fixture')
				local function git(...)
					local r = vim.system({ 'git', '-C', root, ... }):wait()
					assert(r.code == 0, r.stderr)
					return r.stdout
				end
				git('init', '-q')
				vim.fn.writefile({ 'one', 'two' }, root .. '/example')
				git('add', 'example')
				git('-c', 'user.name=Test', '-c', 'user.email=t@localhost', 'commit', '-qm', 'base')
				vim.fn.writefile({ 'one', 'selected', 'keep', 'two' }, root .. '/example')
				require('better_git').setup()
				vim.o.mouse = 'a'
				local function settle()
					coroutine.yield(function(done)
						vim.defer_fn(done, 60)
					end)
				end
				local function wait_for(fn)
					for _ = 1, 80 do
						settle()
						if fn() then
							return true
						end
					end
					return false
				end
				local function line(text)
					return vim.fn.search(text, 'nw')
				end
				local function keys(seq)
					api.nvim_feedkeys(vim.keycode(seq), 'mx', false)
				end
				vim.cmd('BetterGit status ' .. vim.fn.fnameescape(root))
				assert(wait_for(function()
					return line 'M  example' > 0
				end))
				local file = line 'M  example'
				local target = vim.fn.screenpos(api.nvim_get_current_win(), file, 3)
				api.nvim_input_mouse('left', 'press', '', 0, target.row - 1, target.col - 1)
				api.nvim_input_mouse('left', 'release', '', 0, target.row - 1, target.col - 1)
				assert(
					wait_for(function()
						return line '+selected' > 0
					end),
					'click did not expand file'
				)
				api.nvim_win_set_cursor(0, { line '+selected', 0 })
				keys 'Vs'
				assert(
					wait_for(function()
						return line 'Staged (1)' > 0
					end),
					'Visual stage failed'
				)
				assert(git('show', ':example') == 'one\nselected\ntwo\n')
				api.nvim_win_set_cursor(0, { line 'M  example', 0 })
				keys 'Es'
				assert(
					wait_for(function()
						return vim.bo.buftype == 'acwrite' and vim.wo.diff
					end),
					'Index comparison did not open'
				)
				keys 'q'
				assert(vim.bo.filetype == 'bettergit', 'Comparison did not return to status')
				keys 'c'
				assert(vim.bo.filetype == 'bettergitmenu')
				vim.cmd 'vertical resize 40'
				keys '-s'
				assert(line '\\[x\\] --signoff' > 0, 'option was not toggled')
				keys '<Esc>'
				keys '?'
				keys 'b'
				keys '<Esc>'
				assert(vim.bo.filetype == 'bettergitmenu' and line 'Actions' > 0, 'parent menu lost')
				keys '<Esc>'
				keys 'q'
				assert(vim.bo.filetype ~= 'bettergit', 'q failed to return to origin')
			end)
			vim.fn.delete(root, 'rf')
			if not ok then
				if vim.env.BETTER_GIT_TEST_REPORT then
					vim.fn.writefile({ tostring(err) }, vim.env.BETTER_GIT_TEST_REPORT)
				end
				vim.cmd 'cquit 1'
			else
				if vim.env.BETTER_GIT_TEST_REPORT then
					vim.fn.writefile({ 'PASS' }, vim.env.BETTER_GIT_TEST_REPORT)
				end
				vim.cmd 'qa!'
			end
		end)
	end,
})
