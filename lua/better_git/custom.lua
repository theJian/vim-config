local api = vim.api
local jobs = require 'better_git.jobs'
local status = require 'better_git.status'
local view = require 'better_git.view'
local M = {}

local valid_contexts = {
	global = true,
	status = true,
	log = true,
	refs = true,
	revision = true,
	diff = true,
	stashes = true,
	worktrees = true,
	modules = true,
}

local function normalize_contexts(ctx)
	if ctx == nil then
		return { 'status' }
	end
	if type(ctx) == 'string' then
		assert(valid_contexts[ctx], 'Unknown custom command context: ' .. ctx)
		return { ctx }
	end
	assert(type(ctx) == 'table' and vim.islist(ctx) and #ctx > 0, 'custom command context must be a string or list')
	for _, c in ipairs(ctx) do
		assert(type(c) == 'string' and valid_contexts[c], 'Unknown custom command context: ' .. tostring(c))
	end
	return ctx
end

local function tokenize(command)
	if type(command) == 'string' then
		local args, err = jobs.split_args(command)
		assert(args and #args > 0, err or 'custom command cannot be empty')
		return args
	end
	assert(type(command) == 'table' and vim.islist(command) and #command > 0, 'custom command must be a string or list')
	for _, tok in ipairs(command) do
		assert(type(tok) == 'string', 'custom command tokens must be strings')
	end
	return vim.list_slice(command)
end

---Validate a `custom_commands` configuration list, raising an error on invalid entries.
---@param list table
function M.validate(list)
	assert(type(list) == 'table' and vim.islist(list), 'custom_commands must be a list')
	local seen = {}
	for i, spec in ipairs(list) do
		assert(type(spec) == 'table', ('custom_commands[%d] must be a table'):format(i))
		assert(type(spec.name) == 'string' and spec.name ~= '', ('custom_commands[%d] missing name'):format(i))
		assert(not seen[spec.name], 'Duplicate custom command name: ' .. spec.name)
		seen[spec.name] = true
		tokenize(spec.command)
		if spec.kind ~= nil then
			assert(
				spec.kind == 'write' or spec.kind == 'read' or spec.kind == 'terminal',
				'Invalid custom command kind: ' .. tostring(spec.kind)
			)
		end
		if spec.write ~= nil then
			assert(type(spec.write) == 'boolean', 'custom command write must be boolean')
		end
		if spec.key ~= nil then
			assert(type(spec.key) == 'string' and spec.key ~= '', 'custom command key must be a non-empty string')
		end
		normalize_contexts(spec.context)
		if spec.prompts ~= nil then
			assert(type(spec.prompts) == 'table' and vim.islist(spec.prompts), 'custom command prompts must be a list')
			for _, p in ipairs(spec.prompts) do
				assert(type(p) == 'table', 'custom command prompt must be a table')
				assert(p.type == 'input' or p.type == 'menu', 'custom command prompt type must be input or menu')
				assert(type(p.key) == 'string' and p.key ~= '', 'custom command prompt missing key')
				if p.type == 'menu' and p.options ~= nil then
					assert(
						type(p.options) == 'table' or type(p.options) == 'function',
						'custom command menu options must be a list or function'
					)
				end
			end
		end
	end
end

---Return the configured list of custom command specs.
---@return table[]
function M.specs()
	return require('better_git.config').custom_commands or {}
end

---Return all configured custom command action names.
---@return string[]
function M.names()
	local out = {}
	for _, spec in ipairs(M.specs()) do
		if type(spec) == 'table' and type(spec.name) == 'string' and spec.name ~= '' then
			table.insert(out, spec.name)
		end
	end
	return out
end

---Look up a custom command spec by action name.
---@param name string
---@return table?
function M.get(name)
	for _, spec in ipairs(M.specs()) do
		if type(spec) == 'table' and spec.name == name then
			return spec
		end
	end
	return nil
end

local function view_context(v)
	if v.status or v.title == 'Status' then
		return 'status'
	end
	local map = {
		Log = 'log',
		References = 'refs',
		Revision = 'revision',
		Diff = 'diff',
		Stashes = 'stashes',
		Worktrees = 'worktrees',
		Submodules = 'modules',
	}
	return map[v.title]
end

local function matches_context(spec, ctx)
	for _, c in ipairs(normalize_contexts(spec.context)) do
		if c == 'global' or c == ctx then
			return true
		end
	end
	return false
end

local function expand_token(tok, values)
	return (tok:gsub('{{([%w_.%-]+)}}', function(key)
		local val = values[key]
		if val == nil then
			return ''
		end
		local str = tostring(val)
		assert(not str:find('\0', 1, true), 'Invalid NUL byte in command argument')
		return str
	end))
end

local function collect_values(v)
	local repo = v.repo
	local row = v.buf and v.buf == api.nvim_get_current_buf() and view.row(v) or nil
	local branch = repo.branch or ''
	if row and row.ref and vim.startswith(row.ref, 'refs/heads/') then
		branch = row.ref:sub(12)
	end
	local oid = row and (row.oid or row.head or (row.entry and row.entry.code == '*' and row.entry.old))
		or v.rev
		or repo.oid
		or ''
	if oid == '' and row and row.ref then
		local res = jobs.git(
			repo,
			{ 'rev-parse', '--verify', '--end-of-options', row.ref .. '^{commit}' },
			{ allow_failure = true }
		)
		if res.code == 0 then
			oid = vim.trim(res.stdout)
		end
	end
	local rev = row and (row.oid or row.ref or (row.entry and row.entry.code == '*' and row.entry.old))
		or v.rev
		or repo.branch
		or repo.oid
		or ''
	local path = row
			and (
				(row.file and row.file.path)
				or row.file_path
				or row.rel_path
				or (row.entry and row.entry.code ~= '*' and row.entry.path)
				or row.dir
			)
		or v.path
		or ''
	local selector = row and (row.selector or (row.entry and row.entry.selector)) or ''
	local worktree = (v.title == 'Worktrees' and row and row.path) or repo.root or ''
	return {
		root = repo.root or '',
		branch = branch,
		oid = oid,
		rev = rev,
		path = path,
		selector = selector,
		worktree = worktree,
	}
end

local function run_prompts(prompts, values)
	for _, p in ipairs(prompts or {}) do
		if p.type == 'input' then
			local val = jobs.input(p.title or (p.key .. ': '), p.initial)
			if val == nil then
				return false
			end
			values['Prompt.' .. p.key] = val
		elseif p.type == 'menu' then
			local opts = type(p.options) == 'function' and p.options(values) or (p.options or {})
			local chosen = jobs.choose(p.title or p.key, opts, function(item)
				if type(item) == 'table' then
					local name = item.name or item.label or item.value or ''
					return item.description and (name .. '  ' .. item.description) or name
				end
				return tostring(item)
			end)
			if chosen == nil then
				return false
			end
			local val = type(chosen) == 'table' and (chosen.value or chosen.name or chosen.label or '')
				or tostring(chosen)
			values['Prompt.' .. p.key] = val
		end
	end
	return true
end

local function exec_argv(repo, argv)
	local log = {
		command = jobs.redact(table.concat(argv, ' ')),
		root = repo.root,
		state = 'running',
		started_at = vim.uv.hrtime(),
		output = '',
	}
	local history = jobs.history(repo)
	table.insert(history, 1, log)
	jobs.process_changed(repo)
	if #history > 100 then
		table.remove(history)
	end
	local res = coroutine.yield(function(done)
		local ok, job = pcall(vim.system, argv, { cwd = repo.root, text = true }, function(result)
			done(result)
		end)
		if not ok then
			done { code = 127, stdout = '', stderr = tostring(job) }
			return
		end
		log.job = job
	end)
	res.stdout, res.stderr = res.stdout or '', res.stderr or ''
	log.job, log.code = nil, res.code
	log.finished_at = vim.uv.hrtime()
	log.state = res.code == 0 and 'finished' or 'failed'
	log.output = jobs.redact(res.stdout .. res.stderr)
	jobs.process_changed(repo)
	if res.code ~= 0 then
		error(jobs.redact(vim.trim(res.stderr ~= '' and res.stderr or res.stdout)), 0)
	end
	return res
end

local function run_spec(v, spec_or_name)
	local spec = type(spec_or_name) == 'string' and assert(M.get(spec_or_name), 'Unknown custom command') or spec_or_name
	local repo = v.repo
	local template = tokenize(spec.command)
	local values = collect_values(v)
	if not run_prompts(spec.prompts, values) then
		return
	end
	local argv = {}
	for _, tok in ipairs(template) do
		table.insert(argv, expand_token(tok, values))
	end
	assert(#argv > 0 and argv[1] ~= '', 'Empty custom command executable')
	if spec.confirm then
		local prompt = type(spec.confirm) == 'string' and expand_token(spec.confirm, values)
			or ('Run ' .. spec.name .. '?')
		if jobs.choose(prompt, { 'Cancel', 'Run' }) ~= 'Run' then
			return
		end
	end
	local kind = spec.kind or (spec.write and 'write' or 'read')
	local is_write = spec.write == true or kind == 'write'
	if kind == 'terminal' then
		if is_write and not status.saved(repo) then
			return
		end
		vim.cmd 'botright 12new'
		local buf = api.nvim_get_current_buf()
		local id = vim.fn.jobstart(argv, {
			cwd = repo.root,
			term = true,
			on_exit = function()
				if is_write then
					vim.schedule(function()
						api.nvim_exec_autocmds('User', { pattern = 'BetterGitChanged', data = { common = repo.common } })
					end)
				end
			end,
		})
		assert(id > 0, 'Could not launch terminal command')
		vim.keymap.set('n', 'q', function()
			vim.cmd.close()
		end, { buffer = buf })
		vim.cmd.startinsert()
		return
	end
	if is_write and not status.saved(repo) then
		return
	end
	local res = is_write and jobs.transaction(repo, function()
		return exec_argv(repo, argv)
	end) or exec_argv(repo, argv)
	if kind == 'read' then
		return view.text(repo, spec.name, res.stdout)
	elseif res.stdout ~= '' then
		vim.notify(jobs.redact(vim.trim(res.stdout)):sub(1, 1000), vim.log.levels.INFO)
	end
end

---Execute a declarative custom command spec (or registered name) in the context of view `v`.
---@param v table
---@param spec_or_name table|string
function M.run(v, spec_or_name)
	if v and v.sync_change then
		return v.sync_change(function()
			return run_spec(v, spec_or_name)
		end)
	end
	return run_spec(v, spec_or_name)
end

---Bind configured custom command shortcuts matching view `v`'s context.
---@param v table
---@param context? string
function M.bind(v, context)
	local ctx = context or view_context(v)
	if not ctx then
		return
	end
	for _, spec in ipairs(M.specs()) do
		if type(spec) == 'table' and spec.key and spec.key ~= '' and matches_context(spec, ctx) then
			view.bind(v, spec.key, function()
				M.run(v, spec)
			end)
		end
	end
end

return M
