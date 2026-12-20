local M = { executable = 'git' }
local locks, histories = {}, {}
local process_updates = {}
function M.process_changed(repo)
	if process_updates[repo.common] then
		return
	end
	process_updates[repo.common] = true
	vim.defer_fn(function()
		process_updates[repo.common] = nil
		vim.api.nvim_exec_autocmds('User', { pattern = 'BetterGitProcess', data = { common = repo.common } })
	end, 40)
end
local unpack = unpack or table.unpack

function M.start(fn)
	local co = coroutine.create(fn)
	local function step(...)
		local ok, request = coroutine.resume(co, ...)
		if not ok then
			vim.notify(tostring(request), vim.log.levels.ERROR, { title = 'Better Git' })
		elseif coroutine.status(co) ~= 'dead' then
			local registered, err = pcall(request, function(...)
				local args = { n = select('#', ...), ... }
				vim.schedule(function()
					step(unpack(args, 1, args.n))
				end)
			end)
			if not registered then
				vim.notify(tostring(err), vim.log.levels.ERROR)
			end
		end
	end
	step()
end

local cancel_context = {}
local cancelled = {}
function M.prompt_scope(fn, on_cancel)
	local co = coroutine.running()
	cancel_context[co] = true
	local ok, result = pcall(fn)
	cancel_context[co] = nil
	if not ok then
		if result == cancelled then
			return on_cancel()
		end
		error(result, 0)
	end
end

local function answer(value)
	if value == nil and cancel_context[coroutine.running()] then
		error(cancelled, 0)
	end
	return value
end

---Return true when the current coroutine runs inside a transient menu prompt scope.
---@return boolean
function M.in_prompt_scope()
	return cancel_context[coroutine.running()] == true
end

---Abort the active prompt scope so the caller can reopen the transient menu.
function M.cancel()
	if cancel_context[coroutine.running()] then
		error(cancelled, 0)
	end
end

function M.input(prompt, default)
	return answer(coroutine.yield(function(done)
		vim.ui.input({ prompt = prompt, default = default }, done)
	end))
end

function M.choose(prompt, items, format)
	if type(items) ~= 'table' or #items == 0 then
		vim.notify(('No %s available'):format(tostring(prompt or 'items'):lower()), vim.log.levels.INFO)
		return nil
	end
	return answer(coroutine.yield(function(done)
		vim.ui.select(items, { prompt = prompt, format_item = format }, done)
	end))
end

function M.history(repo)
	histories[repo.common] = histories[repo.common] or {}
	return histories[repo.common]
end

---Return true when a write transaction holds the lock for this repository.
---@param repo table
---@return boolean
function M.is_locked(repo)
	return locks[repo.common] ~= nil
end

function M.redact(text)
	return (text:gsub('(%a[%w+.-]*://)[^/%s]+@', '%1[redacted]@'))
end

local function normalize_cr(text)
	text = text:gsub('\r\n', '\n')
	local out = {}
	for _, line in ipairs(vim.split(text, '\n', { plain = true })) do
		line = line:gsub('\r+$', '')
		line = line:gsub('.*\r', '')
		table.insert(out, line)
	end
	return table.concat(out, '\n')
end

---Decode Git C-quoted porcelain path strings back to raw path bytes.
---@param s string
---@return string
function M.unquote(s)
	if s:sub(1, 1) ~= '"' then
		return s
	end
	local out, i = {}, 2
	local escaped = { t = '\t', n = '\n', r = '\r', a = '\a', b = '\b', f = '\f', v = '\v' }
	while i < #s do
		local c = s:sub(i, i)
		if c == '\\' then
			local digits = s:sub(i + 1, i + 3)
			if digits:match '^[0-7][0-7][0-7]$' then
				c = string.char(tonumber(digits, 8))
				i = i + 3
			else
				i = i + 1
				local e = s:sub(i, i)
				c = escaped[e] or e
			end
		end
		table.insert(out, c)
		i = i + 1
	end
	return table.concat(out)
end

-- Preserve bytes in stdout (diffs and path names can contain CRs).
function M.transaction(repo, fn)
	local key, current = repo.common, coroutine.running()
	if locks[key] == current then
		return fn()
	end
	assert(not locks[key], 'Another Git operation is running in this repository')
	locks[key] = current
	local ok, result = pcall(fn)
	locks[key] = nil
	vim.api.nvim_exec_autocmds('User', { pattern = 'BetterGitChanged', data = { common = key } })
	vim.cmd 'silent! checktime'
	if not ok then
		error(result, 0)
	end
	return result
end

local output_limit = 128 * 1024

local function tail(previous, chunk)
	local combined = previous .. chunk
	if #combined > output_limit then
		return combined:sub(-output_limit), true
	end
	return combined, false
