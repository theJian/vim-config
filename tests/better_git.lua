vim.opt.rtp:prepend(vim.fn.getcwd())
local api = vim.api
local root = vim.fn.tempname() .. ' odd'
vim.fn.mkdir(root, 'p')
local function git(...)
	local res = vim.system({ 'git', '-C', root, ... }):wait()
	assert(res.code == 0, res.stderr)
	return res.stdout
end
local function wait(fn, message)
	assert(vim.wait(5000, fn), message)
end
local function keys(s)
	api.nvim_feedkeys(vim.keycode(s), 'mx', false)
end
local function line(pattern)
	for i, text in ipairs(api.nvim_buf_get_lines(0, 0, -1, false)) do
		if text:find(pattern, 1, true) then
			return i
		end
	end
end
git('init', '-q')
vim.fn.writefile({ 'first', 'last' }, root .. '/parser.lua')
git('add', 'parser.lua')
git('-c', 'user.name=Test', '-c', 'user.email=test@localhost', 'commit', '-qm', 'base')
vim.fn.writefile({ 'first', 'one', 'two', 'three', 'last' }, root .. '/parser.lua')
local origin = api.nvim_get_current_buf()
require('better_git').setup()
vim.cmd('BetterGit status ' .. vim.fn.fnameescape(root))
wait(function()
	return line 'parser.lua'
end, 'status did not open')
api.nvim_win_set_cursor(0, { line 'parser.lua', 0 })
keys '<Tab>'
wait(function()
	return line '+one'
end, 'file did not expand')
api.nvim_win_set_cursor(0, { line '+one', 0 })
keys '^'
assert(api.nvim_get_current_line():find('@@', 1, true))
keys '^'
assert(api.nvim_get_current_line():find('parser.lua', 1, true))
vim.cmd 'BetterGit do section-hide-children'
assert(line '@@' and not line '+one')
vim.cmd 'BetterGit do section-show-children'
assert(line '+one')
api.nvim_win_set_cursor(0, { line '+one', 0 })
keys 'Vjs'
wait(function()
	return line 'Staged (1)'
end, 'selection was not staged')
assert(git('show', ':parser.lua') == 'first\none\ntwo\nlast\n')
keys 'c'
assert(vim.bo.filetype == 'bettergitmenu' and line 'commit-create')
keys '<Esc>'
assert(vim.bo.filetype == 'bettergit')
keys 'bC'
assert(line 'branch-set-upstream' and not line 'branch-force-delete')
keys '<Esc>q'
keys '?'
assert(line 'Worktree' and line 'Rebase')
keys '<Esc>'
keys 'q'
assert(api.nvim_get_current_buf() == origin, 'q did not restore the original buffer')
local names = {}
for _, f in ipairs(require 'better_git.catalog') do
	local used = {}
	for _, a in ipairs(vim.list_slice(f, 3)) do
		assert((not names[a[2]] or a[3] == 'link') and not used[a[1]], 'duplicate action/key: ' .. a[2])
		if a[3] ~= 'link' then
			names[a[2]] = true
		end
		used[a[1]] = true
	end
end
git('branch', 'reference-test')
git('tag', 'tag-test')
vim.cmd('BetterGit status ' .. vim.fn.fnameescape(root))
wait(function()
	return line 'Worktree'
end, 'No status for ref test')
vim.cmd 'BetterGit do show-refs-head'
wait(function()
	return line 'refs/heads/reference-test'
end, 'Missing ref row')
local refs = api.nvim_get_current_buf()
vim.ui.select = function(_, _, cb)
	cb 'Branches and tags'
end
vim.cmd 'BetterGit do refs-set-show-commit-count'
wait(function()
	return line '+0 -0'
end, 'Missing comparison counts')
assert(api.nvim_get_current_buf() == refs)
vim.ui.input = function(_, cb)
	cb 'tag-test'
