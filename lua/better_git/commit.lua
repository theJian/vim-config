-- Commit workflows for Better Git (`cc`, `ce`, `ca`, `cw`, `cf`, `cs`).
-- Runs all `git commit` (and pre-commit stage-all) commands asynchronously via
-- `git` CLI argv lists (never shell strings, because `vim.o.shell` may be fish)
-- so hooks, editor flow, templates, `cleanup`, trailers, and signing match Git
-- faithfully. Reads repository state, config, and history through `ffi.git`.
local M = {}

local api = vim.api
local commit_diff = require 'better_git.commit_diff'
local commit_msg = require 'better_git.commit_msg'
local editor = require 'better_git.editor'
local git_ffi = require 'ffi.git'
local panel = require 'lib.panel'
local path_lib = require 'lib.path'
local process = require 'better_git.process'

local WINBAR_BASE = ' Commit  <C-c><C-c> / :wq / ZZ finish  |  <C-c><C-k> / :q! / ZQ abort '
local CONFIG_KEYS = {
	'core.commentChar',
	'core.commentString',
	'commit.verbose',
	'user.name',
	'user.email',
}

local function notify(msg, level)
	vim.notify(msg, level or vim.log.levels.INFO)
end

local function emit_changed(root)
	api.nvim_exec_autocmds('User', {
		pattern = 'BetterGitChanged',
		data = { repo = path_lib.normalize(root) },
	})
end

local function request_cursor_top(root)
	local status = package.loaded['better_git.status']
	if status and type(status.request_cursor_top) == 'function' then
		status.request_cursor_top(root)
	end
end

