vim.api.nvim_create_autocmd('VimEnter', {
	once = true,
	callback = function()
		vim.schedule(function()
			local ok, err = pcall(function()
				assert(vim.v.errmsg == '', vim.v.errmsg)
				assert(vim.deep_equal(vim.opt.completeopt:get(), { 'fuzzy', 'menuone', 'noselect', 'popup' }))
				assert(package.loaded.better_statusline)
				assert(not package.loaded.lualine)
				assert(vim.o.statusline:find('better_statusline', 1, true))
				assert(package.loaded.workspaces and package.loaded.projects)
				assert(package.loaded.better_git and vim.fn.exists ':BetterGit' == 2)
				local gg = vim.fn.maparg('<leader>gg', 'n', false, true)
				assert(gg.rhs == '<Plug>(better-git-status)' and gg.desc == 'Open Better Git status')
				for name in pairs(package.loaded) do
					assert(name:sub(1, 11) ~= 'better_git.', 'eagerly loaded better_git submodule: ' .. name)
					assert(name:sub(1, 4) ~= 'lib.', 'eagerly loaded lib module: ' .. name)
				end
				assert(package.loaded['ffi.git_ops'] == nil, 'eagerly loaded ffi.git_ops')
				assert(vim.fn.hlexists 'BetterGitSectionHeading' == 0, 'eagerly defined BetterGit highlights')
				local refresh_ok, refresh_cmds = pcall(vim.api.nvim_get_autocmds, { group = 'BetterGitRefresh' })
				assert(not refresh_ok or #refresh_cmds == 0, 'eagerly registered BetterGitRefresh autocmds')
				assert(package.loaded.indent and vim.fn.exists ':DetectIndent' == 2)
				assert(package.loaded.which_key and vim.o.timeoutlen == 400)
				assert(vim.fn.maparg('<leader>', 'n', false, true).desc == 'Which-key prefix')
				assert(vim.fn.maparg('<leader>pp', 'n', false, true).desc == 'Switch project')
				assert(vim.fn.maparg('<leader><Tab>.', 'n', false, true).desc == 'Switch workspace')
				assert(not package.loaded['blink.cmp'])
				assert(package.loaded['blink.pairs'])
				assert(vim.fn.maparg('<Tab>', 'i', false, true).desc == 'Select next completion or snippet tabstop')

				vim.keymap.set('i', '<F6>', function()
					vim.fn.complete(1, { 'apple', 'apricot' })
				end, { desc = 'Test completion popup' })
				vim.fn.feedkeys('i' .. vim.keycode '<F6><Tab><CR><Esc>', 'xt')
				vim.keymap.del('i', '<F6>')
				assert(vim.deep_equal(vim.api.nvim_buf_get_lines(0, 0, -1, false), { 'apple' }))
				vim.bo.modified = false
			end)

			if not ok then
				vim.api.nvim_err_writeln('FAIL: startup integration: ' .. err)
				vim.cmd.cquit()
				return
			end

			vim.api.nvim_out_write 'PASS: startup integration\n'
			vim.cmd.qa()
		end)
	end,
})
