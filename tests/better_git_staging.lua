-- End-to-end tests for Better Git staging, unstaging, and discarding from the
-- Status buffer (`s`, `u`, `x`, `S`, `U`).
-- Run after cargo build --release:
--   nvim --headless -u NONE -i NONE -l tests/better_git_staging.lua
vim.opt.rtp:prepend(vim.fn.getcwd())

vim.env.GIT_CONFIG_GLOBAL = '/dev/null'
vim.env.GIT_CONFIG_SYSTEM = '/dev/null'
vim.env.GIT_AUTHOR_NAME = 'Test'
vim.env.GIT_AUTHOR_EMAIL = 'test@example.com'
vim.env.GIT_COMMITTER_NAME = 'Test'
vim.env.GIT_COMMITTER_EMAIL = 'test@example.com'

local api = vim.api
require('better_git').setup()
local keymaps = require 'better_git.keymaps'
local panel = require 'lib.panel'
local process = require 'better_git.process'
local status = require 'better_git.status'

local temp = vim.fn.tempname()
vim.fn.mkdir(temp, 'p')

local notifications = {}
local orig_notify = vim.notify
vim.notify = function(msg, level)
	notifications[#notifications + 1] = { msg = tostring(msg), level = level }
end

local function clear_notifications()
	notifications = {}
end

local function has_notification(substr)
	for i = 1, #notifications do
		if notifications[i].msg:find(substr, 1, true) then
			return true
		end
	end
	return false
end

local function git(dir, ...)
	local args = { 'git', '-C', dir, '-c', 'commit.gpgsign=false' }
	vim.list_extend(args, { ... })
	local r = vim.system(args, { text = true }):wait()
	assert(r.code == 0, ('git %s failed: %s'):format(table.concat({ ... }, ' '), r.stderr))
	return r.stdout
end

local function write_bytes(p, s)
	local dir = vim.fs.dirname(p)
	if dir and dir ~= '' then
		vim.fn.mkdir(dir, 'p')
	end
	local f = assert(io.open(p, 'wb'))
	f:write(s)
	f:close()
end

local function read_bytes(p)
	local f = assert(io.open(p, 'rb'))
	local s = f:read '*a'
	f:close()
	return s
end

local function git_show_index(dir, rel)
	local r = vim.system({ 'git', '-C', dir, 'show', ':' .. rel }, { text = false }):wait()
	if r.code ~= 0 then
		return nil
	end
	return r.stdout
end

local function realpath(p)
	return (vim.uv.fs_realpath(p) or p):gsub('/+$', '')
end

local function open_status(dir)
	local done, ok_flag, err_msg
	status.open {
		dir = dir,
		on_done = function(s, e)
			ok_flag, err_msg, done = s, e, true
		end,
	}
	assert(
		vim.wait(5000, function()
			return done
		end),
		'status.open timed out'
	)
	assert(ok_flag, err_msg)
	return api.nvim_get_current_buf(), status.state(dir)
end

local function wait_until(desc, fn)
	assert(vim.wait(5000, fn, 20), 'timed out waiting for: ' .. desc)
end

local function find_node_line(buf, pred)
	local pstate = assert(panel.state(buf))
	for i, n in ipairs(pstate.nodes) do
		if pred(n) then
			return n.start_line, n
		end
	end
	return nil
end

local function find_section_file_line(buf, sec_id, rel_path)
	return find_node_line(buf, function(n)
		return n.kind == 'file' and n.section_id == sec_id and n.path == rel_path
	end)
end

local function find_section_heading_line(buf, sec_id)
	return find_node_line(buf, function(n)
		return n.kind == 'section' and n.section_id == sec_id
	end)
end

local function find_hunk_line(buf, sec_id, rel_path, hunk_idx)
	return find_node_line(buf, function(n)
		return n.kind == 'hunk' and n.section_id == sec_id and n.path == rel_path and n.hunk_index == hunk_idx
	end)
end

local function find_diff_line(buf, sec_id, rel_path, origin, content_substr)
	local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
	local pstate = assert(panel.state(buf))
	for lno = 1, #lines do
		local n = pstate.line_nodes[lno]
		if
			n
			and n.kind == 'diff_line'
			and n.section_id == sec_id
			and n.path == rel_path
			and (not origin or n.origin == origin)
			and lines[lno]:find(content_substr, 1, true)
		then
			return lno, n
		end
	end
end

local function expand_file(buf, st, sec_id, rel_path)
	local lno = assert(find_section_file_line(buf, sec_id, rel_path), 'missing file row ' .. sec_id .. ':' .. rel_path)
	api.nvim_win_set_cursor(0, { lno, 0 })
	api.nvim_feedkeys(vim.keycode '<Tab>', 'xt', false)
	wait_until('expand ' .. sec_id .. ':' .. rel_path, function()
		local dkey = sec_id .. ':' .. rel_path
		return st.diff_cache[dkey] ~= nil and st.expanded_diffs[dkey] == true
	end)
	vim.wait(100, function()
		return false
	end, 20)
end

local function press_normal(key)
	api.nvim_feedkeys(vim.keycode(key), 'xt', false)
end

local function press_visual(l1, l2, key)
	api.nvim_win_set_cursor(0, { l1, 0 })
	api.nvim_feedkeys('V' .. (l2 > l1 and ((l2 - l1) .. 'j') or '') .. key, 'xt', false)
	assert(not api.nvim_get_mode().mode:match '^[vV\22]', 'action must exit visual mode automatically')
end

local function with_select(pick_fn, body)
	local orig = vim.ui.select
	local seen = {}
	vim.ui.select = function(items, opts, cb)
		seen[#seen + 1] = { items = items, prompt = opts and opts.prompt or '' }
		assert(not (opts and opts.prompt and opts.prompt:find('\n', 1, true)), 'prompt must be single-line')
		assert(items[1] == 'Cancel', 'first choice must be Cancel, got: ' .. tostring(items[1]))
		local idx = pick_fn(items, opts and opts.prompt or '', #seen)
		cb(idx and items[idx] or nil, idx)
	end
	local ok, err = xpcall(function()
		body(seen)
	end, debug.traceback)
	vim.ui.select = orig
	if not ok then
		error(err)
	end
	return seen
end

local ok, err = xpcall(function()
	-- 1. Unborn repo: keys, ? help labels, stage/unstage file/section/all, discard new staged file.
	local unborn = temp .. '/unborn'
	vim.fn.mkdir(unborn, 'p')
	git(unborn, 'init', '-b', 'main')
	write_bytes(unborn .. '/a.txt', 'alpha\n')
	write_bytes(unborn .. '/b.txt', 'beta\n')
	write_bytes(unborn .. '/c.txt', 'gamma\n')

	local ubuf, ust = open_status(unborn)
	-- Verify ? help labels and exact modes.
	local expected_labels = {
		s = 'Stage',
		u = 'Unstage',
		x = 'Discard',
		S = 'Stage all',
		U = 'Unstage all',
	}
	local reg = {}
	for _, entry in ipairs(keymaps.get(ubuf)) do
		reg[entry.lhs] = entry
	end
	for key, label in pairs(expected_labels) do
		assert(reg[key] and reg[key].desc == label and reg[key].group == 'Actions', 'missing keymap ' .. key)
	end
	for _, key in ipairs { 's', 'u', 'x' } do
		assert(vim.fn.maparg(key, 'x', false, true).desc == expected_labels[key])
	end

	-- Verify `?` popup displays all 5 keys and labels.
	local qmap
	for _, m in ipairs(api.nvim_buf_get_keymap(ubuf, 'n')) do
		if m.lhs == '?' then
			qmap = m
		end
	end
	qmap.callback()
	local htext = table.concat(api.nvim_buf_get_lines(0, 0, -1, false), '\n')
	for key, label in pairs(expected_labels) do
		assert(htext:find(key, 1, true) and htext:find(label, 1, true), 'help missing ' .. key .. ' ' .. label)
	end
	api.nvim_win_close(0, true)

	-- Stage single untracked file `b.txt`; verify cursor moves to next sibling `c.txt`.
	local b_line = assert(find_section_file_line(ubuf, 'untracked', 'b.txt'))
	api.nvim_win_set_cursor(0, { b_line, 0 })
	press_normal 's'
	wait_until('b.txt staged', function()
		return find_section_file_line(ubuf, 'staged', 'b.txt') ~= nil
			and find_section_file_line(ubuf, 'untracked', 'b.txt') == nil
	end)
	local cur_node = panel.node_at(ubuf)
	assert(cur_node and cur_node.kind == 'file' and cur_node.path == 'c.txt', 'cursor must advance to next sibling c.txt')

	-- Stage last untracked file `c.txt`; verify cursor wraps to first surviving item `a.txt`.
	press_normal 's'
	wait_until('c.txt staged', function()
		return find_section_file_line(ubuf, 'staged', 'c.txt') ~= nil
			and find_section_file_line(ubuf, 'untracked', 'c.txt') == nil
	end)
	local wrap_node = panel.node_at(ubuf)
	assert(wrap_node and wrap_node.kind == 'file' and wrap_node.path == 'a.txt', 'cursor must wrap to first item a.txt')

	-- Unstage single file on unborn HEAD.
	local sb_line = assert(find_section_file_line(ubuf, 'staged', 'b.txt'))
	api.nvim_win_set_cursor(0, { sb_line, 0 })
	press_normal 'u'
	wait_until('b.txt unstaged on unborn', function()
		return find_section_file_line(ubuf, 'staged', 'b.txt') == nil
			and find_section_file_line(ubuf, 'untracked', 'b.txt') ~= nil
	end)

	-- Stage all (S) and Unstage all (U) on unborn HEAD (no confirmation).
	press_normal 'S'
	wait_until('all staged', function()
		return #(ust.data.staged or {}) == 3 and #(ust.data.untracked or {}) == 0
	end)
	press_normal 'U'
	wait_until('all unstaged on unborn', function()
		return #(ust.data.staged or {}) == 0 and #(ust.data.untracked or {}) == 3
	end)

	-- Section heading `s` stages all untracked files.
	local uh_line = assert(find_section_heading_line(ubuf, 'untracked'))
	api.nvim_win_set_cursor(0, { uh_line, 0 })
	press_normal 's'
	wait_until('section staged', function()
		return #(ust.data.staged or {}) == 3
	end)

	-- Discard staged new file on unborn HEAD removes from index and worktree.
	local sa_line = assert(find_section_file_line(ubuf, 'staged', 'a.txt'))
	api.nvim_win_set_cursor(0, { sa_line, 0 })
	with_select(function()
		return 1 -- Cancel
	end, function(seen)
		press_normal 'x'
		assert(#seen == 1 and seen[1].prompt:find('a.txt', 1, true))
	end)
	assert(vim.fn.filereadable(unborn .. '/a.txt') == 1, 'Cancel must not delete a.txt')

	with_select(function()
		return 2 -- Confirm
	end, function(seen)
		press_normal 'x'
		assert(#seen == 1 and seen[1].prompt:find('a.txt', 1, true))
	end)
	wait_until('unborn staged a.txt discarded', function()
		return find_section_file_line(ubuf, 'staged', 'a.txt') == nil
	end)
	assert(vim.fn.filereadable(unborn .. '/a.txt') == 0 and git_show_index(unborn, 'a.txt') == nil)

	-- 2. Partial staging of untracked file via <Tab> + visual `s`, plus directory discard.
	local untr = temp .. '/untr'
	vim.fn.mkdir(untr .. '/mydir', 'p')
	git(untr, 'init', '-b', 'main')
	write_bytes(untr .. '/seed.txt', 'seed\n')
	git(untr, 'add', 'seed.txt')
	git(untr, 'commit', '-m', 'seed')
	write_bytes(untr .. '/partial.txt', 'p1\np2\np3\n')
	write_bytes(untr .. '/mydir/nested.txt', 'gone\n')

	local tbuf, tst = open_status(untr)
	expand_file(tbuf, tst, 'untracked', 'partial.txt')
	local p1_l = assert(find_diff_line(tbuf, 'untracked', 'partial.txt', '+', 'p1'))
	local p2_l = assert(find_diff_line(tbuf, 'untracked', 'partial.txt', '+', 'p2'))
	press_visual(p1_l, p2_l, 's')
	wait_until('partial untracked staged', function()
		return git_show_index(untr, 'partial.txt') == 'p1\np2\n'
	end)
	assert(read_bytes(untr .. '/partial.txt') == 'p1\np2\np3\n')

	-- Discard untracked directory (actually git shows mydir/nested.txt; delete confirms and removes).
	local nd_line = assert(find_section_file_line(tbuf, 'untracked', 'mydir/nested.txt'))
	api.nvim_win_set_cursor(0, { nd_line, 0 })
	with_select(function()
		return 2
	end, function()
		press_normal 'x'
	end)
	wait_until('untracked deleted', function()
		return vim.fn.filereadable(untr .. '/mydir/nested.txt') == 0
	end)
	assert(
		process.entries(realpath(untr))[1].label:find('delete untracked', 1, true)
			or process.entries(realpath(untr))[2].label:find('delete untracked', 1, true)
	)

	-- 3. Multi-hunk visual line selection, hunk staging/unstaging/discarding, context-only no-op,
	--    staged+unstaged discard preserving non-overlapping edit and refusing overlap.
	local mh = temp .. '/mh'
	vim.fn.mkdir(mh, 'p')
	git(mh, 'init', '-b', 'main')
	local base = {}
	for i = 1, 16 do
		base[i] = ('row %02d'):format(i)
	end
	write_bytes(mh .. '/doc.txt', table.concat(base, '\n') .. '\n')
	git(mh, 'add', 'doc.txt')
	git(mh, 'commit', '-m', 'base')
	local mod = vim.deepcopy(base)
	mod[1] = 'row 01 TOP'
	mod[16] = 'row 16 BOT'
	write_bytes(mh .. '/doc.txt', table.concat(mod, '\n') .. '\n')

	local mbuf, mst = open_status(mh)
	expand_file(mbuf, mst, 'unstaged', 'doc.txt')

	-- Context-only visual selection performs no mutation and notifies.
	clear_notifications()
	local ctx_l = assert(find_diff_line(mbuf, 'unstaged', 'doc.txt', ' ', 'row 02'))
	press_visual(ctx_l, ctx_l, 's')
	assert(has_notification 'No changed lines selected')
	assert(git_show_index(mh, 'doc.txt') == table.concat(base, '\n') .. '\n')

	-- Multi-hunk visual line selection spanning hunk 1 and hunk 2 stages selected lines.
	local h1_plus = assert(find_diff_line(mbuf, 'unstaged', 'doc.txt', '+', 'row 01 TOP'))
	local h2_plus = assert(find_diff_line(mbuf, 'unstaged', 'doc.txt', '+', 'row 16 BOT'))
	local h1_minus = assert(find_diff_line(mbuf, 'unstaged', 'doc.txt', '-', 'row 01'))
	press_visual(h1_minus, h2_plus, 's')
	wait_until('multi-hunk staged', function()
		return find_section_file_line(mbuf, 'staged', 'doc.txt') ~= nil
	end)
	assert(h1_plus)
	assert(git_show_index(mh, 'doc.txt'):find('row 01 TOP', 1, true))
	-- row 16 BOT was added, row 16 minus might also be in range
	assert(find_section_file_line(mbuf, 'staged', 'doc.txt'))

	-- Unstage whole file to cleanly test single-hunk discard & staged+unstaged discard.
	press_normal 'U'
	wait_until('unstaged doc.txt', function()
		return find_section_file_line(mbuf, 'staged', 'doc.txt') == nil
	end)

	-- Stage hunk 1 only via `s` on hunk header.
	expand_file(mbuf, mst, 'unstaged', 'doc.txt')
	local hk1 = assert(find_hunk_line(mbuf, 'unstaged', 'doc.txt', 1))
	api.nvim_win_set_cursor(0, { hk1, 0 })
	press_normal 's'
	wait_until('hunk 1 staged', function()
		return git_show_index(mh, 'doc.txt'):find('row 01 TOP', 1, true) ~= nil
			and git_show_index(mh, 'doc.txt'):find('row 16\n', 1, true) ~= nil
			and find_section_file_line(mbuf, 'staged', 'doc.txt') ~= nil
	end)

	-- Discard staged doc.txt (which also has unstaged hunk 2): preserves row 16 BOT!
	local sdoc_line = assert(find_section_file_line(mbuf, 'staged', 'doc.txt'))
	api.nvim_win_set_cursor(0, { sdoc_line, 0 })
	with_select(function()
		return 2
	end, function()
		press_normal 'x'
	end)
	wait_until('staged doc.txt discarded preserving unstaged', function()
		return find_section_file_line(mbuf, 'staged', 'doc.txt') == nil
	end)
	assert(git_show_index(mh, 'doc.txt'):find('^row 01\n'))
	assert(read_bytes(mh .. '/doc.txt'):find('^row 01\n') and read_bytes(mh .. '/doc.txt'):find('row 16 BOT\n', 1, true))

	-- Overlapping staged + unstaged discard fails cleanly with concise notification.
	write_bytes(mh .. '/doc.txt', table.concat(base, '\n') .. '\n')
	git(mh, 'add', 'doc.txt')
	local ov1 = vim.deepcopy(base)
	ov1[1] = 'row 01 STAGED'
	write_bytes(mh .. '/doc.txt', table.concat(ov1, '\n') .. '\n')
	git(mh, 'add', 'doc.txt')
	local ov2 = vim.deepcopy(base)
	ov2[1] = 'row 01 UNSTAGED OVERLAP'
	write_bytes(mh .. '/doc.txt', table.concat(ov2, '\n') .. '\n')
	status.refresh(mh)
	wait_until('overlap refreshed', function()
		return find_section_file_line(mbuf, 'staged', 'doc.txt') ~= nil
			and find_section_file_line(mbuf, 'unstaged', 'doc.txt') ~= nil
	end)
	clear_notifications()
	api.nvim_win_set_cursor(0, { assert(find_section_file_line(mbuf, 'staged', 'doc.txt')), 0 })
	with_select(function()
		return 2
	end, function()
		press_normal 'x'
	end)
	wait_until('overlap error notified', function()
		return has_notification 'press $ for details'
	end)
	assert(git_show_index(mh, 'doc.txt'):find('row 01 STAGED', 1, true), 'failed overlap must preserve index')

	-- 4. Multi-file visual selection: mixed Untracked+Unstaged works; Staged+Unstaged rejected.
	local mf = temp .. '/mf'
	vim.fn.mkdir(mf, 'p')
	git(mf, 'init', '-b', 'main')
	write_bytes(mf .. '/f1.txt', '1\n')
	write_bytes(mf .. '/f2.txt', '2\n')
	git(mf, 'add', '.')
	git(mf, 'commit', '-m', 'base')
	write_bytes(mf .. '/f1.txt', '1 staged\n')
	git(mf, 'add', 'f1.txt')
	write_bytes(mf .. '/f2.txt', '2 unstaged\n')
	write_bytes(mf .. '/u1.txt', 'untracked\n')

	local mfbuf, mfst = open_status(mf)
	local u1_l = assert(find_section_file_line(mfbuf, 'untracked', 'u1.txt'))
	local f2_l = assert(find_section_file_line(mfbuf, 'unstaged', 'f2.txt'))
	local f1_l = assert(find_section_file_line(mfbuf, 'staged', 'f1.txt'))

	-- Incompatible mix: Unstaged + Staged must be rejected.
	clear_notifications()
	press_visual(f2_l, f1_l, 's')
	assert(has_notification 'Cannot mix Staged changes')
	assert(find_section_file_line(mfbuf, 'unstaged', 'f2.txt'))

	-- Compatible mix: Untracked + Unstaged stages both in one native call.
	press_visual(u1_l, f2_l, 's')
	wait_until('mixed untracked+unstaged staged', function()
		return #(mfst.data.staged or {}) == 3 and #(mfst.data.untracked or {}) == 0 and #(mfst.data.unstaged or {}) == 0
	end)

	-- 5. Conflicted files: clean stages without prompt; markers prompt with Cancel first.
	local cf = temp .. '/cf'
	vim.fn.mkdir(cf, 'p')
	git(cf, 'init', '-b', 'main')
	write_bytes(cf .. '/m.txt', 'base\n')
	git(cf, 'add', 'm.txt')
	git(cf, 'commit', '-m', 'base')
	git(cf, 'checkout', '-b', 'side')
	write_bytes(cf .. '/m.txt', 'side\n')
	git(cf, 'commit', '-am', 'side')
	git(cf, 'checkout', 'main')
	write_bytes(cf .. '/m.txt', 'main\n')
	git(cf, 'commit', '-am', 'main')
	local mr = vim.system({ 'git', '-C', cf, 'merge', 'side' }, { text = true }):wait()
	assert(mr.code ~= 0)

	local cbuf = open_status(cf)
	local cm_line = assert(find_section_file_line(cbuf, 'unstaged', 'm.txt'))
	api.nvim_win_set_cursor(0, { cm_line, 0 })
	with_select(function()
		return 1 -- Cancel
	end, function(seen)
		press_normal 's'
		assert(#seen == 1 and seen[1].prompt:find('conflict markers', 1, true))
	end)
	assert(find_section_file_line(cbuf, 'unstaged', 'm.txt'))

	-- Resolve markers and verify staging runs immediately without prompt.
	write_bytes(cf .. '/m.txt', 'resolved cleanly\n')
	with_select(function()
		error 'must not prompt when conflict markers are gone'
	end, function(seen)
		press_normal 's'
		assert(#seen == 0)
	end)
	wait_until('conflict resolved', function()
		return find_section_file_line(cbuf, 'staged', 'm.txt') ~= nil
			and find_section_file_line(cbuf, 'unstaged', 'm.txt') == nil
	end)

	-- 6. Whole-file-only items (binary, symlink, mode-only, pure rename, submodule).
	local wf = temp .. '/wf'
	local sub_src = temp .. '/wf_sub'
	vim.fn.mkdir(wf, 'p')
	vim.fn.mkdir(sub_src, 'p')
	git(sub_src, 'init', '-b', 'main')
	write_bytes(sub_src .. '/s.txt', 's1\n')
	git(sub_src, 'add', '.')
	git(sub_src, 'commit', '-m', 's1')
	git(wf, 'init', '-b', 'main')
	write_bytes(wf .. '/bin.dat', 'a\0b\0c')
	write_bytes(wf .. '/mode.sh', '#!/bin/sh\necho hi\n')
	write_bytes(wf .. '/ren_a.txt', 'body\n')
	write_bytes(wf .. '/type.txt', 'regular\n')
	git(wf, 'add', '.')
	git(wf, 'commit', '-m', 'base')
	git(wf, '-c', 'protocol.file.allow=always', 'submodule', 'add', sub_src, 'sub')
	git(wf, 'commit', '-m', 'add sub')

	write_bytes(wf .. '/bin.dat', 'x\0y\0z\0w')
	vim.uv.fs_chmod(wf .. '/mode.sh', tonumber('755', 8))
	vim.fn.delete(wf .. '/type.txt')
	vim.uv.fs_symlink('mode.sh', wf .. '/type.txt')
	git(wf, 'mv', 'ren_a.txt', 'ren_b.txt')

	local wfbuf, wfst = open_status(wf)
	-- Expanding binary file renders diff_meta; pressing `s` on it explains whole-file-only.
	expand_file(wfbuf, wfst, 'unstaged', 'bin.dat')
	local bmeta = assert(find_node_line(wfbuf, function(n)
		return n.kind == 'diff_meta' and n.path == 'bin.dat'
	end))
	clear_notifications()
	api.nvim_win_set_cursor(0, { bmeta, 0 })
	press_normal 's'
	assert(has_notification 'whole')

	-- Whole-file staging of binary works.
	api.nvim_win_set_cursor(0, { assert(find_section_file_line(wfbuf, 'unstaged', 'bin.dat')), 0 })
	press_normal 's'
	wait_until('binary staged', function()
		return find_section_file_line(wfbuf, 'staged', 'bin.dat') ~= nil
	end)

	-- Discard staged rename restores ren_a.txt and removes ren_b.txt.
	api.nvim_win_set_cursor(0, { assert(find_section_file_line(wfbuf, 'staged', 'ren_b.txt')), 0 })
	with_select(function()
		return 2
	end, function()
		press_normal 'x'
	end)
	wait_until('staged rename discarded', function()
		return vim.fn.filereadable(wf .. '/ren_a.txt') == 1 and vim.fn.filereadable(wf .. '/ren_b.txt') == 0
	end)

	-- 7. CRLF, no-trailing-newline, line 1, last line, `-`-prefixed and glob paths, >200 CLI batch.
	local edge = temp .. '/edge'
	vim.fn.mkdir(edge, 'p')
	git(edge, 'init', '-b', 'main')
	write_bytes(edge .. '/crlf.txt', 'c1\r\nc2\r\nc3\r\n')
	write_bytes(edge .. '/noeol.txt', 'l1\nl2')
	write_bytes(edge .. '/-dash.txt', 'd1\nd2\n')
	write_bytes(edge .. '/a[1].txt', 'glob\n')
	git(edge, 'add', '--', 'crlf.txt', 'noeol.txt', '-dash.txt', 'a[1].txt')
	git(edge, 'commit', '-m', 'edge base')

	write_bytes(edge .. '/crlf.txt', 'c1\r\nc2 EDIT\r\nc3\r\n')
	write_bytes(edge .. '/noeol.txt', 'l1\nl2 EDIT')
	write_bytes(edge .. '/-dash.txt', 'd1\nd2 EDIT\n')
	write_bytes(edge .. '/a[1].txt', 'glob EDIT\n')

	local ebuf, est = open_status(edge)
	expand_file(ebuf, est, 'unstaged', 'crlf.txt')
	api.nvim_win_set_cursor(0, { assert(find_hunk_line(ebuf, 'unstaged', 'crlf.txt', 1)), 0 })
	press_normal 's'
	wait_until('crlf staged', function()
		return git_show_index(edge, 'crlf.txt') == 'c1\r\nc2 EDIT\r\nc3\r\n'
	end)

	expand_file(ebuf, est, 'unstaged', 'noeol.txt')
	api.nvim_win_set_cursor(0, { assert(find_hunk_line(ebuf, 'unstaged', 'noeol.txt', 1)), 0 })
	press_normal 's'
	wait_until('noeol staged', function()
		return git_show_index(edge, 'noeol.txt') == 'l1\nl2 EDIT'
	end)

	api.nvim_win_set_cursor(0, { assert(find_section_file_line(ebuf, 'unstaged', '-dash.txt')), 0 })
	press_normal 's'
	wait_until('dash staged', function()
		return git_show_index(edge, '-dash.txt') == 'd1\nd2 EDIT\n'
	end)

	-- Glob metacharacter filename stages and unstages literally via --literal-pathspecs.
	api.nvim_win_set_cursor(0, { assert(find_section_file_line(ebuf, 'unstaged', 'a[1].txt')), 0 })
	press_normal 's'
	wait_until('glob path staged', function()
		return git_show_index(edge, 'a[1].txt') == 'glob EDIT\n'
			and find_section_file_line(ebuf, 'staged', 'a[1].txt') ~= nil
	end)
	api.nvim_win_set_cursor(0, { assert(find_section_file_line(ebuf, 'staged', 'a[1].txt')), 0 })
	press_normal 'u'
	wait_until('glob path unstaged', function()
		return git_show_index(edge, 'a[1].txt') == 'glob\n'
			and find_section_file_line(ebuf, 'unstaged', 'a[1].txt') ~= nil
	end)

	-- >200 files staged via section heading (pathspec-from-file), U (git reset -q), and S (git add -A).
	local huge = temp .. '/huge'
	vim.fn.mkdir(huge, 'p')
	git(huge, 'init', '-b', 'main')
	for i = 1, 210 do
		write_bytes(('%s/h_%03d.txt'):format(huge, i), 'x\n')
	end
	local hbuf, hst = open_status(huge)
	local entries_before = #process.entries(realpath(huge))
	api.nvim_win_set_cursor(0, { assert(find_section_heading_line(hbuf, 'untracked')), 0 })
	press_normal 's'
	wait_until('210 files staged via section heading', function()
		return #(hst.data.staged or {}) == 210 and #(hst.data.untracked or {}) == 0
	end)
	assert(#process.entries(realpath(huge)) == entries_before + 1, 'huge section batch must produce 1 process entry')
	assert(process.entries(realpath(huge))[1].kind == 'cli', 'huge section batch must use git CLI')

	press_normal 'U'
	wait_until('210 files unstaged via U', function()
		return #(hst.data.staged or {}) == 0 and #(hst.data.untracked or {}) == 210
	end)
	assert(process.entries(realpath(huge))[1].kind == 'cli', 'U must use git CLI')

	local entries_before_s = #process.entries(realpath(huge))
	press_normal 'S'
	wait_until('210 files staged via S', function()
		return #(hst.data.staged or {}) == 210 and #(hst.data.untracked or {}) == 0
	end)
	assert(#process.entries(realpath(huge)) == entries_before_s + 1, 'S must produce 1 process entry')
	assert(process.entries(realpath(huge))[1].kind == 'cli', 'S must use git CLI')

	-- 8. Safety: stale-diff refusal, unsaved buffer prompt (Cancel vs Save), post-discard checktime.
	local safe = temp .. '/safe'
	vim.fn.mkdir(safe, 'p')
	git(safe, 'init', '-b', 'main')
	write_bytes(safe .. '/s.txt', 'line 1\nline 2\nline 3\n')
	git(safe, 'add', 's.txt')
	git(safe, 'commit', '-m', 'base')
	write_bytes(safe .. '/s.txt', 'line 1\nline 2 EDIT\nline 3\n')

	local sbuf, sst = open_status(safe)
	expand_file(sbuf, sst, 'unstaged', 's.txt')

	-- Modify file on disk behind Status's back -> stale hunk discard fails safely & auto-refreshes.
	write_bytes(safe .. '/s.txt', 'line 1\nline 2 STALE\nline 3\n')
	clear_notifications()
	api.nvim_win_set_cursor(0, { assert(find_hunk_line(sbuf, 'unstaged', 's.txt', 1)), 0 })
	with_select(function()
		return 2
	end, function()
		press_normal 'x'
	end)
	wait_until('stale discard failed and refreshed', function()
		local text = table.concat(api.nvim_buf_get_lines(sbuf, 0, -1, false), '\n')
		return has_notification 'press $ for details' and text:find('+line 2 STALE', 1, true) ~= nil
	end)
	assert(read_bytes(safe .. '/s.txt') == 'line 1\nline 2 STALE\nline 3\n')

	-- External index update behind Status's back -> stale hunk stage fails safely & auto-refreshes.
	write_bytes(safe .. '/s.txt', 'line 1\nline 2 IDX_CHANGE\nline 3\n')
	git(safe, 'add', 's.txt')
	clear_notifications()
	api.nvim_win_set_cursor(0, { assert(find_hunk_line(sbuf, 'unstaged', 's.txt', 1)), 0 })
	press_normal 's'
	wait_until('stale stage failed and refreshed', function()
		return has_notification 'press $ for details'
			and find_section_file_line(sbuf, 'staged', 's.txt') ~= nil
			and find_section_file_line(sbuf, 'unstaged', 's.txt') == nil
	end)
	assert(git_show_index(safe, 's.txt') == 'line 1\nline 2 IDX_CHANGE\nline 3\n')

	-- Reset s.txt to unstaged for the unsaved buffer prompt test.
	git(safe, 'reset', '-q', 'HEAD', '--', 's.txt')
	write_bytes(safe .. '/s.txt', 'line 1\nline 2 EDIT\nline 3\n')
	status.refresh(safe)
	wait_until('s.txt back in unstaged', function()
		return find_section_file_line(sbuf, 'unstaged', 's.txt') ~= nil
			and find_section_file_line(sbuf, 'staged', 's.txt') == nil
	end)

	-- Unsaved Neovim buffer prompt: Cancel aborts; Save and continue saves and stages.
	local file_buf = vim.fn.bufadd(safe .. '/s.txt')
	vim.fn.bufload(file_buf)
	api.nvim_buf_set_lines(file_buf, 1, 2, false, { 'line 2 UNSAVED' })
	assert(vim.bo[file_buf].modified == true)
	api.nvim_set_current_buf(sbuf)
	api.nvim_win_set_cursor(0, { assert(find_section_file_line(sbuf, 'unstaged', 's.txt')), 0 })
	with_select(function()
		return 1 -- Cancel
	end, function(seen)
		press_normal 's'
		assert(#seen == 1 and seen[1].prompt:find('modified buffer', 1, true))
	end)
	assert(vim.bo[file_buf].modified == true)
	assert(git_show_index(safe, 's.txt') == 'line 1\nline 2\nline 3\n')

	with_select(function()
		return 2 -- Save and continue
	end, function()
		press_normal 's'
	end)
	wait_until('saved and staged', function()
		return not vim.bo[file_buf].modified
			and git_show_index(safe, 's.txt'):find('UNSAVED', 1, true) ~= nil
			and find_section_file_line(sbuf, 'staged', 's.txt') ~= nil
	end)

	-- Post-discard checktime reloads open buffer immediately.
	api.nvim_win_set_cursor(0, { assert(find_section_file_line(sbuf, 'staged', 's.txt')), 0 })
	with_select(function()
		return 2
	end, function()
		press_normal 'x'
	end)
	wait_until('discard reloaded buffer', function()
		return api.nvim_buf_get_lines(file_buf, 1, 2, false)[1] == 'line 2'
	end)

	-- 9. Live fs_event watching refreshes expanded files and .git/index externally.
	local watch_repo = temp .. '/watch'
	vim.fn.mkdir(watch_repo, 'p')
	git(watch_repo, 'init', '-b', 'main')
	write_bytes(watch_repo .. '/w.txt', 'w1\nw2\nw3\n')
	git(watch_repo, 'add', 'w.txt')
	git(watch_repo, 'commit', '-m', 'watch base')
	write_bytes(watch_repo .. '/w.txt', 'w1\nw2 FIRST\nw3\n')

	local wbuf, wst = open_status(watch_repo)
	expand_file(wbuf, wst, 'unstaged', 'w.txt')

	-- External write without FocusGained/BufWritePost refreshes diff automatically.
	write_bytes(watch_repo .. '/w.txt', 'w1\nw2 LIVE_REFRESH\nw3\n')
	wait_until('external edit auto-refreshed', function()
		local text = table.concat(api.nvim_buf_get_lines(wbuf, 0, -1, false), '\n')
		return text:find('+w2 LIVE_REFRESH', 1, true) ~= nil
	end)

	-- Immediate partial discard right after external write fails safely via git apply & refreshes.
	write_bytes(watch_repo .. '/w.txt', 'w1\nw2 RACE_EDIT\nw3\n')
	clear_notifications()
	api.nvim_win_set_cursor(0, { assert(find_hunk_line(wbuf, 'unstaged', 'w.txt', 1)), 0 })
	with_select(function()
		return 2
	end, function()
		press_normal 'x'
	end)
	wait_until('stale discard failed safely and refreshed during debounce window', function()
		local text = table.concat(api.nvim_buf_get_lines(wbuf, 0, -1, false), '\n')
		return has_notification 'press $ for details' and text:find('+w2 RACE_EDIT', 1, true) ~= nil
	end)
	assert(read_bytes(watch_repo .. '/w.txt') == 'w1\nw2 RACE_EDIT\nw3\n')

	-- External git add (updating .git/index) auto-refreshes Status without FocusGained.
	git(watch_repo, 'add', 'w.txt')
	wait_until('external git add auto-refreshed', function()
		return find_section_file_line(wbuf, 'staged', 'w.txt') ~= nil
			and find_section_file_line(wbuf, 'unstaged', 'w.txt') == nil
	end)

	-- Wiping Status buffer closes all fs_event watchers cleanly.
	assert(next(wst.watchers) ~= nil, 'expected active watchers while Status is open')
	api.nvim_buf_delete(wbuf, { force = true })
	assert(next(wst.watchers) == nil, 'BufWipeout must close all watchers')

	-- 10. Review regressions:
	--     a) glob discard safety (unstaged and staged)
	--     b) partial u (hunk & visual lines) and partial x (staged hunk)
	--     c) partial hunk cursor fallback from diff_line shifts down to hunk 1
	--     d) visual selection mixing diff lines with non-worktree section rejected
	--     e) staged rename overwriting a tracked file restores both on discard
	--     f) partial action with modified buffer refreshes instead of applying stale patch
	--     g) <S-Tab> level 4 expansion watches expanded files via fs_event

	-- (a) Glob discard safety: discarding `a[1].txt` must not revert `a1.txt`.
	local glob_repo = temp .. '/glob_discard'
	vim.fn.mkdir(glob_repo, 'p')
	git(glob_repo, 'init', '-b', 'main')
	write_bytes(glob_repo .. '/a1.txt', 'one\n')
	write_bytes(glob_repo .. '/a[1].txt', 'bracket\n')
	git(glob_repo, 'add', '--', 'a1.txt', 'a[1].txt')
	git(glob_repo, 'commit', '-m', 'glob base')
	write_bytes(glob_repo .. '/a1.txt', 'one EDITED\n')
	write_bytes(glob_repo .. '/a[1].txt', 'bracket EDITED\n')

	local gbuf = open_status(glob_repo)
	api.nvim_win_set_cursor(0, { assert(find_section_file_line(gbuf, 'unstaged', 'a[1].txt')), 0 })
	with_select(function()
		return 2
	end, function()
		press_normal 'x'
	end)
	wait_until('unstaged glob discarded', function()
		return find_section_file_line(gbuf, 'unstaged', 'a[1].txt') == nil
	end)
	assert(read_bytes(glob_repo .. '/a[1].txt') == 'bracket\n', 'a[1].txt must be reverted')
	assert(read_bytes(glob_repo .. '/a1.txt') == 'one EDITED\n', 'a1.txt must not be reverted by glob')

	-- Same check for staged discard (`git checkout HEAD`).
	write_bytes(glob_repo .. '/a[1].txt', 'bracket STAGED\n')
	git(glob_repo, 'add', '--', 'a[1].txt')
	status.refresh(glob_repo)
	wait_until('staged glob visible', function()
		return find_section_file_line(gbuf, 'staged', 'a[1].txt') ~= nil
	end)
	api.nvim_win_set_cursor(0, { assert(find_section_file_line(gbuf, 'staged', 'a[1].txt')), 0 })
	with_select(function()
		return 2
	end, function()
		press_normal 'x'
	end)
	wait_until('staged glob discarded', function()
		return find_section_file_line(gbuf, 'staged', 'a[1].txt') == nil
	end)
	assert(read_bytes(glob_repo .. '/a[1].txt') == 'bracket\n', 'staged a[1].txt must be reverted')
	assert(read_bytes(glob_repo .. '/a1.txt') == 'one EDITED\n', 'a1.txt must stay edited after staged glob discard')

	-- (b), (c), (d) Multi-hunk partial u, partial staged x, cursor fallback, and bad visual mix.
	local p_repo = temp .. '/partial_adv'
	vim.fn.mkdir(p_repo, 'p')
	git(p_repo, 'init', '-b', 'main')
	local pbase = {}
	for i = 1, 24 do
		pbase[i] = ('L%02d'):format(i)
	end
	write_bytes(p_repo .. '/multi.txt', table.concat(pbase, '\n') .. '\n')
	git(p_repo, 'add', 'multi.txt')
	git(p_repo, 'commit', '-m', 'multi base')
	-- Make hunk 1 larger than hunk 2 so staging hunk 1 from a late diff_line tests shifted hunk ID fallback.
	local pmod = vim.deepcopy(pbase)
	pmod[1] = 'L01 A'
	pmod[2] = 'L02 A'
	pmod[3] = 'L03 A'
	pmod[4] = 'L04 A'
	pmod[24] = 'L24 B'
	write_bytes(p_repo .. '/multi.txt', table.concat(pmod, '\n') .. '\n')

	local pbuf, pst = open_status(p_repo)
	expand_file(pbuf, pst, 'unstaged', 'multi.txt')
	local last_h1_line = assert(find_diff_line(pbuf, 'unstaged', 'multi.txt', '+', 'L04 A'))
	-- Select hunk 1 header? No, single-line Normal `s` on the diff line inside hunk 1.
	api.nvim_win_set_cursor(0, { last_h1_line, 0 })
	press_normal 's'
	wait_until('hunk 1 staged from diff_line', function()
		return git_show_index(p_repo, 'multi.txt'):find('L04 A', 1, true) ~= nil
			and find_section_file_line(pbuf, 'staged', 'multi.txt') ~= nil
	end)
	local pnode = panel.node_at(pbuf)
	assert(
		pnode and pnode.kind == 'hunk' and pnode.path == 'multi.txt' and pnode.hunk_index == 1,
		('expected cursor on shifted hunk 1 of multi.txt, got %s'):format(vim.inspect(pnode and pnode.id))
	)

	-- Stage remaining hunk so both hunks are in Staged changes.
	press_normal 's'
	wait_until('both hunks staged', function()
		return find_section_file_line(pbuf, 'unstaged', 'multi.txt') == nil
			and find_section_file_line(pbuf, 'staged', 'multi.txt') ~= nil
	end)
	expand_file(pbuf, pst, 'staged', 'multi.txt')

	-- (d) Visual selection combining staged diff lines with Recent commits heading is refused.
	local s_h1 = assert(find_diff_line(pbuf, 'staged', 'multi.txt', '+', 'L01 A'))
	local recent_hdr = assert(find_section_heading_line(pbuf, 'recent'))
	clear_notifications()
	press_visual(s_h1, recent_hdr, 'u')
	assert(has_notification 'Incompatible selection', 'diff + non-worktree section must be refused')
	assert(git_show_index(p_repo, 'multi.txt'):find('L01 A', 1, true) ~= nil)

	-- (b) Partial visual `u` unstages only selected staged line(s).
	local s_l01_m = assert(find_diff_line(pbuf, 'staged', 'multi.txt', '-', 'L01'))
	local s_l01_p = assert(find_diff_line(pbuf, 'staged', 'multi.txt', '+', 'L01 A'))
	press_visual(s_l01_m, s_l01_p, 'u')
	wait_until('single staged line unstaged via visual u', function()
		local idx = git_show_index(p_repo, 'multi.txt')
		return idx:find('^L01\n') ~= nil and idx:find('L02 A', 1, true) ~= nil
	end)

	-- Partial `x` on staged hunk 2 discards it from index and worktree (preserving non-overlapping unstaged L01 A and staged L02 A..L04 A).
	wait_until('staged diff refreshed after visual u', function()
		return find_diff_line(pbuf, 'staged', 'multi.txt', '+', 'L01 A') == nil
			and find_hunk_line(pbuf, 'staged', 'multi.txt', 2) ~= nil
	end)
	local s_hk2 = assert(find_hunk_line(pbuf, 'staged', 'multi.txt', 2))
	api.nvim_win_set_cursor(0, { s_hk2, 0 })
	with_select(function()
		return 2
	end, function()
		press_normal 'x'
	end)
	wait_until('staged hunk 2 discarded', function()
		local idx = git_show_index(p_repo, 'multi.txt')
		local wt = read_bytes(p_repo .. '/multi.txt')
		return idx:find('L24 B', 1, true) == nil
			and idx:find('L24\n', 1, true) ~= nil
			and wt:find('L24 B', 1, true) == nil
			and find_hunk_line(pbuf, 'staged', 'multi.txt', 2) == nil
	end)
	local p_wt = read_bytes(p_repo .. '/multi.txt')
	assert(p_wt:find('L24\n', 1, true) ~= nil and p_wt:find('L24 B', 1, true) == nil, 'staged hunk 2 must be reverted in worktree')
	assert(p_wt:find('^L01 A\n') ~= nil and p_wt:find('L02 A\n', 1, true) ~= nil, 'other edits must be preserved')

	-- Partial `u` on remaining staged hunk 1 header unstages it.
	local s_hk1 = assert(find_hunk_line(pbuf, 'staged', 'multi.txt', 1))
	api.nvim_win_set_cursor(0, { s_hk1, 0 })
	press_normal 'u'
	wait_until('staged hunk 1 unstaged', function()
		return find_section_file_line(pbuf, 'staged', 'multi.txt') == nil
	end)
	assert(git_show_index(p_repo, 'multi.txt'):find('L02\n', 1, true) ~= nil)
	assert(read_bytes(p_repo .. '/multi.txt'):find('^L01 A\n') ~= nil)

	-- (e) Staged rename overwriting an existing tracked file (`git mv -f a.txt b.txt`).
	local r_repo = temp .. '/ren_overwrite'
	vim.fn.mkdir(r_repo, 'p')
	git(r_repo, 'init', '-b', 'main')
	write_bytes(r_repo .. '/a.txt', 'original A\n')
	write_bytes(r_repo .. '/b.txt', 'original B\n')
	git(r_repo, 'add', 'a.txt', 'b.txt')
	git(r_repo, 'commit', '-m', 'ren base')
	git(r_repo, 'mv', '-f', 'a.txt', 'b.txt')

	local rbuf = open_status(r_repo)
	local ren_line = assert(find_node_line(rbuf, function(n)
		return n.kind == 'file' and n.section_id == 'staged' and n.status == 'renamed' and n.path == 'b.txt'
	end))
	api.nvim_win_set_cursor(0, { ren_line, 0 })
	with_select(function()
		return 2
	end, function()
		press_normal 'x'
	end)
	wait_until('overwritten staged rename discarded', function()
		return find_section_file_line(rbuf, 'staged', 'b.txt') == nil
			and find_section_file_line(rbuf, 'staged', 'a.txt') == nil
	end)
	assert(read_bytes(r_repo .. '/a.txt') == 'original A\n', 'a.txt must be restored')
	assert(read_bytes(r_repo .. '/b.txt') == 'original B\n', 'overwritten b.txt must be restored, not deleted')

	-- (f) Partial action with modified Neovim buffer refreshes instead of applying stale patch.
	local dirty_repo = temp .. '/dirty_partial'
	vim.fn.mkdir(dirty_repo, 'p')
	git(dirty_repo, 'init', '-b', 'main')
	write_bytes(dirty_repo .. '/d.txt', 'd1\nd2\nd3\n')
	git(dirty_repo, 'add', 'd.txt')
	git(dirty_repo, 'commit', '-m', 'dirty base')
	write_bytes(dirty_repo .. '/d.txt', 'd1\nd2 DISK\nd3\n')

	local dbuf, dst = open_status(dirty_repo)
	expand_file(dbuf, dst, 'unstaged', 'd.txt')
	local d_fbuf = vim.fn.bufadd(dirty_repo .. '/d.txt')
	vim.fn.bufload(d_fbuf)
	api.nvim_buf_set_lines(d_fbuf, 1, 2, false, { 'd2 BUFFER_SAVED' })
	assert(vim.bo[d_fbuf].modified == true)
	api.nvim_set_current_buf(dbuf)
	api.nvim_win_set_cursor(0, { assert(find_hunk_line(dbuf, 'unstaged', 'd.txt', 1)), 0 })
	clear_notifications()
	with_select(function()
		return 2 -- Save and continue
	end, function(seen)
		press_normal 's'
		assert(#seen == 1 and seen[1].prompt:find('modified buffer', 1, true))
	end)
	wait_until('dirty partial saved and refreshed without staging stale patch', function()
		local text = table.concat(api.nvim_buf_get_lines(dbuf, 0, -1, false), '\n')
		return not vim.bo[d_fbuf].modified
			and has_notification 'retry on the updated diff'
			and text:find('+d2 BUFFER_SAVED', 1, true) ~= nil
	end)
	assert(git_show_index(dirty_repo, 'd.txt') == 'd1\nd2\nd3\n', 'stale pre-save patch must not be staged')

	-- (g) <S-Tab> level 4 expansion watches expanded files via fs_event.
	local s_tab_repo = temp .. '/stab_watch'
	vim.fn.mkdir(s_tab_repo, 'p')
	git(s_tab_repo, 'init', '-b', 'main')
	write_bytes(s_tab_repo .. '/t.txt', 't1\nt2\nt3\n')
	git(s_tab_repo, 'add', 't.txt')
	git(s_tab_repo, 'commit', '-m', 'stab base')
	write_bytes(s_tab_repo .. '/t.txt', 't1\nt2 INIT\nt3\n')

	local stbuf, stst = open_status(s_tab_repo)
	press_normal '<S-Tab>' -- level 3
	wait_until('S-Tab level 3 loaded diff', function()
		return stst.diff_cache['unstaged:t.txt'] ~= nil
	end)
	press_normal '<S-Tab>' -- level 4 (unfolded)
	wait_until('S-Tab level 4 visible', function()
		local text = table.concat(api.nvim_buf_get_lines(stbuf, 0, -1, false), '\n')
		return text:find('+t2 INIT', 1, true) ~= nil
	end)
	assert(stst.watchers[realpath(s_tab_repo)] ~= nil, 'expected S-Tab directory watcher')
	-- Allow macOS FSEvents stream arming to settle before writing (matching expand_file).
	vim.wait(100, function()
		return false
	end, 20)
	write_bytes(s_tab_repo .. '/t.txt', 't1\nt2 STAB_LIVE\nt3\n')
	wait_until('S-Tab expanded file auto-refreshed', function()
		local text = table.concat(api.nvim_buf_get_lines(stbuf, 0, -1, false), '\n')
		return text:find('+t2 STAB_LIVE', 1, true) ~= nil
	end)
	api.nvim_buf_delete(stbuf, { force = true })
end, debug.traceback)

vim.notify = orig_notify
vim.fn.delete(temp, 'rf')
if not ok then
	io.stderr:write(err .. '\n')
	vim.cmd 'cquit'
end
print 'PASS: better_git staging, unstaging, discarding, safety guards, and edge cases'
vim.cmd 'qa!'
