local api = vim.api
local fugitive = require 'better_git.fugitive'
local highlights = require 'better_git.highlights'
local jobs = require 'better_git.jobs'
local status = require 'better_git.status'
local view = require 'better_git.view'
local M = {}

local blame_ns = api.nvim_create_namespace 'better_git_blame'
local active_sources = {}
local style_cycle = { 'gutter', 'virtual', 'eol', 'monolithic' }

---Return active Blame view associated with a source buffer, if any.
---@param buf integer
---@return table?
function M.for_buf(buf)
	return active_sources[buf]
end

local function format_age(ts, now)
	if not ts then
		return ''
	end
	local diff = math.max(0, (now or os.time()) - ts)
	if diff < 60 then
		return diff < 5 and 'now' or (diff .. 's')
	elseif diff < 3600 then
		return math.floor(diff / 60) .. 'm'
	elseif diff < 86400 then
		return math.floor(diff / 3600) .. 'h'
	elseif diff < 604800 then
		return math.floor(diff / 86400) .. 'd'
	elseif diff < 2592000 then
		return math.floor(diff / 604800) .. 'w'
	elseif diff < 31536000 then
		return math.floor(diff / 2592000) .. 'mo'
	end
	return math.floor(diff / 31536000) .. 'y'
end

local function age_group(oid, ts, now)
	if oid:match '^0+$' then
		return 'BetterGitBlameUncommitted'
	end
	local diff = math.max(0, (now or os.time()) - (ts or now or os.time()))
	if diff <= 7 * 86400 then
		return 'BetterGitBlameAge1'
	elseif diff <= 30 * 86400 then
		return 'BetterGitBlameAge2'
	elseif diff <= 365 * 86400 then
		return 'BetterGitBlameAge3'
	end
	return 'BetterGitBlameAge4'
end

local function fit_display(text, width)
	local disp = jobs.display(text or '')
	if vim.fn.strdisplaywidth(disp) > width then
		local chars = vim.fn.strchars(disp)
		local out = disp
		while chars > 0 and vim.fn.strdisplaywidth(out) > width - 1 do
			chars = chars - 1
			out = vim.fn.strcharpart(disp, 0, chars)
		end
		disp = out .. '…'
	end
	local pad = math.max(0, width - vim.fn.strdisplaywidth(disp))
	return disp .. string.rep(' ', pad)
end

local function parse_porcelain(raw)
	local lines, record, cache = {}, nil, {}
	for _, l in ipairs(jobs.lines(raw)) do
		local oid, original, final = l:match '^(%x+) (%d+) (%d+)'
		if oid then
			local meta = cache[oid] or {}
			cache[oid] = meta
			record = {
				oid = oid,
				original = tonumber(original),
				final = tonumber(final),
				uncommitted = oid:match '^0+$' ~= nil,
				author = meta.author,
				author_time = meta.author_time,
				date = meta.date,
				summary = meta.summary,
				path = meta.path,
			}
		elseif record then
			if l:sub(1, 1) == '\t' then
				record.source = l:sub(2)
				if record.uncommitted and (not record.author or record.author == '') then
					record.author = 'Not Committed Yet'
				end
				table.insert(lines, record)
				record = nil
			elseif l:match '^author ' then
				record.author = l:sub(8)
				cache[record.oid].author = record.author
			elseif l:match '^author%-time ' then
				local ts = tonumber(l:sub(13))
				record.author_time = ts
				record.date = ts and os.date('%Y-%m-%d', ts) or ''
				cache[record.oid].author_time = ts
				cache[record.oid].date = record.date
			elseif l:match '^summary ' then
				record.summary = l:sub(9)
				cache[record.oid].summary = record.summary
			elseif l:match '^filename ' then
				record.path = jobs.unquote(l:sub(10))
				cache[record.oid].path = record.path
			elseif l:match '^previous ' then
				local previous, old = l:match '^previous (%x+) (.*)$'
				record.previous, record.old = previous, jobs.unquote(old)
			end
		end
	end
	return lines
end

local function build_chunks(lines)
	local chunks, chunk_of_line = {}, {}
	local cur
	for i, r in ipairs(lines) do
		local key = r.oid .. (r.survived and ':S' or '')
		if not cur or cur.key ~= key then
			cur = { key = key, oid = r.oid, start_line = i, end_line = i, first = r }
			table.insert(chunks, cur)
		else
			cur.end_line = i
		end
		chunk_of_line[i] = #chunks
	end
	return chunks, chunk_of_line
end