local function default_flags()
	local cfg = vim.g.better_git_defaults
	if type(cfg) ~= 'table' or type(cfg.commit) ~= 'table' then
		return {}
	end
	local out = {}
	for i = 1, #cfg.commit do
		local flag = cfg.commit[i]
		if type(flag) == 'string' and flag ~= '' then
			out[#out + 1] = flag
		end
	end
	return out
end

local function append_flags(argv, flags)
	for i = 1, #flags do
		argv[#argv + 1] = flags[i]
	end
end

local function prompt_select(prompt, items, cb)
	local clean = (prompt or ''):gsub('[\r\n]+', ' ')
	vim.ui.select(items, { prompt = clean }, cb)
end

local function is_head_pushed(head_info)
	if not head_info or not head_info.head or head_info.head.kind ~= 'branch' then
		return false, nil
	end
	local up = head_info.upstream
	if up and up.oid and up.oid ~= '' and (up.ahead or 0) == 0 then
		return true, up.name
	end
	local push = head_info.push
	if push and push.oid and push.oid ~= '' and (push.ahead or 0) == 0 then
		return true, push.name
	end
	return false, nil
end

local function is_empty_message_error(text)
	return (text or ''):lower():find('empty commit message', 1, true) ~= nil
end

---Return true when a failed Git commit output indicates GPG/pinentry needed a TTY.
---@param text string
---@return boolean
function M.is_gpg_tty_error(text)
	local lower = (text or ''):lower()
	local patterns = {
		'gpg failed to sign',
		'pinentry',
		'inappropriate ioctl for device',
		'no tty',
		'cannot open /dev/tty',
		'need a tty',
		'passphrase',
		'signing failed',
	}
	for i = 1, #patterns do
		if lower:find(patterns[i], 1, true) then
			return true
		end
	end
	return false
end

local function write_temp_message(msg)
	local tmp = vim.fn.tempname() .. '-bg-commit-msg'
	local f, err = io.open(tmp, 'wb')
	if not f then
		return nil, err
	end
	f:write(msg or '')
	if (msg or ''):sub(-1) ~= '\n' then
		f:write '\n'
	end
	f:close()
	return tmp, nil
end

local function run_in_terminal(root, argv, label, tmpfile, submitted_msg, status_win, return_buf)
	if status_win and api.nvim_win_is_valid(status_win) then
		api.nvim_set_current_win(status_win)
	end
	-- Retry in a bottom terminal split (never a tab) so interactive pinentry/GPG can use a TTY.
	vim.cmd 'belowright split'
	local term_win = api.nvim_get_current_win()
	local term_buf = api.nvim_create_buf(false, true)
	api.nvim_win_set_buf(term_win, term_buf)
	vim.bo[term_buf].bufhidden = 'wipe'
	vim.bo[term_buf].swapfile = false

	local function close_term_win()
		pcall(vim.cmd, 'stopinsert')
		if api.nvim_win_is_valid(term_win) then
			local tab = api.nvim_win_get_tabpage(term_win)
			if #api.nvim_tabpage_list_wins(tab) > 1 then
				pcall(api.nvim_win_close, term_win, true)
			elseif return_buf and api.nvim_buf_is_valid(return_buf) then
				pcall(api.nvim_win_set_buf, term_win, return_buf)
			end
		end
		if status_win and api.nvim_win_is_valid(status_win) then
			pcall(api.nvim_set_current_win, status_win)
		end
	end

	local finished = false
	local job_id = vim.fn.jobstart(argv, {
		cwd = root,
		term = true,
		on_exit = function(_, code)
			if finished then
				return
			end
			finished = true
			vim.schedule(function()
				if tmpfile then
					pcall(vim.uv.fs_unlink, tmpfile)
				end
				local ok = code == 0
				process.record_native(root, label .. ' (terminal)', {
					ok = ok,
					output = ok and 'Completed in terminal' or nil,
					error = (not ok) and ('Exited with code ' .. tostring(code)) or nil,
					notify = false,
				})
				close_term_win()
				if ok then
					commit_msg.clear_failed(root)
					if submitted_msg and submitted_msg ~= '' then
						commit_msg.record_submitted(root, submitted_msg)
					end
					request_cursor_top(root)
				elseif submitted_msg and submitted_msg ~= '' then
					commit_msg.set_failed(root, submitted_msg)
					notify('Commit failed in terminal — message saved for next cc', vim.log.levels.ERROR)
				end
				emit_changed(root)
			end)
		end,
	})
	if job_id <= 0 then
		if tmpfile then
			pcall(vim.uv.fs_unlink, tmpfile)
		end
		close_term_win()
		process.record_native(root, label .. ' (terminal)', {
			ok = false,
			error = 'Failed to start terminal job',
			notify = false,
		})
		if submitted_msg and submitted_msg ~= '' then
			commit_msg.set_failed(root, submitted_msg)
		end
		notify('Failed to start terminal for GPG signing', vim.log.levels.ERROR)
		emit_changed(root)
		return
	end
	pcall(vim.cmd, 'startinsert')
end

local function gather_context(root, include_messages, cb)
	local ctx = { config = {}, messages = {} }
	local pending = include_messages and 5 or 4
	local failed = false

	local function done_one(err)
		if failed then
			return
		end
		if err then
			failed = true
			cb(nil, err)
			return
		end
		pending = pending - 1
		if pending == 0 then
			cb(ctx, nil)
		end
	end

	git_ffi.head(root, function(info, err)
		if err or not info then
			done_one(err or 'Failed to read repository HEAD')
			return
		end
		ctx.head = info
		done_one(nil)
	end)
	git_ffi.changes(root, function(info, err)
		if err or not info then
			done_one(err or 'Failed to read repository changes')
			return
		end
		ctx.changes = info
		done_one(nil)
	end)
	git_ffi.repo_state(root, function(info, err)
		if err or not info then
			done_one(err or 'Failed to read repository state')
			return
		end
		ctx.repo_state = info
		done_one(nil)
	end)
	git_ffi.config(root, CONFIG_KEYS, function(values, err)
		if not err and values then
			ctx.config = values
		end
		done_one(nil)
	end)
	if include_messages then
		git_ffi.commit_messages(root, { limit = 50 }, function(entries, err)
			if not err and entries then
				ctx.messages = entries
			end
			done_one(nil)
		end)
	end
end

local function stage_all_then(root, label, cb)
	-- CLI `git add -A` handles `.gitignore`, `.gitattributes` filters, deletions,
	-- and CRLF consistently with Git itself.
	process.run_cli(root, { 'git', 'add', '-A' }, { label = label or 'git add -A', notify = false }, function(res)
		if not res.ok then
			notify(process.format_error('Stage all', res), vim.log.levels.ERROR)
			emit_changed(root)
			return
		end
		cb()
	end)
end

local function build_retry_argv(base_args, tmpfile)
	local argv = { 'git', 'commit' }
	if tmpfile then
		for i = 1, #base_args do
			local a = base_args[i]
			if a ~= '--edit' and not a:match '^%-%-squash=' then
				argv[#argv + 1] = a
			end
		end
		argv[#argv + 1] = '-F'
		argv[#argv + 1] = tmpfile
	else
		append_flags(argv, base_args)
	end
	return argv
end

local function execute_commit(st, ctx, spec)
	local root = path_lib.normalize(st.root)
	local status_win = api.nvim_get_current_win()
	local extra = default_flags()
	local args = {}
	append_flags(args, spec.args or {})
	append_flags(args, extra)
	local argv = { 'git', 'commit' }
	append_flags(argv, args)

	local label = process.format_cmd(argv)
	local submitted_msg = ''
	local comment_prefix = '#'
	local sess

	local function handle_result(res)
		if sess then
			sess.close()
		end
		if res.ok then
			commit_msg.clear_failed(root)
			if submitted_msg ~= '' then
				commit_msg.record_submitted(root, submitted_msg)
			end
			request_cursor_top(root)
			emit_changed(root)
			return
		end

		if sess and sess.aborted then
			notify('Commit aborted', vim.log.levels.INFO)
			emit_changed(root)
			return
		end

		local combined = (res.stderr or '') .. '\n' .. (res.stdout or '')
		if is_empty_message_error(combined) then
			notify('Commit aborted: empty commit message', vim.log.levels.WARN)
			emit_changed(root)
			return
		end

		if M.is_gpg_tty_error(combined) then
			local tmpfile
			if spec.use_editor and submitted_msg ~= '' then
				local werr
				tmpfile, werr = write_temp_message(submitted_msg)
				if not tmpfile then
					commit_msg.set_failed(root, submitted_msg)
					notify('Failed to write temporary commit message: ' .. tostring(werr), vim.log.levels.ERROR)
					emit_changed(root)
					return
				end
			end
			local retry_argv = build_retry_argv(args, tmpfile)
			notify('Signing requires a TTY — retrying in terminal split', vim.log.levels.INFO)
			run_in_terminal(root, retry_argv, label, tmpfile, submitted_msg, status_win, st.buf)
			return
		end

		if spec.use_editor and submitted_msg ~= '' then
			commit_msg.set_failed(root, submitted_msg)
			notify(process.format_error('Commit', res) .. ' — message saved for next cc', vim.log.levels.ERROR)
		else
			notify(process.format_error('Commit', res), vim.log.levels.ERROR)
		end
		emit_changed(root)
	end

	if not spec.use_editor then
		process.run_cli(root, argv, { label = label, notify = false }, handle_result)
		return
	end

	local winbar = WINBAR_BASE
	if spec.pushed_warning then
		winbar = winbar .. ' [ALREADY PUSHED] '
	end
	local is_merge = ctx.repo_state and ctx.repo_state.merge_head == true

	sess = editor.start {
		repo = root,
		label = 'commit',
		filetype = 'gitcommit',
		winbar = winbar,
		split_from_win = status_win,
		return_buf = st.buf,
		open_companion = spec.show_companion and function(ewin)
			return commit_diff.open(root, ewin)
		end or nil,
		on_open = function(buf, _, _, s)
			local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
			comment_prefix = commit_msg.resolve_comment_prefix(lines, ctx.config)
			commit_msg.attach(buf, {
				repo = root,
				prefix = comment_prefix,
				config = ctx.config,
				repo_commits = ctx.messages,
			})
			if spec.restore_failed and not is_merge and not (s and s.reopening) then
				local failed = commit_msg.peek_failed(root)
				if failed and failed ~= '' then
					commit_msg.set_message(buf, failed, comment_prefix)
					notify('Restored previous failed commit message', vim.log.levels.INFO)
				end
			end
		end,
		on_finish = function(_, lines)
			submitted_msg = commit_msg.extract_message(lines, comment_prefix)
		end,
	}

	-- Run `git commit` asynchronously with `sess.env` so hooks, editor flow,
	-- templates, cleanup rules, and signing match Git faithfully.
	process.run_cli(root, argv, { env = sess.env, label = label, notify = false }, handle_result)
end

local function check_basic_guards(ctx, require_commit)
	if ctx.head.bare then
		notify('Cannot commit in a bare repository', vim.log.levels.WARN)
		return false
	end
	if require_commit and ctx.head.head.kind == 'unborn' then
		notify('No commits yet', vim.log.levels.WARN)
		return false
	end
	return true
end

local function warn_if_pushed(ctx)
	local pushed, target = is_head_pushed(ctx.head)
	if pushed then
		notify(('Warning: HEAD is already pushed to %s'):format(target or 'remote'), vim.log.levels.WARN)
	end
	return pushed
end

local function has_staged(ctx)
	return #(ctx.changes.staged or {}) > 0
end

local function has_unstaged_or_untracked(ctx)
	return #(ctx.changes.unstaged or {}) > 0 or #(ctx.changes.untracked or {}) > 0
end

local function resolve_target_commit(st, action_title, cb)
	local node = panel.node_at(st.buf)
	if node and node.kind == 'commit' and node.oid and node.oid ~= '' then
		cb(node.oid)
		return
	end
	git_ffi.revwalk(st.root, { limit = 50 }, function(commits, err)
		if err or not commits or #commits == 0 then
			notify('No commits available to target', vim.log.levels.WARN)
			return
		end
		local items = {}
		local by_label = {}
		for i = 1, #commits do
			local c = commits[i]
			local text = ('%s %s'):format(c.short_oid or c.oid:sub(1, 7), path_lib.display(c.subject or ''))
			items[#items + 1] = text
			by_label[text] = c.oid
		end
		prompt_select(action_title .. ' commit:', items, function(choice)
			if choice and by_label[choice] then
				cb(by_label[choice])
			end
		end)
	end)
end

---`cc`: Create a commit with staged changes (or prompt when nothing is staged).
---@param st table Status state
function M.commit(st)
	gather_context(st.root, true, function(ctx, err)
		if err or not ctx then
			notify(tostring(err or 'Failed to read repository state'), vim.log.levels.ERROR)
			return
		end
		if not check_basic_guards(ctx, false) then
			return
		end
		local is_merge = ctx.repo_state and ctx.repo_state.merge_head == true
		if has_staged(ctx) or is_merge then
			execute_commit(st, ctx, {
				args = {},
				use_editor = true,
				show_companion = true,
				restore_failed = true,
			})
			return
		end
		prompt_select('Nothing staged:', { 'Cancel', 'Stage all and commit', 'Allow empty commit' }, function(choice)
			if choice == 'Stage all and commit' then
				stage_all_then(st.root, 'git add -A', function()
					execute_commit(st, ctx, {
						args = {},
						use_editor = true,
						show_companion = true,
						restore_failed = true,
					})
				end)
			elseif choice == 'Allow empty commit' then
				execute_commit(st, ctx, {
					args = { '--allow-empty' },
					use_editor = true,
					show_companion = true,
					restore_failed = true,
				})
			end
		end)
	end)
end

---`ce`: Extend HEAD with staged changes, keeping the message without opening an editor.
---@param st table Status state
function M.extend(st)
	gather_context(st.root, false, function(ctx, err)
		if err or not ctx then
			notify(tostring(err or 'Failed to read repository state'), vim.log.levels.ERROR)
			return
		end
		if not check_basic_guards(ctx, true) then
			return
		end
		local function run()
			warn_if_pushed(ctx)
			execute_commit(st, ctx, {
				args = { '--amend', '--no-edit' },
				use_editor = false,
			})
		end
		if has_staged(ctx) then
			run()
			return
		end
		if has_unstaged_or_untracked(ctx) then
			prompt_select('Nothing staged:', { 'Cancel', 'Stage all and extend' }, function(choice)
				if choice == 'Stage all and extend' then
					stage_all_then(st.root, 'git add -A', run)
				end
			end)
			return
		end
		notify('Nothing staged', vim.log.levels.INFO)
	end)
end

---`ca`: Amend HEAD with staged changes and edit the commit message.
---@param st table Status state
function M.amend(st)
	gather_context(st.root, true, function(ctx, err)
		if err or not ctx then
			notify(tostring(err or 'Failed to read repository state'), vim.log.levels.ERROR)
			return
		end
		if not check_basic_guards(ctx, true) then
			return
		end
		local pushed = warn_if_pushed(ctx)
		execute_commit(st, ctx, {
			args = { '--amend' },
			use_editor = true,
			show_companion = true,
			pushed_warning = pushed,
		})
	end)
end

---`cw`: Reword HEAD message only (`--only`), ignoring staged changes and omitting companion diff.
---@param st table Status state
function M.reword(st)
	gather_context(st.root, true, function(ctx, err)
		if err or not ctx then
			notify(tostring(err or 'Failed to read repository state'), vim.log.levels.ERROR)
			return
		end
		if not check_basic_guards(ctx, true) then
			return
		end
		local pushed = warn_if_pushed(ctx)
		execute_commit(st, ctx, {
			args = { '--amend', '--only' },
			use_editor = true,
			show_companion = false,
			pushed_warning = pushed,
		})
	end)
end

---`cf`: Create a `fixup!` commit targeting the commit at point (or a picked recent commit).
---@param st table Status state
function M.fixup(st)
	gather_context(st.root, false, function(ctx, err)
		if err or not ctx then
			notify(tostring(err or 'Failed to read repository state'), vim.log.levels.ERROR)
			return
		end
		if not check_basic_guards(ctx, true) then
			return
		end
		local function run_for_oid(oid)
			execute_commit(st, ctx, {
				args = { '--fixup=' .. oid },
				use_editor = false,
			})
		end
		local function proceed()
			resolve_target_commit(st, 'Fixup', run_for_oid)
		end
		if has_staged(ctx) then
			proceed()
			return
		end
		if has_unstaged_or_untracked(ctx) then
			prompt_select('Nothing staged:', { 'Cancel', 'Stage all and fixup' }, function(choice)
				if choice == 'Stage all and fixup' then
					stage_all_then(st.root, 'git add -A', proceed)
				end
			end)
			return
		end
		notify('Nothing staged', vim.log.levels.INFO)
	end)
end

---`cs`: Create a `squash!` commit targeting the commit at point (or a picked recent commit).
---@param st table Status state
function M.squash(st)
	gather_context(st.root, true, function(ctx, err)
		if err or not ctx then
			notify(tostring(err or 'Failed to read repository state'), vim.log.levels.ERROR)
			return
		end
		if not check_basic_guards(ctx, true) then
			return
		end
		local function run_for_oid(oid)
			execute_commit(st, ctx, {
				args = { '--squash=' .. oid, '--edit' },
				use_editor = true,
				show_companion = true,
			})
		end
		local function proceed()
			resolve_target_commit(st, 'Squash', run_for_oid)
		end
		if has_staged(ctx) then
			proceed()
			return
		end
		if has_unstaged_or_untracked(ctx) then
			prompt_select('Nothing staged:', { 'Cancel', 'Stage all and squash' }, function(choice)
				if choice == 'Stage all and squash' then
					stage_all_then(st.root, 'git add -A', proceed)
				end
			end)
			return
		end
		notify('Nothing staged', vim.log.levels.INFO)
	end)
end

return M