end
keys 'f'
wait(function()
	return not line 'refs/heads/reference-test' and line 'refs/tags/tag-test'
end, 'Ref filter failed')
api.nvim_win_set_cursor(0, { line 'refs/tags/tag-test', 0 })
keys 'yy'
assert(vim.fn.getreg '"' == 'refs/tags/tag-test')
keys '<CR>'
wait(function()
	return require('better_git.view').buffers[api.nvim_get_current_buf()].title == 'Revision'
end, 'Ref tip did not open')
local revision_buf = api.nvim_get_current_buf()
keys 'yy'
vim.cmd 'BetterGit do go-backward'
assert(api.nvim_get_current_buf() == refs)
vim.cmd 'BetterGit do go-forward'
assert(api.nvim_get_current_buf() == revision_buf)
keys 'qq'
vim.cmd.enew()
vim.cmd 'BetterGit do pop-revision-stack'
wait(function()
	return line '(base)'
end, 'Copied revision did not insert into editable buffer')
vim.bo.modified = false
vim.cmd 'BetterGit repositories'
wait(function()
	return line(root) and line 'modified'
end, 'Repository state missing')
local roots_buf = api.nvim_get_current_buf()
vim.ui.input = function(_, cb)
	cb 'no-matching-root'
end
keys 'F'
wait(function()
	return not line(root) and line 'Browse for directory'
end, 'Repository filter failed')
vim.cmd 'BetterGit do repolist-unmark'
keys 'q'
assert(api.nvim_get_current_buf() ~= roots_buf)
local outside = vim.fn.tempname()
vim.fn.mkdir(outside, 'p')
vim.cmd.cd(vim.fn.fnameescape(outside))
local inputs = { root, outside .. '/mirror.git' }
vim.ui.input = function(_, cb)
	cb(table.remove(inputs, 1))
