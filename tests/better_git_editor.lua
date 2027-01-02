-- Headless tests for Better Git reusable IPC editor bridge, commit message
-- helpers (comments, scissors, history, trailers), and staged-diff companion.
-- Run with:
--   nvim --headless -u NONE -i NONE -l tests/better_git_editor.lua
vim.opt.rtp:prepend(vim.fn.getcwd())

vim.env.GIT_CONFIG_GLOBAL = '/dev/null'
vim.env.GIT_CONFIG_SYSTEM = '/dev/null'
vim.env.GIT_AUTHOR_NAME = 'Test Author'
vim.env.GIT_AUTHOR_EMAIL = 'author@example.com'
vim.env.GIT_COMMITTER_NAME = 'Test Author'
vim.env.GIT_COMMITTER_EMAIL = 'author@example.com'

local api = vim.api
require 'autocmds'
local commit_diff = require 'better_git.commit_diff'
local commit_msg = require 'better_git.commit_msg'
local editor = require 'better_git.editor'
local help = require 'better_git.help'
local panel = require 'lib.panel'
local statusline = require 'better_statusline'

local temp = vim.fn.tempname()
vim.fn.mkdir(temp, 'p')

local function make_repo(name)
	local dir = temp .. '/' .. name
	vim.fn.mkdir(dir, 'p')
	local function git(...)
		local argv = { 'git', '-C', dir, '-c', 'commit.gpgsign=false' }
		vim.list_extend(argv, { ... })
		local res = vim.system(argv, { text = true }):wait()
		assert(res.code == 0, ('git %s failed: %s'):format(table.concat({ ... }, ' '), res.stderr or ''))
		return vim.trim(res.stdout or '')
	end
	git('init', '-b', 'main')
	return dir, git
end

local function wait_for(predicate, msg, timeout_ms)
	assert(vim.wait(timeout_ms or 5000, predicate, 20), msg or 'timed out')
end

local function run_git_with_editor(repo, args, opts)
	local sess = editor.start(opts)
	local done, code, stdout, stderr
	local argv = { 'git', '-C', repo, '-c', 'commit.gpgsign=false' }
	vim.list_extend(argv, args)
	vim.system(argv, { env = sess.env, text = true }, function(res)
		vim.schedule(function()
			code = res.code
			stdout = res.stdout or ''
			stderr = res.stderr or ''
			done = true
		end)
	end)
	wait_for(function()
		return sess.buf ~= nil and sess.win ~= nil and api.nvim_win_is_valid(sess.win)
	end, 'editor window did not open')
	return sess, function()
		wait_for(function()
			return done == true
		end, 'git process did not exit')
		return code, stdout, stderr
	end
end

