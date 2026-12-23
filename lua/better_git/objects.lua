local api = vim.api
local jobs = require 'better_git.jobs'
local status = require 'better_git.status'
local view = require 'better_git.view'
local M = {}

local uri_prefix = 'better-git-object://'
local object_states = {}
local tree_states = {}

local function sync_git(repo_or_dir, args, opts)
	opts = opts or {}
	local argv = { jobs.executable, '--no-pager' }
	if opts.literal_pathspecs ~= false then
		table.insert(argv, '--literal-pathspecs')
	end
	local cwd
	if type(repo_or_dir) == 'table' then
		if repo_or_dir.bare or not repo_or_dir.root then
			table.insert(argv, '--git-dir=' .. (repo_or_dir.gitdir or repo_or_dir.common))
			cwd = repo_or_dir.root or vim.fn.getcwd()
		else
			cwd = opts.cwd or repo_or_dir.root
			table.insert(argv, '-C')
			table.insert(argv, repo_or_dir.root)
		end
	elseif type(repo_or_dir) == 'string' and repo_or_dir ~= '' then
		cwd = repo_or_dir
		table.insert(argv, '-C')
		table.insert(argv, repo_or_dir)
	end
	vim.list_extend(argv, args)
	local sys = {
		cwd = cwd,
		text = opts.binary ~= true,
		stdin = opts.stdin,
		env = { GIT_TERMINAL_PROMPT = '0', GIT_PAGER = 'cat' },
	}
	local res = vim.system(argv, sys):wait()
	res.stdout = res.stdout or ''
	res.stderr = res.stderr or ''
	if res.code ~= 0 and not opts.allow_failure then
		error(jobs.redact(vim.trim(res.stderr ~= '' and res.stderr or res.stdout)), 0)
	end
	return res
end

local function sync_snapshot(dir)
	if not dir or dir == '' or dir:find('\0', 1, true) then
		return nil
	end
	local lib = require('ffi.loader').load()
	if not lib then
		return nil
	end
	local ffi = require 'ffi'
	local abs = vim.fn.fnamemodify(dir, ':p')
	local capacity = 65536
	while capacity <= 64 * 1024 * 1024 do
		local out = ffi.new('uint8_t[?]', capacity)
		local size = tonumber(lib.ffi_git_snapshot_v1(abs, out, capacity))
		if size <= 0 then
			return nil
		end
		if size <= capacity then
			local raw = ffi.string(out, size)
			if raw:byte() == 0 then
				return nil
			end
			local fields = vim.split(raw, '\0', { plain = true })
			local snap = {
				root = fields[1],
				common = fields[2],
				gitdir = fields[3],
				branch = fields[4],
				oid = fields[5],
				upstream = fields[6],
				divergence = fields[7],
				bare = fields[8] == 'Bare',
				operation = fields[9],
				entries = {},
			}
			for i = 10, #fields - 1, 4 do
				table.insert(snap.entries, {
					layer = fields[i],
					code = fields[i + 1],
					old = fields[i + 2],
					path = fields[i + 3],
				})
			end
			return snap
		end
		capacity = size
	end
end

local function sync_discover(dir)
	if not dir or dir == '' then
		return nil, 'Missing directory'
	end
	local snap = sync_snapshot(dir)
	if snap then
		return snap
	end
	local top = sync_git(dir, {
		'rev-parse',
		'--path-format=absolute',
		'--show-toplevel',
		'--git-common-dir',
		'--git-dir',
		'--is-bare-repository',
	}, { allow_failure = true, literal_pathspecs = false })
	if top.code ~= 0 then
		return nil, vim.trim(top.stderr ~= '' and top.stderr or 'Could not find repository')
	end
	local lines = jobs.lines(top.stdout)
	local bare = lines[4] == 'true'
	return {
		root = status.canonical(lines[1]),
		common = status.canonical(lines[2]),
		gitdir = status.canonical(lines[3]),
		bare = bare,
		branch = '',
		oid = '',
		upstream = '',
		divergence = '',
		operation = 'Clean',
		entries = {},
	}
end

---Construct a `better-git-object://<gitdir>//<spec>` URI for a repository object.
---@param repo table Repository descriptor containing `gitdir` or `common`.
---@param spec string Git object specification (e.g. `:0:path`, `HEAD:path`, `oid`).
---@return string
function M.object_uri(repo, spec)
	assert(type(repo) == 'table', 'Expected repository table')
	assert(type(spec) == 'string' and spec ~= '', 'Expected object spec')
	local gitdir = assert(repo.gitdir or repo.common, 'Repository gitdir required')
	gitdir = gitdir:gsub('/+$', ''):gsub('//+', '/')
	return uri_prefix .. gitdir .. '//' .. spec
