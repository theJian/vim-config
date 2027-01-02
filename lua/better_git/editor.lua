-- Reusable in-instance Git editor bridge backed by a private temp-dir mailbox.
-- Routes Git's `GIT_EDITOR` and `GIT_SEQUENCE_EDITOR` back into the running
-- Neovim instance via `editor_client.lua` without spawning a nested TUI.
-- Usable for commit messages, merge messages, rebase todo, and tag annotations.
local M = {}

local api = vim.api
local path_lib = require 'lib.path'

local next_session_id = 0
local POLL_INTERVAL_MS = 25

local function client_script_path()
	local src = debug.getinfo(1, 'S').source
	if src:sub(1, 1) == '@' then
		src = src:sub(2)
	end
	local dir = vim.fs.dirname(vim.fn.fnamemodify(src, ':p'))
	return dir .. '/editor_client.lua'
end

local function sh_quote(value)
	return "'" .. tostring(value):gsub("'", "'\\''") .. "'"
end

local function make_session_dir(id)
	local dir = ('%s-bg-ed-%d'):format(vim.fn.tempname(), id)
	vim.fn.delete(dir, 'rf')
	vim.fn.mkdir(dir, 'p', tonumber('700', 8))
	return dir
end

local function read_target_lines(target_path)
	local f = io.open(target_path, 'rb')
	if not f then
		return { '' }
	end
	local content = f:read '*a' or ''
	f:close()
	if content == '' then
		return { '' }
	end
	content = content:gsub('\r\n', '\n'):gsub('\n$', '')
	return vim.split(content, '\n', { plain = true })
end

local function write_target_lines(target_path, lines)
	local f, err = io.open(target_path, 'wb')
	if not f then
		return false, err
	end
	f:write(table.concat(lines, '\n'))
	f:write '\n'
	f:close()
	return true
end

local function write_atomic_json(tmp, dest, value)
	local f = io.open(tmp, 'wb')
	if not f then
		return false
	end
	f:write(vim.json.encode(value))
	f:write '\n'
	f:close()
	local ok = vim.uv.fs_rename(tmp, dest)
	return ok ~= nil
end

local function classify_cmdline(cmdline)
	local trimmed = vim.trim(cmdline or '')
	if trimmed == '' then
		return nil
	end
	trimmed = trimmed:gsub('^silent!?%s+', ''):gsub('^vertical%s+', ''):gsub('^horizontal%s+', '')
	local cmd, bang = trimmed:match '^([a-zA-Z]+)(!?)'
	if not cmd then
		return nil
	end
	cmd = cmd:lower()
	if
		cmd == 'wq'
		or cmd == 'wqa'
		or cmd == 'wqall'
		or cmd == 'x'
		or cmd == 'xi'
		or cmd == 'xit'
		or cmd == 'exi'
		or cmd == 'exit'
	then
		return 'finish'
	end
	if
		bang == '!'
		and (
			cmd == 'q'
			or cmd == 'qu'
			or cmd == 'qui'
			or cmd == 'quit'
			or cmd == 'qa'
			or cmd == 'qall'
			or cmd == 'bd'
			or cmd == 'bdel'
			or cmd == 'bdelete'
			or cmd == 'bw'
			or cmd == 'bwip'
			or cmd == 'bwipeout'
		)
	then
		return 'abort'
	end
	if cmd == 'cq' or cmd == 'cquit' then
		return 'abort'
	end
	return nil
end

local function close_uv(handle)
	if not handle then
		return
	end
	pcall(function()
		handle:stop()
	end)
	pcall(function()
		if not handle:is_closing() then
			handle:close()
		end
	end)
end

