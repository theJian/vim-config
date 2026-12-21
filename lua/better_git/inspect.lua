local api = vim.api
local cherry = require 'better_git.cherry'
local highlights = require 'better_git.highlights'
local jobs = require 'better_git.jobs'
local rewrite = require 'better_git.rewrite'
local view = require 'better_git.view'
local word_diff = require 'better_git.word_diff'
local M = {}
M.names = {
	'log-refresh',
	'log-double-commit-limit',
	'log-half-commit-limit',
	'log-toggle-commit-limit',
	'log-move-to-parent',
	'log-move-to-revision',
	'toggle-margin',
	'toggle-margin-details',
	'cycle-margin-style',
	'margin-settings',
	'log-set-default-arguments',
	'log-save-default-arguments',
	'log-select-pick',
	'log-select-quit',
	'log-bury-buffer',
}
local log_defaults = {}
local margin_cycle = { 'author+age', 'author+date', 'age', 'author', 'hidden' }

local function format_age(ts, now)
	if not ts then
		return ''
	end
	local diff = math.max(0, (now or os.time()) - ts)
	if diff < 60 then
		return diff .. 's'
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

local function format_commit_time(ts_str, off_str)
	local ts = tonumber(ts_str)
	if not ts then
		return nil, '', ''
	end
	local off_min = tonumber(off_str) or 0
	local local_ts = ts + off_min * 60
	local date = os.date('!%Y-%m-%d', local_ts) or ''
	local iso_base = os.date('!%Y-%m-%d %H:%M:%S', local_ts)
	local iso_date = ''
	if iso_base then
		local sign = off_min < 0 and '-' or '+'
		local abs_off = math.abs(off_min)
		iso_date = ('%s %s%02d%02d'):format(iso_base, sign, math.floor(abs_off / 60), abs_off % 60)
	end
	return ts, date, iso_date
end

local function compact_author(name)
	if vim.fn.strchars(name) <= 16 then
		return name
	end
	return vim.fn.strcharpart(name, 0, 15) .. '…'
end

local function add_graph_spans(spans, text, limit)
	for i = 1, limit do
		local ch = text:sub(i, i)
		if ch == '*' or ch == '|' or ch == '/' or ch == '\\' or ch == '_' then
			local col = math.floor((i - 1) / 2) % 6 + 1
			table.insert(spans, { i - 1, i, 'BetterGitGraph' .. col })
		end
	end
end

local function format_duration(started_at, finished_at)
	if not started_at then
		return ''
	end
	local ms = ((finished_at or vim.uv.hrtime()) - started_at) / 1e6
	if ms < 1000 then
		return ('%dms'):format(math.floor(ms + 0.5))
	elseif ms < 60000 then
		return ('%.1fs'):format(ms / 1000)
	end
	local secs = math.floor(ms / 1000)
	return ('%dm%ds'):format(math.floor(secs / 60), secs % 60)
end

local function diffstat_spans(dline, graph_len)
	local body = graph_len > 0 and dline:sub(graph_len + 1) or dline
	local bar = body:find(' | ', 1, true)
	if bar then
		local gs, ge = body:find('[+-]+$', bar + 3)
		if not gs then
			return nil
		end
		local spans, pos = {}, gs
		while pos <= ge do
			local ch = body:sub(pos, pos)
			local run_end = pos
			while run_end < ge and body:sub(run_end + 1, run_end + 1) == ch do
				run_end = run_end + 1
			end
			table.insert(
				spans,
				{
					graph_len + pos - 1,
					graph_len + run_end,
					ch == '+' and 'BetterGitFileAdded' or 'BetterGitFileDeleted',
				}
			)
			pos = run_end + 1
		end
		return spans
	end
	if body:match '^ ?%d+ files? changed' then
		local spans = {}
		local s1, e1 = body:find '%d+ insertions?%(%+%)'
		if s1 then
			table.insert(spans, { graph_len + s1 - 1, graph_len + e1, 'BetterGitFileAdded' })
		end
		local s2, e2 = body:find '%d+ deletions?%(%-%)'
		if s2 then
			table.insert(spans, { graph_len + s2 - 1, graph_len + e2, 'BetterGitFileDeleted' })
		end
		return #spans > 0 and spans or nil
	end
	return nil
end

local function is_patch_meta(line)
	return vim.startswith(line, 'diff ')
		or vim.startswith(line, 'index ')
		or vim.startswith(line, '--- ')
		or vim.startswith(line, '+++ ')
		or vim.startswith(line, 'old mode ')
		or vim.startswith(line, 'new mode ')
		or vim.startswith(line, 'new file mode ')
		or vim.startswith(line, 'deleted file mode ')
		or vim.startswith(line, '\\ ')
end

local function subscribe(v, repo, pattern, callback)
	local listener = api.nvim_create_autocmd('User', {
		pattern = pattern,
		callback = function(ev)
			if (not ev.data or ev.data.common == repo.common) and api.nvim_buf_is_valid(v.buf) then
				callback()
			end
		end,
	})
	api.nvim_create_autocmd('BufWipeout', {
		buffer = v.buf,
		once = true,
		callback = function()
			api.nvim_del_autocmd(listener)
		end,
	})
end

