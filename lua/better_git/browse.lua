local api = vim.api
local config = require 'better_git.config'
local jobs = require 'better_git.jobs'
local status = require 'better_git.status'
local view = require 'better_git.view'
local M = {}

local function sync_git(repo_or_dir, args, opts)
	opts = opts or {}
	local argv = { jobs.executable, '--no-pager', '--literal-pathspecs' }
	local cwd
	if type(repo_or_dir) == 'table' then
		if repo_or_dir.bare or not repo_or_dir.root then
			table.insert(argv, '--git-dir=' .. (repo_or_dir.gitdir or repo_or_dir.common))
			cwd = repo_or_dir.root or vim.fn.getcwd()
		else
			cwd = repo_or_dir.root
			table.insert(argv, '-C')
			table.insert(argv, repo_or_dir.root)
		end
	elseif type(repo_or_dir) == 'string' and repo_or_dir ~= '' then
		cwd = repo_or_dir
		table.insert(argv, '-C')
		table.insert(argv, repo_or_dir)
	end
	vim.list_extend(argv, args)
	local res = vim.system(argv, {
		cwd = cwd,
		text = true,
		env = { GIT_TERMINAL_PROMPT = '0', GIT_PAGER = 'cat' },
	}):wait()
	res.stdout = res.stdout or ''
	res.stderr = res.stderr or ''
	if res.code ~= 0 and not opts.allow_failure then
		error(jobs.redact(vim.trim(res.stderr ~= '' and res.stderr or res.stdout)), 0)
	end
	return res
end

local function sync_discover(dir)
	local top = sync_git(dir, {
		'rev-parse',
		'--path-format=absolute',
		'--show-toplevel',
		'--git-common-dir',
		'--git-dir',
		'--is-bare-repository',
	}, { allow_failure = true })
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

local function encode_segment(seg)
	return (seg:gsub('([^%w%-_%.~])', function(c)
		return ('%%%02X'):format(c:byte())
	end))
end

local function encode_path(path, keep_slashes)
	if not path or path == '' then
		return ''
	end
	local out = {}
	for _, seg in ipairs(vim.split(path, '/', { plain = true, trimempty = true })) do
		table.insert(out, encode_segment(seg))
	end
	return table.concat(out, keep_slashes == false and '%2F' or '/')
end

local function resolve_forge(host, port)
	local hosts = config.browse_hosts or {}
	if port and hosts[host .. ':' .. port] then
		return hosts[host .. ':' .. port]
	end
	if hosts[host] then
		return hosts[host]
	end
	local patterns = {}
	for pat in pairs(hosts) do
		table.insert(patterns, pat)
	end
	table.sort(patterns, function(a, b)
		if #a ~= #b then
			return #a > #b
		end
		return a < b
	end)
	for _, pat in ipairs(patterns) do
		local ok, matched = pcall(string.match, host, pat)
		if ok and matched then
			return hosts[pat]
		end
	end

	if host == 'github.com' or host:match '^github%.' or host:match '%.github%.' then
		return 'github'
	elseif host == 'gitlab.com' or host:match '^gitlab%.' or host:match '%.gitlab%.' then
		return 'gitlab'
	elseif host == 'bitbucket.org' or host:match '^bitbucket%.' or host:match '%.bitbucket%.' then
		return 'bitbucket'
	elseif
		host == 'codeberg.org'
		or host:match '^gitea%.'
		or host:match '%.gitea%.'
		or host:match '^forgejo%.'
		or host:match '%.forgejo%.'
	then
		return 'gitea'
	elseif host == 'git.sr.ht' or host:match '%.sr%.ht$' then
		return 'sourcehut'
	elseif host == 'dev.azure.com' or host == 'ssh.dev.azure.com' or host:match '%.visualstudio%.com$' then
		return 'azure'
	end
	return nil
end