end

---Parse a `better-git-object://<gitdir>//<spec>` buffer name into its gitdir and spec.
---@param name string?
---@return table? parsed Table with `gitdir` and `spec`, or `nil` if not a match.
function M.parse_uri(name)
	if type(name) ~= 'string' or not vim.startswith(name, uri_prefix) then
		return nil
	end
	local rest = name:sub(#uri_prefix + 1)
	local sep = rest:find('//', 1, true)
	if not sep or sep <= 1 then
		return nil
	end
	return {
		gitdir = rest:sub(1, sep - 1),
		spec = rest:sub(sep + 2),
	}
end

local function parse_stage_entries(raw, path)
	local stages = {}
	for _, rec in ipairs(vim.split(raw, '\0', { plain = true, trimempty = true })) do
		local mode, oid, stage, name = rec:match '^(%d+) (%x+) (%d)\t(.*)$'
		if mode and name == path then
			stages[stage] = { mode = mode, oid = oid, stage = stage }
		end
	end
	return stages
end

---Read stage-0 index `(mode, oid)` for `path` inside a `jobs.git` coroutine.
---@param repo table
---@param path string
---@return string? mode
---@return string? oid
function M.index_entry(repo, path)
	local raw = jobs.git(repo, { 'ls-files', '--stage', '-z', '--', path }).stdout
	if raw == '' then
		return nil, nil
	end
	local stages = parse_stage_entries(raw, path)
	assert(not (stages['1'] or stages['2'] or stages['3']), 'Resolve unmerged index stages first')
	local entry = stages['0']
	if not entry then
		return nil, nil
	end
	return entry.mode, entry.oid
end

local function index_stages_sync(repo, path)
	local raw = sync_git(repo, { 'ls-files', '--stage', '-z', '--', path }, { binary = true }).stdout
	return parse_stage_entries(raw, path)
end

---Reconstruct exact raw bytes from buffer lines, `fileformat`, and `endofline`.
---@param buf integer
---@return string
function M.buffer_bytes(buf)
	local eol = vim.bo[buf].fileformat == 'dos' and '\r\n' or '\n'
	local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
	if #lines == 1 and lines[1] == '' and not vim.bo[buf].endofline then
		return ''
	end
	return table.concat(lines, eol) .. (vim.bo[buf].endofline and eol or '')
end

---Load raw blob bytes into `buf` preserving line endings, `noeol`, filetype, and treesitter.
---@param buf integer
---@param raw string
---@param opts table? Options: `{ path, readonly, buftype, bufhidden, reject_binary }`.
---@return boolean is_binary
function M.load_raw_into_buffer(buf, raw, opts)
	opts = opts or {}
	local is_binary = raw:find('\0', 1, true) ~= nil
	if is_binary and opts.reject_binary then
		error('Cannot open binary object in editable mode', 0)
	end
	vim.bo[buf].readonly = false
	vim.bo[buf].modifiable = true
	vim.bo[buf].swapfile = false
	vim.bo[buf].buftype = opts.buftype or 'nofile'
	vim.bo[buf].bufhidden = opts.bufhidden or 'hide'
	if is_binary then
		vim.bo[buf].fileformat = 'unix'
		vim.bo[buf].endofline = true
		api.nvim_buf_set_lines(buf, 0, -1, false, { '(binary blob, ' .. #raw .. ' bytes)' })
	else
		local dos = raw:find('\r\n', 1, true) and not raw:gsub('\r\n', ''):find('\n', 1, true)
		local initial = dos and raw:gsub('\r\n', '\n') or raw
		vim.bo[buf].fileformat = dos and 'dos' or 'unix'
		vim.bo[buf].endofline = raw ~= '' and raw:sub(-1) == '\n'
		api.nvim_buf_set_lines(buf, 0, -1, false, jobs.lines(initial))
	end
	if opts.readonly then
		vim.bo[buf].modifiable = false
		vim.bo[buf].readonly = true
	else
		vim.bo[buf].modifiable = true
		vim.bo[buf].readonly = false
	end
	vim.bo[buf].modified = false
	if not is_binary and opts.path and opts.path ~= '' then
		local ok, ft = pcall(vim.filetype.match, { filename = opts.path, buf = buf })
		if ok and ft and ft ~= '' then
			vim.bo[buf].filetype = ft
			pcall(vim.treesitter.start, buf)
		end
	end
	return is_binary
end

---Atomically write `data` to stage-0 index entry `path` inside `jobs.transaction`, checking stale `(mode, oid)`.
---@param repo table
---@param path string
---@param data string
---@param state table `{ mode = string?, oid = string?, raw = string?, work_mode = integer? }`
---@param stale_msg string?
---@return string mode
---@return string oid
function M.write_index_blob(repo, path, data, state, stale_msg)
	assert(not data:find('\0', 1, true), 'Use a whole-file action for binary data')
	return jobs.transaction(repo, function()
		local current_mode, current_oid = M.index_entry(repo, path)
		assert(
			current_mode == state.mode and current_oid == state.oid,
			stale_msg or 'Index entry changed. Reopen the object buffer.'
		)
		if data ~= state.raw or not state.oid then
			local work_mode = state.work_mode
			if not work_mode and not state.mode and not repo.bare then
				local st = vim.uv.fs_lstat(repo.root .. '/' .. path)
				if st and st.type == 'file' then
					work_mode = st.mode
				end
			end
			local new_mode = state.mode or (work_mode and bit.band(work_mode, 64) ~= 0 and '100755' or '100644')
			local written =
				vim.trim(jobs.git(repo, { 'hash-object', '-w', '--stdin' }, { write = true, stdin = data }).stdout)
			jobs.git(
				repo,
				{ 'update-index', '-z', '--index-info' },
				{ write = true, stdin = ('%s %s\t%s\0'):format(new_mode, written, path) }
			)
			state.mode, state.oid, state.raw = new_mode, written, data
		end
		return state.mode, state.oid
	end)
end

local function write_object_buffer(buf)
	local state = assert(object_states[buf], 'Buffer is not a writable Git index object')
	local data = M.buffer_bytes(buf)
	local tick = api.nvim_buf_get_changedtick(buf)
	M.write_index_blob(state.repo, state.path, data, state, 'Index entry changed. Reopen the object buffer.')
	if api.nvim_buf_is_valid(buf) and api.nvim_buf_get_changedtick(buf) == tick then
		vim.bo[buf].modified = false
	end
end

local function open_commit_revision(repo, oid, transient_buf, prev_buf)
	local v = require('better_git.revision').open(repo, oid)
	if
		v
		and api.nvim_buf_is_valid(v.buf)
		and prev_buf
		and prev_buf > 0
		and prev_buf ~= transient_buf
		and api.nvim_buf_is_valid(prev_buf)
	then
		v.from = prev_buf
		v.back = function()
			if api.nvim_buf_is_valid(prev_buf) then
				api.nvim_win_set_buf(0, prev_buf)
			else
				vim.cmd.enew()
			end
			if #vim.fn.win_findbuf(v.buf) == 0 and api.nvim_buf_is_valid(v.buf) then
				api.nvim_buf_delete(v.buf, { force = true })
			end
		end
		view.bind(v, 'q', v.back)
	end
end

local load_object_buffer

local function find_buf_by_name(name)
	for _, b in ipairs(api.nvim_list_bufs()) do
		if api.nvim_buf_is_valid(b) and api.nvim_buf_get_name(b) == name then
			return b
		end
	end
	return nil
end

local function edit_object_uri(uri)
	local existing = find_buf_by_name(uri)
	if existing and api.nvim_buf_is_loaded(existing) and not vim.bo[existing].modified then
		api.nvim_win_set_buf(0, existing)
		load_object_buffer(existing, uri)
		return
	end
	vim.cmd.edit(vim.fn.fnameescape(uri))
end

local function render_tree_buffer(buf, repo, rev_base, tree_path, spec)
	local clean_path = (tree_path or ''):gsub('^/+', ''):gsub('/+$', '')
	local tree_ref = clean_path ~= '' and (rev_base .. ':' .. clean_path) or (rev_base .. '^{tree}')
	local tree_oid = vim.trim(sync_git(repo, { 'rev-parse', '--verify', '--end-of-options', tree_ref }).stdout)
	local raw = sync_git(repo, { 'ls-tree', '-z', tree_oid }, { binary = true }).stdout
	local lines = { '..' }
	local entries = { [1] = { parent = true } }
	local spans = { [1] = { { 0, 2, 'BetterGitSectionHeading' } } }
	for _, rec in ipairs(vim.split(raw, '\0', { plain = true, trimempty = true })) do
		local mode, obj_type, oid, name = rec:match '^(%d+) (%a+) (%x+)\t(.*)$'
		if mode then
			local short = oid:sub(1, 10)
			local disp_name = jobs.display(name)
			local suffix = obj_type == 'tree' and '/' or (obj_type == 'commit' and ' (submodule)' or '')
			local text = short .. '  ' .. disp_name .. suffix
			table.insert(lines, text)
			local idx = #lines
			entries[idx] = {
				mode = mode,
				type = obj_type,
				oid = oid,
				name = name,
				child_path = clean_path ~= '' and (clean_path .. '/' .. name) or name,
			}
			local row_spans = { { 0, #short, 'BetterGitHash' } }
			if obj_type == 'tree' then
				table.insert(row_spans, { #short + 2, #short + 2 + #disp_name + 1, 'BetterGitSectionHeading' })
			end
			spans[idx] = row_spans
		end
	end
	vim.bo[buf].readonly = false
	vim.bo[buf].modifiable = true
	vim.bo[buf].swapfile = false
	vim.bo[buf].buftype = 'nofile'
	vim.bo[buf].bufhidden = 'hide'
	vim.bo[buf].filetype = 'bettergit_tree'
	api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	api.nvim_buf_clear_namespace(buf, view.ns, 0, -1)
	for lnum, row_spans in pairs(spans) do
		for _, s in ipairs(row_spans) do
			api.nvim_buf_set_extmark(buf, view.ns, lnum - 1, s[1], { end_col = s[2], hl_group = s[3], priority = 150 })
		end
	end
	vim.bo[buf].modifiable = false
	vim.bo[buf].readonly = true
	vim.bo[buf].modified = false
	local clean_rev_base = rev_base:gsub('%^{tree}$', '')
	tree_states[buf] = {
		repo = repo,
		rev_base = clean_rev_base ~= '' and clean_rev_base or rev_base,
		tree_path = clean_path,
		entries = entries,
	}
	for _, w in ipairs(vim.fn.win_findbuf(buf)) do
		view.set_winbar(buf, w, jobs.display(spec):gsub('%%', '%%%%') .. '   <CR> open   - parent')
	end
	local function go_parent()
		local st = tree_states[buf]
		if not st then
			return
		end
		if st.tree_path ~= '' then
			local parent_dir = vim.fs.dirname(st.tree_path)
			local target_spec = (parent_dir == '.' or parent_dir == '') and (st.rev_base .. ':')
				or (st.rev_base .. ':' .. parent_dir)
			edit_object_uri(M.object_uri(st.repo, target_spec))
			return
		end
		local base_rev = st.rev_base:gsub('%^{tree}$', '')
		local t_res = sync_git(st.repo, { 'cat-file', '-t', '--end-of-options', base_rev }, { allow_failure = true })
		local kind = vim.trim(t_res.stdout)
		if t_res.code == 0 and (kind == 'commit' or kind == 'tag') then
			local c_res = sync_git(
				st.repo,
				{ 'rev-parse', '--verify', '--end-of-options', base_rev .. '^{commit}' },
				{ allow_failure = true }
			)
			if c_res.code == 0 then
				local commit_oid = vim.trim(c_res.stdout)
				jobs.start(function()
					require('better_git.revision').open(st.repo, commit_oid)
				end)
				return
			end
		end
		vim.notify('Already at root tree', vim.log.levels.INFO)
	end
	vim.keymap.set('n', '<CR>', function()
		local st = tree_states[buf]
		if not st then
			return
		end
		local row = st.entries[api.nvim_win_get_cursor(0)[1]]
		if not row then
			return
		end
		if row.parent then
			return go_parent()
		end
		if row.type == 'commit' then
			vim.notify('Submodule ' .. jobs.display(row.name) .. ' (' .. row.oid:sub(1, 10) .. ')', vim.log.levels.INFO)
			return
		end
		edit_object_uri(M.object_uri(st.repo, st.rev_base .. ':' .. row.child_path))
	end, { buffer = buf, silent = true, nowait = true })
	vim.keymap.set('n', '-', go_parent, { buffer = buf, silent = true, nowait = true })
end

load_object_buffer = function(buf, name)
	local parsed = assert(M.parse_uri(name), 'Invalid Better Git object URI')
	local repo, err = sync_discover(parsed.gitdir)
	assert(repo, err)
	local spec = parsed.spec
	object_states[buf] = nil
	tree_states[buf] = nil

	local stage, stage_path = spec:match '^:([0-3]):(.*)$'
	if stage then
		assert(stage_path ~= '', 'Missing path in stage spec: ' .. spec)
		local stages = index_stages_sync(repo, stage_path)
		if stage == '0' then
			assert(not (stages['1'] or stages['2'] or stages['3']), 'Resolve unmerged index stages first')
			local entry = stages['0']
			local raw, work_mode = '', nil
			if not repo.bare then
				local st = vim.uv.fs_lstat(repo.root .. '/' .. stage_path)
				if st and st.type == 'file' then
					work_mode = st.mode
				end
			end
			if entry then
				assert(entry.mode:match '^100', 'Use a whole-file action for this index mode')
				raw = sync_git(repo, { 'cat-file', 'blob', entry.oid }, { binary = true }).stdout
			elseif not work_mode then
				error('Index entry is absent for ' .. stage_path, 0)
			end
			M.load_raw_into_buffer(buf, raw, {
				path = stage_path,
				buftype = 'acwrite',
				bufhidden = 'hide',
				readonly = false,
				reject_binary = true,
			})
			object_states[buf] = {
				repo = repo,
				path = stage_path,
				mode = entry and entry.mode or nil,
				oid = entry and entry.oid or nil,
				raw = raw,
				work_mode = work_mode,
			}
			for _, w in ipairs(vim.fn.win_findbuf(buf)) do
				view.set_winbar(buf, w, jobs.display(spec):gsub('%%', '%%%%') .. '   :write stage')
			end
			return
		end
		local entry = assert(stages[stage], ('Stage %s is absent for %s'):format(stage, stage_path))
		local raw = sync_git(repo, { 'cat-file', 'blob', entry.oid }, { binary = true }).stdout
		M.load_raw_into_buffer(buf, raw, {
			path = stage_path,
			buftype = 'nofile',
			bufhidden = 'hide',
			readonly = true,
		})
		for _, w in ipairs(vim.fn.win_findbuf(buf)) do
			view.set_winbar(buf, w, jobs.display(spec):gsub('%%', '%%%%') .. ' [read-only]')
		end
		return
	end

	local rev, obj_path = spec:match '^([^:]+):(.*)$'
	local target_ref = spec
	if rev then
		local trimmed_path = obj_path:gsub('/+$', '')
		target_ref = trimmed_path ~= '' and (rev .. ':' .. trimmed_path) or (rev .. ':')
		obj_path = trimmed_path
	end
	local obj_type = vim.trim(sync_git(repo, { 'cat-file', '-t', '--end-of-options', target_ref }).stdout)
	if obj_type == 'tag' then
		local peeled = sync_git(repo, { 'rev-parse', '--verify', '--end-of-options', target_ref .. '^{}' })
		target_ref = vim.trim(peeled.stdout)
		obj_type = vim.trim(sync_git(repo, { 'cat-file', '-t', '--end-of-options', target_ref }).stdout)
	end
	if obj_type == 'tree' then
		return render_tree_buffer(buf, repo, rev or target_ref, obj_path or '', spec)
	end
	if obj_type == 'commit' then
		local commit_oid =
			vim.trim(sync_git(repo, { 'rev-parse', '--verify', '--end-of-options', target_ref .. '^{commit}' }).stdout)
		vim.bo[buf].buftype = 'nofile'
		vim.bo[buf].bufhidden = 'wipe'
		vim.bo[buf].modifiable = false
		vim.bo[buf].readonly = true
		vim.bo[buf].modified = false
		local prev_buf = vim.fn.bufnr '#'
		jobs.start(function()
			open_commit_revision(repo, commit_oid, buf, prev_buf)
		end)
		return
	end
	assert(obj_type == 'blob', 'Unsupported Git object type: ' .. obj_type)
	local raw = sync_git(repo, { 'cat-file', 'blob', '--end-of-options', target_ref }, { binary = true }).stdout
	M.load_raw_into_buffer(buf, raw, {
		path = obj_path,
		buftype = 'nofile',
		bufhidden = 'hide',
		readonly = true,
	})
	for _, w in ipairs(vim.fn.win_findbuf(buf)) do
		view.set_winbar(buf, w, jobs.display(spec):gsub('%%', '%%%%') .. ' [read-only]')
	end
end

function M.setup()
	local group = api.nvim_create_augroup('BetterGitObjects', { clear = true })
	api.nvim_create_autocmd('BufReadCmd', {
		group = group,
		pattern = uri_prefix .. '*',
		callback = function(ev)
			load_object_buffer(ev.buf, ev.match ~= '' and ev.match or api.nvim_buf_get_name(ev.buf))
		end,
	})
	api.nvim_create_autocmd('BufWriteCmd', {
		group = group,
		pattern = uri_prefix .. '*',
		callback = function(ev)
			jobs.start(function()
				write_object_buffer(ev.buf)
			end)
		end,
	})
	api.nvim_create_autocmd('BufWipeout', {
		group = group,
		pattern = uri_prefix .. '*',
		callback = function(ev)
			object_states[ev.buf] = nil
			tree_states[ev.buf] = nil
		end,
	})
end

return M