end

local function terminal(repo, argv, editor, log, done)
	vim.cmd 'botright 12new'
	local buf = vim.api.nvim_get_current_buf()
	local env = vim.tbl_extend('force', editor and editor.env or {}, { GIT_TERMINAL_PROMPT = '1' })
	local id = vim.fn.jobstart(argv, {
		cwd = repo.root,
		term = true,
		env = env,
		on_exit = function(_, code)
			vim.schedule(function()
				-- Interactive terminal input and authentication exchanges stay out
				-- of the stored process log.
				done { code = code, stdout = '', stderr = code ~= 0 and 'See Git terminal output' or '' }
			end)
		end,
	})
	assert(id > 0, 'Could not launch Git terminal')
	if log then
		log.job = {
			kill = function()
				vim.fn.jobstop(id)
			end,
		}
	end
	vim.keymap.set('n', 'q', function()
		vim.cmd.close()
	end, { buffer = buf })
	vim.cmd.startinsert()
end

local function build_argv(args, opts)
	local argv = { M.executable, '--no-pager' }
	if opts.literal_pathspecs ~= false then
		table.insert(argv, '--literal-pathspecs')
	end
	vim.list_extend(argv, args)
	return argv
end

local function error_text(result)
	return M.redact(vim.trim(result.stderr ~= '' and result.stderr or result.stdout))
end

local function run(repo, args, opts)
	opts = opts or {}
	local argv = build_argv(args, opts)
	local log
	if (opts.write or opts.log) and not opts.snapshot then
		log = {
			command = M.redact(table.concat(argv, ' ')),
			root = repo.root,
			state = 'running',
			started_at = vim.uv.hrtime(),
			output = '',
			args = M.redact(table.concat(args, ' ')) == table.concat(args, ' ') and vim.deepcopy(args) or nil,
			replay = opts.replay,
			literal_pathspecs = opts.literal_pathspecs,
		}
		local history = M.history(repo)
		table.insert(history, 1, log)
		M.process_changed(repo)
		if #history > 100 then
			table.remove(history)
		end
	end
	local editor = opts.editor and require('better_git.editor').session(repo, log, opts.sequence, opts.accept_sequence)
	local result = coroutine.yield(function(done)
		if opts.terminal then
			local ok, err = pcall(terminal, repo, argv, editor, log, done)
			if not ok then
				done { code = 127, stderr = tostring(err) }
			end
			return
		end
		local sys = {
			cwd = repo.root,
			stdin = opts.stdin,
			env = vim.tbl_extend('force', editor and editor.env or { GIT_TERMINAL_PROMPT = '0' }, opts.env or {}),
		}
		local stdout, stderr = '', ''
		if log then
			local scheduled
			local function output()
				if scheduled then
					return
				end
				scheduled = true
				vim.defer_fn(function()
					scheduled = false
					if log.code ~= nil then
						return
					end
					local complete = (stdout:match '^(.*\n)' or '') .. (stderr:match '^(.*\n)' or '')
					log.output = (log.truncated and '[earlier output truncated]\n' or '')
						.. normalize_cr(M.redact(complete:sub(-output_limit)))
					M.process_changed(repo)
				end, 80)
			end
			sys.stdout = function(err, data)
				if err or data then
					local cut
					stdout, cut = tail(stdout, err or data)
					log.truncated = log.truncated or cut
					output()
				end
			end
			sys.stderr = function(err, data)
				if err or data then
					local cut
					stderr, cut = tail(stderr, err or data)
					log.truncated = log.truncated or cut
					output()
				end
			end
		end
		local ok, job = pcall(vim.system, argv, sys, function(res)
			if log then
				res.stdout, res.stderr = stdout, stderr
			end
			done(res)
		end)
		if not ok then
			return done { code = 127, stderr = tostring(job) }
		end
		if log then
			log.job = job
		end
	end)
	if editor then
		editor.close(result.code)
	end
	result.stdout, result.stderr = result.stdout or '', result.stderr or ''
	if log then
		log.job, log.code = nil, result.code
		log.finished_at = vim.uv.hrtime()
		log.state = result.code == 0 and 'finished' or 'failed'
		local body = result.stdout .. result.stderr
		log.truncated = log.truncated or #body > output_limit
		log.output = (log.truncated and '[earlier output truncated]\n' or '')
			.. normalize_cr(M.redact(body:sub(-output_limit)))
		M.process_changed(repo)
	end
	if result.code ~= 0 and not opts.allow_failure then
		error(error_text(result), 0)
	end
	return result
end