---Normalize an SSH, `ssh://`, `git://`, `http://`, or `https://` Git remote URL.
---@param url string
---@return table parsed
function M.parse_remote(url)
	assert(type(url) == 'string', 'Expected remote URL string')
	local trimmed = vim.trim(url)
	assert(trimmed ~= '', 'Empty remote URL')

	local scheme, host, port, raw_path
	local proto, rest = trimmed:match '^(%a[%w+.-]*)://(.*)$'
	if proto then
		scheme = proto:lower()
		local authority, path_part = rest:match '^([^/]+)/(.*)$'
		assert(authority and path_part, 'Invalid remote URL: ' .. trimmed)
		authority = authority:gsub('^[^@]+@', '')
		local h, p = authority:match '^([^:]+):(%d+)$'
		if h then
			host, port = h:lower(), p
		else
			host = authority:lower()
		end
		raw_path = path_part
	else
		local scp_host, path_part = trimmed:match '^[^@:/]+@([^:/]+):(.+)$'
		if not scp_host then
			scp_host, path_part = trimmed:match '^([^:/]+):(.+)$'
		end
		assert(scp_host and path_part, 'Unsupported remote URL: ' .. trimmed)
		scheme = 'ssh'
		host = scp_host:lower()
		raw_path = path_part
	end

	raw_path = raw_path:gsub('^/+', ''):gsub('/+$', ''):gsub('%.git$', '')
	assert(raw_path ~= '', 'Remote URL is missing repository path: ' .. trimmed)

	local web_scheme = (scheme == 'http') and 'http' or 'https'
	local web_host = host
	local web_port = ((scheme == 'http' or scheme == 'https') and port) or nil
	local web_path = raw_path

	if host == 'ssh.dev.azure.com' then
		local org, proj, repo_name = raw_path:match '^v3/([^/]+)/([^/]+)/(.+)$'
		if org then
			web_host = 'dev.azure.com'
			web_port = nil
			web_path = org .. '/' .. proj .. '/_git/' .. repo_name
		end
	elseif host == 'vs-ssh.visualstudio.com' then
		local org, proj, repo_name = raw_path:match '^v3/([^/]+)/([^/]+)/(.+)$'
		if org then
			web_host = org .. '.visualstudio.com'
			web_port = nil
			web_path = proj .. '/_git/' .. repo_name
		end
	end

	local authority_out = web_port and (web_host .. ':' .. web_port) or web_host
	local base = web_scheme .. '://' .. authority_out .. '/' .. web_path
	local forge = resolve_forge(host, port) or resolve_forge(web_host, web_port)

	return {
		scheme = web_scheme,
		host = host,
		web_host = web_host,
		port = port,
		path = web_path,
		base = base,
		forge = forge,
		raw = trimmed,
	}
end

