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
	end)
	done, failure = true, not ok and err
end)
assert(vim.wait(10000, function()
	return done
end))
vim.fn.delete(root, 'rf')
assert(not failure, failure)
print 'Better Git partial staging, unstaging and stale selection passed'