local function test_editor_finish_abort_and_autosave()
	local repo, git = make_repo 'editor_basic'
	vim.fn.writefile({ 'hello' }, repo .. '/a.txt')
	git('add', 'a.txt')
	git('commit', '-m', 'seed')

	-- Enable statusline to verify editor winbar is preserved.
	statusline.setup()
	local tabs_before = #api.nvim_list_tabpages()
	local return_buf = api.nvim_get_current_buf()
	local custom_winbar = ' Commit  <C-c><C-c> / :wq / ZZ finish  |  <C-c><C-k> / :q! / ZQ abort '

	-- 1. Commit via :w (draft only), auto-save check, then :wq finish.
	vim.fn.writefile({ 'hello', 'world' }, repo .. '/a.txt')
	git('add', 'a.txt')
	local sess, wait_git = run_git_with_editor(repo, { 'commit' }, {
		repo = repo,
		label = 'commit',
		winbar = custom_winbar,
		return_buf = return_buf,
		open_companion = function(ewin)
			return commit_diff.open(repo, ewin)
		end,
	})
	assert(#api.nvim_list_tabpages() == tabs_before, 'editor must never open a tab')
	assert(vim.bo[sess.buf].buftype == 'acwrite', 'editor buffer must be acwrite')
	assert(vim.bo[sess.buf].filetype == 'gitcommit', 'editor buffer must be gitcommit')
	assert(vim.wo[sess.win].winbar == custom_winbar, 'editor winbar mismatch')
	assert(sess.companion and api.nvim_win_is_valid(sess.companion.win), 'companion diff should open')
	local comp_win = sess.companion.win

	-- Trigger better_statusline refresh and ensure winbar is preserved.
	statusline.refresh()
	vim.wait(100, function()
		return false
	end, 10)
	assert(vim.wo[sess.win].winbar == custom_winbar, 'better_statusline must preserve editor winbar')

	-- Auto-save events (InsertLeave / TextChanged) must NOT finish or write the commit.
	api.nvim_set_current_win(sess.win)
	api.nvim_buf_set_lines(sess.buf, 0, 1, false, { 'draft via edit' })
	api.nvim_exec_autocmds('InsertLeave', { buffer = sess.buf })
	api.nvim_exec_autocmds('TextChanged', { buffer = sess.buf })
	assert(not sess.resolved and vim.bo[sess.buf].modified, 'autosave must not write/finish acwrite editor')

	-- Explicit :w saves draft without finishing.
	vim.cmd 'write'
	assert(not sess.resolved, ':w must not finish commit')
	assert(not vim.bo[sess.buf].modified, ':w must clear modified')
	local draft_on_disk = table.concat(vim.fn.readfile(sess.target_path), '\n')
	assert(draft_on_disk:find('draft via edit', 1, true), 'draft should be written on :w')

	-- Finish with :wq.
	vim.cmd 'wq'
	local code = wait_git()
	assert(code == 0, 'expected exit 0 from :wq')
	assert(not api.nvim_win_is_valid(comp_win), 'companion diff must close with editor')
	assert(git('log', '-n', '1', '--format=%s') == 'draft via edit')

	-- 2. Finish via ZZ.
	vim.fn.writefile({ 'hello', 'world', 'zz' }, repo .. '/a.txt')
	git('add', 'a.txt')
	sess, wait_git = run_git_with_editor(repo, { 'commit' }, { repo = repo, label = 'commit' })
	api.nvim_buf_set_lines(sess.buf, 0, 1, false, { 'finish zz' })
	vim.api.nvim_feedkeys('ZZ', 'mx', false)
	assert(wait_git() == 0 and git('log', '-n', '1', '--format=%s') == 'finish zz')

	-- 3. Finish via <C-c><C-c> in Insert mode.
	vim.fn.writefile({ 'hello', 'world', 'zz', 'cc-i' }, repo .. '/a.txt')
	git('add', 'a.txt')
	sess, wait_git = run_git_with_editor(repo, { 'commit' }, { repo = repo, label = 'commit' })
	api.nvim_buf_set_lines(sess.buf, 0, 1, false, { 'finish cc insert' })
	api.nvim_feedkeys(vim.keycode 'A<C-c><C-c>', 'mx', false)
	assert(wait_git() == 0 and git('log', '-n', '1', '--format=%s') == 'finish cc insert')

	-- 4. Finish via <C-c><C-c> in Normal mode.
	vim.fn.writefile({ 'hello', 'world', 'zz', 'cc-i', 'cc-n' }, repo .. '/a.txt')
	git('add', 'a.txt')
	sess, wait_git = run_git_with_editor(repo, { 'commit' }, { repo = repo, label = 'commit' })
	api.nvim_buf_set_lines(sess.buf, 0, 1, false, { 'finish cc normal' })
	api.nvim_feedkeys(vim.keycode '<C-c><C-c>', 'mx', false)
	assert(wait_git() == 0 and git('log', '-n', '1', '--format=%s') == 'finish cc normal')

	-- 5. Abort paths: :q!, ZQ, <C-c><C-k> (Normal & Insert). Staged change stays intact.
	vim.fn.writefile({ 'abort-test' }, repo .. '/b.txt')
	git('add', 'b.txt')
	local head_before = git('rev-parse', 'HEAD')

	sess, wait_git = run_git_with_editor(repo, { 'commit' }, { repo = repo, label = 'commit' })
	api.nvim_buf_set_lines(sess.buf, 0, 1, false, { 'should abort q!' })
	api.nvim_feedkeys(':q!' .. vim.keycode '<CR>', 'mtx', false)
	assert(wait_git() ~= 0 and git('rev-parse', 'HEAD') == head_before, ':q! must abort')

	sess, wait_git = run_git_with_editor(repo, { 'commit' }, { repo = repo, label = 'commit' })
	api.nvim_buf_set_lines(sess.buf, 0, 1, false, { 'should abort ZQ' })
	api.nvim_feedkeys('ZQ', 'mx', false)
	assert(wait_git() ~= 0 and git('rev-parse', 'HEAD') == head_before, 'ZQ must abort')

	sess, wait_git = run_git_with_editor(repo, { 'commit' }, { repo = repo, label = 'commit' })
	api.nvim_buf_set_lines(sess.buf, 0, 1, false, { 'should abort ck normal' })
	api.nvim_feedkeys(vim.keycode '<C-c><C-k>', 'mx', false)
	assert(wait_git() ~= 0 and git('rev-parse', 'HEAD') == head_before, '<C-c><C-k> normal must abort')

	sess, wait_git = run_git_with_editor(repo, { 'commit' }, { repo = repo, label = 'commit' })
	api.nvim_buf_set_lines(sess.buf, 0, 1, false, { 'should abort ck insert' })
	api.nvim_feedkeys(vim.keycode 'A<C-c><C-k>', 'mx', false)
	assert(wait_git() ~= 0 and git('rev-parse', 'HEAD') == head_before, '<C-c><C-k> insert must abort')
	assert(git('diff', '--cached', '--name-only') == 'b.txt', 'staged file must remain intact after abort')
end

local function test_unexpected_close_and_only_window()
	local repo, git = make_repo 'editor_close'
	vim.fn.writefile({ 'x' }, repo .. '/x.txt')
	git('add', 'x.txt')
	git('commit', '-m', 'seed')

	vim.fn.writefile({ 'x', 'y' }, repo .. '/x.txt')
	git('add', 'x.txt')
	local origin_buf = api.nvim_get_current_buf()
	local orig_select = vim.ui.select
	local prompts = {}
	local choice_queue = { 'Keep editing', 'Abort commit' }
	vim.ui.select = function(items, opts, cb)
		prompts[#prompts + 1] = { items = items, prompt = opts.prompt }
		cb(table.remove(choice_queue, 1))
	end

	local sess, wait_git = run_git_with_editor(repo, { 'commit' }, {
		repo = repo,
		label = 'commit',
		return_buf = origin_buf,
		open_companion = function(ewin)
			return commit_diff.open(repo, ewin)
		end,
	})
	-- First close -> Keep editing restores editor window and buffer.
	api.nvim_buf_set_lines(sess.buf, 0, 1, false, { 'keep me' })
	vim.cmd 'close'
	wait_for(function()
		return #prompts == 1 and sess.win ~= nil and api.nvim_win_is_valid(sess.win)
	end, 'Keep editing must reopen editor window')
	assert(vim.deep_equal(prompts[1].items, { 'Keep editing', 'Finish commit', 'Abort commit' }))
	assert(api.nvim_buf_get_lines(sess.buf, 0, 1, false)[1] == 'keep me')

	-- Second close -> Abort commit terminates git cleanly.
	vim.cmd 'close'
	assert(wait_git() ~= 0)
	vim.ui.select = orig_select

	-- <C-w>o inside editor closes companion/other windows without aborting or E444 on finish.
	local sess2, wait_git2 = run_git_with_editor(repo, { 'commit' }, {
		repo = repo,
		label = 'commit',
		return_buf = origin_buf,
		open_companion = function(ewin)
			return commit_diff.open(repo, ewin)
		end,
	})
	local ewin = sess2.win
	api.nvim_set_current_win(ewin)
	api.nvim_buf_set_lines(sess2.buf, 0, 1, false, { 'after only' })
	vim.cmd 'only'
	wait_for(function()
		return #api.nvim_list_wins() == 1
	end, 'expected single window after :only')
	assert(not sess2.resolved, '<C-w>o must not abort or finish commit')
	api.nvim_feedkeys(vim.keycode '<C-c><C-c>', 'mx', false)
	assert(wait_git2() == 0, 'finish after <C-w>o must succeed without E444')
	assert(git('log', '-n', '1', '--format=%s') == 'after only')
	assert(api.nvim_get_current_buf() == origin_buf, 'return_buf restored after last-window finish')

	-- :bd -> Keep editing preserves draft and keymaps; <C-c><C-c> commits it.
	vim.fn.writefile({ 'x', 'y', 'bd-keep' }, repo .. '/x.txt')
	git('add', 'x.txt')
	choice_queue = { 'Keep editing' }
	vim.ui.select = function(items, opts, cb)
		prompts[#prompts + 1] = { items = items, prompt = opts.prompt }
		cb(table.remove(choice_queue, 1))
	end
	local sess3, wait_git3 = run_git_with_editor(repo, { 'commit' }, {
		repo = repo,
		label = 'commit',
		return_buf = origin_buf,
	})
	api.nvim_set_current_win(sess3.win)
	api.nvim_buf_set_lines(sess3.buf, 0, 1, false, { 'survives bd keep' })
	vim.bo[sess3.buf].modified = false
	vim.cmd 'bd'
	wait_for(function()
		return sess3.win ~= nil and api.nvim_win_is_valid(sess3.win) and api.nvim_buf_is_loaded(sess3.buf)
	end, 'Keep editing after :bd must reopen loaded editor buffer')
	assert(api.nvim_buf_get_lines(sess3.buf, 0, 1, false)[1] == 'survives bd keep', 'draft must survive :bd')
	api.nvim_set_current_win(sess3.win)
	api.nvim_feedkeys(vim.keycode '<C-c><C-c>', 'mx', false)
	assert(wait_git3() == 0, 'finish after :bd -> Keep editing must succeed')
	assert(git('log', '-n', '1', '--format=%s') == 'survives bd keep')

	-- :bd -> Finish commit writes the snapshotted draft rather than an empty message.
	vim.fn.writefile({ 'x', 'y', 'bd-keep', 'bd-fin' }, repo .. '/x.txt')
	git('add', 'x.txt')
	choice_queue = { 'Finish commit' }
	local sess4, wait_git4 = run_git_with_editor(repo, { 'commit' }, {
		repo = repo,
		label = 'commit',
		return_buf = origin_buf,
	})
	api.nvim_set_current_win(sess4.win)
	api.nvim_buf_set_lines(sess4.buf, 0, 1, false, { 'survives bd finish' })
	vim.bo[sess4.buf].modified = false
	vim.cmd 'bd'
	assert(wait_git4() == 0, ':bd -> Finish commit must commit snapshotted draft')
	assert(git('log', '-n', '1', '--format=%s') == 'survives bd finish')

	-- <C-w>o followed by :bd in sole window prompts and aborts cleanly without hanging.
	vim.fn.writefile({ 'x', 'y', 'bd-keep', 'bd-fin', 'bd-only' }, repo .. '/x.txt')
	git('add', 'x.txt')
	choice_queue = { 'Abort commit' }
	local sess5, wait_git5 = run_git_with_editor(repo, { 'commit' }, {
		repo = repo,
		label = 'commit',
		return_buf = origin_buf,
	})
	api.nvim_set_current_win(sess5.win)
	vim.cmd 'only'
	wait_for(function()
		return #api.nvim_list_wins() == 1
	end, 'expected single window after :only')
	api.nvim_buf_set_lines(sess5.buf, 0, 1, false, { 'sole window bd abort' })
	vim.bo[sess5.buf].modified = false
	vim.cmd 'bd'
	assert(wait_git5() ~= 0, 'sole-window :bd -> Abort commit must exit non-zero')
	assert(git('log', '-n', '1', '--format=%s') == 'survives bd finish')
	vim.ui.select = orig_select
end

local function test_non_commit_flow_annotated_tag()
	local repo, git = make_repo 'editor_tag'
	vim.fn.writefile({ 'tag me' }, repo .. '/t.txt')
	git('add', 't.txt')
	git('commit', '-m', 'seed')

	local sess, wait_git = run_git_with_editor(repo, { 'tag', '-a', 'v0.1.0' }, {
		repo = repo,
		label = 'tag',
		filetype = 'gitcommit',
	})
	api.nvim_buf_set_lines(sess.buf, 0, 1, false, { 'Release v0.1.0' })
	vim.cmd 'wq'
	assert(wait_git() == 0, 'annotated tag should succeed')
	assert(git('tag', '-l', '-n1', 'v0.1.0'):find('Release v0.1.0', 1, true))
end

local function test_commit_msg_helpers_and_companion_diff()
	local repo, git = make_repo 'msg_helpers'
	vim.fn.writefile({ 'line 1', 'line 2' }, repo .. '/f.txt')
	git('add', 'f.txt')
	git('commit', '-m', 'initial commit')

	-- Comment char resolution (`;`, `auto`, and `core.commentString`).
	assert(commit_msg.resolve_comment_prefix({}, { ['core.commentChar'] = ';' }) == ';')
	assert(commit_msg.resolve_comment_prefix({}, { ['core.commentString'] = '//' }) == '//')
	assert(
		commit_msg.resolve_comment_prefix({
			'',
			'; Please enter the commit message for your changes.',
		}, { ['core.commentChar'] = 'auto' }) == ';'
	)

	-- Verbose scissors split preserves footer.
	local sample = {
		'Subject line',
		'',
		'Body line',
		'',
		'# Please enter the commit message',
		'# ------------------------ >8 ------------------------',
		'# Do not modify or remove the line above.',
		'diff --git a/f.txt b/f.txt',
		'+added',
	}
	assert(commit_msg.extract_message(sample, '#') == 'Subject line\n\nBody line')
	local msg_part, footer_part = commit_msg.split_message_and_footer(sample, '#')
	assert(msg_part[1] == 'Subject line' and footer_part[1] == '')
	assert(footer_part[2]:find('Please enter', 1, true))

	-- History cycling + draft preservation + trailers in Normal & Insert modes.
	local buf = api.nvim_create_buf(false, true)
	api.nvim_set_current_buf(buf)
	api.nvim_buf_set_lines(buf, 0, -1, false, {
		'my live draft',
		'',
		'; Please enter the commit message',
	})
	commit_msg.clear_repo(repo)
	commit_msg.record_submitted(repo, 'failed session msg')
	commit_msg.attach(buf, {
		repo = repo,
		prefix = ';',
		config = { ['user.name'] = 'Jane Dev', ['user.email'] = 'jane@example.com' },
		repo_commits = { { subject = 'initial commit', message = 'initial commit\n' } },
	})

	api.nvim_feedkeys(vim.keycode '<M-p>', 'mx', false)
	assert(api.nvim_buf_get_lines(buf, 0, 1, false)[1] == 'failed session msg')
	assert(api.nvim_buf_get_lines(buf, -2, -1, false)[1] == '; Please enter the commit message')
	api.nvim_feedkeys(vim.keycode '<M-p>', 'mx', false)
	assert(api.nvim_buf_get_lines(buf, 0, 1, false)[1] == 'initial commit')
	api.nvim_feedkeys(vim.keycode '<M-n><M-n>', 'mx', false)
	assert(api.nvim_buf_get_lines(buf, 0, 1, false)[1] == 'my live draft')

	-- <C-c><C-s> inserts Signed-off-by idempotently above comments.
	api.nvim_feedkeys(vim.keycode '<C-c><C-s>', 'mx', false)
	api.nvim_feedkeys(vim.keycode '<C-c><C-s>', 'mx', false)
	local text = table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
	local _, count = text:gsub('Signed%-off%-by: Test Author <author@example%.com>', '')
	assert(count == 1, 'Signed-off-by must be inserted once: ' .. text)

	-- <C-c><C-t> validates and inserts trailer in Insert mode.
	local orig_input = vim.ui.input
	local orig_notify = vim.notify
	local notices = {}
	vim.notify = function(m, l)
		notices[#notices + 1] = { msg = m, level = l }
	end
	vim.ui.input = function(opts, cb)
		assert(opts.prompt == 'Trailer (Key: Value): ')
		cb 'not-a-trailer'
	end
	api.nvim_feedkeys(vim.keycode '<C-c><C-t>', 'mx', false)
	assert(#notices >= 1 and notices[#notices].msg:find('Key: Value', 1, true))
	vim.ui.input = function(_, cb)
		cb 'Reviewed-by: Bob <bob@example.com>'
	end
	api.nvim_feedkeys(vim.keycode 'A<C-c><C-t><Esc>', 'mx', false)
	text = table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
	assert(text:find('Reviewed-by: Bob <bob@example.com>', 1, true), 'missing trailer: ' .. text)
	vim.ui.input = orig_input
	vim.notify = orig_notify
	api.nvim_buf_delete(buf, { force = true })

	-- Companion diff opens, renders foldable staged diff, supports ? help, and closes cleanly.
	vim.fn.writefile({ 'line 1', 'line 2 changed' }, repo .. '/f.txt')
	git('add', 'f.txt')
	local anchor = api.nvim_get_current_win()
	local comp = commit_diff.open(repo, anchor)
	wait_for(function()
		local body = table.concat(api.nvim_buf_get_lines(comp.buf, 0, -1, false), '\n')
		return body:find('f.txt', 1, true) and body:find('+line 2 changed', 1, true)
	end, 'companion diff did not load staged hunk')
	assert(vim.bo[comp.buf].filetype == 'bettergitdiff')
	assert(not vim.bo[comp.buf].modifiable and not vim.bo[comp.buf].buflisted)
	api.nvim_set_current_win(comp.win)
	panel.jump_kind(comp.buf, 'hunk', 1)
	local hnode = panel.node_at(comp.buf)
	assert(hnode and hnode.kind == 'hunk' and hnode.foldable)
	local hwin, hbuf = help.open(comp.buf)
	assert(api.nvim_win_is_valid(hwin))
	local htext = table.concat(api.nvim_buf_get_lines(hbuf, 0, -1, false), '\n')
	assert(htext:find('<Tab>', 1, true) and htext:find(']c', 1, true))
	api.nvim_win_close(hwin, true)
	comp.close()
	assert(not api.nvim_win_is_valid(comp.win))
end

local ok, err = xpcall(function()
	test_editor_finish_abort_and_autosave()
	test_unexpected_close_and_only_window()
	test_non_commit_flow_annotated_tag()
	test_commit_msg_helpers_and_companion_diff()
end, debug.traceback)

vim.fn.delete(temp, 'rf')
if not ok then
	io.stderr:write(err .. '\n')
	vim.cmd 'cquit'
end
print 'PASS: better_git editor bridge, commit message helpers, and staged-diff companion'
vim.cmd 'qa!'