function M.log(repo, argv)
	local v = view.open(repo, 'Log')
	local rows, offset, generation = {}, 0, 0
	local loading, tip = false, repo.oid
	local defaults = log_defaults[repo.root] or require('better_git.config').options(repo.root, 'Log view')
	local limit = defaults.limit or require('better_git.config').page_size
	local margin = defaults.margin ~= false
	local style = defaults.style or 'author+age'
	local details = defaults.details == true
	if style == 'hidden' then
		margin = false
	end
	local flags, paths, has_sep = {}, {}, false
	do
		local list = argv or {}
		local i = 1
		while i <= #list do
			local arg = list[i]
			if has_sep then
				table.insert(paths, arg)
			elseif arg == '--' then
				has_sep = true
			elseif arg:match '^%-%-max%-count=%d+$' or arg:match '^%-n%d+$' then
				local parsed = tonumber(arg:match '(%d+)$')
				assert(parsed and parsed >= 1, 'Enter a positive commit count')
				limit = math.max(1, math.min(100, parsed))
			elseif (arg == '--max-count' or arg == '-n') and list[i + 1] and list[i + 1]:match '^%d+$' then
				local parsed = tonumber(list[i + 1])
				assert(parsed and parsed >= 1, 'Enter a positive commit count')
				limit = math.max(1, math.min(100, parsed))
				i = i + 1
			else
				table.insert(flags, arg)
			end
			i = i + 1
		end
	end
	local fast_path = #flags == 0 and not has_sep and #paths == 0
	local init_specs = { { args = { 'remote' }, opts = { allow_failure = true } } }
	if fast_path then
		table.insert(init_specs, { args = { 'rev-parse', '--verify', 'HEAD' }, opts = { allow_failure = true } })
	end
	local init_res = jobs.git_all(repo, init_specs)
	local remotes = {}
	for _, remote in ipairs(jobs.lines(init_res[1].stdout)) do
		remotes[remote] = true
	end
	if fast_path then
		local h = init_res[2]
		tip = h.code == 0 and vim.trim(h.stdout) or ''
	end
	local function build_margin(r, now)
		if not margin or style == 'hidden' or not r.oid then
			return nil
		end
		local author_raw = jobs.display(r.author or '')
		if details then
			local date_full = (r.iso_date and r.iso_date ~= '') and r.iso_date or (r.date or '')
			if author_raw ~= '' and date_full ~= '' then
				return { { author_raw, 'BetterGitAuthor' }, { '  ', 'Normal' }, { date_full, 'BetterGitDate' } }
			elseif author_raw ~= '' then
				return { { author_raw, 'BetterGitAuthor' } }
			elseif date_full ~= '' then
				return { { date_full, 'BetterGitDate' } }
			end
			return nil
		end
		local author_text = compact_author(author_raw)
		local age_text = r.ts and format_age(r.ts, now) or (r.date or '')
		if style == 'author+age' then
			return { { author_text, 'BetterGitAuthor' }, { '  ', 'Normal' }, { age_text, 'BetterGitDate' } }
		elseif style == 'author+date' then
			return { { author_text, 'BetterGitAuthor' }, { '  ', 'Normal' }, { r.date or '', 'BetterGitDate' } }
		elseif style == 'age' then
			return { { age_text, 'BetterGitDate' } }
		elseif style == 'date' then
			return { { r.date or '', 'BetterGitDate' } }
		elseif style == 'author' then
			return { { author_text, 'BetterGitAuthor' } }
		end
		return nil
	end
	local function update_filter_winbar()
		local parts = {}
		for _, fl in ipairs(flags) do
			if
				fl == '--graph'
				or fl == '--all'
				or fl == '--first-parent'
				or vim.startswith(fl, '--grep=')
				or vim.startswith(fl, '--author=')
				or vim.startswith(fl, '-S')
				or vim.startswith(fl, '-G')
			then
				table.insert(parts, jobs.display(fl))
			end
		end
		if #paths > 0 then
			table.insert(parts, '-- ' .. jobs.display(table.concat(paths, ' ')))
		end
		if #parts > 0 then
			local bar = ('Log   ' .. table.concat(parts, '  ')):gsub('%%', '%%%%')
			v.filter_summary = table.concat(parts, '  ')
			v.has_filter_winbar = true
			for _, w in ipairs(vim.fn.win_findbuf(v.buf)) do
				view.set_winbar(v.buf, w, bar)
			end
		else
			v.filter_summary = nil
			if v.has_filter_winbar then
				v.has_filter_winbar = nil
				vim.b[v.buf].better_statusline_skip_winbar = nil
				for _, w in ipairs(vim.fn.win_findbuf(v.buf)) do
					vim.wo[w].winbar = ''
				end
			end
		end
	end
	local function redraw(has_more)
		local now = os.time()
		local visible = {}
		for i, r in ipairs(rows) do
			local virt = build_margin(r, now)
			local marked = r.oid and cherry.is_marked(repo, r.oid)
			visible[i] = {
				text = r.text,
				spans = r.spans,
				hl = r.hl,
				id = r.id,
				oid = r.oid,
				virt_text = virt,
				virt_text_pos = virt and 'right_align' or nil,
				extra_virt_text = marked and { { ' [PICK]', 'BetterGitAhead' } } or nil,
			}
		end
		if has_more then
			table.insert(
				visible,
				{ text = 'Load ' .. limit .. ' more commits', more = true, hl = 'BetterGitSectionHeading' }
			)
		end
		v.margin_options = { margin = margin, style = style, details = details }
		view.render(v, visible)
		update_filter_winbar()
	end
	local function page()
		local next_rows = {}
		if #flags == 0 and not has_sep and #paths == 0 then
			if tip == '' then
				return next_rows, 0
			end
			local fields = vim.split(
				require('better_git.revision').read(repo, 'log_rich', tip, tostring(limit), offset),
				'\0',
				{ plain = true }
			)
			local count = math.min(limit, math.floor((#fields - 1) / 6))
			for i = 1, count * 6, 6 do
				local oid = fields[i]
				local author = fields[i + 1]
				local ts, date, iso_date = format_commit_time(fields[i + 2], fields[i + 3])
				local refs = fields[i + 4]
				local summary = jobs.display(fields[i + 5])
				local short = oid:sub(1, 10)
				local text = short .. '  ' .. summary
				local spans = { { 0, #short, 'BetterGitHash' } }
				if refs ~= '' then
					local refs_disp = jobs.display(refs)
					local off = #text + 2
					text = text .. ' (' .. refs_disp .. ')'
					highlights.add_decoration_spans(spans, refs_disp, off, remotes)
				end
				table.insert(next_rows, {
					short = short,
					summary = summary,
					author = author,
					ts = ts,
					date = date,
					iso_date = iso_date,
					oid = oid,
					id = oid,
					text = text,
					spans = spans,
				})
			end
			return next_rows, count
		end
		local reflog = vim.list_contains(flags, '-g')
		local format = '--format=%H%x00%an%x00%at%x00%as%x00%ai%x00%D%x00%h%x00' .. (reflog and '%gd%x00%gs' or '%s')
		local args = { 'log', '--no-color', '--decorate=short', format, '-n' .. limit, '--skip=' .. offset }
		vim.list_extend(args, flags)
		if has_sep or #paths > 0 then
			table.insert(args, '--')
			vim.list_extend(args, paths)
		end
		local count = 0
		local in_hunk, hunk_rows = false, {}
		local function flush_hunk()
			if #hunk_rows == 0 then
				return
			end
			local lines = {}
			for idx, hr in ipairs(hunk_rows) do
				lines[idx] = hr.text
			end
			local refine = word_diff.refine_hunk(lines, 0, true)
			for idx, hr in ipairs(hunk_rows) do
				hr.spans = refine[idx]
			end
			hunk_rows = {}
		end
		for _, line in ipairs(jobs.lines(jobs.git(repo, args).stdout)) do
			local prefix, rest = line:match '^(.-)(%x%x%x%x%x%x%x+%z.*)$'
			if rest then
				flush_hunk()
				in_hunk = false
				local parts = vim.split(rest, '\0', { plain = true })
				local oid, author, ts, date, iso_date, refs, short =
					parts[1], parts[2], tonumber(parts[3]), parts[4], parts[5], parts[6], parts[7]
				local selector, subject
				if reflog then
					selector, subject = parts[8], parts[9] or ''
				else
					subject = parts[8] or ''
				end
				count = count + 1
				local id = reflog and (oid .. ':' .. (offset + count)) or oid
				local prefix_disp = jobs.display(prefix)
				local short_disp = jobs.display(short)
				local spans = {}
				add_graph_spans(spans, prefix_disp, #prefix_disp)
				local text = prefix_disp .. short_disp
				table.insert(spans, { #prefix_disp, #text, 'BetterGitHash' })
				if refs ~= '' then
					local refs_disp = jobs.display(refs)
					local off = #text + 2
					text = text .. ' (' .. refs_disp .. ')'
					highlights.add_decoration_spans(spans, refs_disp, off, remotes)
				end
				if selector and selector ~= '' then
					local sel_disp = jobs.display(selector)
					local off = #text + 1
					text = text .. ' ' .. sel_disp
					table.insert(spans, { off, #text, 'BetterGitStash' })
				end
				if subject ~= '' then
					text = text .. '  ' .. jobs.display(subject)
				end
				table.insert(next_rows, {
					text = text,
					spans = spans,
					author = author,
					ts = ts,
					date = date,
					iso_date = iso_date,
					id = id,
					oid = oid,
				})
			elseif line ~= '' then
				local dline = jobs.display(line)
				if
					not in_hunk
					and not is_patch_meta(line)
					and not line:match '^@@'
					and line:match '^[%*|/\\%._ ]+$'
				then
					local spans = {}
					add_graph_spans(spans, dline, #dline)
					table.insert(next_rows, { text = dline, spans = spans })
				elseif vim.startswith(line, 'diff ') then
					flush_hunk()
					in_hunk = false
					table.insert(next_rows, { text = dline, hl = 'BetterGitSectionHeading' })
				elseif line:match '^@@' then
					flush_hunk()
					in_hunk = true
					table.insert(next_rows, { text = dline, hl = 'BetterGitHunkHeader' })
				elseif is_patch_meta(line) then
					flush_hunk()
					in_hunk = false
					table.insert(next_rows, { text = dline, hl = 'Comment' })
				elseif in_hunk then
					local mark = dline:sub(1, 1)
					local row = {
						text = dline,
						hl = mark == '+' and 'BetterGitDiffAdd'
							or mark == '-' and 'BetterGitDiffDelete'
							or 'BetterGitDiffContext',
					}
					table.insert(next_rows, row)
					table.insert(hunk_rows, row)
				else
					local gprefix = dline:match '^([%*|/\\%._ ]*[%*|/\\][%*|/\\%._ ]*)' or ''
					local spans = diffstat_spans(dline, #gprefix)
					if spans then
						add_graph_spans(spans, dline, #gprefix)
					end
					table.insert(next_rows, { text = dline, spans = spans })
				end
			end
		end
		flush_hunk()
		return next_rows, count
	end
	local function more()
		if loading or not api.nvim_buf_is_valid(v.buf) then
			return false
		end
		local request = generation
		loading = true
		local ok, additions, count = pcall(page)
		if request ~= generation or not api.nvim_buf_is_valid(v.buf) then
			return false
		end
		loading = false
		if not ok then
			error(additions, 0)
		end
		vim.list_extend(rows, additions)
		offset = offset + count
		redraw(count == limit)
		return true
	end
	require('better_git.commands').bind(v)
	for k, p in pairs { ['<CR>'] = false, o = 'split', O = 'tab' } do
		view.bind(v, k, function()
			local row = view.row(v)
			if not row then
				return
			end
			if row.more then
				return more()
			end
			if row.oid then
				require('better_git.revision').open(repo, row.oid, p or nil)
			end
		end)
	end
	view.bind(v, 'yy', function()
		local r = view.row(v)
		if r and r.oid then
			view.copy_revision(repo, r.oid)
		end
	end)
	local function reload_log(keep_depth)
		local target_pages = keep_depth and math.max(1, math.ceil(offset / limit)) or 1
		generation = generation + 1
		local request = generation
		loading = true
		if #flags == 0 and not has_sep and #paths == 0 then
			local h = jobs.git(repo, { 'rev-parse', '--verify', 'HEAD' }, { allow_failure = true })
			if generation ~= request then
				return
			end
			tip = h.code == 0 and vim.trim(h.stdout) or ''
		end
		offset, rows, loading = 0, {}, false
		for p = 1, target_pages do
			if not more() or generation ~= request then
				return
			end
			local last_row = v.rows[#v.rows]
			if p < target_pages and not (last_row and last_row.more) then
				break
			end
		end
	end
	local suppress_change = 0
	local pending_change = false
	local function with_log_reload(fn)
		suppress_change = suppress_change + 1
		if suppress_change == 1 then
			pending_change = false
		end
		local ok, result = pcall(fn)
		suppress_change = suppress_change - 1
		local should_reload = pending_change
		if suppress_change == 0 then
			pending_change = false
		end
		if should_reload and suppress_change == 0 and api.nvim_buf_is_valid(v.buf) then
			reload_log(true)
		end
		if not ok then
			error(result, 0)
		end
		return result
	end
	v.sync_change = with_log_reload
	local function toggle_flag(flag)
		for idx, existing in ipairs(flags) do
			if existing == flag then
				table.remove(flags, idx)
				return
			end
		end
		table.insert(flags, flag)
	end
	local function get_filter_flag(flag)
		local eq = flag:sub(1, 2) == '--' and (flag .. '=') or flag
		for idx, existing in ipairs(flags) do
			if vim.startswith(existing, eq) then
				return existing:sub(#eq + 1)
			elseif existing == flag and flags[idx + 1] then
				return flags[idx + 1]
			end
		end
		return ''
	end
	local function strip_flag(flag)
		local eq = flag:sub(1, 2) == '--' and (flag .. '=') or flag
		local cleaned, i = {}, 1
		while i <= #flags do
			local f = flags[i]
			if vim.startswith(f, eq) then
				i = i + 1
			elseif f == flag then
				i = i + 2
			else
				table.insert(cleaned, f)
				i = i + 1
			end
		end
		flags = cleaned
	end
	local function set_filter_flag(flag, value)
		strip_flag(flag)
		if value and value ~= '' then
			assert(not value:find('\0', 1, true), 'Invalid filter pattern')
			local sep = flag:sub(1, 2) == '--' and '=' or ''
			table.insert(flags, flag .. sep .. value)
		end
	end
	local function clear_all_filters()
		for _, fl in ipairs { '--grep', '--author', '-S', '-G' } do
			strip_flag(fl)
		end
		paths, has_sep = {}, false
	end
	v.log = function(name)
		local has_more = v.rows[#v.rows] and v.rows[#v.rows].more
		if name == 'log-bury-buffer' or name == 'log-select-quit' then
			return v.back()
		elseif name == 'log-select-pick' then
			local r = view.row(v)
			if r and r.oid then
				view.copy_revision(repo, r.oid)
				return v.back()
			end
		elseif name == 'log-move-to-parent' or name == 'log-move-to-revision' then
			local r = view.row(v)
			local oid
			local win = api.nvim_get_current_win()
			if name == 'log-move-to-parent' then
				assert(r and r.oid, 'Select a commit')
				oid = vim.trim(jobs.git(repo, { 'rev-parse', r.oid .. '^' }).stdout)
			else
				local rev = jobs.input 'Revision: '
				if not rev then
					return
				end
				oid =
					vim.trim(jobs.git(repo, { 'rev-parse', '--verify', '--end-of-options', rev .. '^{commit}' }).stdout)
			end
			local pages = 0
			while api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == v.buf do
				for i, item in ipairs(rows) do
					if item.oid == oid then
						api.nvim_win_set_cursor(win, { i, 0 })
						return
					end
				end
				if not (v.rows[#v.rows] and v.rows[#v.rows].more) then
					error('Revision outside this log', 0)
				end
				pages = pages + 1
				assert(pages <= 20, 'Revision not found in loaded history')
				if not more() then
					return
				end
			end
			return
		elseif name == 'toggle-margin' then
			margin = not margin
			if margin and style == 'hidden' then
				style = 'author+age'
			end
			return redraw(has_more)
		elseif name == 'toggle-margin-details' then
			details = not details
			return redraw(has_more)
		elseif name == 'cycle-margin-style' then
			local idx
			for i, s in ipairs(margin_cycle) do
				if s == style then
					idx = i
					break
				end
			end
			style = idx and margin_cycle[(idx % #margin_cycle) + 1] or margin_cycle[1]
			margin = style ~= 'hidden'
			return redraw(has_more)
		elseif name == 'margin-settings' then
			local chosen = jobs.choose('Log margin', { 'Author+Age', 'Author+Date', 'Age', 'Author', 'Date', 'Hidden' })
			if chosen then
				style = chosen:lower()
				margin = style ~= 'hidden'
				redraw(has_more)
			end
			return
		elseif name == 'log-save-default-arguments' or name == 'log-set-default-arguments' then
			log_defaults[repo.root] = { limit = limit, margin = margin, style = style, details = details }
			if name == 'log-save-default-arguments' then
				require('better_git.config').persist(repo.root, 'Log view', log_defaults[repo.root])
			end
			return
		elseif name == 'log-double-commit-limit' then
			limit = math.min(100, limit * 2)
		elseif name == 'log-half-commit-limit' then
			limit = math.max(1, math.floor(limit / 2))
		elseif name == 'log-toggle-commit-limit' then
			limit = limit == 100 and 25 or 100
		end
		reload_log(false)
	end
	view.bind(v, 'gr', function()
		v.log 'log-refresh'
	end)
	view.bind(v, 'm', function()
		v.log 'toggle-margin'
	end)
	local function bind_rewrite(key, fn)
		view.bind(v, key, function()
			local r = assert(view.row(v), 'Select a commit')
			assert(r.oid, 'Select a commit')
			with_log_reload(function()
				fn(r.oid)
			end)
		end)
	end
	bind_rewrite('<C-k>', function(oid)
		rewrite.move(repo, oid, 'up')
	end)
	bind_rewrite('<C-j>', function(oid)
		rewrite.move(repo, oid, 'down')
	end)
	bind_rewrite('s', function(oid)
		rewrite.squash_down(repo, oid)
	end)
	bind_rewrite('f', function(oid)
		rewrite.fixup_down(repo, oid)
	end)
	bind_rewrite('x', function(oid)
		rewrite.run(repo, oid, 'drop', true)
	end)
	view.bind(v, 'C', function()
		local r = view.row(v)
		if r and r.oid then
			cherry.toggle(repo, r.oid)
		end
	end)
	view.bind(v, 'C', function()
		local a, b = vim.fn.line 'v', vim.fn.line '.'
		if a > b then
			a, b = b, a
		end
		local oids = {}
		for idx = a, b do
			local r = v.rows[idx]
			if r and r.oid then
				table.insert(oids, r.oid)
			end
		end
		vim.cmd.normal { vim.keycode '<Esc>', bang = true }
		assert(#oids > 0, 'Select commit rows')
		cherry.toggle(repo, oids)
	end, 'x')
	view.bind(v, 'V', function()
		with_log_reload(function()
			cherry.paste(repo)
		end)
	end)
	view.bind(v, 'F', function()
		local choice = jobs.choose('Filter log', {
			'Grep message (--grep)',
			'Filter author (--author)',
			'Pickaxe string (-S)',
			'Diff regex (-G)',
			'Filter paths (--)',
			'Clear all filters',
		})
		if not choice then
			return
		end
		if choice == 'Clear all filters' then
			clear_all_filters()
		elseif choice == 'Filter paths (--)' then
			local raw = jobs.input('Filter paths (empty clears): ', #paths > 0 and jobs.join_args(paths) or '')
			if raw == nil then
				return
			end
			local parts, err = jobs.split_args(raw)
			assert(parts, err)
			for _, p in ipairs(parts) do
				assert(not p:find('\0', 1, true), 'Invalid Git pathspec')
			end
			paths = parts
			has_sep = #paths > 0
		else
			local flag_map = {
				['Grep message (--grep)'] = '--grep',
				['Filter author (--author)'] = '--author',
				['Pickaxe string (-S)'] = '-S',
				['Diff regex (-G)'] = '-G',
			}
			local fl = flag_map[choice]
			local val = jobs.input(choice .. ' (empty clears): ', get_filter_flag(fl))
			if val == nil then
				return
			end
			set_filter_flag(fl, val)
		end
		reload_log(false)
	end)
	for key, fl in pairs { ['|'] = '--graph', a = '--all', P = '--first-parent' } do
		view.bind(v, key, function()
			toggle_flag(fl)
			reload_log(false)
		end)
	end
	subscribe(v, repo, 'BetterGitChanged', function()
		if suppress_change > 0 then
			pending_change = true
			return
		end
		jobs.start(function()
			reload_log(true)
		end)
	end)
	subscribe(v, repo, 'BetterGitClipboard', function()
		local has_more = v.rows[#v.rows] and v.rows[#v.rows].more
		redraw(has_more)
	end)
	more()
	return v
end

function M.worktrees(repo)
	local v = view.open(repo, 'Worktrees')
	local generation = 0
	local function refresh()
		generation = generation + 1
		local request = generation
		local raw = jobs.git(repo, { 'worktree', 'list', '--porcelain', '-z' }).stdout
		if request ~= generation or not api.nvim_buf_is_valid(v.buf) then
			return
		end
		local fields = vim.split(raw, '\0', { plain = true })
		local rows, item = {}, {}
		for _, field in ipairs(fields) do
			if field == '' then
				if item.worktree then
					local desc = item.branch
						or (item.bare and 'bare')
						or (item.detached and item.HEAD and (item.HEAD:sub(1, 10) .. ' (detached)'))
						or item.HEAD
						or 'bare'
					local tags = {}
					if item.locked then
						table.insert(tags, '[locked]')
					end
					if item.prunable then
						table.insert(tags, '[prunable]')
					end
					table.insert(rows, {
						text = jobs.display(
							item.worktree .. '  ' .. desc .. (#tags > 0 and ('  ' .. table.concat(tags, ' ')) or '')
						),
						id = item.worktree,
						path = item.worktree,
						branch = item.branch,
						head = item.HEAD,
						locked = item.locked ~= nil,
						prunable = item.prunable ~= nil,
						bare = item.bare ~= nil,
						main = #rows == 0,
					})
				end
				item = {}
			else
				local key, val = field:match '^(%S+)%s?(.*)$'
				if key then
					item[key] = val
				end
			end
		end
		view.render(v, rows)
	end
	require('better_git.commands').bind(v)
	view.bind(v, '<CR>', function()
		local row = view.row(v)
		if row then
			require('better_git').open(row.path)
		end
	end)
	view.bind(v, 'gr', refresh)
	view.bind(v, 'a', function()
		local dir = jobs.input 'Worktree directory: '
		if not dir or dir == '' then
			return
		end
		assert(not dir:find('\0', 1, true) and dir:sub(1, 1) ~= '-', 'Invalid worktree directory')
		local kind = jobs.choose('Worktree branch', { 'Existing branch/revision', 'New branch' })
		if not kind then
			return
		end
		local args = { 'worktree', 'add' }
		if kind == 'New branch' then
			local name = jobs.input 'New branch: '
			if not name or name == '' then
				return
			end
			jobs.git(repo, { 'check-ref-format', '--branch', name })
			local start = jobs.input('Start revision: ', 'HEAD')
			if not start or start == '' then
				return
			end
			assert(not start:find('\0', 1, true) and start:sub(1, 1) ~= '-', 'Invalid Git operand')
			vim.list_extend(args, { '-b', name, '--', dir, start })
		else
			local rev = jobs.input('Branch or revision: ', 'HEAD')
			if not rev or rev == '' then
				return
			end
			assert(not rev:find('\0', 1, true) and rev:sub(1, 1) ~= '-', 'Invalid Git operand')
			vim.list_extend(args, { '--', dir, rev })
		end
		jobs.git(repo, args, { write = true })
		refresh()
	end)
	view.bind(v, 'x', function()
		local row = view.row(v)
		if not row then
			return
		end
		assert(not row.main, 'Cannot remove the main worktree')
		if jobs.choose('Remove worktree ' .. jobs.display(row.path) .. '?', { 'Cancel', 'Confirm' }) ~= 'Confirm' then
			return
		end
		jobs.git(repo, { 'worktree', 'remove', '--', row.path }, { write = true })
		refresh()
	end)
	view.bind(v, 'l', function()
		local row = view.row(v)
		if not row then
			return
		end
		assert(not row.main, 'Cannot lock the main worktree')
		jobs.git(repo, { 'worktree', 'lock', '--', row.path }, { write = true })
		refresh()
	end)
	view.bind(v, 'u', function()
		local row = view.row(v)
		if not row then
			return
		end
		jobs.git(repo, { 'worktree', 'unlock', '--', row.path }, { write = true })
		refresh()
	end)
	view.bind(v, 'p', function()
		if jobs.choose('Prune stale worktrees?', { 'Cancel', 'Confirm' }) ~= 'Confirm' then
			return
		end
		jobs.git(repo, { 'worktree', 'prune' }, { write = true })
		refresh()
	end)
	subscribe(v, repo, 'BetterGitChanged', function()
		jobs.start(refresh)
	end)
	refresh()
	return v
end

function M.modules(repo)
	local v = view.open(repo, 'Submodules')
	local generation = 0
	local function refresh()
		generation = generation + 1
		local request = generation
		local raw = jobs.git(repo, { 'ls-files', '--stage', '-z' }).stdout
		if request ~= generation or not api.nvim_buf_is_valid(v.buf) then
			return
		end
		local rows = {}
		for _, field in ipairs(vim.split(raw, '\0', { plain = true })) do
			local oid, path = field:match '^160000 (%x+) 0\t(.*)$'
			if oid then
				local root = repo.root .. '/' .. path
				local initialized = vim.uv.fs_stat(root .. '/.git') ~= nil
				local label = 'uninitialized'
				if initialized then
					local module = require('better_git.status').discover(root)
					if request ~= generation or not api.nvim_buf_is_valid(v.buf) then
						return
					end
					if module then
						local dirty = false
						for _, e in ipairs(module.entries) do
							if e.code ~= '*' then
								dirty = true
								break
							end
						end
						label = (module.oid == oid and 'recorded' or module.oid:sub(1, 10))
							.. (dirty and ' [modified]' or '')
					end
				end
				table.insert(rows, {
					text = jobs.display(path .. '  ' .. oid:sub(1, 10) .. '  ' .. label),
					id = path,
					rel_path = path,
					path = root,
					initialized = initialized,
				})
			end
		end
		view.render(v, rows)
	end
	require('better_git.commands').bind(v)
	view.bind(v, '<CR>', function()
		local row = view.row(v)
		if not row then
			return
		end
		assert(row.initialized, 'Initialize and update the submodule first')
		require('better_git').open(row.path)
	end)
	view.bind(v, 'gr', refresh)
	view.bind(v, 'u', function()
		local row = view.row(v)
		if not row then
			return
		end
		jobs.git(repo, { 'submodule', 'update', '--init', '--recursive', '--', row.rel_path }, { write = true })
		refresh()
	end)
	view.bind(v, 'i', function()
		local row = view.row(v)
		if not row then
			return
		end
		jobs.git(repo, { 'submodule', 'init', '--', row.rel_path }, { write = true })
		refresh()
	end)
	view.bind(v, 's', function()
		local row = view.row(v)
		if not row then
			return
		end
		jobs.git(repo, { 'submodule', 'sync', '--recursive', '--', row.rel_path }, { write = true })
		refresh()
	end)
	view.bind(v, 'f', function()
		local row = view.row(v)
		if not row then
			return
		end
		assert(row.initialized, 'Initialize and update the submodule first')
		jobs.git({ root = row.path, common = row.path }, { 'fetch' }, { write = true })
		refresh()
	end)
	view.bind(v, 'd', function()
		local row = view.row(v)
		if not row then
			return
		end
		if
			jobs.choose('Deinit submodule ' .. jobs.display(row.rel_path) .. '?', { 'Cancel', 'Confirm' }) ~= 'Confirm'
		then
			return
		end
		jobs.git(repo, { 'submodule', 'deinit', '--', row.rel_path }, { write = true })
		refresh()
	end)
	subscribe(v, repo, 'BetterGitChanged', function()
		jobs.start(refresh)
	end)
	refresh()
	return v
end

function M.stashes(repo)
	local v = view.open(repo, 'Stashes')
	local generation = 0
	local function refresh()
		generation = generation + 1
		local request = generation
		local raw = jobs.git(repo, { 'stash', 'list', '--format=%H%x00%gd%x00%gd %s' }).stdout
		if request ~= generation or not api.nvim_buf_is_valid(v.buf) then
			return
		end
		local rows = {}
		for _, line in ipairs(jobs.lines(raw)) do
			local oid, selector, label = line:match '^(%x+)%z(.-)%z(.*)$'
			if oid then
				table.insert(rows, { text = jobs.display(label), oid = oid, selector = selector, id = oid })
			end
		end
		view.render(v, rows)
	end
	local function check_stash_row(row)
		local check = jobs.git(repo, { 'rev-parse', '--verify', row.selector }, { allow_failure = true })
		assert(
			check.code == 0 and vim.trim(check.stdout) == row.oid,
			'The stash list changed. Refresh and select again.'
		)
	end
	require('better_git.commands').bind(v)
	view.bind(v, '<CR>', function()
		local row = view.row(v)
		if row then
			require('better_git.revision').open(repo, row.oid)
		end
	end)
	view.bind(v, 'gr', refresh)
	view.bind(v, 'a', function()
		local row = view.row(v)
		if not row or not row.oid then
			return
		end
		if not require('better_git.status').saved(repo) then
			return
		end
		jobs.transaction(repo, function()
			check_stash_row(row)
			jobs.git(repo, { 'stash', 'apply', '--index', row.oid }, { write = true })
		end)
		refresh()
	end)
	view.bind(v, 'p', function()
		local row = view.row(v)
		if not row or not row.selector then
			return
		end
		if not require('better_git.status').saved(repo) then
			return
		end
		jobs.transaction(repo, function()
			check_stash_row(row)
			jobs.git(repo, { 'stash', 'pop', '--index', row.selector }, { write = true })
		end)
		refresh()
	end)
	view.bind(v, 'x', function()
		local row = view.row(v)
		if not row or not row.selector then
			return
		end
		if jobs.choose('Drop ' .. row.selector .. ' (' .. row.text .. ')?', { 'Cancel', 'Confirm' }) ~= 'Confirm' then
			return
		end
		jobs.transaction(repo, function()
			check_stash_row(row)
			jobs.git(repo, { 'stash', 'drop', row.selector }, { write = true })
		end)
		refresh()
	end)
	view.bind(v, 'b', function()
		local row = view.row(v)
		if not row or not row.selector then
			return
		end
		local name = jobs.input 'New branch: '
		if not name or name == '' then
			return
		end
		jobs.git(repo, { 'check-ref-format', '--branch', name })
		if not require('better_git.status').saved(repo) then
			return
		end
		jobs.transaction(repo, function()
			check_stash_row(row)
			jobs.git(repo, { 'stash', 'branch', name, row.selector }, { write = true })
		end)
		refresh()
	end)
	subscribe(v, repo, 'BetterGitChanged', function()
		jobs.start(refresh)
	end)
	refresh()
	return v
end

function M.process(repo)
	local v = view.open(repo, 'Processes')
	local folded = {}
	local function refresh()
		local rows = {}
		for _, item in ipairs(jobs.history(repo)) do
			local waiting = vim.startswith(item.state, 'waiting')
			local state = waiting and 'WAITING...' or item.state:upper()
			local state_hl = item.state == 'running' and 'BetterGitProcessRunning'
				or waiting and 'DiagnosticWarn'
				or item.state == 'finished' and 'BetterGitProcessDone'
				or 'BetterGitProcessFailed'
			local exit = item.code and ('  exit ' .. item.code) or ''
			local dur = item.started_at and ('  ' .. format_duration(item.started_at, item.finished_at)) or ''
			folded[item] = folded[item] == nil and (item.state == 'finished') or folded[item]
			local prefix = folded[item] and '> ' or 'v '
			local cmd = jobs.display(item.command)
			local label = prefix .. state .. '  ' .. cmd .. exit .. dur
			local spans = {
				{ #prefix, #prefix + #state, state_hl },
			}
			if exit ~= '' then
				local es = #prefix + #state + 2 + #cmd
				table.insert(
					spans,
					{ es, es + #exit, item.code == 0 and 'BetterGitProcessDone' or 'BetterGitProcessFailed' }
				)
			end
			if dur ~= '' then
				local ds = #prefix + #state + 2 + #cmd + #exit
				table.insert(spans, { ds, ds + #dur, 'Comment' })
			end
			table.insert(rows, { text = label, item = item, id = item, spans = spans })
			if not folded[item] then
				table.insert(rows, { text = '  ' .. jobs.display(item.root), item = item, hl = 'Comment' })
				for _, line in ipairs(jobs.lines(item.output or '')) do
					table.insert(rows, { text = '  ' .. jobs.display(line), item = item })
				end
			end
		end
		view.render(v, rows)
	end
	view.bind(v, '<Tab>', function()
		local r = view.row(v)
		if r then
			folded[r.item] = not folded[r.item]
			refresh()
		end
	end)
	view.bind(v, 'yy', function()
		local r = view.row(v)
		if r then
			vim.fn.setreg('"', r.item.command)
		end
	end)
	view.bind(v, 'r', function()
		local r = view.row(v)
		if not r or not r.item.replay or not r.item.args or r.item.job then
			return
		end
		local input = jobs.input('Review Git command: git ', jobs.join_args(r.item.args))
		if not input then
			return
		end
		local args
		if vim.trim(input):sub(1, 1) == '[' then
			args = vim.json.decode(input)
		else
			local err
			args, err = jobs.split_args(input)
			assert(args, err)
		end
		assert(vim.islist(args) and #args > 0, 'Expected a Git argument list')
		for _, arg in ipairs(args) do
			assert(type(arg) == 'string', 'Expected string operands')
		end
		if
			jobs.choose('Run in ' .. r.item.root .. ': ' .. jobs.redact(table.concat(args, ' ')), { 'Cancel', 'Run' })
			~= 'Run'
		then
			return
		end
		local actual, err = require('better_git.status').discover(r.item.root)
		assert(actual, err)
		if require('better_git.status').saved(actual) then
			jobs.git(
				actual,
				args,
				{ write = true, editor = true, replay = true, literal_pathspecs = r.item.literal_pathspecs }
			)
		end
	end)
	view.bind(v, 'gr', refresh)
	view.bind(v, 'x', function()
		local row = view.row(v)
		if
			row
			and row.item.job
			and jobs.choose('Cancel Git process?', { 'Keep running', 'Cancel process' }) == 'Cancel process'
		then
			row.item.job:kill(15)
		end
	end)
	subscribe(v, repo, 'BetterGitProcess', refresh)
	refresh()
	return v
end

function M.conflict(repo, path, rebuild)
	if rebuild then
		local name = repo.root .. '/' .. path
		local stat = vim.uv.fs_lstat(name)
		assert(stat and stat.type == 'file', 'Choose a regular conflicted file')
		local before = jobs.git(repo, { 'ls-files', '-u', '-z', '--', path }).stdout
		assert(
			before:find(' 2\t', 1, true) and before:find(' 3\t', 1, true),
			'Choose a conflict with both sides present'
		)
		local backup = name .. '.ORIG'
		if
			jobs.choose(
					'Back up '
						.. jobs.display(name)
						.. ' to '
						.. jobs.display(backup)
						.. ' and rebuild conflict markers?',
					{ 'Cancel', 'Rebuild' }
				)
				~= 'Rebuild'
			or not require('better_git.status').saved(repo, { path })
		then
			return
		end
		jobs.transaction(repo, function()
			assert(jobs.git(repo, { 'ls-files', '-u', '-z', '--', path }).stdout == before, 'Conflict stages changed')
			local current = vim.uv.fs_lstat(name)
			assert(
				current
					and current.type == 'file'
					and current.ino == stat.ino
					and current.size == stat.size
					and vim.deep_equal(current.mtime, stat.mtime),
				'File changed during confirmation'
			)
			assert(vim.uv.fs_copyfile(name, backup, { excl = true }))
			jobs.git(repo, { 'checkout', '--conflict=diff3', '--', path }, { write = true })
		end)
	end
	local sides = {}
	local labels = repo.operation:match 'Rebase' and { 'Base', 'Onto', 'Replayed commit' }
		or { 'Base', 'Ours', 'Theirs' }
	for i, name in ipairs(labels) do
		local r = jobs.git(repo, { 'show', ':' .. i .. ':' .. path }, { allow_failure = true })
		sides[i] = { name = name .. ' (stage ' .. i .. ')', data = r.stdout, absent = r.code ~= 0 }
	end
	local origin = api.nvim_get_current_win()
	vim.cmd.tabnew()
	local tab, result = api.nvim_get_current_tabpage(), api.nvim_get_current_win()
	vim.cmd.edit(vim.fn.fnameescape(repo.root .. '/' .. path))
	local buf = api.nvim_get_current_buf()
	vim.cmd.diffthis()
	local function side(i, place)
		local s = sides[i]
		local sv = view.source(repo, s.name, s.data, place, { allow_empty = true, path = path })
		view.set_winbar(sv.buf, 0, s.name .. (s.absent and ' [deleted]' or ' [read-only]'))
		vim.cmd.diffthis()
	end
	side(2, 'split')
	side(3, 'vsplit')
	api.nvim_set_current_win(result)
	view.set_winbar(buf, result, 'Result   :write save   :BetterGitResolve actions')
	vim.w[result].better_statusline_skip_winbar = true
	local function back()
		if api.nvim_tabpage_is_valid(tab) then
			api.nvim_set_current_tabpage(tab)
			vim.cmd.tabclose()
		end
		if api.nvim_win_is_valid(origin) then
			api.nvim_set_current_win(origin)
		end
	end
	api.nvim_buf_create_user_command(buf, 'BetterGitResolve', function()
		jobs.start(function()
			local choices = {
				'Show merge base',
				'Take stage 2: ' .. labels[2],
				'Take stage 3: ' .. labels[3],
				'Stage result',
				'Resolve as deleted',
				'Return to status',
			}
			local choice = jobs.choose(jobs.display(path), choices)
			if not choice then
				return
			end
			if choice == choices[1] then
				side(1, 'split')
			elseif choice == choices[6] then
				back()
			elseif choice == choices[4] then
				local markers = false
				for _, line in ipairs(api.nvim_buf_get_lines(buf, 0, -1, false)) do
					if line:match '^<<<<<<<' or line:match '^=======' or line:match '^>>>>>>>' then
						markers = true
						break
					end
				end
				if
					markers
					and jobs.choose('Conflict markers remain in file. Stage anyway?', { 'Cancel', 'Stage anyway' })
						~= 'Stage anyway'
				then
					return
				end
				if vim.bo[buf].modified then
					api.nvim_buf_call(buf, function()
						vim.cmd.write()
					end)
				end
				jobs.git(repo, { 'add', '-A', '--', path }, { write = true })
				back()
			else
				local stage = choice == choices[2] and 2 or 3
				local remove = choice == choices[5] or sides[stage].absent
				local label = remove and 'Resolve as deleted' or 'Replace worktree with ' .. labels[stage]
				if jobs.choose(label .. ': ' .. jobs.display(path), { 'Cancel', label }) ~= label then
					return
				end
				if not require('better_git.status').saved(repo, { path }) then
					return
				end
				local args = remove and { 'rm', '--', path }
					or { 'checkout', stage == 2 and '--ours' or '--theirs', '--', path }
				jobs.git(repo, args, { write = true })
				if remove then
					back()
				else
					api.nvim_buf_call(buf, function()
						vim.cmd.edit { bang = true }
					end)
				end
			end
		end)
	end, { force = true })
	local target_tab = tab
	local watcher
	watcher = api.nvim_create_autocmd('TabClosed', {
		callback = function()
			if not api.nvim_tabpage_is_valid(target_tab) then
				api.nvim_del_autocmd(watcher)
				if api.nvim_buf_is_valid(buf) then
					vim.b[buf].better_statusline_skip_winbar = nil
					pcall(api.nvim_buf_del_user_command, buf, 'BetterGitResolve')
				end
			end
		end,
	})
end

return M
