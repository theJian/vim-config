local api = vim.api
local jobs = require 'better_git.jobs'
local status = require 'better_git.status'
local view = require 'better_git.view'
local M = {}

local uri_prefix = 'better-git-object://'
local object_states = {}
local tree_states = {}

local function smods_placement(smods)
	if not smods then
		return nil
	end
	if smods.tab >= 0 then
		return 'tab'
	end
	if smods.vertical then
		return 'vsplit'
	end
	if smods.horizontal or smods.split ~= '' then
		return 'split'
	end
	return nil
end

local function open_placement(placement)
	if placement == 'tab' then
		vim.cmd.tabnew()
	elseif placement == 'vsplit' then
		vim.cmd.vsplit()
	elseif placement == 'split' then
		vim.cmd.split()
	end
end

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

local function repo_relpath(repo, abs_path)
	if not repo or repo.bare or not abs_path or abs_path == '' then
		return nil
	end
	local real_root = status.canonical(repo.root)
	local real = status.canonical(abs_path)
	if vim.startswith(abs_path, repo.root .. '/') then
		return abs_path:sub(#repo.root + 2)
	end
	if vim.startswith(real, real_root .. '/') then
		return real:sub(#real_root + 2)
	end
	return nil
end

local function spec_relpath(spec)
	if not spec then
		return nil
	end
	local staged = spec:match '^:[0-3]:(.+)$'
	if staged then
		return staged
	end
	local _, path = spec:match '^([^:]+):(.+)$'
	if path and path ~= '' then
		return path
	end
	return nil
end

local function context(buf)
	buf = buf or api.nvim_get_current_buf()
	local v = view.buffers[buf]
	if v and v.repo then
		local row = buf == api.nvim_get_current_buf() and view.row(v)
		local rel = (row and row.entry and row.entry.code ~= '*' and row.entry.path)
			or (row and row.file and row.file.path)
			or (row and (row.file_path or row.rel_path))
			or v.path
		return v.repo, rel
	end
	local name = api.nvim_buf_get_name(buf)
	local parsed = M.parse_uri(name)
	if parsed then
		local repo, err = sync_discover(parsed.gitdir)
		return assert(repo, err), spec_relpath(parsed.spec), parsed
	end
	if vim.bo[buf].buftype == '' and name ~= '' then
		local st = vim.uv.fs_lstat(name)
		local search_dir = (st and st.type == 'directory') and name or vim.fs.dirname(name)
		local repo = sync_discover(search_dir)
		if repo then
			return repo, repo_relpath(repo, name)
		end
	end
	local cwd = vim.fn.getcwd()
	local repo, err = sync_discover(cwd)
	return assert(repo, err), nil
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

local function cwd_to_repo_path(repo, path)
	if repo.bare then
		return path
	end
	if vim.startswith(path, '/') then
		local rel = repo_relpath(repo, path)
		return rel or path:sub(2)
	end
	local cwd = vim.fn.getcwd()
	local cwd_rel = repo_relpath(repo, cwd)
	local joined = cwd_rel and (cwd_rel .. '/' .. path) or path
	return vim.fs.normalize(joined)
end

---Expand Fugitive-style shorthands (`:0:%`, `:%`, `HEAD:%`, `%`, `//0/<path>`, `:path`, etc.).
---@param repo table?
---@param spec string?
---@param cur_file_rel string? Repo-relative path of the current file.
---@return string? resolved Normalized object spec or repo-relative worktree path.
---@return string? kind `'object'` or `'worktree'`.
function M.resolve_spec(repo, spec, cur_file_rel)
	if not spec or spec == '' then
		return nil, nil
	end
	local slash_stage, slash_path = spec:match '^//([0-3])/(.*)$'
	if slash_stage then
		local path = (slash_path == '%' or slash_path == '')
				and assert(cur_file_rel, 'No current file for % expansion')
			or slash_path
		return ':' .. slash_stage .. ':' .. path, 'object'
	end
	local bare_slash_stage = spec:match '^//([0-3])$'
	if bare_slash_stage then
		return ':' .. bare_slash_stage .. ':' .. assert(cur_file_rel, 'No current file for % expansion'), 'object'
	end
	if spec == '%' then
		return assert(cur_file_rel, 'No current file for % expansion'), 'worktree'
	end
	if spec:sub(1, 1) == ':' then
		local stage, rest = spec:match '^:([0-3]):(.*)$'
		if stage then
			local path = (rest == '%' or rest == '') and assert(cur_file_rel, 'No current file for % expansion')
				or rest
			return ':' .. stage .. ':' .. path, 'object'
		end
		local rest = spec:sub(2)
		local path = (rest == '%' or rest == '') and assert(cur_file_rel, 'No current file for % expansion') or rest
		return ':0:' .. path, 'object'
	end
	local rev, path_part = spec:match '^([^:]+):(.*)$'
	if rev then
		local path = (path_part == '%' or path_part == '')
				and assert(cur_file_rel, 'No current file for % expansion')
			or path_part
		return rev .. ':' .. path, 'object'
	end
	if repo and not repo.bare then
		local direct = vim.uv.fs_lstat(repo.root .. '/' .. spec)
		if direct then
			return spec, 'worktree'
		end
		local rel_from_cwd = cwd_to_repo_path(repo, spec)
		if rel_from_cwd and not vim.startswith(rel_from_cwd, '..') then
			local st = vim.uv.fs_lstat(repo.root .. '/' .. rel_from_cwd)
			if st then
				return rel_from_cwd, 'worktree'
			end
		end
	end
	if repo then
		local check = sync_git(repo, { 'rev-parse', '--verify', '--end-of-options', spec }, { allow_failure = true })
		if check.code == 0 then
			return spec, 'object'
		end
	end
	return repo and cwd_to_repo_path(repo, spec) or spec, 'worktree'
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
			local written = vim.trim(
				jobs.git(repo, { 'hash-object', '-w', '--stdin' }, { write = true, stdin = data }).stdout
			)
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

local function open_object_uri_in_win(uri, placement)
	open_placement(placement)
	edit_object_uri(uri)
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
		local t_res = sync_git(
			st.repo,
			{ 'cat-file', '-t', '--end-of-options', base_rev },
			{ allow_failure = true }
		)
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

local function expand_standalone_percent(args, repo, cur_rel)
	local out = {}
	for _, tok in ipairs(args) do
		if tok == '%' then
			local buf_name = api.nvim_buf_get_name(0)
			if cur_rel then
				table.insert(out, cur_rel)
			elseif vim.bo.buftype == '' and buf_name ~= '' then
				table.insert(out, buf_name)
			else
				error('No current file for % expansion', 0)
			end
		elseif tok:match '^:[0-3]?:' or tok == ':%' or tok:match '^//([0-3])/' or tok:match '^[^:]+:%%$' then
			local resolved = M.resolve_spec(repo, tok, cur_rel)
			table.insert(out, resolved or tok)
		else
			table.insert(out, tok)
		end
	end
	return out
end

local global_arg_flags = {
	['-C'] = true,
	['-c'] = true,
	['--git-dir'] = true,
	['--work-tree'] = true,
	['--namespace'] = true,
	['--super-prefix'] = true,
	['--config-env'] = true,
	['--exec-path'] = true,
}

local function split_git_invocation(args)
	local cleaned = {}
	local repo_dir
	local i = 1
	local sub_idx
	while i <= #args do
		local a = args[i]
		if a == '--paginate' then
			i = i + 1
		elseif a == '--no-pager' or a == '-p' then
			table.insert(cleaned, a)
			i = i + 1
		elseif global_arg_flags[a] then
			if a == '-C' and args[i + 1] then
				repo_dir = repo_dir and vim.fs.joinpath(repo_dir, args[i + 1]) or args[i + 1]
			end
			table.insert(cleaned, a)
			if args[i + 1] then
				i = i + 1
				table.insert(cleaned, args[i])
			end
			i = i + 1
		elseif a:sub(1, 1) == '-' then
			if vim.startswith(a, '-C') and #a > 2 then
				local dir = a:sub(3)
				repo_dir = repo_dir and vim.fs.joinpath(repo_dir, dir) or dir
			end
			table.insert(cleaned, a)
			i = i + 1
		else
			sub_idx = #cleaned + 1
			for j = i, #args do
				table.insert(cleaned, args[j])
			end
			break
		end
	end
	return cleaned, sub_idx, repo_dir
end

local readonly_subs = {
	['rev-parse'] = true,
	['cat-file'] = true,
	['ls-files'] = true,
	['ls-tree'] = true,
	['ls-remote'] = true,
	['for-each-ref'] = true,
	['show-ref'] = true,
	describe = true,
	shortlog = true,
	grep = true,
	log = true,
	diff = true,
	show = true,
	status = true,
	blame = true,
	['merge-base'] = true,
	['name-rev'] = true,
	['check-ignore'] = true,
	['check-ref-format'] = true,
	['count-objects'] = true,
	var = true,
	version = true,
	help = true,
}

local editor_subs = {
	commit = true,
	rebase = true,
	['cherry-pick'] = true,
	revert = true,
	merge = true,
	tag = true,
	notes = true,
	am = true,
}

local config_read_flags = {
	['--get'] = true,
	['--get-all'] = true,
	['--list'] = true,
	['-l'] = true,
	['--show-origin'] = true,
}
local config_write_flags = {
	['--unset'] = true,
	['--unset-all'] = true,
	['--add'] = true,
	['--replace-all'] = true,
	['--edit'] = true,
	['-e'] = true,
}
local branch_write_flags = {
	['-d'] = true,
	['-D'] = true,
	['-m'] = true,
	['-M'] = true,
	['-c'] = true,
	['-C'] = true,
	['--delete'] = true,
	['--move'] = true,
	['--copy'] = true,
	['--set-upstream-to'] = true,
	['--unset-upstream'] = true,
}
local branch_read_flags = {
	['-l'] = true,
	['--list'] = true,
	['-a'] = true,
	['--all'] = true,
	['-r'] = true,
	['--remotes'] = true,
	['--show-current'] = true,
}

local function is_write_subcommand(sub, rest)
	if not sub or sub:sub(1, 1) == '-' then
		return false
	end
	if readonly_subs[sub] then
		return false
	end
	if sub == 'config' then
		local positional = 0
		for _, a in ipairs(rest) do
			if config_read_flags[a] then
				return false
			end
			if config_write_flags[a] then
				return true
			end
			if a:sub(1, 1) ~= '-' then
				positional = positional + 1
			end
		end
		return positional >= 2
	end
	if sub == 'branch' then
		local has_pos = false
		for _, a in ipairs(rest) do
			if branch_write_flags[a] or vim.startswith(a, '--set-upstream-to=') then
				return true
			end
			if branch_read_flags[a] then
				return false
			end
			if a:sub(1, 1) ~= '-' then
				has_pos = true
			end
		end
		return has_pos
	end
	if sub == 'tag' then
		local has_pos = false
		for _, a in ipairs(rest) do
			if a == '-d' or a == '--delete' or a == '-a' or a == '-s' or a == '-f' then
				return true
			end
			if a == '-l' or a == '--list' or a == '-v' or a == '--verify' then
				return false
			end
			if a:sub(1, 1) ~= '-' then
				has_pos = true
			end
		end
		return has_pos
	end
	if sub == 'remote' then
		return #rest > 0 and rest[1] ~= '-v' and rest[1] ~= '--verbose' and rest[1] ~= 'show'
	end
	if sub == 'stash' then
		local action = rest[1]
		return action ~= 'list' and action ~= 'show'
	end
	if sub == 'worktree' then
		return rest[1] ~= 'list'
	end
	if sub == 'reflog' then
		return rest[1] == 'expire' or rest[1] == 'delete'
	end
	return true
end

local function route_blame(repo, rest, cur_rel, placement)
	local path, rev, reverse = nil, nil, false
	local blame_opts = {}
	local after_sep = false
	local positionals = {}
	for _, a in ipairs(rest) do
		if after_sep then
			path = a
		elseif a == '--' then
			after_sep = true
		elseif a == '--reverse' then
			reverse = true
		elseif a == '-w' or a == '--ignore-all-space' then
			blame_opts.ignore_ws = true
		elseif a == '-M' then
			blame_opts.detect_moves = true
		elseif a == '-C' then
			blame_opts.detect_copies = true
		elseif a == '--porcelain' or a == '--line-porcelain' or vim.startswith(a, '-L') then
			return false
		elseif a:sub(1, 1) ~= '-' then
			table.insert(positionals, a)
		end
	end
	if not path then
		if #positionals == 1 then
			local cand = positionals[1]
			if not repo.bare and vim.uv.fs_lstat(repo.root .. '/' .. cand) then
				path = cand
			elseif cur_rel then
				rev = cand
				path = cur_rel
			else
				path = cand
			end
		elseif #positionals >= 2 then
			rev = positionals[1]
			path = positionals[2]
		else
			path = cur_rel
		end
	elseif #positionals >= 1 then
		rev = positionals[1]
	end
	assert(path and path ~= '', 'Choose a file to blame')
	local line = (path == cur_rel) and api.nvim_win_get_cursor(0)[1] or nil
	open_placement(placement)
	require('better_git.blame').open(repo, path, rev, reverse, line, false, blame_opts)
	return true
end

local function route_log(repo, sub, rest, placement)
	if sub == 'reflog' and (rest[1] == 'expire' or rest[1] == 'delete' or rest[1] == 'exists') then
		return false
	end
	local log_args = {}
	if sub == 'reflog' then
		table.insert(log_args, '-g')
	end
	for i, a in ipairs(rest) do
		if sub == 'reflog' and i == 1 and a == 'show' then
		elseif a == '--oneline' then
		elseif vim.startswith(a, '--format') or vim.startswith(a, '--pretty') then
			return false
		else
			table.insert(log_args, a)
		end
	end
	open_placement(placement)
	require('better_git.inspect').log(repo, log_args)
	return true
end

local function route_show(repo, rest, placement)
	local positional
	for _, a in ipairs(rest) do
		if a:sub(1, 1) == '-' then
			return false
		end
		if positional then
			return false
		end
		positional = a
	end
	local target = positional or 'HEAD'
	local t_res = jobs.git(repo, { 'cat-file', '-t', '--end-of-options', target }, { allow_failure = true })
	if t_res.code ~= 0 then
		return false
	end
	local obj_type = vim.trim(t_res.stdout)
	if obj_type == 'tag' then
		local peeled = jobs.git(
			repo,
			{ 'rev-parse', '--verify', '--end-of-options', target .. '^{}' },
			{ allow_failure = true }
		)
		if peeled.code == 0 then
			local pt = jobs.git(
				repo,
				{ 'cat-file', '-t', '--end-of-options', vim.trim(peeled.stdout) },
				{ allow_failure = true }
			)
			if pt.code == 0 then
				obj_type = vim.trim(pt.stdout)
			end
		end
	end
	if obj_type == 'commit' then
		local oid_res = jobs.git(repo, { 'rev-parse', '--verify', '--end-of-options', target .. '^{commit}' })
		require('better_git.revision').open(repo, vim.trim(oid_res.stdout), placement)
		return true
	end
	if obj_type == 'blob' or obj_type == 'tree' then
		local uri = M.object_uri(repo, target)
		open_object_uri_in_win(uri, placement)
		return true
	end
	return false
end

local function route_mergetool(repo, rest, cur_rel)
	local target
	local after_sep = false
	for _, a in ipairs(rest) do
		if after_sep then
			target = a
			break
		elseif a == '--' then
			after_sep = true
		elseif a == '--gui' or a == '-t' or vim.startswith(a, '--tool') then
			return false
		elseif a:sub(1, 1) ~= '-' then
			target = a
			break
		end
	end
	local snap = status.discover(repo.root)
	local conflicts = {}
	for _, e in ipairs(snap and snap.entries or {}) do
		if e.layer == 'Conflicts' then
			table.insert(conflicts, e.path)
		end
	end
	if #conflicts == 0 then
		vim.notify('No conflicted files to merge', vim.log.levels.INFO)
		return true
	end
	if not target then
		if cur_rel and vim.list_contains(conflicts, cur_rel) then
			target = cur_rel
		elseif #conflicts == 1 then
			target = conflicts[1]
		else
			target = jobs.choose('Conflicted file', conflicts, jobs.display)
			if not target then
				return true
			end
		end
	end
	assert(vim.list_contains(conflicts, target), 'File is not conflicted: ' .. target)
	require('better_git.inspect').conflict(snap, target)
	return true
end

local function execute_git(opts)
	local parsed, parse_err = jobs.split_args(opts.args)
	if not parsed then
		vim.notify(parse_err, vim.log.levels.ERROR, { title = 'Better Git' })
		return
	end
	local placement = smods_placement(opts.smods)
	local cur_buf = api.nvim_get_current_buf()
	local cur_name = api.nvim_buf_get_name(cur_buf)
	local cur_win_repo, cur_rel
	do
		local v = view.buffers[cur_buf]
		if v and v.repo then
			cur_win_repo = v.repo
			local row = view.row(v)
			cur_rel = (row and row.entry and row.entry.code ~= '*' and row.entry.path) or v.path
		else
			local p = M.parse_uri(cur_name)
			if p then
				cur_win_repo = sync_discover(p.gitdir)
				cur_rel = spec_relpath(p.spec)
			end
		end
	end

	jobs.start(function()
		local cleaned, sub_idx, flag_dir = split_git_invocation(parsed)
		local sub = sub_idx and cleaned[sub_idx] or nil
		local repo = cur_win_repo
		if flag_dir then
			repo = assert(status.discover(flag_dir))
		elseif not repo then
			local search_dir = (vim.bo[cur_buf].buftype == '' and cur_name ~= '') and vim.fs.dirname(cur_name)
				or vim.fn.getcwd()
			local discovered, err = status.discover(search_dir)
			if not discovered then
				if sub == 'init' or sub == 'clone' then
					local cwd = vim.fn.getcwd()
					local res = jobs.git({ root = cwd, common = cwd }, cleaned, {
						write = true,
						literal_pathspecs = false,
						allow_failure = opts.bang,
						env = { GIT_PAGER = 'cat' },
					})
					local msg = vim.trim(res.stdout .. res.stderr)
					if msg ~= '' then
						vim.notify(jobs.redact(msg), vim.log.levels.INFO)
					end
					return
				end
				error(err, 0)
			end
			repo = discovered
		end
		if not cur_rel and vim.bo[cur_buf].buftype == '' and cur_name ~= '' then
			cur_rel = repo_relpath(repo, cur_name)
		end
		cleaned = expand_standalone_percent(cleaned, repo, cur_rel)
		sub = sub_idx and cleaned[sub_idx] or nil
		local rest = sub_idx and vim.list_slice(cleaned, sub_idx + 1) or {}

		if not sub or (sub == 'status' and #rest == 0) then
			return require('better_git').open(repo.root, placement)
		end
		if sub == 'blame' and route_blame(repo, rest, cur_rel, placement) then
			return
		end
		if
			sub == 'diff'
			and not vim.list_contains(rest, '--name-only')
			and not vim.list_contains(rest, '--name-status')
		then
			open_placement(placement)
			return require('better_git.diff').open(repo, vim.list_slice(cleaned, sub_idx))
		end
		if (sub == 'log' or sub == 'reflog') and route_log(repo, sub, rest, placement) then
			return
		end
		if sub == 'show' and route_show(repo, rest, placement) then
			return
		end
		if sub == 'mergetool' and route_mergetool(repo, rest, cur_rel) then
			return
		end

		local is_write = is_write_subcommand(sub, rest)
		local is_editor = editor_subs[sub] == true and is_write
		local res = jobs.git(repo, cleaned, {
			write = is_write,
			editor = is_editor,
			replay = is_write,
			literal_pathspecs = false,
			allow_failure = opts.bang,
			env = { GIT_PAGER = 'cat' },
		})
		local out = res.stdout
		if res.stderr ~= '' then
			out = out ~= '' and (out .. (out:sub(-1) == '\n' and '' or '\n') .. res.stderr) or res.stderr
		end
		local out_lines = jobs.lines(out)
		if #out_lines > 1 then
			view.text(repo, 'Git: ' .. table.concat(cleaned, ' '), out, placement or 'split')
		elseif #out_lines == 1 and vim.trim(out_lines[1]) ~= '' then
			vim.notify(jobs.redact(vim.trim(out_lines[1])), vim.log.levels.INFO)
		end
	end)
end

local git_subcommands = {
	'add',
	'am',
	'apply',
	'bisect',
	'blame',
	'branch',
	'cat-file',
	'checkout',
	'cherry-pick',
	'clean',
	'clone',
	'commit',
	'config',
	'describe',
	'diff',
	'fetch',
	'grep',
	'init',
	'log',
	'ls-files',
	'merge',
	'mergetool',
	'mv',
	'notes',
	'pull',
	'push',
	'rebase',
	'reflog',
	'remote',
	'reset',
	'restore',
	'revert',
	'rev-parse',
	'rm',
	'show',
	'stash',
	'status',
	'submodule',
	'switch',
	'tag',
	'worktree',
}

local subcommand_options = {
	commit = { '--amend', '--no-edit', '--no-verify', '--signoff', '--all', '--message=', '--fixup=', '--squash=' },
	diff = { '--cached', '--staged', '--stat', '--name-only', '--name-status', '--word-diff', '--merge-base', '-U' },
	log = { '--all', '--graph', '--oneline', '--stat', '--patch', '--first-parent', '--grep=', '--author=', '-n' },
	checkout = { '-b', '-B', '--detach', '--track', '--ours', '--theirs', '--' },
	switch = { '-c', '-C', '--detach', '--track' },
	rebase = { '-i', '--interactive', '--onto', '--continue', '--abort', '--skip', '--autosquash' },
	push = { '-u', '--set-upstream', '--force-with-lease', '--force', '--tags', '--delete' },
	fetch = { '--all', '--prune', '--tags' },
	pull = { '--rebase', '--ff-only', '--no-rebase' },
	reset = { '--soft', '--mixed', '--hard' },
	restore = { '--staged', '--worktree', '--source=' },
	branch = { '-d', '-D', '-m', '-M', '-a', '-r', '--list', '--set-upstream-to=', '--unset-upstream' },
	tag = { '-a', '-s', '-d', '-l', '-f', '-m' },
	stash = { 'push', 'pop', 'apply', 'drop', 'list', 'show', 'branch' },
	grep = { '-n', '-i', '-w', '-l', '-F', '-E', '--cached' },
}

local function repo_completion_items(repo, kind)
	local out = {}
	if kind ~= 'paths' then
		table.insert(out, 'HEAD')
		local refs = sync_git(repo, { 'for-each-ref', '--format=%(refname:short)' }, { allow_failure = true })
		if refs.code == 0 then
			vim.list_extend(out, jobs.lines(refs.stdout))
		end
	end
	if kind ~= 'refs' and not repo.bare then
		local files = sync_git(
			repo,
			{ 'ls-files', '-co', '--exclude-standard', '-z' },
			{ allow_failure = true, binary = true }
		)
		if files.code == 0 then
			for _, f in ipairs(vim.split(files.stdout, '\0', { plain = true, trimempty = true })) do
				table.insert(out, f)
			end
		end
	end
	return out
end

local function filter_candidates(list, lead)
	local result, seen = {}, {}
	for _, item in ipairs(list) do
		if vim.startswith(item, lead) and not seen[item] then
			seen[item] = true
			table.insert(result, item)
		end
	end
	return result
end

local function complete_git(lead, line, cursor)
	local before = line:sub(1, cursor)
	local tokens = jobs.split_args(before) or {}
	local ends_space = before:match '%s$' ~= nil
	local rest_tokens = vim.list_slice(tokens, 2)
	local cleaned, sub_idx = split_git_invocation(rest_tokens)
	if not sub_idx or (sub_idx == #cleaned and not ends_space) then
		return filter_candidates(git_subcommands, lead)
	end
	local sub = cleaned[sub_idx]
	if vim.startswith(lead, '-') then
		return filter_candidates(subcommand_options[sub] or {}, lead)
	end
	local ok, repo = pcall(context)
	if not ok or not repo then
		return vim.fn.getcompletion(lead, 'file')
	end
	local after_sep = vim.list_contains(tokens, '--')
	local path_only = after_sep
		or sub == 'add'
		or sub == 'rm'
		or sub == 'mv'
		or sub == 'restore'
		or sub == 'blame'
	local ref_only = sub == 'merge' or sub == 'rebase' or sub == 'cherry-pick' or sub == 'revert' or sub == 'switch'
	local kind = path_only and 'paths' or (ref_only and 'refs' or 'both')
	return filter_candidates(repo_completion_items(repo, kind), lead)
end

local function parse_single_spec(raw_args)
	local trimmed = vim.trim(raw_args)
	if trimmed == '' then
		return ''
	end
	local tokens = jobs.split_args(trimmed)
	if tokens and #tokens == 1 then
		return tokens[1]
	end
	return trimmed
end

local function open_gedit(default_placement, opts)
	local placement = smods_placement(opts.smods) or default_placement
	local repo, cur_rel = context()
	local spec = parse_single_spec(opts.args)
	if spec == '' then
		jobs.start(function()
			require('better_git').open(repo.root, placement)
		end)
		return
	end
	local resolved, kind = M.resolve_spec(repo, spec, cur_rel)
	if kind == 'worktree' then
		open_placement(placement)
		vim.cmd.edit(vim.fn.fnameescape(repo.root .. '/' .. resolved))
		return
	end
	if not resolved:match '^:[0-3]:' and not resolved:find(':', 1, true) then
		local t_res = sync_git(repo, { 'cat-file', '-t', '--end-of-options', resolved }, { allow_failure = true })
		local obj_type = t_res.code == 0 and vim.trim(t_res.stdout) or ''
		if obj_type == 'tag' then
			local peeled = sync_git(
				repo,
				{ 'rev-parse', '--verify', '--end-of-options', resolved .. '^{}' },
				{ allow_failure = true }
			)
			if peeled.code == 0 then
				local p_res = sync_git(repo, { 'cat-file', '-t', '--end-of-options', vim.trim(peeled.stdout) })
				obj_type = vim.trim(p_res.stdout)
			end
		end
		if obj_type == 'commit' then
			local oid_res = sync_git(repo, { 'rev-parse', '--verify', '--end-of-options', resolved .. '^{commit}' })
			local oid = vim.trim(oid_res.stdout)
			jobs.start(function()
				require('better_git.revision').open(repo, oid, placement)
			end)
			return
		end
	end
	open_object_uri_in_win(M.object_uri(repo, resolved), placement)
end

local function complete_spec(lead)
	local ok, repo, cur_rel = pcall(context)
	if not ok or not repo then
		return {}
	end
	local candidates = { ':0:', ':1:', ':2:', ':3:', ':%', ':0:%', 'HEAD:%', 'HEAD:' }
	if cur_rel then
		table.insert(candidates, '%')
	end
	local stage = lead:match '^(:[0-3]?):.*$'
	if stage then
		local s_prefix = stage == ':' and ':0:' or (stage .. ':')
		for _, p in ipairs(repo_completion_items(repo, 'paths')) do
			table.insert(candidates, s_prefix .. p)
		end
		return filter_candidates(candidates, lead)
	end
	if lead:sub(1, 1) == ':' then
		for _, p in ipairs(repo_completion_items(repo, 'paths')) do
			table.insert(candidates, ':' .. p)
			table.insert(candidates, ':0:' .. p)
		end
		return filter_candidates(candidates, lead)
	end
	local rev_part, path_part = lead:match '^([^:]+):(.*)$'
	if rev_part and path_part then
		local tree = sync_git(
			repo,
			{ 'ls-tree', '-r', '--name-only', '-z', rev_part },
			{ allow_failure = true, binary = true }
		)
		if tree.code == 0 then
			for _, p in ipairs(vim.split(tree.stdout, '\0', { plain = true, trimempty = true })) do
				table.insert(candidates, rev_part .. ':' .. p)
			end
		end
		return filter_candidates(candidates, lead)
	end
	vim.list_extend(candidates, repo_completion_items(repo, 'both'))
	return filter_candidates(candidates, lead)
end

local function clear_diff_win(w)
	if not api.nvim_win_is_valid(w) then
		return
	end
	api.nvim_win_call(w, function()
		vim.cmd 'silent! diffoff'
	end)
	if vim.w[w].better_git_diff_winbar then
		vim.w[w].better_git_diff_winbar = nil
		vim.w[w].better_statusline_skip_winbar = nil
		vim.wo[w].winbar = ''
	end
end

---Disable diff mode and restore temporary diffsplit winbars across windows in `tab`.
---@param tab integer? Tabpage handle (defaults to current tabpage `0`).
function M.diffoff(tab)
	tab = tab or 0
	if not api.nvim_tabpage_is_valid(tab) then
		return
	end
	for _, w in ipairs(api.nvim_tabpage_list_wins(tab)) do
		clear_diff_win(w)
	end
end

local function setup_diff_win_cleanup(wins, tab)
	local tracked = {}
	for _, w in ipairs(wins) do
		tracked[w] = true
	end
	local augroup
	local function check_remaining()
		local alive = {}
		for w in pairs(tracked) do
			if api.nvim_win_is_valid(w) and api.nvim_win_get_tabpage(w) == tab then
				table.insert(alive, w)
			end
		end
		if #alive <= 1 then
			for _, w in ipairs(alive) do
				clear_diff_win(w)
			end
			if augroup then
				pcall(api.nvim_del_autocmd, augroup)
			end
		end
	end
	augroup = api.nvim_create_autocmd('WinClosed', {
		callback = function(ev)
			local closed = tonumber(ev.match)
			if closed and tracked[closed] then
				tracked[closed] = nil
				vim.schedule(check_remaining)
			end
		end,
	})
end

local function resolve_diff_target(repo, arg, cur_rel)
	arg = vim.trim(arg or '')
	if arg == '' then
		return ':0:' .. cur_rel
	end
	if arg == '--ours' or arg == ':2' or arg == ':2:' or arg == '//2' then
		return ':2:' .. cur_rel
	end
	if arg == '--theirs' or arg == ':3' or arg == ':3:' or arg == '//3' then
		return ':3:' .. cur_rel
	end
	if arg == '--base' or arg == ':1' or arg == ':1:' or arg == '//1' then
		return ':1:' .. cur_rel
	end
	if arg == ':0' or arg == ':0:' or arg == ':' or arg == '//0' then
		return ':0:' .. cur_rel
	end
	local slash_stage, slash_path = arg:match '^//([0-3])/(.*)$'
	if slash_stage then
		return ':' .. slash_stage .. ':' .. ((slash_path == '%' or slash_path == '') and cur_rel or slash_path)
	end
	if arg:sub(1, 1) == ':' then
		local st, rest = arg:match '^:([0-3]):(.*)$'
		if st then
			return ':' .. st .. ':' .. ((rest == '%' or rest == '') and cur_rel or rest)
		end
		return ':0:' .. arg:sub(2)
	end
	if arg:find(':', 1, true) then
		local resolved = M.resolve_spec(repo, arg, cur_rel)
		return resolved
	end
	return arg .. ':' .. cur_rel
end

local function open_conflict_split(repo, rel, work_win, vertical, bang)
	local tab = api.nvim_get_current_tabpage()
	if bang then
		M.diffoff(tab)
	end
	local stages = index_stages_sync(repo, rel)
	local split_cmd = vertical and 'vsplit' or 'split'
	api.nvim_set_current_win(work_win)
	vim.cmd.diffthis()
	vim.w[work_win].better_git_diff_winbar = true
	vim.w[work_win].better_statusline_skip_winbar = true
	vim.wo[work_win].winbar = jobs.display('WORKTREE  ' .. rel):gsub('%%', '%%%%') .. '   :write file'

	local function open_stage(stage_num, mod, label)
		api.nvim_set_current_win(work_win)
		vim.cmd(mod .. ' ' .. split_cmd)
		local w = api.nvim_get_current_win()
		if stages[stage_num] then
			edit_object_uri(M.object_uri(repo, ':' .. stage_num .. ':' .. rel))
		else
			local b = api.nvim_create_buf(false, true)
			api.nvim_win_set_buf(w, b)
			M.load_raw_into_buffer(b, '', { path = rel, buftype = 'nofile', bufhidden = 'wipe', readonly = true })
			local bar = jobs.display(':' .. stage_num .. ':' .. rel):gsub('%%', '%%%%')
			view.set_winbar(b, w, bar .. ' [' .. label .. ' absent]')
		end
		vim.cmd.diffthis()
		return w
	end

	local ours_win = open_stage('2', 'leftabove', 'ours')
	local theirs_win = open_stage('3', 'rightbelow', 'theirs')
	api.nvim_set_current_win(work_win)
	setup_diff_win_cleanup({ ours_win, work_win, theirs_win }, tab)
end

local function execute_diffsplit(mode, opts)
	local repo, cur_rel, parsed = context()
	assert(cur_rel and cur_rel ~= '', 'Choose a repository file buffer for diffsplit')
	assert(not repo.bare, 'A bare repository has no worktree')
	local work_abs = repo.root .. '/' .. cur_rel
	local arg = vim.trim(opts.args or '')

	local vertical = mode == 'v'
	if mode == 'auto' then
		if opts.smods and opts.smods.horizontal then
			vertical = false
		elseif opts.smods and opts.smods.vertical then
			vertical = true
		else
			vertical = not vim.tbl_contains(vim.opt.diffopt:get(), 'horizontal')
		end
	end

	local work_win = api.nvim_get_current_win()
	local cur_name = api.nvim_buf_get_name(0)
	local cur_view = view.buffers[api.nvim_get_current_buf()]
	if parsed or cur_view or status.canonical(cur_name) ~= status.canonical(work_abs) then
		vim.cmd.edit(vim.fn.fnameescape(work_abs))
	end

	if arg == '' then
		local unmerged = sync_git(repo, { 'ls-files', '-u', '-z', '--', cur_rel }, { binary = true }).stdout
		if unmerged ~= '' then
			return open_conflict_split(repo, cur_rel, work_win, vertical, opts.bang)
		end
	end

	local tab = api.nvim_get_current_tabpage()
	if opts.bang then
		M.diffoff(tab)
	end
	local target_spec = resolve_diff_target(repo, arg, cur_rel)
	local uri = M.object_uri(repo, target_spec)
	vim.cmd.diffthis()
	vim.w[work_win].better_git_diff_winbar = true
	vim.w[work_win].better_statusline_skip_winbar = true
	vim.wo[work_win].winbar = jobs.display('WORKTREE  ' .. cur_rel):gsub('%%', '%%%%') .. '   :write file'

	vim.cmd('leftabove ' .. (vertical and 'vsplit' or 'split'))
	local obj_win = api.nvim_get_current_win()
	edit_object_uri(uri)
	vim.cmd.diffthis()
	setup_diff_win_cleanup({ obj_win, work_win }, tab)
end

local function execute_gread(opts)
	local buf = api.nvim_get_current_buf()
	assert(vim.bo[buf].modifiable, 'Buffer is not modifiable')
	local repo, cur_rel = context(buf)
	local arg = vim.trim(opts.args or '')
	local target_spec
	if arg == '' or arg == ':0' or arg == ':0:' or arg == ':' then
		assert(cur_rel, 'Buffer has no repository-relative path')
		target_spec = ':0:' .. cur_rel
	elseif arg == '--ours' or arg == ':2' or arg == ':2:' then
		assert(cur_rel, 'Buffer has no repository-relative path')
		target_spec = ':2:' .. cur_rel
	elseif arg == '--theirs' or arg == ':3' or arg == ':3:' then
		assert(cur_rel, 'Buffer has no repository-relative path')
		target_spec = ':3:' .. cur_rel
	elseif arg == '--base' or arg == ':1' or arg == ':1:' then
		assert(cur_rel, 'Buffer has no repository-relative path')
		target_spec = ':1:' .. cur_rel
	elseif arg:sub(1, 1) == ':' or arg:sub(1, 2) == '//' or arg:find(':', 1, true) then
		target_spec = assert(M.resolve_spec(repo, arg, cur_rel))
	else
		assert(cur_rel, 'Buffer has no repository-relative path')
		target_spec = arg .. ':' .. cur_rel
	end

	local raw
	local stage, stage_path = target_spec:match '^:([0-3]):(.*)$'
	if stage then
		local stages = index_stages_sync(repo, stage_path)
		local entry = assert(stages[stage], ('Stage %s is absent for %s'):format(stage, stage_path))
		raw = sync_git(repo, { 'cat-file', 'blob', entry.oid }, { binary = true }).stdout
	else
		local t_res = sync_git(repo, { 'cat-file', '-t', '--end-of-options', target_spec })
		assert(vim.trim(t_res.stdout) == 'blob', 'Gread requires a blob object: ' .. target_spec)
		raw = sync_git(repo, { 'cat-file', 'blob', '--end-of-options', target_spec }, { binary = true }).stdout
	end

	assert(not raw:find('\0', 1, true), 'Cannot read binary object into text buffer')
	local dos = raw:find('\r\n', 1, true) and not raw:gsub('\r\n', ''):find('\n', 1, true)
	local text = dos and raw:gsub('\r\n', '\n') or raw
	local lines = jobs.lines(text)

	vim.bo[buf].undolevels = vim.bo[buf].undolevels
	if opts.range and opts.range > 0 then
		api.nvim_buf_set_lines(buf, opts.line1 - 1, opts.line2, false, lines)
	else
		api.nvim_buf_set_lines(buf, 0, -1, false, lines)
		vim.bo[buf].fileformat = dos and 'dos' or 'unix'
		vim.bo[buf].endofline = raw ~= '' and raw:sub(-1) == '\n'
	end
end

local function close_after_gwq(win, buf, is_object)
	if #api.nvim_list_wins() > 1 and api.nvim_win_is_valid(win) then
		api.nvim_win_close(win, false)
	elseif api.nvim_buf_is_valid(buf) then
		vim.cmd.enew()
	end
	if is_object and api.nvim_buf_is_valid(buf) and #vim.fn.win_findbuf(buf) == 0 then
		api.nvim_buf_delete(buf, { force = true })
	end
end

local function execute_gwrite(quit_after, opts)
	local buf = api.nvim_get_current_buf()
	local win = api.nvim_get_current_win()
	local repo, cur_rel, parsed = context(buf)
	local arg = vim.trim(opts.args or '')

	jobs.start(function()
		if parsed and arg == '' then
			assert(object_states[buf], 'Cannot write read-only object buffer (pass a destination path)')
			write_object_buffer(buf)
			if quit_after and api.nvim_buf_is_valid(buf) and not vim.bo[buf].modified then
				close_after_gwq(win, buf, true)
			end
			return
		end

		local target_rel = arg ~= '' and cwd_to_repo_path(repo, arg) or cur_rel
		assert(target_rel and target_rel ~= '', 'Buffer is not associated with a repository path')
		assert(not repo.bare, 'A bare repository has no worktree')
		local abs_target = repo.root .. '/' .. target_rel

		if parsed or arg ~= '' then
			local data = M.buffer_bytes(buf)
			vim.fn.mkdir(vim.fs.dirname(abs_target), 'p')
			local f = assert(io.open(abs_target, 'wb'))
			assert(f:write(data))
			assert(f:close())
			if not parsed and arg == '' then
				vim.bo[buf].modified = false
			end
		elseif vim.bo[buf].modified or vim.fn.filereadable(abs_target) == 0 then
			api.nvim_buf_call(buf, function()
				vim.cmd.write { bang = opts.bang }
			end)
		end

		local add_args = opts.bang and { 'add', '-f', '--', target_rel } or { 'add', '--', target_rel }
		jobs.git(repo, add_args, { write = true })
		if quit_after then
			close_after_gwq(win, buf, parsed ~= nil)
		end
	end)
end

local function execute_gmove(rename_only, opts)
	local buf = api.nvim_get_current_buf()
	assert(vim.bo[buf].buftype == '', 'Choose a worktree file buffer to move')
	if vim.bo[buf].modified and not opts.bang then
		error('No write since last change (save or add !)', 0)
	end
	local repo, cur_rel = context(buf)
	assert(cur_rel and cur_rel ~= '', 'Current buffer is not inside a Git repository')
	local target = vim.trim(opts.args)
	assert(target ~= '', 'Enter a destination path')

	local dst_rel
	if rename_only then
		if vim.startswith(target, '/') then
			dst_rel = target:sub(2)
		elseif not target:find('/', 1, true) then
			local dir = vim.fs.dirname(cur_rel)
			dst_rel = (dir ~= '.' and dir ~= '') and (dir .. '/' .. target) or target
		else
			local dir = vim.fs.dirname(cur_rel)
			dst_rel = vim.fs.normalize((dir ~= '.' and dir ~= '') and (dir .. '/' .. target) or target)
		end
	else
		dst_rel = cwd_to_repo_path(repo, target)
	end
	local dst_abs = repo.root .. '/' .. dst_rel
	local dst_stat = vim.uv.fs_lstat(dst_abs)
	if dst_stat and dst_stat.type == 'directory' then
		dst_rel = dst_rel:gsub('/+$', '') .. '/' .. vim.fs.basename(cur_rel)
		dst_abs = repo.root .. '/' .. dst_rel
	end

	jobs.start(function()
		vim.fn.mkdir(vim.fs.dirname(dst_abs), 'p')
		local mv_args = opts.bang and { 'mv', '-f', '--', cur_rel, dst_rel } or { 'mv', '--', cur_rel, dst_rel }
		jobs.git(repo, mv_args, { write = true })
		if not api.nvim_buf_is_valid(buf) then
			return
		end
		local pos = api.nvim_win_get_cursor(0)
		local old_buf = buf
		vim.cmd.edit { args = { vim.fn.fnameescape(dst_abs) }, bang = true }
		local new_buf = api.nvim_get_current_buf()
		pcall(api.nvim_win_set_cursor, 0, { math.min(pos[1], api.nvim_buf_line_count(new_buf)), pos[2] })
		if old_buf ~= new_buf and api.nvim_buf_is_valid(old_buf) then
			for _, w in ipairs(vim.fn.win_findbuf(old_buf)) do
				if api.nvim_win_is_valid(w) then
					api.nvim_win_set_buf(w, new_buf)
				end
			end
			api.nvim_buf_delete(old_buf, { force = true })
		end
	end)
end

local function switch_windows_away(target_buf)
	local replacement
	local alt = vim.fn.bufnr '#'
	if alt > 0 and alt ~= target_buf and api.nvim_buf_is_valid(alt) and vim.bo[alt].buflisted then
		replacement = alt
	end
	if not replacement then
		for _, b in ipairs(api.nvim_list_bufs()) do
			if b ~= target_buf and api.nvim_buf_is_valid(b) and vim.bo[b].buflisted then
				replacement = b
				break
			end
		end
	end
	for _, w in ipairs(vim.fn.win_findbuf(target_buf)) do
		if api.nvim_win_is_valid(w) then
			if not replacement or not api.nvim_buf_is_valid(replacement) then
				replacement = api.nvim_create_buf(true, false)
			end
			api.nvim_win_set_buf(w, replacement)
		end
	end
end

local function execute_gdelete(allow_untracked, opts)
	local cur_buf = api.nvim_get_current_buf()
	local repo, cur_rel = context(cur_buf)
	local arg = vim.trim(opts.args or '')
	local target_rel = arg ~= '' and cwd_to_repo_path(repo, arg) or cur_rel
	assert(target_rel and target_rel ~= '', 'Choose a repository file to delete')
	assert(not repo.bare, 'A bare repository has no worktree')
	local abs_target = repo.root .. '/' .. target_rel

	local target_buf = arg == '' and cur_buf or vim.fn.bufnr(abs_target)
	if target_buf and target_buf > 0 and api.nvim_buf_is_valid(target_buf) then
		if vim.bo[target_buf].modified and not opts.bang then
			error('No write since last change (add ! to override)', 0)
		end
	else
		target_buf = nil
	end

	local check_tracked = sync_git(
		repo,
		{ 'ls-files', '--error-unmatch', '--', target_rel },
		{ allow_failure = true }
	)
	local tracked = check_tracked.code == 0

	jobs.start(function()
		if tracked then
			local rm_args = opts.bang and { 'rm', '-f', '--', target_rel } or { 'rm', '--', target_rel }
			jobs.git(repo, rm_args, { write = true })
		else
			assert(allow_untracked or opts.bang, 'File is untracked (use :GUnlink or :GDelete!)')
			local st = vim.uv.fs_lstat(abs_target)
			assert(st, 'File does not exist: ' .. target_rel)
			jobs.transaction(repo, function()
				assert(vim.uv.fs_unlink(abs_target))
			end)
		end
		if target_buf and api.nvim_buf_is_valid(target_buf) then
			switch_windows_away(target_buf)
			api.nvim_buf_delete(target_buf, { force = true })
		end
	end)
end

local function execute_ggrep(is_loc, opts)
	local args, err = jobs.split_args(opts.args or '')
	assert(args, err)
	local repo, cur_rel = context()
	args = expand_standalone_percent(args, repo, cur_rel)

	local cwd = vim.fn.getcwd()
	local run_cwd = (not repo.bare and repo_relpath(repo, cwd)) and cwd or repo.root
	local argv = { 'grep', '--full-name', '-z', '-n', '--column', '--no-color' }
	vim.list_extend(argv, args)

	local res = sync_git(
		repo,
		argv,
		{ allow_failure = true, literal_pathspecs = false, cwd = run_cwd, binary = true }
	)
	assert(res.code == 0 or res.code == 1, vim.trim(res.stderr ~= '' and res.stderr or res.stdout))

	local items = {}
	for _, line in ipairs(jobs.lines(res.stdout)) do
		if line ~= '' then
			local parts = vim.split(line, '\0', { plain = true })
			local file = parts[1]
			local lnum = tonumber(parts[2]) or 1
			local col = tonumber(parts[3]) or 1
			local text = parts[4] or ''
			local filename
			if not repo.bare and vim.uv.fs_lstat(repo.root .. '/' .. file) then
				filename = repo.root .. '/' .. file
			elseif file:find(':', 1, true) then
				filename = M.object_uri(repo, file)
			else
				filename = repo.root .. '/' .. file
			end
			table.insert(items, {
				filename = filename,
				lnum = lnum,
				col = col,
				text = text,
				valid = true,
			})
		end
	end

	local title = (is_loc and 'Glgrep ' or 'Ggrep ') .. (opts.args or '')
	if is_loc then
		vim.fn.setloclist(0, {}, ' ', { title = title, items = items })
	else
		vim.fn.setqflist({}, ' ', { title = title, items = items })
	end
	if #items == 0 then
		vim.notify('No matches found', vim.log.levels.INFO)
	elseif not opts.bang then
		vim.cmd(is_loc and 'lopen' or 'copen')
		pcall(vim.cmd, is_loc and 'lfirst' or 'cfirst')
	end
end

local function detect_single_log_path(repo, args)
	local after_sep = {}
	local in_sep = false
	for _, a in ipairs(args) do
		if in_sep then
			table.insert(after_sep, a)
		elseif a == '--' then
			in_sep = true
		end
	end
	if #after_sep == 1 then
		return after_sep[1]
	end
	if #after_sep > 1 then
		return nil
	end
	local candidate
	for _, a in ipairs(args) do
		if a:sub(1, 1) ~= '-' and not repo.bare and vim.uv.fs_lstat(repo.root .. '/' .. a) then
			if candidate then
				return nil
			end
			candidate = a
		end
	end
	return candidate
end

local function execute_gclog(is_loc, opts)
	local args, err = jobs.split_args(opts.args or '')
	assert(args, err)
	local repo, cur_rel = context()
	args = expand_standalone_percent(args, repo, cur_rel)

	local has_range = opts.range and opts.range > 0
	local log_args = { 'log', '--format=%x1e%H%x00%h%x00%an%x00%as%x00%s' }
	if has_range then
		assert(cur_rel and cur_rel ~= '', 'Line-range history requires a tracked file buffer')
		table.insert(log_args, '-L')
		table.insert(log_args, ('%d,%d:%s'):format(opts.line1, opts.line2, cur_rel))
	end
	vim.list_extend(log_args, args)

	local single_path = has_range and cur_rel or detect_single_log_path(repo, args)
	local res = sync_git(repo, log_args, { literal_pathspecs = false, allow_failure = true })
	if res.code ~= 0 then
		if res.stderr:find('does not have any commits yet', 1, true) then
			vim.notify('No commits found', vim.log.levels.INFO)
			return
		end
		error(jobs.redact(vim.trim(res.stderr ~= '' and res.stderr or res.stdout)), 0)
	end

	local raw_entries = {}
	local cur_entry, seen_hunk
	for _, line in ipairs(jobs.lines(res.stdout)) do
		if line:sub(1, 1) == '\x1e' then
			local fields = vim.split(line:sub(2), '\0', { plain = true })
			local oid, short, author, date, subject = fields[1], fields[2], fields[3], fields[4], fields[5]
			cur_entry = {
				oid = oid,
				path = single_path,
				lnum = has_range and opts.line1 or 1,
				text = ('%s (%s %s) %s'):format(short or '', author or '', date or '', subject or ''),
			}
			seen_hunk = false
			table.insert(raw_entries, cur_entry)
		elseif cur_entry and has_range then
			local plus_path = line:match '^%+%+%+ b/(.+)$'
			if plus_path then
				cur_entry.path = plus_path
			elseif not seen_hunk then
				local new_start = line:match '^@@ %-%d+,?%d* %+(%d+),?%d* @@'
				if new_start then
					seen_hunk = true
					cur_entry.lnum = math.max(1, tonumber(new_start) or 1)
				end
			end
		end
	end

	local blob_exists = {}
	if #raw_entries > 0 then
		local batch_queries = {}
		for _, entry in ipairs(raw_entries) do
			if entry.path and entry.path ~= '' then
				local spec = entry.oid .. ':' .. entry.path
				table.insert(batch_queries, spec)
			end
		end
		if #batch_queries > 0 then
			local batch = sync_git(
				repo,
				{ 'cat-file', '--batch-check=%(objecttype)' },
				{ stdin = table.concat(batch_queries, '\n') .. '\n', allow_failure = true }
			)
			local types = jobs.lines(batch.stdout)
			for idx, spec in ipairs(batch_queries) do
				if types[idx] == 'blob' then
					blob_exists[spec] = true
				end
			end
		end
	end

	local items = {}
	for _, entry in ipairs(raw_entries) do
		local spec = entry.oid
		if entry.path and entry.path ~= '' then
			local candidate = entry.oid .. ':' .. entry.path
			if blob_exists[candidate] then
				spec = candidate
			end
		end
		table.insert(items, {
			filename = M.object_uri(repo, spec),
			lnum = entry.lnum,
			text = entry.text,
			valid = true,
		})
	end

	local title = (is_loc and 'Gllog ' or 'Gclog ') .. (opts.args or '')
	if is_loc then
		vim.fn.setloclist(0, {}, ' ', { title = title, items = items })
	else
		vim.fn.setqflist({}, ' ', { title = title, items = items })
	end
	if #items == 0 then
		vim.notify('No commits found', vim.log.levels.INFO)
	elseif not opts.bang then
		vim.cmd(is_loc and 'lopen' or 'copen')
	end
end

local function complete_repo_files(lead)
	local ok, repo = pcall(context)
	if not ok or not repo then
		return vim.fn.getcompletion(lead, 'file')
	end
	return filter_candidates(repo_completion_items(repo, 'paths'), lead)
end

---Register `better-git-object://` autocmds and Fugitive-compatible Ex commands (idempotent).
function M.setup()
	local group = api.nvim_create_augroup('BetterGitFugitive', { clear = true })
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

	for _, cmd in ipairs { 'Git', 'G' } do
		api.nvim_create_user_command(cmd, execute_git, { nargs = '*', bang = true, complete = complete_git })
	end
	for cmd, place in pairs {
		Gedit = false,
		Gsplit = 'split',
		Gvsplit = 'vsplit',
		Gtabedit = 'tab',
	} do
		api.nvim_create_user_command(cmd, function(opts)
			open_gedit(place or nil, opts)
		end, { nargs = '?', complete = complete_spec })
	end
	for cmd, mode in pairs {
		Gdiffsplit = 'auto',
		Gvdiffsplit = 'v',
		Ghdiffsplit = 'h',
	} do
		api.nvim_create_user_command(cmd, function(opts)
			execute_diffsplit(mode, opts)
		end, { nargs = '?', bang = true, complete = complete_spec })
	end
	api.nvim_create_user_command('Gread', execute_gread, { nargs = '?', range = true, complete = complete_spec })
	api.nvim_create_user_command('Gwrite', function(opts)
		execute_gwrite(false, opts)
	end, { nargs = '?', bang = true, complete = complete_repo_files })
	api.nvim_create_user_command('Gwq', function(opts)
		execute_gwrite(true, opts)
	end, { nargs = '?', bang = true, complete = complete_repo_files })
	api.nvim_create_user_command('GMove', function(opts)
		execute_gmove(false, opts)
	end, { nargs = 1, bang = true, complete = complete_repo_files })
	api.nvim_create_user_command('GRename', function(opts)
		execute_gmove(true, opts)
	end, { nargs = 1, bang = true, complete = complete_repo_files })
	for cmd, allow_untracked in pairs {
		GDelete = false,
		GRemove = false,
		GUnlink = true,
	} do
		api.nvim_create_user_command(cmd, function(opts)
			execute_gdelete(allow_untracked, opts)
		end, { nargs = '?', bang = true, complete = complete_repo_files })
	end
	api.nvim_create_user_command('Ggrep', function(opts)
		execute_ggrep(false, opts)
	end, { nargs = '*', bang = true, complete = complete_repo_files })
	api.nvim_create_user_command('Glgrep', function(opts)
		execute_ggrep(true, opts)
	end, { nargs = '*', bang = true, complete = complete_repo_files })
	api.nvim_create_user_command('Gclog', function(opts)
		execute_gclog(false, opts)
	end, { nargs = '*', range = true, bang = true, complete = complete_git })
	api.nvim_create_user_command('Gllog', function(opts)
		execute_gclog(true, opts)
	end, { nargs = '*', range = true, bang = true, complete = complete_git })
	require('better_git.browse').setup()
end

return M
