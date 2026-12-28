-- Direct `!` git command runner and reusable Output scratch buffer.
-- Commands run asynchronously via argv lists (never shell strings, because
-- `vim.o.shell` may be fish) and pass `--no-pager` so non-interactive output
-- never hangs. The CLI is used here because user-entered Git commands may invoke
-- aliases, hooks, filters, or credential helpers that git2 does not replicate.
local M = {}

local api = vim.api
local help = require 'better_git.help'
local keymaps = require 'better_git.keymaps'
local panel = require 'lib.panel'
local path_lib = require 'lib.path'
local process = require 'better_git.process'

---@type table<string, integer>
local output_buffers = {}
---@type table<string, table>
local output_docs = {}
---@type table<string, integer>
local run_seq = {}

local function normalize_repo(repo)
	if not repo or repo == '' then
		return ''
	end
	return path_lib.normalize(repo)
end

---Split a command line into an argv list without invoking a shell.
---Supports whitespace separation, single quotes, double quotes, backslash
---escapes, and empty quoted tokens. Returns `nil, err` on unclosed quotes or a
---dangling trailing backslash.
---@param cmdline string
---@return string[]? argv
---@return string? err
function M.split_argv(cmdline)
	if type(cmdline) ~= 'string' then
		return nil, 'command must be a string'
	end
	local argv = {}
	local cur = {}
	local has_token = false
	local state = 'normal' -- 'normal' | 'single' | 'double'
	local i = 1
	local len = #cmdline

	while i <= len do
		local ch = cmdline:sub(i, i)
		if state == 'normal' then
			if ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n' then
				if has_token then
					argv[#argv + 1] = table.concat(cur)
					cur = {}
					has_token = false
				end
			elseif ch == "'" then
				state = 'single'
				has_token = true
			elseif ch == '"' then
				state = 'double'
				has_token = true
			elseif ch == '\\' then
				if i == len then
					return nil, 'Trailing backslash escape'
				end
				i = i + 1
				cur[#cur + 1] = cmdline:sub(i, i)
				has_token = true
			else
				cur[#cur + 1] = ch
				has_token = true
			end
		elseif state == 'single' then
			if ch == "'" then
				state = 'normal'
			else
				cur[#cur + 1] = ch
			end
		else -- double
			if ch == '"' then
				state = 'normal'
			elseif ch == '\\' then
				if i == len then
					return nil, 'Trailing backslash escape'
				end
				i = i + 1
				local next_ch = cmdline:sub(i, i)
				if next_ch == '"' or next_ch == '\\' or next_ch == '$' or next_ch == '`' then
					cur[#cur + 1] = next_ch
				else
					cur[#cur + 1] = '\\' .. next_ch
				end
			else
				cur[#cur + 1] = ch
			end
		end
		i = i + 1
	end

	if state == 'single' then
		return nil, 'Unclosed single quote'
	end
	if state == 'double' then
		return nil, 'Unclosed double quote'
	end
	if has_token then
		argv[#argv + 1] = table.concat(cur)
	end
	return argv, nil
end

local function build_output_doc(title, output_lines, opts)
	opts = opts or {}
	local lines = {}
	local hls = {}
	local nodes = {}

	local status_tag = ''
	local status_hl = 'BetterGitProcessOk'
	if opts.pending then
		status_tag = '[running] '
		status_hl = 'BetterGitProcessPending'
	elseif opts.code ~= nil then
		status_tag = ('[exit %d] '):format(opts.code)
		status_hl = opts.ok and 'BetterGitProcessOk' or 'BetterGitProcessError'
	end
	local dur = opts.duration_ms and ('  %.0fms'):format(opts.duration_ms) or ''
	local display_title = path_lib.display(title or 'Output')
	local header = status_tag .. display_title .. dur
	lines[1] = header
	if #status_tag > 0 then
		hls[#hls + 1] = { 0, 0, #status_tag - 1, status_hl }
	end
	hls[#hls + 1] = { 0, #status_tag, #status_tag + #display_title, 'BetterGitHeaderLabel' }
	if #dur > 0 then
		hls[#hls + 1] = { 0, #header - #dur, #header, 'BetterGitMuted' }
	end
	nodes[#nodes + 1] = {
		id = 'out:header',
		kind = 'header',
		level = 0,
		start_line = 1,
		end_line = 1,
		foldable = false,
		yank = title or '',
	}

	lines[2] = ''
	if not output_lines or #output_lines == 0 then
		lines[3] = opts.pending and 'Running…' or '(no output)'
		hls[#hls + 1] = { 2, 0, #lines[3], 'BetterGitMuted' }
	else
		for i = 1, #output_lines do
			local text = (tostring(output_lines[i] or ''):gsub('\r', ''):gsub('\n', '\\n'))
			local lno = #lines + 1
			lines[lno] = text
			nodes[#nodes + 1] = {
				id = 'out:line:' .. tostring(i),
				kind = 'output_line',
				level = 1,
				start_line = lno,
				end_line = lno,
				foldable = false,
				yank = output_lines[i],
			}
		end
	end

	return { lines = lines, highlights = hls, nodes = nodes }
end

---Display command output in the reusable read-only `bettergit://<repo>/Output` scratch buffer.
---@param repo string
---@param title string
---@param output_lines string[]
---@param opts? { ok?: boolean, code?: integer, duration_ms?: number, pending?: boolean, display?: boolean, vertical?: boolean, horizontal?: boolean }
---@return integer buf
function M.show_output(repo, title, output_lines, opts)
	opts = opts or {}
	local key = normalize_repo(repo)
	require('better_git.highlights').ensure()

	local buf = panel.create {
		name = 'bettergit://' .. key .. '/Output',
		filetype = 'bettergitoutput',
		namespace = 'better-git-output',
		vars = { better_git_repo = key },
	}
	local is_new = output_buffers[key] ~= buf
	output_buffers[key] = buf
	output_docs[key] = { title = title, lines = output_lines, opts = opts }

	if is_new then
		keymaps.apply(buf, {
			{
				lhs = 'yy',
				rhs = function()
					panel.copy_at_point(buf)
				end,
				desc = 'Copy line or command',
				group = 'Actions',
			},
			{
				lhs = 'gr',
				rhs = function()
					local last = output_docs[key]
					if last then
						panel.render(buf, build_output_doc(last.title, last.lines, last.opts), {})
					end
				end,
				desc = 'Redraw output',
				group = 'Actions',
				nowait = true,
			},
			{
				lhs = '!',
				rhs = function()
					M.prompt(key)
				end,
				desc = 'Run git command',
				group = 'Actions',
				nowait = true,
			},
			{
				lhs = '$',
				rhs = function()
					process.open(key)
				end,
				desc = 'Open process log',
				group = 'Views',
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
				desc = 'Close output buffer',
				group = 'General',
			},
		})

		api.nvim_create_autocmd('BufWipeout', {
			buffer = buf,
			once = true,
			callback = function()
				if output_buffers[key] == buf then
					output_buffers[key] = nil
					output_docs[key] = nil
				end
			end,
		})
	end

	local cur_win = api.nvim_get_current_win()
	local is_float = api.nvim_win_get_config(cur_win).relative ~= ''
	if opts.display ~= false and not is_float then
		panel.display(buf, { vertical = opts.vertical, horizontal = opts.horizontal })
	end
	panel.render(buf, build_output_doc(title, output_lines, opts), {})
	return buf
end

local function split_result_lines(stdout, stderr)
	local out = {}
	for _, chunk in ipairs { stdout, stderr } do
		if chunk and chunk ~= '' then
			local normalized = chunk:gsub('\r\n', '\n'):gsub('\n$', '')
			local parts = vim.split(normalized, '\n', { plain = true })
			for i = 1, #parts do
				out[#out + 1] = parts[i]
			end
		end
	end
	return out
end

---Run a user-entered Git command line asynchronously in `repo`.
---@param repo string
---@param cmdline string
---@param opts? { on_error?: fun(err: string), on_done?: fun(res: table, buf: integer) }
function M.run_git(repo, cmdline, opts)
	opts = opts or {}
	local key = normalize_repo(repo)
	if key == '' then
		vim.notify('No repository found for git command', vim.log.levels.WARN)
		if opts.on_error then
			opts.on_error 'no_repo'
		end
		return
	end
	local parsed, err = M.split_argv(cmdline)
	if not parsed then
		vim.notify('Invalid git command: ' .. err, vim.log.levels.WARN)
		if opts.on_error then
			opts.on_error(err)
		end
		return
	end
	if #parsed == 0 then
		vim.notify('Git command cannot be empty', vim.log.levels.WARN)
		if opts.on_error then
			opts.on_error 'empty'
		end
		return
	end
	if parsed[1] == 'git' then
		table.remove(parsed, 1)
	end
	if #parsed == 0 then
		vim.notify('Git command requires arguments', vim.log.levels.WARN)
		if opts.on_error then
			opts.on_error 'empty'
		end
		return
	end

	local argv = { 'git', '--no-pager' }
	local display_argv = { 'git' }
	for i = 1, #parsed do
		argv[#argv + 1] = parsed[i]
		display_argv[#display_argv + 1] = parsed[i]
	end
	local display_cmd = process.format_cmd(display_argv)

	run_seq[key] = (run_seq[key] or 0) + 1
	local seq = run_seq[key]
	-- Open/reuse Output immediately with a running header so async completion
	-- updates in-place instead of hijacking whatever window is active later.
	local buf = M.show_output(key, display_cmd, {}, { pending = true })

	process.run_cli(key, argv, { label = display_cmd }, function(res)
		local out_lines = split_result_lines(res.stdout, res.stderr)
		local final_opts = {
			ok = res.ok,
			code = res.code,
			duration_ms = res.duration_ms,
		}
		if run_seq[key] == seq and output_buffers[key] == buf and api.nvim_buf_is_valid(buf) then
			output_docs[key] = { title = display_cmd, lines = out_lines, opts = final_opts }
			panel.render(buf, build_output_doc(display_cmd, out_lines, final_opts), {})
		end
		if not res.ok and (not api.nvim_buf_is_valid(buf) or vim.fn.bufwinid(buf) == -1) then
			vim.notify(process.format_error(display_cmd, res), vim.log.levels.WARN)
		end
		if opts.on_done then
			opts.on_done(res, buf)
		end
	end)
end

---Prompt directly for a Git command line and run it asynchronously in `repo`.
---@param repo string
---@param opts? { on_error?: fun(err: string), on_done?: fun(res: table, buf: integer) }
function M.prompt(repo, opts)
	vim.ui.input({ prompt = 'Git command: ' }, function(cmdline)
		if cmdline == nil or vim.trim(cmdline) == '' then
			return
		end
		M.run_git(repo, cmdline, opts)
	end)
end

return M