local function find_source_buffer(repo, path, rev)
	if rev and not rev:find('%.%.', 1, true) then
		local spec = (rev == ':index' and ':0:' or (rev .. ':')) .. path
		local uri = fugitive.object_uri(repo, spec)
		for _, b in ipairs(api.nvim_list_bufs()) do
			if api.nvim_buf_is_valid(b) and api.nvim_buf_is_loaded(b) and api.nvim_buf_get_name(b) == uri then
				return b
			end
		end
		return nil
	end
	if rev or repo.bare then
		return nil
	end
	local target = repo.root .. '/' .. path
	local canon_target = status.canonical(target)
	for _, b in ipairs(api.nvim_list_bufs()) do
		if api.nvim_buf_is_valid(b) and api.nvim_buf_is_loaded(b) and vim.bo[b].buftype == '' then
			local bname = api.nvim_buf_get_name(b)
			if bname == target or (bname ~= '' and status.canonical(bname) == canon_target) then
				return b
			end
		end
	end
	return nil
end

local function commit_parent(repo, oid)
	local out = jobs.git(repo, { 'rev-list', '-1', '--parents', oid, '--' }).stdout
	local parts = vim.split(vim.trim(out), ' ', { plain = true, trimempty = true })
	if parts[2] then
		return parts[2]
	end
	local empty = jobs.git(repo, { 'hash-object', '-t', 'tree', '/dev/null' }).stdout
	return vim.trim(empty)
end

local function read_blame_data(repo, path, rev, reverse, removal, flags, source_buf)
	local args = { 'blame', '--line-porcelain' }
	if removal then
		table.insert(args, '--first-parent')
	end
	if reverse then
		table.insert(args, '--reverse')
	end
	if flags.w then
		table.insert(args, '-w')
	end
	if flags.M then
		table.insert(args, '-M')
	end
	if flags.C then
		table.insert(args, '-C')
	end
	local contents, target_rev = nil, rev
	if not reverse and not removal then
		if rev == ':index' then
			contents = jobs.git(repo, { 'show', ':' .. path }).stdout
			target_rev = nil
		elseif not rev then
			local sbuf = source_buf or find_source_buffer(repo, path, nil)
			if sbuf and api.nvim_buf_is_valid(sbuf) and vim.bo[sbuf].modified then
				contents = fugitive.buffer_bytes(sbuf)
			end
		end
	end
	if contents then
		vim.list_extend(args, { '--contents', '-' })
	elseif target_rev then
		table.insert(args, target_rev)
	end
	vim.list_extend(args, { '--', path })
	local raw = jobs.git(repo, args, { stdin = contents }).stdout
	local lines = parse_porcelain(raw)
	if removal then
		local start, finish = rev:match '^(%x+)%.%.(%x+)$'
		local child = {}
		local parent = start
		for _, rec in
			ipairs(
				jobs.lines(
					jobs.git(repo, { 'log', '--first-parent', '--reverse', '--format=%H%x00%an%x00%at%x00%as', rev }).stdout
				)
			)
		do
			local id, author, at, date = rec:match '^(%x+)%z(.-)%z(.-)%z(.*)$'
			child[parent] = { oid = id, author = author, author_time = tonumber(at), date = date }
			parent = id
		end
		for _, rec in ipairs(lines) do
			local next_commit = child[rec.oid]
			if next_commit then
				rec.oid = next_commit.oid
				rec.author = next_commit.author
				rec.author_time = next_commit.author_time
				rec.date = next_commit.date
			else
				assert(rec.oid == finish, 'Choose a range on the same first-parent chain')
				rec.survived = true
			end
		end
	end
	local chunks, chunk_of_line = build_chunks(lines)
	return lines, chunks, chunk_of_line
end