---Construct a forge web URL from parsed remote metadata and target context.
---@param ctx table
---@return string url
function M.build_url(ctx)
	local base = assert(ctx.base, 'Missing repository base URL')
	local forge = ctx.forge or resolve_forge(ctx.host or '', ctx.port)
	if type(forge) == 'function' then
		return assert(forge(ctx), 'Custom browse_hosts builder returned empty URL')
	end
	assert(forge, 'Unsupported Git host (configure browse_hosts): ' .. tostring(ctx.host))

	local kind = ctx.kind or (ctx.path and ctx.path ~= '' and 'blob' or (ctx.oid and 'commit' or 'tree'))
	local clean_path = (ctx.path or ''):gsub('^/+', ''):gsub('/+$', '')
	local enc_path = encode_path(clean_path, true)
	local rev = ctx.rev and ctx.rev ~= '' and ctx.rev or ctx.oid
	local enc_rev = rev and encode_path(rev, true) or ''
	local oid = ctx.oid and ctx.oid ~= '' and ctx.oid or nil

	local l1 = ctx.line1 and tonumber(ctx.line1) or nil
	local l2 = ctx.line2 and tonumber(ctx.line2) or nil
	if l1 and l2 and l2 < l1 then
		l1, l2 = l2, l1
	end
	if l1 == l2 then
		l2 = nil
	end

	if forge == 'github' then
		if kind == 'commit' then
			local target = assert(oid or rev, 'Commit OID required')
			return base .. '/commit/' .. encode_segment(target)
		elseif kind == 'blob' then
			assert(enc_path ~= '' and enc_rev ~= '', 'Revision and path required for GitHub blob URL')
			local frag = l1 and ('#L' .. l1 .. (l2 and ('-L' .. l2) or '')) or ''
			return base .. '/blob/' .. enc_rev .. '/' .. enc_path .. frag
		end
		if enc_path ~= '' and enc_rev ~= '' then
			return base .. '/tree/' .. enc_rev .. '/' .. enc_path
		elseif enc_rev ~= '' then
			return base .. '/tree/' .. enc_rev
		end
		return base
	elseif forge == 'gitlab' then
		if kind == 'commit' then
			local target = assert(oid or rev, 'Commit OID required')
			return base .. '/-/commit/' .. encode_segment(target)
		elseif kind == 'blob' then
			assert(enc_path ~= '' and enc_rev ~= '', 'Revision and path required for GitLab blob URL')
			local frag = l1 and ('#L' .. l1 .. (l2 and ('-' .. l2) or '')) or ''
			return base .. '/-/blob/' .. enc_rev .. '/' .. enc_path .. frag
		end
		if enc_path ~= '' and enc_rev ~= '' then
			return base .. '/-/tree/' .. enc_rev .. '/' .. enc_path
		elseif enc_rev ~= '' then
			return base .. '/-/tree/' .. enc_rev
		end
		return base
	elseif forge == 'bitbucket' then
		if kind == 'commit' then
			local target = assert(oid or rev, 'Commit OID required')
			return base .. '/commits/' .. encode_segment(target)
		elseif kind == 'blob' then
			assert(enc_path ~= '' and enc_rev ~= '', 'Revision and path required for Bitbucket blob URL')
			local frag = l1 and ('#lines-' .. l1 .. (l2 and (':' .. l2) or '')) or ''
			return base .. '/src/' .. enc_rev .. '/' .. enc_path .. frag
		end
		if enc_path ~= '' and enc_rev ~= '' then
			return base .. '/src/' .. enc_rev .. '/' .. enc_path
		elseif enc_rev ~= '' then
			return base .. '/src/' .. enc_rev
		end
		return base
	elseif forge == 'gitea' then
		if kind == 'commit' then
			local target = assert(oid or rev, 'Commit OID required')
			return base .. '/commit/' .. encode_segment(target)
		end
		local tree_ref
		if oid then
			tree_ref = 'commit/' .. encode_segment(oid)
		elseif rev and rev:match '^%x%x%x%x%x%x%x+$' then
			tree_ref = 'commit/' .. encode_segment(rev)
		elseif enc_rev ~= '' then
			tree_ref = 'branch/' .. enc_rev
		end
		if kind == 'blob' then
			assert(enc_path ~= '' and tree_ref, 'Revision and path required for Gitea/Codeberg blob URL')
			local frag = l1 and ('#L' .. l1 .. (l2 and ('-L' .. l2) or '')) or ''
			return base .. '/src/' .. tree_ref .. '/' .. enc_path .. frag
		end
		if tree_ref and enc_path ~= '' then
			return base .. '/src/' .. tree_ref .. '/' .. enc_path
		elseif tree_ref then
			return base .. '/src/' .. tree_ref
		end
		return base
	elseif forge == 'sourcehut' then
		if kind == 'commit' then
			local target = assert(oid or rev, 'Commit OID required')
			return base .. '/commit/' .. encode_segment(target)
		elseif kind == 'blob' then
			assert(enc_path ~= '' and enc_rev ~= '', 'Revision and path required for Sourcehut blob URL')
			local frag = l1 and ('#L' .. l1 .. (l2 and ('-' .. l2) or '')) or ''
			return base .. '/tree/' .. enc_rev .. '/item/' .. enc_path .. frag
		end
		if enc_path ~= '' and enc_rev ~= '' then
			return base .. '/tree/' .. enc_rev .. '/item/' .. enc_path
		elseif enc_rev ~= '' then
			return base .. '/tree/' .. enc_rev
		end
		return base
	elseif forge == 'azure' then
		if kind == 'commit' then
			local target = assert(oid or rev, 'Commit OID required')
			return base .. '/commit/' .. encode_segment(target)
		end
		local version
		if oid then
			version = 'GC' .. encode_segment(oid)
		elseif rev and rev:match '^%x%x%x%x%x%x%x+$' then
			version = 'GC' .. encode_segment(rev)
		elseif enc_rev ~= '' then
			version = 'GB' .. enc_rev
		end
		if enc_path ~= '' then
			local url = base .. '?path=/' .. enc_path .. (version and ('&version=' .. version) or '')
			if kind == 'blob' and l1 then
				url = url .. ('&line=%d&lineEnd=%d&lineStartColumn=1&lineEndColumn=1'):format(l1, l2 or l1)
			end
			return url
		elseif version then
			return base .. '?version=' .. version
		end
		return base
	end

	error('Unsupported Git forge preset: ' .. tostring(forge), 0)
