-- Per-repository Process log (`$`), async Git CLI runner, native write
-- recorder, and `User BetterGitChanged` event emitter.
--
-- CLI commands always pass argv lists to `vim.system` (never shell strings)
-- because `vim.o.shell` may be fish.
local M = {}

local help = require 'better_git.help'
local keymaps = require 'better_git.keymaps'
local panel = require 'lib.panel'
local path = require 'lib.path'

---@type table<string, table[]>
local histories = {}
---@type table<string, integer>
local buffers = {}
local next_id = 0
local max_entries = 200

local function normalize_repo(repo)
	return (repo or ''):gsub('/+$', '')
end

local function history_for(repo)
	local key = normalize_repo(repo)
	if not histories[key] then
		histories[key] = {}
	end
	return histories[key], key
end

local function emit_changed(repo)
	vim.api.nvim_exec_autocmds('User', {
		pattern = 'BetterGitChanged',
		data = { repo = repo },
	})
end

---Format an argv list into a readable, re-runnable command string.
---Quotes empty strings as `''` and arguments containing whitespace, quotes,
---or backslashes so `run.split_argv` and POSIX shells round-trip them cleanly.
---@param argv string[]
---@return string
function M.format_cmd(argv)
	local parts = {}
	for i = 1, #argv do
		local arg = argv[i]
		if arg == '' then
			parts[#parts + 1] = "''"
		elseif arg:find('[%s"\'\\]') then
			local escaped = arg:gsub('[\\"$`]', '\\%0')
			parts[#parts + 1] = '"' .. escaped .. '"'
		else
			parts[#parts + 1] = arg
		end
	end
	return table.concat(parts, ' ')
end

local function build_doc(repo)
	local list = history_for(repo)
	local lines = { 'Process log for ' .. path.display(repo), '' }
	local hls = { { 0, 0, #lines[1], 'BetterGitHeaderLabel' } }
	local nodes = {}
	local default_folded = {}

	if #list == 0 then
		lines[#lines + 1] = 'No mutating Git operations recorded yet.'
		hls[#hls + 1] = { #lines - 1, 0, #lines[#lines], 'BetterGitMuted' }
		return { lines = lines, highlights = hls, nodes = nodes }, default_folded
	end

	for _, entry in ipairs(list) do
		local status_text, status_hl
		if entry.pending then
			status_text = 'running'
			status_hl = 'BetterGitProcessPending'
		elseif entry.ok then
			status_text = entry.kind == 'native' and 'ok (native)' or ('exit ' .. tostring(entry.code))
			status_hl = 'BetterGitProcessOk'
		else
			status_text = entry.kind == 'native' and 'error (native)' or ('exit ' .. tostring(entry.code))
			status_hl = 'BetterGitProcessError'
		end
		local dur = entry.duration_ms and ('%.0fms'):format(entry.duration_ms) or ''
		local prefix = ('[%s] '):format(status_text)
		local suffix = dur ~= '' and ('  ' .. dur) or ''
		local header = prefix .. path.display(entry.label) .. suffix
		local start_line = #lines + 1
		lines[start_line] = header
		hls[#hls + 1] = { start_line - 1, 0, #prefix - 1, status_hl }
		local label_start = #prefix
		local label_end = label_start + #path.display(entry.label)
		hls[#hls + 1] = { start_line - 1, label_start, label_end, 'BetterGitSectionHeading' }
		if suffix ~= '' then
			hls[#hls + 1] = { start_line - 1, label_end, #header, 'BetterGitMuted' }
		end

		local out_lines = entry.output_lines or {}
		local end_line = start_line
		if #out_lines > 0 then
			for _, ol in ipairs(out_lines) do
				lines[#lines + 1] = '  ' .. path.display(ol)
				end_line = #lines
			end
		end
		local node_id = 'proc:' .. tostring(entry.id)
		nodes[#nodes + 1] = {
			id = node_id,
			kind = 'section',
			level = 1,
			start_line = start_line,
			end_line = end_line,
			foldable = end_line > start_line,
			yank = entry.label,
		}
		if end_line > start_line and entry.ok then
			default_folded[node_id] = true
		end
	end
	return { lines = lines, highlights = hls, nodes = nodes }, default_folded
end

function M.refresh(repo, apply_defaults)
	local key = normalize_repo(repo)
	local buf = buffers[key]
	if not buf or not vim.api.nvim_buf_is_valid(buf) then
		return
	end
	local snap = panel.snapshot_state(buf)
	local doc, defaults = build_doc(key)
	panel.render(buf, doc, {
		snap = snap,
		default_folded = defaults,
		apply_defaults = apply_defaults,
	})
end

local function split_output(stdout, stderr)
	local combined = {}
	for _, chunk in ipairs { stdout, stderr } do
		if chunk and chunk ~= '' then
			local text = chunk:gsub('\r\n', '\n'):gsub('\n$', '')
			for _, line in ipairs(vim.split(text, '\n', { plain = true })) do
				combined[#combined + 1] = line
			end
		end
	end
	return combined
end

local function push_entry(repo, entry)
	local list, key = history_for(repo)
	table.insert(list, 1, entry)
	while #list > max_entries do
		table.remove(list)
	end
	return key
end

---Format a single concise user-facing error line for a failed CLI or native
---operation while keeping full output inspectable in `$`.
---@param action string Short operation name (e.g. `'Stage hunk'`)
---@param res { code?: integer, stderr?: string, stdout?: string, error?: string }
---@return string
function M.format_error(action, res)
	res = res or {}
	local detail
	local chunks = { res.stderr, res.error, res.stdout }
	for i = 1, 3 do
		local chunk = chunks[i]
		if chunk and chunk ~= '' then
			local normalized = chunk:gsub('\r\n', '\n')
			for _, line in ipairs(vim.split(normalized, '\n', { plain = true })) do
				local trimmed = vim.trim(line)
				if trimmed ~= '' then
					detail = trimmed
					break
				end
			end
			if detail then
				break
			end
		end
	end
	if not detail then
		detail = 'exit ' .. tostring(res.code or -1)
	end
	return ('%s failed: %s (press $ for details)'):format(action, detail)
end

---Run a mutating Git CLI command asynchronously using an argv list.
---Records the entry newest-first in the repository's Process log and emits
---`User BetterGitChanged` upon completion (when `opts.notify ~= false`).
---@param repo string Canonical repository root
---@param argv string[] Argument vector (e.g. `{ 'git', 'init' }`)
---@param opts? { cwd?: string, label?: string, env?: table<string, string>, notify?: boolean, stdin?: string|string[], text?: boolean }
---@param cb? fun(result: { ok: boolean, code: integer, stdout: string, stderr: string, duration_ms: number })
function M.run_cli(repo, argv, opts, cb)
	assert(type(argv) == 'table' and #argv > 0, 'argv must be a non-empty list')
	opts = opts or {}
	local use_text = opts.text == nil and true or opts.text
	local key = normalize_repo(repo)
	next_id = next_id + 1
	local entry = {
		id = next_id,
		kind = 'cli',
		label = opts.label or M.format_cmd(argv),
		pending = true,
		ok = false,
		code = nil,
		duration_ms = nil,
		output_lines = {},
	}
	push_entry(key, entry)
	M.refresh(key, false)

	local start_ns = vim.uv.hrtime()
	vim.system(argv, {
		cwd = opts.cwd or key,
		env = opts.env,
		stdin = opts.stdin,
		text = use_text,
	}, function(res)
		local duration_ms = (vim.uv.hrtime() - start_ns) / 1e6
		vim.schedule(function()
			entry.pending = false
			entry.code = res.code or -1
			entry.ok = entry.code == 0
			entry.duration_ms = duration_ms
			entry.output_lines = split_output(res.stdout, res.stderr)
			M.refresh(key, false)
			if opts.notify ~= false then
				emit_changed(key)
			end
			if cb then
				cb {
					ok = entry.ok,
					code = entry.code,
					stdout = res.stdout or '',
					stderr = res.stderr or '',
					duration_ms = duration_ms,
				}
			end
		end)
	end)
end

---Record a mutating native `git2` write in the repository's Process log and
---emit `User BetterGitChanged`.
---@param repo string
---@param label string
---@param result { ok: boolean, duration_ms?: number, output?: string, error?: string, notify?: boolean }
function M.record_native(repo, label, result)
	local key = normalize_repo(repo)
	next_id = next_id + 1
	local output_lines = split_output(result.output, result.error)
	local entry = {
		id = next_id,
		kind = 'native',
		label = label,
		pending = false,
		ok = result.ok == true,
		code = result.ok and 0 or 1,
		duration_ms = result.duration_ms or 0,
		output_lines = output_lines,
	}
	push_entry(key, entry)
	M.refresh(key, false)
	if result.notify ~= false then
		emit_changed(key)
	end
end

---@param repo string
---@return table[]
function M.entries(repo)
	local list = history_for(repo)
	return list
end

---Open (or reuse) the per-repository Process log buffer.
---@param repo string
---@param opts? { vertical?: boolean, horizontal?: boolean }
---@return integer buf
function M.open(repo, opts)
	local key = normalize_repo(repo)
	local name = 'bettergit://' .. key .. '/Process'
	require('better_git.highlights').ensure()
	local buf = panel.create {
		name = name,
		filetype = 'bettergitprocess',
		namespace = 'better-git-process',
		vars = { better_git_repo = key },
	}
	local is_new = buffers[key] ~= buf
	buffers[key] = buf
	if is_new then
		keymaps.apply(buf, {
			{
				lhs = '<Tab>',
				rhs = function()
					panel.toggle_fold_at(buf)
				end,
				desc = 'Toggle output fold',
				group = 'Folding',
			},
			{
				lhs = '<S-Tab>',
				rhs = function()
					local win = vim.api.nvim_get_current_win()
					if vim.api.nvim_win_get_buf(win) ~= buf then
						return
					end
					if vim.w[win].better_git_proc_all_folded then
						vim.w[win].better_git_proc_all_folded = false
						vim.cmd 'silent! normal! zR'
					else
						vim.w[win].better_git_proc_all_folded = true
						vim.cmd 'silent! normal! zM'
					end
				end,
				desc = 'Toggle all process output folds',
				group = 'Folding',
			},
			{
				lhs = ']]',
				rhs = function()
					panel.jump_section(buf, 1)
				end,
				desc = 'Next process entry',
				group = 'Navigation',
			},
			{
				lhs = '[[',
				rhs = function()
					panel.jump_section(buf, -1)
				end,
				desc = 'Previous process entry',
				group = 'Navigation',
			},
			{
				lhs = 'gr',
				rhs = function()
					M.refresh(key, false)
				end,
				desc = 'Refresh process log',
				group = 'Actions',
				nowait = true,
			},
			{
				lhs = 'yy',
				rhs = function()
					panel.copy_at_point(buf)
				end,
				desc = 'Copy command label',
				group = 'Actions',
			},
			{
				lhs = '!',
				rhs = function()
					require('better_git.run').prompt(key)
				end,
				desc = 'Run git command',
				group = 'Actions',
				nowait = true,
			},
			{
				lhs = '?',
				rhs = function()
					help.open(buf)
				end,
				desc = 'Open help popup',
				group = 'General',
			},
			{
				lhs = 'q',
				rhs = function()
					panel.close(buf)
				end,
				desc = 'Close process log',
				group = 'General',
			},
		})
	end
	panel.display(buf, opts or {})
	M.refresh(key, is_new)
	return buf
end

return M