---Open a multi-style Git blame view (`gutter`, `virtual`, `eol`, or `monolithic`).
---@param repo table
---@param path string
---@param rev? string
---@param reverse? boolean
---@param position? integer
---@param removal? boolean
---@param opts? table
---@return table view
function M.open(repo, path, rev, reverse, position, removal, opts)
	opts = opts or {}
	highlights.ensure()
	local cur_buf = api.nvim_get_current_buf()
	local cur_win = api.nvim_get_current_win()

	-- Prevent stacking multiple blame sessions on the same source/view buffer.
	local existing = opts.replace or active_sources[cur_buf] or view.buffers[cur_buf]
	if existing and existing.title == 'Blame' and existing._teardown and existing ~= opts.replace then
		existing._teardown(true)
		cur_buf = api.nvim_get_current_buf()
		cur_win = api.nvim_get_current_win()
	end

	local style = opts.style
	if not style then
		if reverse or removal then
			style = 'monolithic'
		else
			style = 'gutter'
		end
	end

	local origin_buf = opts.origin_buf or cur_buf
	local origin_win = opts.origin_win or cur_win
	local origin_pos = opts.origin_pos or api.nvim_win_call(origin_win, vim.fn.winsaveview)
	local origin_wrap = opts.origin_wrap
	if origin_wrap == nil then
		origin_wrap = vim.wo[origin_win].wrap
	end
	local origin_winbar = opts.origin_winbar
	if origin_winbar == nil then
		origin_winbar = vim.wo[origin_win].winbar
	end

	local flags = {
		w = opts.ignore_ws == true,
		M = opts.detect_moves == true,
		C = opts.detect_copies == true,
	}

	local initial_source = (not reverse and not removal) and find_source_buffer(repo, path, rev) or nil
	local lines, chunks, chunk_of_line = read_blame_data(repo, path, rev, reverse, removal, flags, initial_source)

	-- Create the Blame buffer off-screen first so opening gutter does not flash over source_win.
	local buf = api.nvim_create_buf(false, true)
	local v = {
		repo = repo,
		buf = buf,
		rows = {},
		title = 'Blame',
		path = path,
		rev = rev,
		from = origin_buf,
		origin_pos = origin_pos,
		normal = {},
	}
	view.buffers[buf] = v
	api.nvim_buf_set_name(buf, ('better-git://%d/Blame'):format(buf))
	vim.bo[buf].bufhidden = 'hide'
	vim.bo[buf].filetype = 'bettergit'

	local state = {
		style = style,
		flags = flags,
		show_author = opts.show_author ~= false,
		show_hash = opts.show_hash ~= false,
		eol_hash = opts.eol_hash == true,
		lines = lines,
		chunks = chunks,
		chunk_of_line = chunk_of_line,
		origin_buf = origin_buf,
		origin_win = origin_win,
		origin_pos = origin_pos,
		origin_wrap = origin_wrap,
		origin_winbar = origin_winbar,
		source_buf = initial_source,
		source_win = api.nvim_win_is_valid(cur_win) and cur_win or origin_win,
		created_source = false,
		scratch_source = false,
		saved_source_win_opts = nil,
		saved_source_maps = {},
		gutter_win = nil,
		switching = false,
		closed = false,
	}

	local render_style
	local actions = {}

	local function active_cursor_line()
		local win = api.nvim_get_current_win()
		if state.style == 'gutter' and state.gutter_win and api.nvim_win_is_valid(state.gutter_win) then
			if win ~= state.gutter_win and win ~= state.source_win then
				win = state.gutter_win
			end
		end
		if not api.nvim_win_is_valid(win) then
			return 1
		end
		local l = api.nvim_win_get_cursor(win)[1]
		return math.max(1, math.min(l, math.max(1, #state.lines)))
	end

	local function set_line(line_no)
		if #state.lines == 0 then
			return
		end
		line_no = math.max(1, math.min(line_no, #state.lines))
		if state.style == 'gutter' then
			if state.gutter_win and api.nvim_win_is_valid(state.gutter_win) then
				api.nvim_win_set_cursor(state.gutter_win, { line_no, 0 })
			end
			if state.source_win and api.nvim_win_is_valid(state.source_win) and state.source_buf then
				local ltext = api.nvim_buf_get_lines(state.source_buf, line_no - 1, line_no, false)[1] or ''
				local col = api.nvim_win_get_cursor(state.source_win)[2]
				api.nvim_win_set_cursor(state.source_win, { line_no, math.min(col, math.max(0, #ltext - 1)) })
			end
			pcall(vim.cmd.syncbind)
		else
			local win = (state.source_win and api.nvim_win_is_valid(state.source_win)) and state.source_win
				or api.nvim_get_current_win()
			if api.nvim_win_is_valid(win) then
				api.nvim_win_set_cursor(win, { line_no, 0 })
			end
		end
	end

	local function current()
		assert(#state.lines > 0, 'No blame attribution available')
		return assert(state.lines[active_cursor_line()], 'No attribution at cursor')
	end

	local function detach_source_maps()
		local sbuf = state.source_buf
		if not sbuf or not api.nvim_buf_is_valid(sbuf) or next(state.saved_source_maps) == nil then
			state.saved_source_maps = {}
			return
		end
		for lhs, prev in pairs(state.saved_source_maps) do
			pcall(vim.keymap.del, 'n', lhs, { buffer = sbuf })
			if type(prev) == 'table' then
				api.nvim_buf_call(sbuf, function()
					vim.fn.mapset('n', false, prev)
				end)
			end
		end
		state.saved_source_maps = {}
	end

	local function attach_source_maps()
		local sbuf = state.source_buf
		if not sbuf or not api.nvim_buf_is_valid(sbuf) or next(state.saved_source_maps) ~= nil then
			return
		end
		local existing_maps = {}
		for _, map in ipairs(api.nvim_buf_get_keymap(sbuf, 'n')) do
			existing_maps[vim.keycode(map.lhs)] = map
		end
		for lhs, fn in pairs(actions) do
			state.saved_source_maps[lhs] = existing_maps[vim.keycode(lhs)] or false
			vim.keymap.set('n', lhs, function()
				jobs.start(fn)
			end, { buffer = sbuf, silent = true, nowait = true })
		end
	end

	local function clear_source_marks()
		if state.source_buf and api.nvim_buf_is_valid(state.source_buf) then
			api.nvim_buf_clear_namespace(state.source_buf, blame_ns, 0, -1)
		end
	end

	local function restore_source_win()
		local swin = state.source_win
		if swin and api.nvim_win_is_valid(swin) and state.saved_source_win_opts then
			vim.wo[swin].scrollbind = state.saved_source_win_opts.scrollbind
			vim.wo[swin].cursorbind = state.saved_source_win_opts.cursorbind
			vim.wo[swin].wrap = state.saved_source_win_opts.wrap
			vim.wo[swin].foldenable = state.saved_source_win_opts.foldenable
		end
		state.saved_source_win_opts = nil
	end

	local function close_gutter_win()
		if state.gutter_win and api.nvim_win_is_valid(state.gutter_win) then
			local tab = api.nvim_win_get_tabpage(state.gutter_win)
			if #api.nvim_tabpage_list_wins(tab) > 1 then
				pcall(api.nvim_win_close, state.gutter_win, true)
			end
		end
		state.gutter_win = nil
	end

	local function ensure_source_write_au(sbuf)
		if state.source_write_au then
			return
		end
		state.source_write_au = api.nvim_create_autocmd('BufWritePost', {
			buffer = sbuf,
			callback = function()
				if state.closed or state.switching or state.style == 'monolithic' or rev then
					return
				end
				jobs.start(function()
					if state.closed then
						return
					end
					local pos = active_cursor_line()
					state.lines, state.chunks, state.chunk_of_line =
						read_blame_data(repo, path, rev, reverse, removal, state.flags, state.source_buf)
					render_style(pos)
				end)
			end,
		})
	end

	local function ensure_source_buffer()
		local swin = (state.source_win and api.nvim_win_is_valid(state.source_win)) and state.source_win
			or api.nvim_get_current_win()
		state.source_win = swin

		if state.source_buf and api.nvim_buf_is_valid(state.source_buf) then
			active_sources[state.source_buf] = v
			ensure_source_write_au(state.source_buf)
			return state.source_buf
		end

		local found = find_source_buffer(repo, path, rev)
		if found then
			state.source_buf = found
			state.created_source = false
			state.scratch_source = false
		elseif not rev and not repo.bare and vim.fn.filereadable(repo.root .. '/' .. path) == 1 then
			api.nvim_win_call(swin, function()
				vim.cmd.edit(vim.fn.fnameescape(repo.root .. '/' .. path))
			end)
			state.source_buf = api.nvim_win_get_buf(swin)
			state.created_source = true
			state.scratch_source = false
		elseif rev and not rev:find('%.%.', 1, true) then
			local spec = (rev == ':index' and ':0:' or (rev .. ':')) .. path
			local check = jobs.git(repo, { 'cat-file', '-t', '--end-of-options', spec }, { allow_failure = true })
			if check.code == 0 and vim.trim(check.stdout) == 'blob' then
				local uri = fugitive.object_uri(repo, spec)
				api.nvim_win_call(swin, function()
					vim.cmd.edit(vim.fn.fnameescape(uri))
				end)
				state.source_buf = api.nvim_win_get_buf(swin)
				state.created_source = true
				state.scratch_source = false
			end
		end

		if not state.source_buf or not api.nvim_buf_is_valid(state.source_buf) then
			local sbuf = api.nvim_create_buf(false, true)
			local src_lines = {}
			for i, r in ipairs(state.lines) do
				src_lines[i] = r.source or ''
			end
			if #src_lines == 0 then
				src_lines[1] = ''
			end
			vim.bo[sbuf].buftype = 'nofile'
			vim.bo[sbuf].bufhidden = 'hide'
			vim.bo[sbuf].swapfile = false
			vim.bo[sbuf].modifiable = true
			api.nvim_buf_set_lines(sbuf, 0, -1, false, src_lines)
			vim.bo[sbuf].modifiable = false
			vim.bo[sbuf].readonly = true
			local ok_ft, ft = pcall(vim.filetype.match, { filename = path, buf = sbuf })
			if ok_ft and ft and ft ~= '' then
				vim.bo[sbuf].filetype = ft
				pcall(vim.treesitter.start, sbuf)
			end
			state.source_buf = sbuf
			state.created_source = true
			state.scratch_source = true
		end

		active_sources[state.source_buf] = v
		ensure_source_write_au(state.source_buf)
		return state.source_buf
	end

	local function teardown(restore_origin)
		if state.closed then
			return
		end
		state.closed = true
		state.switching = true
		if state.win_closed_au then
			pcall(api.nvim_del_autocmd, state.win_closed_au)
			state.win_closed_au = nil
		end
		if state.source_write_au then
			pcall(api.nvim_del_autocmd, state.source_write_au)
			state.source_write_au = nil
		end
		clear_source_marks()
		detach_source_maps()
		restore_source_win()

		local sbuf = state.source_buf
		if sbuf and active_sources[sbuf] == v then
			active_sources[sbuf] = nil
		end

		local cur_line = 1
		if state.gutter_win and api.nvim_win_is_valid(state.gutter_win) then
			cur_line = api.nvim_win_get_cursor(state.gutter_win)[1]
		elseif state.source_win and api.nvim_win_is_valid(state.source_win) then
			cur_line = api.nvim_win_get_cursor(state.source_win)[1]
		end

		close_gutter_win()

		local target_win = (state.source_win and api.nvim_win_is_valid(state.source_win)) and state.source_win
			or api.nvim_get_current_win()
		if api.nvim_win_is_valid(target_win) then
			api.nvim_set_current_win(target_win)
			if
				restore_origin
				and state.origin_buf
				and api.nvim_buf_is_valid(state.origin_buf)
				and state.origin_buf ~= sbuf
			then
				api.nvim_win_set_buf(target_win, state.origin_buf)
				if state.origin_pos then
					pcall(api.nvim_win_call, target_win, function()
						vim.fn.winrestview(state.origin_pos)
					end)
				end
				vim.wo[target_win].wrap = state.origin_wrap
				if
					not package.loaded.better_statusline
					or vim.b[buf].better_statusline_skip_winbar
					or vim.b[state.origin_buf].better_statusline_skip_winbar
				then
					vim.wo[target_win].winbar = state.origin_winbar or ''
				end
			elseif sbuf and api.nvim_buf_is_valid(sbuf) and api.nvim_win_get_buf(target_win) ~= sbuf then
				api.nvim_win_set_buf(target_win, sbuf)
				local line_count = api.nvim_buf_line_count(sbuf)
				api.nvim_win_set_cursor(target_win, { math.max(1, math.min(cur_line, line_count)), 0 })
				vim.wo[target_win].wrap = state.origin_wrap
				if not package.loaded.better_statusline or vim.b[sbuf].better_statusline_skip_winbar then
					vim.wo[target_win].winbar = state.origin_winbar or ''
				else
					package.loaded.better_statusline.refresh()
				end
			end
		end

		if state.scratch_source and sbuf and api.nvim_buf_is_valid(sbuf) and #vim.fn.win_findbuf(sbuf) == 0 then
			pcall(api.nvim_buf_delete, sbuf, { force = true })
		end
		if api.nvim_buf_is_valid(buf) and #vim.fn.win_findbuf(buf) == 0 then
			pcall(api.nvim_buf_delete, buf, { force = true })
		end
		state.switching = false
	end

	v._teardown = teardown
	v.back = function()
		teardown(true)
	end

	local function winbar_label()
		local parts = { 'Blame (' .. state.style .. ')' }
		local active_flags = {}
		if state.flags.w then
			table.insert(active_flags, '-w')
		end
		if state.flags.M then
			table.insert(active_flags, '-M')
		end
		if state.flags.C then
			table.insert(active_flags, '-C')
		end
		if #active_flags > 0 then
			table.insert(parts, '[' .. table.concat(active_flags, ' ') .. ']')
		end
		if rev then
			table.insert(parts, jobs.display(rev))
		end
		table.insert(parts, 'c style   ]c/[c chunk   q close')
		return table.concat(parts, '   '):gsub('%%', '%%%%')
	end

	render_style = function(target_line)
		if state.closed then
			return
		end
		target_line = target_line or active_cursor_line()
		state.switching = true
		local ok, render_err = pcall(function()
			local now = os.time()
			if state.style == 'monolithic' then
				close_gutter_win()
				clear_source_marks()
				detach_source_maps()
				restore_source_win()
				local win = (state.source_win and api.nvim_win_is_valid(state.source_win)) and state.source_win
					or api.nvim_get_current_win()
				state.source_win = win
				if api.nvim_win_get_buf(win) ~= buf then
					api.nvim_win_set_buf(win, buf)
				end
				api.nvim_set_current_win(win)
				vim.wo[win].wrap = false

				local rows = {}
				for _, r in ipairs(state.lines) do
					local hl_age = age_group(r.oid, r.author_time, now)
					local spans = {}
					local text = ''
					if state.show_hash then
						local prefix = r.survived and 'survives  '
							or (r.uncommitted and '0000000000' or r.oid:sub(1, 10))
						local prefix_hl = r.survived and 'BetterGitTag'
							or (r.uncommitted and 'BetterGitBlameUncommitted' or 'BetterGitHash')
						table.insert(spans, { 0, #prefix, prefix_hl })
						text = prefix .. '  '
					end
					if state.show_author then
						local auth_disp = fit_display(r.uncommitted and 'Not Committed' or (r.author or ''), 14)
						local auth_off = #text
						table.insert(spans, {
							auth_off,
							auth_off + #auth_disp,
							r.uncommitted and 'BetterGitBlameUncommitted' or 'BetterGitAuthor',
						})
						text = text .. auth_disp .. ' '
						local date_str = r.date or ''
						if date_str ~= '' then
							local date_off = #text
							table.insert(spans, { date_off, date_off + #date_str, hl_age })
							text = text .. date_str
						end
						text = text .. '  '
					end
					text = text .. jobs.display(r.source or '')
					table.insert(rows, { text = text, spans = spans, oid = r.oid, id = r.final })
				end
				view.render(v, rows)
				view.set_winbar(buf, win, winbar_label())
				set_line(target_line)
				return
			end

			local sbuf = ensure_source_buffer()
			local swin = state.source_win
			if api.nvim_win_get_buf(swin) ~= sbuf then
				api.nvim_win_set_buf(swin, sbuf)
			end
			attach_source_maps()

			if state.style == 'gutter' then
				clear_source_marks()
				if not state.saved_source_win_opts then
					state.saved_source_win_opts = {
						scrollbind = vim.wo[swin].scrollbind,
						cursorbind = vim.wo[swin].cursorbind,
						wrap = vim.wo[swin].wrap,
						foldenable = vim.wo[swin].foldenable,
					}
				end
				vim.wo[swin].wrap = false
				vim.wo[swin].foldenable = false
				vim.wo[swin].scrollbind = true
				vim.wo[swin].cursorbind = true

				local rows = {}
				local max_w = 12
				for i, r in ipairs(state.lines) do
					local ci = state.chunk_of_line[i]
					local chunk = state.chunks[ci]
					local hl_age = age_group(r.oid, r.author_time, now)
					local spans = {}
					local text
					if chunk and i == chunk.start_line then
						local parts = {}
						local off = 0
						if state.show_hash then
							local oid_str = r.uncommitted and '00000000' or r.oid:sub(1, 8)
							local oid_hl = r.uncommitted and 'BetterGitBlameUncommitted' or 'BetterGitHash'
							table.insert(spans, { off, off + #oid_str, oid_hl })
							table.insert(parts, oid_str)
							off = off + #oid_str + 2
						end
						if state.show_author then
							local auth_str = fit_display(r.uncommitted and 'Uncommitted' or (r.author or ''), 12)
							local auth_hl = r.uncommitted and 'BetterGitBlameUncommitted' or 'BetterGitAuthor'
							table.insert(spans, { off, off + #auth_str, auth_hl })
							table.insert(parts, auth_str)
							off = off + #auth_str + 2
							local age_str = r.uncommitted and 'now' or format_age(r.author_time, now)
							if age_str ~= '' then
								table.insert(spans, { off, off + #age_str, hl_age })
								table.insert(parts, age_str)
							end
						end
						if #parts == 0 then
							text = '  │'
							table.insert(spans, { 2, #text, hl_age })
						else
							text = table.concat(parts, '  ')
						end
					else
						text = '  │'
						table.insert(spans, { 2, #text, hl_age })
					end
					max_w = math.max(max_w, vim.fn.strdisplaywidth(text))
					table.insert(rows, { text = text, spans = spans, oid = r.oid, id = r.final })
				end

				local gutter_width = math.max(12, math.min(36, max_w + 2))
				if not state.gutter_win or not api.nvim_win_is_valid(state.gutter_win) then
					api.nvim_set_current_win(swin)
					vim.cmd('leftabove ' .. gutter_width .. 'vsplit')
					state.gutter_win = api.nvim_get_current_win()
					api.nvim_win_set_buf(state.gutter_win, buf)
				else
					pcall(api.nvim_win_set_width, state.gutter_win, gutter_width)
					if api.nvim_win_get_buf(state.gutter_win) ~= buf then
						api.nvim_win_set_buf(state.gutter_win, buf)
					end
				end
				local gwin = state.gutter_win
				vim.wo[gwin].wrap = false
				vim.wo[gwin].number = false
				vim.wo[gwin].relativenumber = false
				vim.wo[gwin].signcolumn = 'no'
				vim.wo[gwin].foldcolumn = '0'
				vim.wo[gwin].foldenable = false
				vim.wo[gwin].winfixwidth = true
				vim.wo[gwin].scrollbind = true
				vim.wo[gwin].cursorbind = true

				view.render(v, rows)
				view.set_winbar(buf, gwin, winbar_label())
				api.nvim_set_current_win(gwin)
				set_line(target_line)
				return
			end

			close_gutter_win()
			restore_source_win()
			api.nvim_set_current_win(swin)
			clear_source_marks()

			local max_line = api.nvim_buf_line_count(sbuf)
			if state.style == 'virtual' then
				for _, chunk in ipairs(state.chunks) do
					if chunk.start_line <= max_line then
						local r = chunk.first
						local hl_age = age_group(r.oid, r.author_time, now)
						local virt = {}
						local function push(txt, hl)
							if #virt > 0 then
								table.insert(virt, { '  ', 'Normal' })
							end
							table.insert(virt, { txt, hl })
						end
						if state.show_hash then
							push(
								r.uncommitted and '00000000' or r.oid:sub(1, 8),
								r.uncommitted and 'BetterGitBlameUncommitted' or hl_age
							)
						end
						if state.show_author then
							push(
								r.uncommitted and 'Not Committed Yet' or jobs.display(r.author or ''),
								r.uncommitted and 'BetterGitBlameUncommitted' or 'BetterGitAuthor'
							)
							if not r.uncommitted and r.date and r.date ~= '' then
								push(r.date, 'BetterGitDate')
							end
						end
						if r.summary and r.summary ~= '' then
							push(jobs.display(r.summary), 'BetterGitBlameHeading')
						end
						if #virt > 0 then
							api.nvim_buf_set_extmark(
								sbuf,
								blame_ns,
								chunk.start_line - 1,
								0,
								{ virt_lines = { virt }, virt_lines_above = true }
							)
						end
					end
				end
			else
				for _, chunk in ipairs(state.chunks) do
					if chunk.start_line <= max_line then
						local r = chunk.first
						local hl_age = age_group(r.oid, r.author_time, now)
						local virt = { { '  ', 'Normal' } }
						local function push(txt, hl)
							if #virt > 1 then
								table.insert(virt, { '  ', 'Normal' })
							end
							table.insert(virt, { txt, hl })
						end
						if r.uncommitted then
							if state.eol_hash then
								push('00000000', 'BetterGitBlameUncommitted')
							end
							push('Not Committed Yet', 'BetterGitBlameUncommitted')
						else
							if state.eol_hash then
								push(r.oid:sub(1, 8), hl_age)
							end
							if state.show_author then
								push(jobs.display(r.author or ''), 'BetterGitAuthor')
								local age_str = format_age(r.author_time, now)
								if age_str ~= '' then
									push(age_str, hl_age)
								end
							end
							if r.summary and r.summary ~= '' then
								push(jobs.display(r.summary), 'Comment')
							end
						end
						if #virt > 1 then
							api.nvim_buf_set_extmark(
								sbuf,
								blame_ns,
								chunk.start_line - 1,
								0,
								{ virt_text = virt, virt_text_pos = 'eol' }
							)
						end
					end
				end
			end
			set_line(target_line)
		end)
		state.switching = false
		if not ok then
			error(render_err, 0)
		end
	end

	local function reblame(next_path, next_rev, next_pos, next_reverse, next_removal)
		local preserved = {
			style = state.style,
			ignore_ws = state.flags.w,
			detect_moves = state.flags.M,
			detect_copies = state.flags.C,
			show_author = state.show_author,
			show_hash = state.show_hash,
			eol_hash = state.eol_hash,
			origin_buf = state.origin_buf,
			origin_win = state.origin_win,
			origin_pos = state.origin_pos,
			origin_wrap = state.origin_wrap,
			origin_winbar = state.origin_winbar,
			replace = v,
		}
		teardown(false)
		return M.open(repo, next_path, next_rev, next_reverse, next_pos, next_removal, preserved)
	end

	local function jump_chunk(step, same_commit)
		if #state.chunks == 0 then
			return
		end
		local l = active_cursor_line()
		local ci = state.chunk_of_line[l] or 1
		if not same_commit then
			local target_ci = ci + step
			if target_ci >= 1 and target_ci <= #state.chunks then
				set_line(state.chunks[target_ci].start_line)
			elseif step < 0 and ci == 1 and l > 1 then
				set_line(state.chunks[1].start_line)
			end
			return
		end
		local cur_oid = state.chunks[ci].oid
		for k = ci + step, step > 0 and #state.chunks or 1, step do
			if state.chunks[k].oid == cur_oid then
				set_line(state.chunks[k].start_line)
				return
			end
		end
	end

	local function cycle_style()
		local pos = active_cursor_line()
		local idx
		for i, name in ipairs(style_cycle) do
			if name == state.style then
				idx = i
				break
			end
		end
		state.style = idx and style_cycle[(idx % #style_cycle) + 1] or style_cycle[1]
		render_style(pos)
	end

	local function open_subview(open_fn)
		local was_gutter = state.style == 'gutter'
		local pos = active_cursor_line()
		if was_gutter then
			state.switching = true
			close_gutter_win()
			restore_source_win()
			if state.source_win and api.nvim_win_is_valid(state.source_win) then
				api.nvim_set_current_win(state.source_win)
			end
			state.switching = false
		end
		local sub = open_fn()
		if was_gutter and sub and sub.back then
			local orig_back = sub.back
			sub.back = function()
				orig_back()
				if not state.closed and state.style == 'gutter' then
					render_style(pos)
				end
			end
			view.bind(sub, 'q', sub.back)
		end
		return sub
	end

	local function open_commit(place)
		local r = current()
		assert(not r.uncommitted, 'Line has uncommitted changes')
		if place == 'tab' then
			return require('better_git.revision').open(repo, r.oid, 'tab')
		end
		if place == 'split' then
			if state.style == 'gutter' and state.source_win and api.nvim_win_is_valid(state.source_win) then
				api.nvim_set_current_win(state.source_win)
			end
			return require('better_git.revision').open(repo, r.oid, 'split')
		end
		if state.style == 'gutter' then
			return open_subview(function()
				return require('better_git.revision').open(repo, r.oid)
			end)
		end
		return require('better_git.revision').open(repo, r.oid)
	end

	local function open_commit_diff()
		local r = current()
		assert(not r.uncommitted, 'Line has uncommitted changes')
		local parent = commit_parent(repo, r.oid)
		local target_path = r.path or path
		local diff_args = { 'diff', parent, r.oid, '--', target_path }
		if r.old and r.old ~= target_path then
			table.insert(diff_args, r.old)
		end
		if state.style == 'gutter' then
			return open_subview(function()
				return require('better_git.diff').open(repo, diff_args)
			end)
		end
		return require('better_git.diff').open(repo, diff_args)
	end

	local function toggle_flag(flag)
		local pos = active_cursor_line()
		state.flags[flag] = not state.flags[flag]
		state.lines, state.chunks, state.chunk_of_line =
			read_blame_data(repo, path, rev, reverse, removal, state.flags, state.source_buf)
		render_style(pos)
	end

	local function toggle_author()
		local pos = active_cursor_line()
		state.show_author = not state.show_author
		render_style(pos)
		if state.style == 'virtual' or state.style == 'eol' then
			local r = current()
			local msg = r.uncommitted and '00000000  Not Committed Yet'
				or jobs.display(
					r.oid:sub(1, 10)
						.. '  '
						.. (r.author or '')
						.. '  '
						.. (r.date or '')
						.. (r.summary and ('  ' .. r.summary) or '')
				)
			vim.notify(msg, vim.log.levels.INFO)
		end
	end

	actions = {
		['q'] = function()
			teardown(true)
		end,
		['c'] = cycle_style,
		[']c'] = function()
			jump_chunk(1, false)
		end,
		['[c'] = function()
			jump_chunk(-1, false)
		end,
		[']s'] = function()
			jump_chunk(1, true)
		end,
		['[s'] = function()
			jump_chunk(-1, true)
		end,
		['<CR>'] = function()
			open_commit()
		end,
		['o'] = function()
			open_commit 'split'
		end,
		['O'] = function()
			open_commit 'tab'
		end,
		['p'] = function()
			local r = current()
			assert(r.previous, 'No earlier attribution')
			reblame(r.old or path, r.previous, r.original or 1, false, false)
		end,
		['-'] = function()
			local r = current()
			assert(r.previous, 'No earlier attribution')
			reblame(r.old or path, r.previous, r.original or 1, false, false)
		end,
		['~'] = function()
			local l = active_cursor_line()
			local r = current()
			local target_rev
			if rev and not rev:find('%.%.', 1, true) then
				target_rev = rev .. '~1'
			elseif not r.uncommitted then
				target_rev = r.oid .. '~1'
			else
				target_rev = 'HEAD'
			end
			local check = jobs.git(
				repo,
				{ 'rev-parse', '--verify', '--end-of-options', target_rev .. '^{commit}' },
				{ allow_failure = true }
			)
			assert(check.code == 0, 'No parent commit')
			local parent_oid = vim.trim(check.stdout)
			local target_path = r.path or path
			local has_path = jobs.git(
				repo,
				{ 'cat-file', '-e', parent_oid .. ':' .. target_path },
				{ allow_failure = true }
			)
			if has_path.code ~= 0 and r.old and r.old ~= '' then
				target_path = r.old
			end
			reblame(target_path, parent_oid, l, false, false)
		end,
		['A'] = toggle_author,
		['m'] = toggle_author,
		['C'] = function()
			local pos = active_cursor_line()
			if state.style == 'eol' then
				state.eol_hash = not state.eol_hash
			else
				state.show_hash = not state.show_hash
			end
			render_style(pos)
		end,
		['D'] = open_commit_diff,
		['-w'] = function()
			toggle_flag 'w'
		end,
		['-M'] = function()
			toggle_flag 'M'
		end,
		['-C'] = function()
			toggle_flag 'C'
		end,
		['yy'] = function()
			view.copy_revision(repo, current().oid)
		end,
		['go'] = function()
			require('better_git.browse').open_for_view(v)
		end,
	}

	for key, fn in pairs(actions) do
		view.bind(v, key, fn)
	end

	v.location = function()
		local l = active_cursor_line()
		local r = state.lines[l]
		if not r then
			return path, l, rev
		end
		return r.path or path, r.original or l, not r.uncommitted and r.oid or rev
	end
	v.blame_record = function()
		return state.lines[active_cursor_line()]
	end

	state.win_closed_au = api.nvim_create_autocmd('WinClosed', {
		callback = function(ev)
			if state.closed or state.switching then
				return
			end
			local closed = tonumber(ev.match)
			if not closed then
				return
			end
			if closed == state.gutter_win or (state.style == 'gutter' and closed == state.source_win) then
				vim.schedule(function()
					if not state.closed and not state.switching then
						teardown(true)
					end
				end)
			end
		end,
	})

	api.nvim_create_autocmd('BufWipeout', {
		buffer = buf,
		once = true,
		callback = function()
			view.buffers[buf] = nil
			if not state.closed then
				teardown(false)
			end
		end,
	})

	render_style(position or 1)
	return v
end

return M