end
vim.cmd 'BetterGit do clone-mirror'
wait(function()
	return vim.fn.isdirectory(outside .. '/mirror.git/objects') == 1 and line 'Bare repository'
end, 'Named clone from outside a repository failed')
assert(#inputs == 0)
vim.cmd.cd(vim.fn.fnameescape(vim.fs.dirname(root)))

-- Verify symlink canonicalization in status.saved() and line.echo(), plus untracked line.echo() safety.
local symlink = vim.fn.tempname()
assert(vim.uv.fs_symlink(root, symlink))
local jobs = require 'better_git.jobs'
local status_mod = require 'better_git.status'
local line_mod = require 'better_git.line'
local rev_mod = require 'better_git.revision'
local views = require 'better_git.view'

-- Verify no dead '>' twisty on Recent commits in Status.
vim.cmd('BetterGit status ' .. vim.fn.fnameescape(root))
wait(function()
	return line 'Recent commits'
end, 'Missing Recent commits')
local status_view = views.buffers[api.nvim_get_current_buf()]
for _, row in ipairs(status_view.rows) do
	if row.entry and row.entry.layer == 'Recent commits' then
		assert(row.text:match '^    %x+  ', 'Unexpected twisty on Recent commits: ' .. row.text)
	end
end
status_view.back()

local done_sym, sym_err
jobs.start(function()
	local ok, err = pcall(function()
		local repo = assert(status_mod.discover(root))
		vim.cmd.edit(vim.fn.fnameescape(symlink .. '/parser.lua'))
		local sym_buf = api.nvim_get_current_buf()
		api.nvim_buf_set_lines(0, 0, 1, false, { 'modified via symlink' })
		vim.ui.select = function(_, _, cb)
			cb 'Cancel'
		end
		assert(not status_mod.saved(repo, { 'parser.lua' }), 'saved() missed symlinked modified buffer')
		vim.bo.modified = false
		assert(status_mod.saved(repo, { 'parser.lua' }))

		local echoed = {}
		local orig_echo = api.nvim_echo
		api.nvim_echo = function(chunks, ...)
			if chunks[1] then
				table.insert(echoed, chunks[1][1])
			end
			return orig_echo(chunks, ...)
		end
		local notify_errors = {}
		local orig_notify = vim.notify
		vim.notify = function(msg, level)
			if level == vim.log.levels.ERROR then
				table.insert(notify_errors, tostring(msg))
			end
		end
		line_mod.echo(repo, 'parser.lua')
		assert(vim.wait(2000, function()
			return #echoed > 0
		end), 'line.echo() did not emit attribution on symlinked buffer')
		assert(echoed[#echoed]:find('Test', 1, true) and echoed[#echoed]:find('%d%d%d%d%-%d%d%-%d%d'))
		line_mod.echo(repo, 'parser.lua') -- toggle off

		vim.fn.writefile({ 'brand new' }, root .. '/untracked_echo.lua')
		vim.cmd.edit(vim.fn.fnameescape(root .. '/untracked_echo.lua'))
		local untracked_buf = api.nvim_get_current_buf()
		echoed = {}
		line_mod.echo(repo, 'untracked_echo.lua')
		assert(vim.wait(2000, function()
			return #echoed > 0
		end), 'line.echo() did not echo untracked message')
		assert(echoed[#echoed] == 'Not Committed Yet' and #notify_errors == 0, vim.inspect { echoed, notify_errors })
		line_mod.echo(repo, 'untracked_echo.lua')
		api.nvim_echo = orig_echo
		vim.notify = orig_notify
		api.nvim_set_current_buf(origin)
		api.nvim_buf_delete(untracked_buf, { force = true })
		api.nvim_buf_delete(sym_buf, { force = true })
		vim.fn.delete(root .. '/untracked_echo.lua')
	end)
	done_sym, sym_err = true, not ok and err
end)
wait(function()
	return done_sym
end, 'Symlink/echo check timed out')
assert(not sym_err, sym_err)

-- Verify M.blob p/n across renames and :index, M.edit historical path/line, and Revision merge/rename/empty rows.
git('reset', '--hard', 'HEAD')
local blob_lines = {}
for i = 1, 20 do
	blob_lines[i] = 'line ' .. i
end
vim.fn.writefile(blob_lines, root .. '/old_blob.lua')
git('add', 'old_blob.lua')
git('-c', 'user.name=Test', '-c', 'user.email=test@localhost', 'commit', '-qm', 'c1 old_blob')
local c1 = vim.trim(git('rev-parse', 'HEAD'))

git('mv', 'old_blob.lua', 'new_blob.lua')
blob_lines[1] = 'renamed line 1'
vim.fn.writefile(blob_lines, root .. '/new_blob.lua')
git('add', 'new_blob.lua')
git('-c', 'user.name=Test', '-c', 'user.email=test@localhost', 'commit', '-qm', 'c2 rename')
local c2 = vim.trim(git('rev-parse', 'HEAD'))

table.insert(blob_lines, 1, 'prepended 1')
table.insert(blob_lines, 2, 'prepended 2')
vim.fn.writefile(blob_lines, root .. '/new_blob.lua')
git('add', 'new_blob.lua')
git('-c', 'user.name=Test', '-c', 'user.email=test@localhost', 'commit', '-qm', 'c3 prepend')
local c3 = vim.trim(git('rev-parse', 'HEAD'))

local done_rev, rev_err
jobs.start(function()
	local ok, err = pcall(function()
		local repo = assert(status_mod.discover(root))
		local notify_errors = {}
		local orig_notify = vim.notify
		vim.notify = function(msg, level)
			if level == vim.log.levels.ERROR then
				table.insert(notify_errors, tostring(msg))
			end
		end
		local bv = rev_mod.blob(repo, ':index', 'new_blob.lua')
		assert(vim.b[bv.buf].better_statusline_skip_winbar == true)
		local function cur_blob()
			return views.buffers[api.nvim_get_current_buf()]
		end
		keys 'n'
		wait(function()
			return #notify_errors > 0
		end, 'Expected error on n at :index')
		assert(notify_errors[#notify_errors]:find('Already at index', 1, true))

		keys 'p'
		wait(function()
			return cur_blob().rev == c3
		end, 'p from :index did not open c3')
		keys 'p'
		wait(function()
			return cur_blob().rev == c2
		end, 'p from c3 did not open c2')
		keys 'p'
		wait(function()
			return cur_blob().rev == c1 and cur_blob().path == 'old_blob.lua'
		end, 'p from c2 did not follow rename to c1:old_blob.lua')

		notify_errors = {}
		keys 'p'
		wait(function()
			return #notify_errors > 0
		end, 'Expected error on p at c1')
		assert(notify_errors[#notify_errors]:find('No earlier commit', 1, true))

		keys 'n'
		wait(function()
			return cur_blob().rev == c2 and cur_blob().path == 'new_blob.lua'
		end, 'n from c1 did not follow rename to c2:new_blob.lua')
		keys 'n'
		wait(function()
			return cur_blob().rev == c3
		end, 'n from c2 did not open c3')

		notify_errors = {}
		keys 'n'
		wait(function()
			return #notify_errors > 0
		end, 'Expected error on n at c3')
		assert(notify_errors[#notify_errors]:find('No later commit', 1, true))
		vim.notify = orig_notify
		while views.buffers[api.nvim_get_current_buf()] do
			keys 'q'
		end

		-- Verify M.edit opens historical filename ('old_blob.lua') at original line 15 (shifted to 17 in c3).
		vim.ui.select = function(items, _, cb)
			cb(vim.list_contains(items, 'Rewrite') and 'Rewrite' or items[1])
		end
		local main_branch = vim.trim(git('symbolic-ref', '--short', 'HEAD'))
		local edit_poll = vim.uv.new_timer()
		edit_poll:start(
			20,
			20,
			vim.schedule_wrap(function()
				if vim.bo.filetype == 'gitrebase' then
					edit_poll:stop()
					edit_poll:close()
					keys '<C-c><C-c>'
				end
			end)
		)
		line_mod.edit({ repo = repo }, 'new_blob.lua', 17)
		if not edit_poll:is_closing() then
			edit_poll:stop()
			edit_poll:close()
		end
		local edit_buf = api.nvim_get_current_buf()
		assert(vim.fs.basename(api.nvim_buf_get_name(edit_buf)) == 'old_blob.lua', api.nvim_buf_get_name(edit_buf))
		assert(api.nvim_win_get_cursor(0)[1] == 15)
		api.nvim_set_current_buf(origin)
		api.nvim_buf_delete(edit_buf, { force = true })
		git('rebase', '--abort')

		-- Verify Revision view displays all merge parents, rename arrow, and non-blank note for empty file.
		local rv_rename = rev_mod.open(repo, c2)
		assert(line 'old_blob.lua -> new_blob.lua', 'Rename arrow missing from Revision view')
		rv_rename.back()

		git('branch', 'merge-side', c1)
		git('checkout', '-q', 'merge-side')
		vim.fn.writefile({}, root .. '/empty.bin')
		git('add', 'empty.bin')
		git('-c', 'user.name=Test', '-c', 'user.email=test@localhost', 'commit', '-qm', 'side empty')
		local side_tip = vim.trim(git('rev-parse', 'HEAD'))
		git('checkout', '-q', main_branch)
		git('-c', 'user.name=Test', '-c', 'user.email=test@localhost', 'merge', '--no-ff', '-qm', 'merge commit', 'merge-side')
		local merge_oid = vim.trim(git('rev-parse', 'HEAD'))
		repo = assert(status_mod.discover(root))
		local rv_merge = rev_mod.open(repo, merge_oid)
		assert(line('Parent  ' .. c3 .. ' ' .. side_tip), 'Merge parents line missing both parents')
		rv_merge.back()

		local rv_empty = rev_mod.open(repo, side_tip)
		api.nvim_win_set_cursor(0, { line 'empty.bin', 0 })
		keys '<Tab>'
		wait(function()
			return line '(empty file)'
		end, 'Expanded empty file missing clear note row')
		rv_empty.back()
	end)
	done_rev, rev_err = true, not ok and err
end)
wait(function()
	return done_rev
end, 'Revision/blob test timed out')
assert(not rev_err, rev_err)

vim.fn.delete(symlink)
vim.fn.delete(outside, 'rf')
vim.fn.delete(root, 'rf')
print 'Better Git status, Visual stage, transient menus and return passed'