---Run multiple read-only Git commands concurrently inside one coroutine yield barrier.
---@param repo table
---@param specs table[] Each item has `args` and optional `opts`.
---@return table[]
function M.git_all(repo, specs)
	local count = #specs
	if count == 0 then
		return {}
	end
	local argvs, opts_list = {}, {}
	for i = 1, count do
		local spec = specs[i]
		local spec_opts = spec.opts or {}
		assert(
			not spec_opts.write and not spec_opts.terminal and not spec_opts.editor,
			'git_all only supports read-only commands'
		)
		opts_list[i] = spec_opts
		argvs[i] = build_argv(spec.args, spec_opts)
	end
	local results = coroutine.yield(function(done)
		local out, remaining = {}, count
		local function finish(i, res)
			out[i] = res
			remaining = remaining - 1
			if remaining == 0 then
				done(out)
			end
		end
		for i = 1, count do
			local spec_opts = opts_list[i]
			local sys = {
				cwd = repo.root,
				stdin = spec_opts.stdin,
				env = vim.tbl_extend('force', { GIT_TERMINAL_PROMPT = '0' }, spec_opts.env or {}),
			}
			local ok, job = pcall(vim.system, argvs[i], sys, function(res)
				finish(i, res)
			end)
			if not ok then
				finish(i, { code = 127, stdout = '', stderr = tostring(job) })
			end
		end
	end)
	local first_err
	for i = 1, count do
		local res = results[i]
		res.stdout, res.stderr = res.stdout or '', res.stderr or ''
		if res.code ~= 0 and not opts_list[i].allow_failure and not first_err then
			first_err = error_text(res)
		end
	end
	if first_err then
		error(first_err, 0)
	end
	return results
end

function M.git(repo, args, opts)
	opts = opts or {}
	if not opts.write then
		return run(repo, args, opts)
	end
	return M.transaction(repo, function()
		local wip = package.loaded['better_git.wip']
		local automatic = wip and wip.enabled(repo) and not opts.snapshot
		if automatic then
			wip.capture(repo, 'before ' .. args[1])
		end
		local ok, result = pcall(run, repo, args, opts)
		if automatic then
			wip.capture(repo, 'after ' .. args[1])
		end
		if not ok then
			error(result, 0)
		end
		return result
	end)
end

function M.lines(raw)
	local lines = vim.split(raw, '\n', { plain = true })
	if lines[#lines] == '' then
		table.remove(lines)
	end
	return lines
end

---Split a shell-style command string into an argument vector.
---@param text string
---@return string[]? args
---@return string? err
function M.split_args(text)
	if type(text) ~= 'string' then
		return nil, 'Expected command string'
	end
	local args, buf, has_token = {}, {}, false
	local quote
	local i, n = 1, #text
	local function flush()
		if has_token then
			table.insert(args, table.concat(buf))
			buf, has_token = {}, false
		end
	end
	while i <= n do
		local c = text:sub(i, i)
		if quote == "'" then
			if c == "'" then
				quote = nil
			else
				table.insert(buf, c)
			end
		elseif quote == '"' then
			if c == '"' then
				quote = nil
			elseif c == '\\' then
				if i == n then
					return nil, 'Unclosed double quote'
				end
				local next_c = text:sub(i + 1, i + 1)
				if next_c == '"' or next_c == '\\' or next_c == '$' or next_c == '`' then
					table.insert(buf, next_c)
					i = i + 1
				elseif next_c == '\n' then
					i = i + 1
				else
					table.insert(buf, '\\')
				end
			else
				table.insert(buf, c)
			end
		elseif c == ' ' or c == '\t' or c == '\n' or c == '\r' then
			flush()
		elseif c == "'" or c == '"' then
			quote = c
			has_token = true
		elseif c == '\\' then
			if i == n then
				return nil, 'Trailing backslash'
			end
			local next_c = text:sub(i + 1, i + 1)
			i = i + 1
			if next_c ~= '\n' then
				table.insert(buf, next_c)
				has_token = true
			end
		else
			table.insert(buf, c)
			has_token = true
		end
		i = i + 1
	end
	if quote == "'" then
		return nil, 'Unclosed single quote'
	end
	if quote == '"' then
		return nil, 'Unclosed double quote'
	end
	flush()
	return args
end

---Format an argument list as a shell-style command line compatible with split_args.
---@param args string[]
---@return string
function M.join_args(args)
	local out = {}
	for _, arg in ipairs(args) do
		if arg == '' then
			table.insert(out, "''")
		elseif arg:match '^[%w_./:=,@%+%-^~]+$' then
			table.insert(out, arg)
		else
			table.insert(out, "'" .. arg:gsub("'", "'\\''") .. "'")
		end
	end
	return table.concat(out, ' ')
end

function M.display(value)
	return vim.fn.strtrans(value)
end

return M
