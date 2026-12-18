vim.opt.rtp:prepend(vim.fn.getcwd())
local jobs = require 'better_git.jobs'
local patch = require 'better_git.patch'
local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
local repo = { root = root, common = root .. '/.git' }
local done, failure
jobs.start(function()
	local ok, err = pcall(function()
		local function git(...)
			return jobs.git(repo, { ... }).stdout
		end
		git('init', '-q')
		local path = ':(glob) odd name'
		local file = root .. '/' .. path
		vim.fn.writefile({ 'first', 'last' }, file)
		git('add', '--', path)
		git('-c', 'user.name=Test', '-c', 'user.email=t@localhost', 'commit', '-qm', 'base')
		vim.fn.writefile({ 'first', 'one', 'two', 'three', 'last' }, file)
		local entry = { layer = 'Unstaged', code = 'M', path = path }
		local raw = patch.read(repo, entry)
		patch.apply(repo, entry, raw, 1, 2, 3, 'stage')
		assert(git('show', ':' .. path) == 'first\none\ntwo\nlast\n')
		assert(not pcall(patch.apply, repo, entry, raw, 1, 2, 3, 'stage'))
		entry.layer = 'Staged'
		patch.apply(repo, entry, patch.read(repo, entry), 1, 3, 3, 'unstage')
		assert(git('show', ':' .. path) == 'first\none\nlast\n')
		assert(table.concat(vim.fn.readfile(file), '/') == 'first/one/two/three/last')
		local fresh = { layer = 'Untracked', code = '?', path = 'a new file' }
		vim.fn.writefile({ 'alpha', 'beta', 'gamma' }, root .. '/' .. fresh.path)
		local creation = patch.read(repo, fresh)
		patch.apply(repo, fresh, creation, 1, 1, 2, 'stage')
		assert(git('show', ':' .. fresh.path) == 'alpha\nbeta\n')
		fresh.layer, fresh.code = 'Staged', 'A'
		patch.apply(repo, fresh, patch.read(repo, fresh), 1, 1, 1, 'unstage')
		assert(git('show', ':' .. fresh.path) == 'beta\n')
		assert(table.concat(vim.fn.readfile(root .. '/' .. fresh.path), '/') == 'alpha/beta/gamma')

		local both = { layer = 'Staged', code = 'M', path = 'distant' }
		local lines = {}
		for i = 1, 20 do
			lines[i] = 'line ' .. i
		end
		vim.fn.writefile(lines, root .. '/distant')
		git('add', '--', 'distant')
		git('-c', 'user.name=Test', '-c', 'user.email=t@localhost', 'commit', '-qm', 'both layers')
		lines[2] = 'staged'
		vim.fn.writefile(lines, root .. '/distant')
		git('add', 'distant')
		lines[18] = 'keep unstaged'
		vim.fn.writefile(lines, root .. '/distant')
		patch.discard_staged(repo, patch.read(repo, both))
		assert(vim.fn.readfile(root .. '/distant')[2] == 'line 2')
		assert(vim.fn.readfile(root .. '/distant')[18] == 'keep unstaged')
		assert(git('diff', '--cached', '--', 'distant') == '')

		local function write_bytes(name, bytes)
			local f = assert(io.open(root .. '/' .. name, 'wb'))
			assert(f:write(bytes))
			assert(f:close())
		end
		git('config', 'core.autocrlf', 'false')
		git('config', 'core.filemode', 'true')
		local crlf = { layer = 'Unstaged', code = 'M', path = 'crlf' }
		write_bytes(crlf.path, 'base\r\nend')
		git('add', '--', crlf.path)
		write_bytes(crlf.path, 'base\r\nnew\r\nend')
		patch.apply(repo, crlf, patch.read(repo, crlf), 1, 2, 2, 'stage')
		assert(git('show', ':crlf') == 'base\r\nnew\r\nend')
		local change = { layer = 'Unstaged', code = 'M', path = 'newlines' }
		write_bytes(change.path, 'before')
		git('add', '--', change.path)
		write_bytes(change.path, 'after')
		local raw_change = patch.read(repo, change)
		assert(raw_change:find('No newline at end of file', 1, true))
		patch.apply(repo, change, raw_change, 1, nil, nil, 'stage')
		assert(git('show', ':newlines') == 'after')

		write_bytes('binary', '\0old\0')
		write_bytes('executable', 'script\n')
		write_bytes('before', ('retained\n'):rep(30))
		git('add', '--', 'binary', 'executable', 'before')
		git('-c', 'user.name=Test', '-c', 'user.email=t@localhost', 'commit', '-qm', 'edge cases')
		write_bytes('binary', '\0new\255')
		assert(vim.uv.fs_chmod(root .. '/executable', 493))
		git('mv', '--', 'before', 'after')
		write_bytes('after', 'new line\n' .. ('retained\n'):rep(30))
		git('add', '--', 'after')
		local status = require 'better_git.status'
		local function whole(layer, path, action)
			local data = assert(status.discover(root))
			local v = status.open(data)
			for i, row in ipairs(v.rows) do
				if row.entry and row.entry.layer == layer and row.entry.path == path then
					vim.api.nvim_win_set_cursor(0, { i, 0 })
					status.action(v, action)
					v.back()
					return
				end
			end
			error('Missing file row for ' .. path)
		end
		whole('Unstaged', 'binary', 'stage')
		assert(git('show', ':binary') == '\0new\255')
		whole('Unstaged', 'executable', 'stage')
		assert(git('ls-files', '--stage', 'executable'):match '^100755')
		whole('Staged', 'after', 'unstage')
		assert(git('ls-files', '--', 'before', 'after') == 'before\n')
		assert(vim.fn.filereadable(root .. '/after') == 1 and vim.fn.filereadable(root .. '/before') == 0)

		-- Verify Y on a staged hunk yanks a forward-applicable patch and whole-file reasons display cleanly.
		write_bytes('empty_new', '')
		git('add', '--', 'empty_new')
		local st_data = assert(status.discover(root))
		local sv = status.open(st_data)
		assert(vim.wait(3000, function()
			return sv.generation >= 1
		end))
		local function find_row(layer, target_path)
			for i, row in ipairs(sv.rows) do
				if row.entry and row.entry.layer == layer and row.entry.path == target_path then
					return i
				end
			end
		end
		local empty_i = assert(find_row('Staged', 'empty_new'))
		vim.api.nvim_win_set_cursor(0, { empty_i, 0 })
		vim.api.nvim_feedkeys(vim.keycode '<Tab>', 'mx', false)
		assert(vim.wait(3000, function()
			return sv.rows[empty_i + 1] and sv.rows[empty_i + 1].text:find('(empty file)', 1, true)
		end))
		local exec_i = assert(find_row('Staged', 'executable'))
		vim.api.nvim_win_set_cursor(0, { exec_i, 0 })
		vim.api.nvim_feedkeys(vim.keycode '<Tab>', 'mx', false)
		assert(vim.wait(3000, function()
			return sv.rows[exec_i + 1] and sv.rows[exec_i + 1].text:find('(mode change)', 1, true)
		end))
		sv.back()
		git('reset', '--hard', 'HEAD')

		write_bytes('yank.txt', 'one\ntwo\nthree\n')
		git('add', '--', 'yank.txt')
		git('-c', 'user.name=Test', '-c', 'user.email=t@localhost', 'commit', '-qm', 'yank base')
		write_bytes('yank.txt', 'one\nTWO\nthree\n')
		git('add', '--', 'yank.txt')
		sv = status.open(assert(status.discover(root)))
		assert(vim.wait(3000, function()
			return sv.generation >= 1
		end))
		local yank_i = assert(find_row('Staged', 'yank.txt'))
		vim.api.nvim_win_set_cursor(0, { yank_i, 0 })
		vim.api.nvim_feedkeys(vim.keycode '<Tab>', 'mx', false)
		assert(vim.wait(3000, function()
			return sv.rows[yank_i + 1] and sv.rows[yank_i + 1].hunk == 1
		end))
		vim.fn.setreg('"', '')
		vim.api.nvim_win_set_cursor(0, { yank_i + 1, 0 })
		vim.api.nvim_feedkeys('Y', 'mx', false)
		assert(vim.wait(3000, function()
			return vim.fn.getreg '"' ~= ''
		end))
		local yanked = vim.fn.getreg '"'
		sv.back()
		git('reset', '-q', 'HEAD', '--', 'yank.txt')
		jobs.git(repo, { 'apply', '--cached', '--whitespace=nowarn' }, { stdin = yanked })
		assert(git('show', ':yank.txt') == 'one\nTWO\nthree\n')
		git('reset', '--hard', 'HEAD')

		-- Verify \ No newline at end of file partial replacement in forward and reverse.
		write_bytes('noeol', 'a\nold')
		git('add', '--', 'noeol')
		git('-c', 'user.name=Test', '-c', 'user.email=t@localhost', 'commit', '-qm', 'noeol base')
		write_bytes('noeol', 'a\nnew')
		local noeol_u = { layer = 'Unstaged', code = 'M', path = 'noeol' }
		local raw_noeol_u = patch.read(repo, noeol_u)
		patch.apply(repo, noeol_u, raw_noeol_u, 1, 4, 4, 'stage')
		assert(git('show', ':noeol') == 'a\noldnew')
		write_bytes('noeol', 'a\nnew')
		git('add', '--', 'noeol')
		local noeol_s = { layer = 'Staged', code = 'M', path = 'noeol' }
		patch.apply(repo, noeol_s, patch.read(repo, noeol_s), 1, 4, 4, 'unstage')
		assert(git('show', ':noeol') == 'a\n')
		git('add', '--', 'noeol')
		patch.apply(repo, noeol_s, patch.read(repo, noeol_s), 1, 2, 2, 'unstage')
		assert(git('show', ':noeol') == 'a\noldnew')
		git('reset', '--hard', 'HEAD')

		-- Verify multi-file staged discard in a single confirmation.
		write_bytes('d1.txt', 'base1\n')
		write_bytes('d2.txt', 'base2\n')
		git('add', '--', 'd1.txt', 'd2.txt')
		git('-c', 'user.name=Test', '-c', 'user.email=t@localhost', 'commit', '-qm', 'discard base')
		write_bytes('d1.txt', 'staged1\n')
		write_bytes('d2.txt', 'staged2\n')
		git('add', '--', 'd1.txt', 'd2.txt')
		vim.ui.select = function(items, _, cb)
			assert(vim.list_contains(items, 'Confirm'))
			cb 'Confirm'
		end
		sv = status.open(assert(status.discover(root)))
		assert(vim.wait(3000, function()
			return sv.generation >= 1
		end))
		local d1_i = assert(find_row('Staged', 'd1.txt'))
		local d2_i = assert(find_row('Staged', 'd2.txt'))
		assert(d2_i == d1_i + 1)
		vim.api.nvim_win_set_cursor(0, { d1_i, 0 })
		vim.api.nvim_feedkeys(vim.keycode 'Vjx', 'mx', false)
		assert(vim.wait(3000, function()
			return git('diff', '--cached') == ''
		end))
		assert(vim.fn.readfile(root .. '/d1.txt')[1] == 'base1')
		assert(vim.fn.readfile(root .. '/d2.txt')[1] == 'base2')
		sv.back()

		-- Verify untracked directory discard cleans the directory and its contents.
		vim.fn.mkdir(root .. '/untracked_dir/nested', 'p')
		write_bytes('untracked_dir/nested/file.txt', 'temp\n')
		local dir_repo = {
			root = root,
			common = root .. '/.git',
			gitdir = root .. '/.git',
			branch = 'main',
			oid = git('rev-parse', 'HEAD'),
			upstream = '',
			divergence = '',
			bare = false,
			operation = 'Clean',
			entries = { { layer = 'Untracked', code = '?', old = 'untracked_dir', path = 'untracked_dir' } },
		}
		local dir_view = status.open(dir_repo)
		dir_view.generation = 999
		vim.ui.select = function(items, prompt_opts, cb)
			assert(prompt_opts.prompt:find('untracked_dir', 1, true))
			assert(vim.list_contains(items, 'Confirm'))
			cb 'Confirm'
		end
		for i, row in ipairs(dir_view.rows) do
			if row.entry and row.entry.path == 'untracked_dir' then
				vim.api.nvim_win_set_cursor(0, { i, 0 })
				break
			end
		end
		status.action(dir_view, 'discard')
		assert(vim.fn.isdirectory(root .. '/untracked_dir') == 0)
		dir_view.back()
	end)
	done, failure = true, not ok and err
end)
assert(vim.wait(10000, function()
	return done
end))
vim.fn.delete(root, 'rf')
assert(not failure, failure)
print 'Better Git partial staging, unstaging and stale selection passed'
