local M = { executable = 'git' }
local locks, histories = {}, {}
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

function M.input(prompt, default)
	return coroutine.yield(function(done)
		vim.ui.input({ prompt = prompt, default = default }, done)
	end)
end

function M.choose(prompt, items, format)
	return coroutine.yield(function(done)
		vim.ui.select(items, { prompt = prompt, format_item = format }, done)
	end)
end

function M.history(repo)
	histories[repo.common] = histories[repo.common] or {}
	return histories[repo.common]
end

function M.redact(text)
	return (text:gsub('(%a[%w+.-]*://)[^/%s]+@', '%1[redacted]@'))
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

local function run(repo, args, opts)
	opts = opts or {}
	local argv = { M.executable, '--no-pager', '--literal-pathspecs' }
	vim.list_extend(argv, args)
	local log
	if opts.write or opts.log then
		log = { command = M.redact(table.concat(argv, ' ')), root = repo.root, state = 'running' }
		local history = M.history(repo)
		table.insert(history, 1, log)
		if #history > 100 then
			table.remove(history)
		end
	end
	local editor = opts.editor and require('better_git.editor').session(repo, log)
	local result = coroutine.yield(function(done)
		local ok, job = pcall(vim.system, argv, {
			cwd = repo.root,
			stdin = opts.stdin,
			env = editor and editor.env or { GIT_TERMINAL_PROMPT = '0' },
		}, function(res)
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
		log.state = result.code == 0 and 'finished' or 'failed'
		log.output = M.redact((result.stdout .. result.stderr):sub(-128 * 1024))
	end
	if result.code ~= 0 and not opts.allow_failure then
		error(M.redact(vim.trim(result.stderr ~= '' and result.stderr or result.stdout)), 0)
	end
	return result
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

function M.display(value)
	return vim.fn.strtrans(value)
end

return M