---@class BetterGitEditorOpts
---@field repo string Repository root path.
---@field label? string Short human noun for prompts (default `'commit'`).
---@field winbar? string Custom winbar text for the editor window.
---@field filetype? string Buffer filetype (default `'gitcommit'`).
---@field split_from_win? integer Window to split below (honoring `splitbelow`).
---@field return_buf? integer Fallback buffer when closing the last window after `<C-w>o`.
---@field open_companion? fun(editor_win: integer, editor_buf: integer): table?
---@field on_open? fun(buf: integer, win: integer, target_path: string, session: table)
---@field on_finish? fun(buf: integer, lines: string[], target_path: string, session: table)
---@field on_abort? fun(buf: integer, target_path: string, session: table)
---@field on_close? fun(session: table)

---Start an IPC editor session and return its handle (`env`, `finish`, `abort`, `close`).
---Pass `session.env` to `vim.system` / `process.run_cli` so Git invokes the bridge.
---@param opts BetterGitEditorOpts
---@return table session
function M.start(opts)
	opts = opts or {}
	next_session_id = next_session_id + 1
	local id = next_session_id
	local repo = path_lib.normalize(opts.repo or vim.fn.getcwd())
	local label = opts.label or 'commit'
	local session_dir = make_session_dir(id)
	local req_path = session_dir .. '/req.json'
	local resp_tmp = session_dir .. '/resp.json.tmp'
	local resp_path = session_dir .. '/resp.json'

	local client_lua = client_script_path()
	-- Git invokes GIT_EDITOR / GIT_SEQUENCE_EDITOR via POSIX /bin/sh regardless of
	-- `vim.o.shell`, so POSIX single-quoting safely handles spaces and metacharacters.
	-- `--noplugin` keeps startup instant and avoids touching user state directories.
	local editor_cmd = table.concat({
		sh_quote(vim.v.progpath),
		'--headless',
		'--clean',
		'--noplugin',
		'-u',
		'NONE',
		'-i',
		'NONE',
		'-l',
		sh_quote(client_lua),
		sh_quote(session_dir),
	}, ' ')

	local session = {
		id = id,
		repo = repo,
		session_dir = session_dir,
		env = {
			GIT_EDITOR = editor_cmd,
			GIT_SEQUENCE_EDITOR = editor_cmd,
		},
		buf = nil,
		win = nil,
		companion = nil,
		target_path = nil,
		request_handled = false,
		resolved = false,
		aborted = false,
		closing_internally = false,
		prompting_close = false,
		reopening = false,
		last_lines = nil,
		wrote_in_tick = false,
		finish_in_tick = false,
		abort_in_tick = false,
		augroup = nil,
		leave_augroup = nil,
		watcher = nil,
		poll_timer = nil,
		return_win = opts.split_from_win,
		return_buf = opts.return_buf,
	}

	local function stop_watch()
		close_uv(session.watcher)
		session.watcher = nil
		close_uv(session.poll_timer)
		session.poll_timer = nil
	end

	local function close_companion()
		local comp = session.companion
		session.companion = nil
		if comp and type(comp.close) == 'function' then
			pcall(comp.close)
		end
	end

	local function clear_tick_flags()
		vim.schedule(function()
			session.wrote_in_tick = false
			session.finish_in_tick = false
			session.abort_in_tick = false
		end)
	end

	local function cleanup_dir()
		stop_watch()
		if session.leave_augroup then
			pcall(api.nvim_del_augroup_by_id, session.leave_augroup)
			session.leave_augroup = nil
		end
		vim.fn.delete(session_dir, 'rf')
	end

	local function cleanup_ui()
		session.closing_internally = true
		if session.augroup then
			pcall(api.nvim_del_augroup_by_id, session.augroup)
			session.augroup = nil
		end
		close_companion()
		local win = session.win
		if win and api.nvim_win_is_valid(win) then
			local cur_tab = api.nvim_win_get_tabpage(win)
			local wins = api.nvim_tabpage_list_wins(cur_tab)
			if #wins > 1 then
				pcall(api.nvim_win_close, win, true)
			else
				-- Guard against E444 after <C-w>o inside the editor window.
				local target = session.return_buf
				if target and api.nvim_buf_is_valid(target) and target ~= session.buf then
					pcall(api.nvim_win_set_buf, win, target)
				else
					pcall(api.nvim_win_call, win, function()
						vim.cmd.enew()
					end)
				end
			end
		end
		session.win = nil
		if session.return_win and api.nvim_win_is_valid(session.return_win) then
			pcall(api.nvim_set_current_win, session.return_win)
		end
		local buf = session.buf
		session.buf = nil
		if buf and api.nvim_buf_is_valid(buf) then
			pcall(api.nvim_buf_delete, buf, { force = true })
		end
		if opts.on_close then
			pcall(opts.on_close, session)
		end
		session.closing_internally = false
	end

	local function reply(code)
		stop_watch()
		-- Keep session_dir alive until `session.close()` so the client can read resp.json.
		write_atomic_json(resp_tmp, resp_path, { code = code })
	end

	local function stop_insert_if_active()
		if api.nvim_get_mode().mode:sub(1, 1) == 'i' then
			vim.cmd.stopinsert()
		end
	end

	local function snapshot_lines(buf)
		if buf and api.nvim_buf_is_valid(buf) and api.nvim_buf_is_loaded(buf) then
			session.last_lines = api.nvim_buf_get_lines(buf, 0, -1, false)
		end
	end

	function session.save()
		local buf = session.buf
		local target = session.target_path
		if not buf or not api.nvim_buf_is_valid(buf) or not api.nvim_buf_is_loaded(buf) or not target then
			return false
		end
		local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
		session.last_lines = lines
		local ok, err = write_target_lines(target, lines)
		if not ok then
			vim.notify('Failed to write ' .. label .. ' file: ' .. tostring(err), vim.log.levels.ERROR)
			return false
		end
		vim.bo[buf].modified = false
		return true
	end

	function session.finish()
		if session.resolved then
			return
		end
		stop_insert_if_active()
		local buf = session.buf
		local target = session.target_path
		local lines = {}
		if buf and api.nvim_buf_is_valid(buf) and api.nvim_buf_is_loaded(buf) then
			lines = api.nvim_buf_get_lines(buf, 0, -1, false)
			session.last_lines = lines
			vim.bo[buf].modified = false
		elseif session.last_lines then
			lines = session.last_lines
		end
		if target then
			local ok, err = write_target_lines(target, lines)
			if not ok then
				vim.notify('Failed to write ' .. label .. ' file: ' .. tostring(err), vim.log.levels.ERROR)
				return
			end
		end
		session.resolved = true
		session.aborted = false
		if opts.on_finish then
			pcall(opts.on_finish, buf, lines, target, session)
		end
		cleanup_ui()
		reply(0)
	end

	function session.abort()
		if session.resolved then
			return
		end
		stop_insert_if_active()
		local buf = session.buf
		local target = session.target_path
		session.resolved = true
		session.aborted = true
		if opts.on_abort then
			pcall(opts.on_abort, buf, target, session)
		end
		cleanup_ui()
		reply(1)
	end

	function session.close()
		if not session.resolved then
			session.resolved = true
			session.aborted = true
			cleanup_ui()
			reply(1)
		end
		cleanup_dir()
	end

	local function open_editor_window(buf, reopen)
		local anchor = session.return_win
		if anchor and api.nvim_win_is_valid(anchor) then
			api.nvim_set_current_win(anchor)
		end
		-- Honor splitbelow without ever opening a new tabpage.
		vim.cmd 'belowright split'
		local win = api.nvim_get_current_win()
		api.nvim_win_set_buf(win, buf)
		vim.wo[win].wrap = true
		vim.wo[win].linebreak = true
		if opts.winbar and opts.winbar ~= '' then
			vim.wo[win].winbar = opts.winbar
		end
		session.win = win
		if opts.open_companion and (not reopen or not session.companion) then
			close_companion()
			local comp = opts.open_companion(win, buf)
			session.companion = comp
			if api.nvim_win_is_valid(win) then
				api.nvim_set_current_win(win)
			end
		end
		return win
	end

	local setup_editor_buffer

	local function prompt_unexpected_close()
		if session.resolved or session.closing_internally or session.prompting_close then
			return
		end
		session.prompting_close = true
		-- Window closed or buffer unloaded via :q, :close, :bd, <C-w>q, <C-w>c, etc. Ask the user.
		vim.schedule(function()
			session.prompting_close = false
			if session.resolved then
				return
			end
			local keep = 'Keep editing'
			local fin = 'Finish ' .. label
			local abt = 'Abort ' .. label
			vim.ui.select({ keep, fin, abt }, { prompt = 'Editor window closed:' }, function(choice)
				if session.resolved then
					return
				end
				if choice == fin then
					session.finish()
				elseif choice == abt then
					session.abort()
				elseif session.buf and api.nvim_buf_is_valid(session.buf) and api.nvim_buf_is_loaded(session.buf) then
					open_editor_window(session.buf, true)
				else
					local saved = session.last_lines or { '' }
					session.reopening = true
					local new_buf = setup_editor_buffer(saved, session.target_path, true)
					local win = open_editor_window(new_buf, true)
					if opts.on_open then
						opts.on_open(new_buf, win, session.target_path, session)
					end
					if api.nvim_buf_is_valid(new_buf) then
						api.nvim_buf_set_lines(new_buf, 0, -1, false, saved)
						vim.bo[new_buf].modified = true
					end
					session.reopening = false
				end
			end)
		end)
	end

	local function install_buffer_hooks(buf)
		local aug = api.nvim_create_augroup('BetterGitEditor_' .. tostring(id), { clear = true })
		session.augroup = aug

		api.nvim_create_autocmd('BufWriteCmd', {
			group = aug,
			buffer = buf,
			callback = function()
				if session.save() then
					session.wrote_in_tick = true
					clear_tick_flags()
				end
			end,
		})

		api.nvim_create_autocmd('CmdlineLeave', {
			group = aug,
			callback = function()
				if session.resolved or api.nvim_get_current_buf() ~= buf then
					return
				end
				if vim.fn.getcmdtype() ~= ':' then
					return
				end
				local action = classify_cmdline(vim.fn.getcmdline())
				if action == 'finish' then
					session.finish_in_tick = true
					clear_tick_flags()
				elseif action == 'abort' then
					session.abort_in_tick = true
					clear_tick_flags()
				end
			end,
		})

		api.nvim_create_autocmd('WinClosed', {
			group = aug,
			callback = function(ev)
				if session.resolved or session.closing_internally then
					return
				end
				local closed_win = tonumber(ev.match)
				if not closed_win or closed_win ~= session.win then
					return
				end
				snapshot_lines(buf)
				session.win = nil
				if session.finish_in_tick or session.wrote_in_tick then
					session.finish()
					return
				end
				if session.abort_in_tick then
					session.abort()
					return
				end
				prompt_unexpected_close()
			end,
		})

		api.nvim_create_autocmd('BufUnload', {
			group = aug,
			buffer = buf,
			callback = function()
				if session.resolved or session.closing_internally then
					return
				end
				snapshot_lines(buf)
				if session.abort_in_tick then
					session.abort()
					return
				end
				if session.finish_in_tick or session.wrote_in_tick then
					session.finish()
					return
				end
				if session.win and api.nvim_win_is_valid(session.win) and api.nvim_win_get_buf(session.win) == buf then
					session.win = nil
				end
				prompt_unexpected_close()
			end,
		})

		api.nvim_create_autocmd('BufWipeout', {
			group = aug,
			buffer = buf,
			once = true,
			callback = function()
				if session.resolved or session.closing_internally or session.prompting_close then
					return
				end
				if session.abort_in_tick then
					session.abort()
				elseif session.finish_in_tick or session.wrote_in_tick then
					session.finish()
				else
					session.abort()
				end
			end,
		})

		local finish_rhs = function()
			session.finish()
		end
		local abort_rhs = function()
			session.abort()
		end
		vim.keymap.set('n', 'ZZ', finish_rhs, { buffer = buf, silent = true, desc = 'Finish ' .. label })
		vim.keymap.set('n', 'ZQ', abort_rhs, { buffer = buf, silent = true, desc = 'Abort ' .. label })
		vim.keymap.set({ 'n', 'i' }, '<C-c><C-c>', finish_rhs, { buffer = buf, silent = true, desc = 'Finish ' .. label })
		vim.keymap.set({ 'n', 'i' }, '<C-c><C-k>', abort_rhs, { buffer = buf, silent = true, desc = 'Abort ' .. label })
	end

	setup_editor_buffer = function(lines, target_path, reopening)
		local buf_name = ('bettergit://%s/Edit/%d'):format(repo, id)
		if reopening then
			local existing = vim.fn.bufnr(buf_name)
			if existing ~= -1 and api.nvim_buf_is_valid(existing) then
				local prev = session.closing_internally
				session.closing_internally = true
				pcall(api.nvim_buf_delete, existing, { force = true })
				session.closing_internally = prev
			end
		end
		local buf = api.nvim_create_buf(false, true)
		api.nvim_buf_set_name(buf, buf_name)
		-- `acwrite` keeps lua/autocmds.lua auto-save from firing on InsertLeave/TextChanged
		-- and routes explicit `:w` through BufWriteCmd so drafts save without finishing.
		vim.bo[buf].buftype = 'acwrite'
		vim.bo[buf].bufhidden = 'hide'
		vim.bo[buf].buflisted = false
		vim.bo[buf].swapfile = false
		vim.bo[buf].undofile = false
		vim.bo[buf].filetype = opts.filetype or 'gitcommit'
		vim.b[buf].better_git_repo = repo
		vim.b[buf].better_statusline_winbar = false

		api.nvim_buf_set_lines(buf, 0, -1, false, lines)
		session.last_lines = lines
		vim.bo[buf].modified = false
		session.buf = buf
		session.target_path = target_path

		install_buffer_hooks(buf)
		return buf
	end

	local function open_for_target(target_path)
		if session.resolved then
			reply(1)
			return
		end
		local lines = read_target_lines(target_path)
		local buf = setup_editor_buffer(lines, target_path, false)
		local win = open_editor_window(buf, false)
		if opts.on_open then
			opts.on_open(buf, win, target_path, session)
		end
		if api.nvim_buf_is_valid(buf) then
			session.last_lines = api.nvim_buf_get_lines(buf, 0, -1, false)
			vim.bo[buf].modified = false
		end
	end

	local function check_request()
		if session.request_handled or session.resolved then
			return
		end
		if not vim.uv.fs_stat(req_path) then
			return
		end
		session.request_handled = true
		stop_watch()
		local f = io.open(req_path, 'rb')
		if not f then
			reply(1)
			return
		end
		local raw = f:read '*a' or ''
		f:close()
		local ok, payload = pcall(vim.json.decode, raw)
		if not ok or type(payload) ~= 'table' or type(payload.path) ~= 'string' then
			reply(1)
			return
		end
		open_for_target(payload.path)
	end

	local leave_aug = api.nvim_create_augroup('BetterGitEditorLeave_' .. tostring(id), { clear = true })
	session.leave_augroup = leave_aug
	api.nvim_create_autocmd('VimLeavePre', {
		group = leave_aug,
		once = true,
		callback = function()
			cleanup_dir()
		end,
	})

	local watcher = vim.uv.new_fs_event()
	if watcher then
		session.watcher = watcher
		local started = pcall(watcher.start, watcher, session_dir, {}, function(err)
			if not err then
				vim.schedule(check_request)
			end
		end)
		if not started then
			close_uv(watcher)
			session.watcher = nil
		end
	end

	-- Light poll fallback ensures prompt pickup even if FSEvents coalesces or drops.
	local timer = assert(vim.uv.new_timer())
	session.poll_timer = timer
	timer:start(POLL_INTERVAL_MS, POLL_INTERVAL_MS, vim.schedule_wrap(check_request))

	return session
end

return M