end

local function pick_remote(repo, preferred)
	local remotes = jobs.lines(sync_git(repo, { 'remote' }, { allow_failure = true }).stdout)
	assert(#remotes > 0, 'No Git remotes configured')
	local chosen = preferred
	if not chosen or chosen == '' then
		local sym = sync_git(repo, { 'symbolic-ref', '-q', '--short', 'HEAD' }, { allow_failure = true })
		local branch = sym.code == 0 and vim.trim(sym.stdout) or nil
		local candidates = {}
		if branch and branch ~= '' then
			table.insert(candidates, 'branch.' .. branch .. '.pushRemote')
		end
		table.insert(candidates, 'remote.pushDefault')
		if branch and branch ~= '' then
			table.insert(candidates, 'branch.' .. branch .. '.remote')
		end
		for _, cfg_key in ipairs(candidates) do
			local res = sync_git(repo, { 'config', '--get', cfg_key }, { allow_failure = true })
			local val = res.code == 0 and vim.trim(res.stdout) or ''
			if val ~= '' and vim.list_contains(remotes, val) then
				chosen = val
				break
			end
		end
	end
	if not chosen or chosen == '' then
		chosen = vim.list_contains(remotes, 'origin') and 'origin' or remotes[1]
	end
	local url_res = sync_git(repo, { 'remote', 'get-url', chosen }, { allow_failure = true })
	local remote_url = url_res.code == 0 and vim.trim(url_res.stdout)
		or vim.trim(sync_git(repo, { 'config', '--get', 'remote.' .. chosen .. '.url' }).stdout)
	assert(remote_url ~= '', 'Remote has no URL: ' .. chosen)
	return chosen, remote_url
end

---Resolve remote, revision, commit OID, and path for `repo` and build a forge URL.
---@param repo table
---@param opts? table
---@return string url
---@return table ctx
function M.url_for_repo(repo, opts)
	opts = opts or {}
	local remote_name, remote_url
	if opts.remote_url then
		remote_name = opts.remote or 'origin'
		remote_url = opts.remote_url
	else
		remote_name, remote_url = pick_remote(repo, opts.remote)
	end
	local parsed = M.parse_remote(remote_url)

	local branch
	local sym = sync_git(repo, { 'symbolic-ref', '-q', '--short', 'HEAD' }, { allow_failure = true })
	if sym.code == 0 then
		local b = vim.trim(sym.stdout)
		if b ~= '' then
			branch = b
		end
	end

	local oid = opts.oid
	local rev = opts.rev
	if oid and oid ~= '' then
		if not rev or rev == '' then
			rev = oid
		end
	elseif rev and rev ~= '' then
		local rp = sync_git(
			repo,
			{ 'rev-parse', '--verify', '--end-of-options', rev .. '^{commit}' },
			{ allow_failure = true }
		)
		if rp.code == 0 then
			oid = vim.trim(rp.stdout)
			if rev == 'HEAD' or rev:find '[~^@{}]' then
				rev = oid
			end
		end
	else
		local head_res = sync_git(repo, { 'rev-parse', '--verify', 'HEAD' }, { allow_failure = true })
		if head_res.code == 0 then
			oid = vim.trim(head_res.stdout)
		end
		rev = branch or oid
	end

	local path = opts.path and opts.path ~= '' and opts.path or nil
	local kind = opts.kind
	if not kind then
		if path then
			local is_dir = path:sub(-1) == '/'
			if not is_dir and not repo.bare then
				local st = vim.uv.fs_lstat(repo.root .. '/' .. path)
				is_dir = st ~= nil and st.type == 'directory'
			end
			if not is_dir and rev then
				local ct = sync_git(
					repo,
					{ 'cat-file', '-t', '--end-of-options', rev .. ':' .. path },
					{ allow_failure = true }
				)
				if ct.code == 0 and vim.trim(ct.stdout) == 'tree' then
					is_dir = true
				end
			end
			kind = is_dir and 'tree' or 'blob'
		elseif oid and opts.oid then
			kind = 'commit'
		else
			kind = 'tree'
		end
	end

	local ctx = {
		host = parsed.host,
		web_host = parsed.web_host,
		port = parsed.port,
		base = parsed.base,
		repo_path = parsed.path,
		forge = parsed.forge,
		kind = kind,
		rev = rev,
		oid = oid,
		branch = branch,
		path = path and path:gsub('/+$', '') or nil,
		line1 = opts.line1,
		line2 = opts.line2,
		remote = remote_name,
		remote_url = remote_url,
	}
	return M.build_url(ctx), ctx
end

local function view_target(v)
	local title = v.title
	if title == 'Blame' then
		local rec = v.blame_record and v.blame_record()
		if rec and not rec.uncommitted then
			return { kind = 'commit', oid = rec.oid }
		end
		local bpath, bline, brev = v.location()
		return { kind = bpath and 'blob' or 'tree', path = bpath, rev = brev, line1 = bline }
	elseif title == 'Log' then
		local row = view.row(v)
		if row and row.oid then
			return { kind = 'commit', oid = row.oid }
		end
		return { kind = 'tree' }
	elseif title == 'Revision' then
		local row = view.row(v)
		if row and row.file and v.location then
			local fpath, fline, frev = v.location()
			return {
				kind = 'blob',
				path = fpath or row.file.path,
				rev = frev or v.rev,
				oid = frev or v.rev,
				line1 = row.n and fline or nil,
			}
		end
		return { kind = 'commit', oid = v.rev }
	elseif title == 'References' then
		local row = view.row(v)
		if row and row.ref then
			if vim.startswith(row.ref, 'refs/heads/') then
				return { kind = 'tree', rev = row.ref:sub(12), oid = row.oid }
			elseif vim.startswith(row.ref, 'refs/tags/') then
				return { kind = 'tree', rev = row.ref:sub(11), oid = row.oid }
			elseif vim.startswith(row.ref, 'refs/remotes/') then
				local rem, rbranch = row.ref:match '^refs/remotes/([^/]+)/(.+)$'
				return { kind = 'tree', remote = rem, rev = rbranch or row.ref, oid = row.oid }
			end
			return { kind = 'commit', oid = row.oid }
		end
		return { kind = 'tree' }
	elseif v.status then
		local row = view.row(v)
		if row and row.entry then
			local e = row.entry
			if e.code == '*' and e.layer ~= 'Stashes' then
				return { kind = 'commit', oid = e.old }
			elseif e.code ~= '*' then
				local line1
				if row.n and v.location then
					local lpath, lno = v.location()
					if lpath == e.path then
						line1 = lno
					end
				end
				return { kind = 'blob', path = e.path, line1 = line1 }
			end
		elseif row and row.dir then
			return { kind = 'tree', path = row.dir }
		end
		return { kind = 'tree' }
	elseif title == 'Blob' then
		return {
			kind = v.path and 'blob' or 'tree',
			path = v.path,
			rev = v.rev ~= ':index' and v.rev or nil,
			line1 = api.nvim_win_get_cursor(0)[1],
		}
	elseif title == 'Diff' then
		local row = view.row(v)
		if row and (row.file or row.file_path) then
			if v.location then
				local fpath, fline, frev = v.location()
				return {
					kind = 'blob',
					path = fpath or row.file_path,
					rev = frev ~= ':index' and frev or nil,
					line1 = row.n and fline or nil,
				}
			end
			return { kind = 'blob', path = row.file_path or (row.file and row.file.path) }
		end
		return { kind = 'tree' }
	end
	return { kind = v.path and 'blob' or 'tree', path = v.path }
end

local function emit_url(url, bang)
	if bang then
		pcall(vim.fn.setreg, '+', url)
		vim.fn.setreg('"', url)
		vim.notify('Copied URL: ' .. url, vim.log.levels.INFO)
		return url
	end
	local ok, err = vim.ui.open(url)
	if ok == false then
		error('Could not open browser URL: ' .. tostring(err or url), 0)
	end
	vim.notify(url, vim.log.levels.INFO)
	return url
end

---Open or copy the remote forge URL for a Better Git view (or file context table).
---@param v table
---@param opts? table `{ bang?: boolean }`
---@return string url
function M.open_for_view(v, opts)
	opts = opts or {}
	local target = view_target(v)
	if opts.line1 then
		target.line1 = opts.line1
		target.line2 = opts.line2
	end
	local url = M.url_for_repo(v.repo, target)
	return emit_url(url, opts.bang)
end

local function current_context()
	local buf = api.nvim_get_current_buf()
	local blame_mod = package.loaded['better_git.blame']
	local active_blame = blame_mod and blame_mod.for_buf(buf)
	if active_blame then
		return active_blame.repo, nil, nil, active_blame
	end
	local v = view.buffers[buf]
	if v and v.repo then
		return v.repo, nil, nil, v
	end
	local fugitive = require 'better_git.fugitive'
	local name = api.nvim_buf_get_name(buf)
	local parsed_uri = fugitive.parse_uri(name)
	if parsed_uri then
		local repo, err = sync_discover(parsed_uri.gitdir)
		assert(repo, err)
		local spec = parsed_uri.spec
		local stage_path = spec:match '^:[0-3]:(.*)$'
		if stage_path then
			return repo, stage_path, nil, nil
		end
		local rev, path = spec:match '^([^:]+):(.*)$'
		if rev then
			return repo, path ~= '' and path or nil, rev, nil
		end
		return repo, nil, spec, nil
	end
	if vim.bo[buf].buftype == '' and name ~= '' then
		local st = vim.uv.fs_lstat(name)
		local search_dir = (st and st.type == 'directory') and name or vim.fs.dirname(name)
		local repo = sync_discover(search_dir)
		if repo then
			return repo, repo_relpath(repo, name), nil, nil
		end
	end
	local repo, err = sync_discover(vim.fn.getcwd())
	return assert(repo, err), nil, nil, nil
end

---Execute `:GBrowse` for the current file, range, revision, or Better Git view.
---@param opts table Command options table from `nvim_create_user_command`.
---@return string url
function M.open(opts)
	opts = opts or {}
	local repo, cur_rel, buf_rev, v = current_context()
	local args = opts.fargs
	if not args then
		local err
		args, err = jobs.split_args(opts.args or '')
		assert(args, err)
	end

	local line1, line2
	if opts.range and opts.range > 0 then
		line1 = opts.line1
		if opts.range == 2 and opts.line2 and opts.line2 ~= opts.line1 then
			line2 = opts.line2
		end
	end

	if v and #args == 0 then
		return M.open_for_view(v, { bang = opts.bang, line1 = line1, line2 = line2 })
	end

	local target = { rev = buf_rev, path = cur_rel, line1 = line1, line2 = line2 }
	if #args > 0 then
		local remotes = jobs.lines(sync_git(repo, { 'remote' }, { allow_failure = true }).stdout)
		local rest = {}
		local after_sep = false
		local path_only
		for idx, tok in ipairs(args) do
			if after_sep then
				path_only = tok
			elseif tok == '--' then
				after_sep = true
			elseif
				idx == 1
				and vim.list_contains(remotes, tok)
				and not (not repo.bare and vim.uv.fs_lstat(repo.root .. '/' .. tok))
			then
				target.remote = tok
			else
				table.insert(rest, tok)
			end
		end
		if path_only then
			target.path = path_only
		end
		if #rest == 1 then
			local arg = rest[1]
			local r_rev, r_path = arg:match '^([^:]+):(.*)$'
			if r_rev then
				target.rev = r_rev
				target.path = r_path ~= '' and r_path or nil
			elseif path_only then
				target.rev = arg
			else
				local is_ref = sync_git(
					repo,
					{ 'rev-parse', '--verify', '--end-of-options', arg },
					{ allow_failure = true }
				)
				local exists = not repo.bare and vim.uv.fs_lstat(repo.root .. '/' .. arg) ~= nil
				if is_ref.code == 0 and not exists then
					target.rev = arg
					local obj_type = vim.trim(
						sync_git(repo, { 'cat-file', '-t', '--end-of-options', arg }, { allow_failure = true }).stdout
					)
					if not cur_rel then
						target.path = nil
						if obj_type == 'commit' and arg:match '^%x%x%x%x%x%x%x+$' then
							target.kind = 'commit'
						else
							target.kind = 'tree'
						end
					end
				else
					target.path = arg
				end
			end
		elseif #rest >= 2 then
			target.rev = rest[1]
			target.path = rest[2]
		end
	end

	local url = M.url_for_repo(repo, target)
	return emit_url(url, opts.bang)
end

local function complete_browse(lead)
	local ok, repo = pcall(current_context)
	if not ok or not repo then
		return vim.fn.getcompletion(lead, 'file')
	end
	local items, seen, out = {}, {}, {}
	local remotes = jobs.lines(sync_git(repo, { 'remote' }, { allow_failure = true }).stdout)
	vim.list_extend(items, remotes)
	table.insert(items, 'HEAD')
	local refs = sync_git(repo, { 'for-each-ref', '--format=%(refname:short)' }, { allow_failure = true })
	if refs.code == 0 then
		vim.list_extend(items, jobs.lines(refs.stdout))
	end
	if not repo.bare then
		local files = sync_git(repo, { 'ls-files', '-co', '--exclude-standard', '-z' }, { allow_failure = true })
		if files.code == 0 then
			vim.list_extend(items, vim.split(files.stdout, '\0', { plain = true, trimempty = true }))
		end
	end
	for _, item in ipairs(items) do
		if vim.startswith(item, lead) and not seen[item] then
			seen[item] = true
			table.insert(out, item)
		end
	end
	return out
end

---Register `:GBrowse` Ex command (idempotent).
function M.setup()
	api.nvim_create_user_command('GBrowse', function(opts)
		M.open(opts)
	end, { nargs = '*', range = true, bang = true, complete = complete_browse })
end

return M
