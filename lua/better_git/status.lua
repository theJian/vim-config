-- Status cockpit buffer (`bettergit://<repo>/Status`).
-- Stage 1 is read-only: repository discovery, headers, sections, inline diffs,
-- navigation, visiting, process log access, help popup, and auto-refresh.
local M = {}

local api = vim.api
local buffer = require 'better_git.buffer'
local git_ffi = require 'ffi.git'
local help = require 'better_git.help'
local process = require 'better_git.process'
local registry = require 'better_git.registry'

---@type table<string, table>
local repos = {}

local section_cap = 200
local auto_fold_threshold = 10
local max_diff_bytes = 256 * 1024
local max_batch_diffs = 20
local write_debounce_ms = 150

local refresh_initialized = false
---@type table<string, uv.uv_timer_t>
local write_timers = {}

local function normalize_dir(path)
	local p = vim.fn.fnamemodify(path, ':p')
	p = vim.uv.fs_realpath(p) or p
	if #p > 1 then
		p = p:gsub('/+$', '')
	end
	return p
end

local function target_dir(opts)
	if opts and opts.dir and opts.dir ~= '' then
		local p = normalize_dir(opts.dir)
		local stat = vim.uv.fs_stat(p)
		if stat and stat.type == 'file' then
			return vim.fs.dirname(p)
		end
		return p
	end
	local buf = api.nvim_get_current_buf()
	local existing_repo = vim.b[buf].better_git_repo
	if existing_repo and existing_repo ~= '' then
		return existing_repo
	end
	local name = api.nvim_buf_get_name(buf)
	if vim.bo[buf].buftype == '' and name ~= '' then
		return normalize_dir(vim.fn.fnamemodify(name, ':h'))
	end
	return normalize_dir(vim.fn.getcwd())
end

local function render_loading(st)
	local lines = { 'Loading Git status for ' .. buffer.display_text(st.root) .. '…' }
	local hls = { { 0, 0, #lines[1], 'BetterGitMuted' } }
	buffer.render(st.buf, { lines = lines, highlights = hls, nodes = {} }, {})
end

local function badge_info(item)
	if item.status == 'conflict' then
		return 'conflict', 'BetterGitFileConflict'
	end
	if item.submodule then
		return item.status == 'new' and 'new submodule' or 'submodule', 'BetterGitFileSubmodule'
	end
	if item.binary then
		local base = item.status == 'modified' and 'binary' or (item.status .. ' binary')
		return base, 'BetterGitFileBinary'
	end
	if item.status == 'renamed' then
		return 'renamed', 'BetterGitFileRenamed'
	elseif item.status == 'new' then
		return 'new', 'BetterGitFileNew'
	elseif item.status == 'deleted' then
		return 'deleted', 'BetterGitFileDeleted'
	elseif item.status == 'typechange' then
		return 'typechange', 'BetterGitFileTypechange'
	end
	return 'modified', 'BetterGitFileModified'
end

local function format_file_row(item)
	local badge, badge_hl = badge_info(item)
	local pad = string.rep(' ', math.max(1, 13 - #badge))
	local display_path
	if item.status == 'renamed' and item.old_path and item.old_path ~= vim.NIL and item.old_path ~= '' then
		display_path = buffer.display_text(item.old_path) .. ' -> ' .. buffer.display_text(item.path)
	else
		display_path = buffer.display_text(item.path)
	end
	return badge, badge_hl, '  ' .. badge .. pad .. display_path, 2 + #badge + #pad
end

local function add_header(lines, hls, label, parts)
	local line = label
	local row = #lines
	hls[#hls + 1] = { row, 0, #label, 'BetterGitHeaderLabel' }
	for _, part in ipairs(parts) do
		local text, group = part[1], part[2]
		if text and text ~= '' then
			local col = #line
			line = line .. text
			if group then
				hls[#hls + 1] = { row, col, #line, group }
			end
		end
	end
	lines[#lines + 1] = line
end

local function append_section(st, lines, hls, nodes, default_folded, spec)
	local items = spec.items
	if not items or #items == 0 then
		return
	end
	if #lines > 0 and lines[#lines] ~= '' then
		lines[#lines + 1] = ''
	end
	local sec_line = #lines + 1
	local title = spec.title
	local count_text = (' (%d)'):format(#items)
	lines[sec_line] = title .. count_text
	hls[#hls + 1] = { sec_line - 1, 0, #title, 'BetterGitSectionHeading' }
	hls[#hls + 1] = { sec_line - 1, #title, #lines[sec_line], 'BetterGitCount' }

	local limit = st.section_limits[spec.id] or section_cap
	local shown = math.min(#items, limit)
	for i = 1, shown do
		spec.render_item(items[i], i)
	end
	if #items > shown then
		local remaining = #items - shown
		local more_line = #lines + 1
		local text = ('  … %d more'):format(remaining)
		lines[more_line] = text
		hls[#hls + 1] = { more_line - 1, 0, #text, 'BetterGitMuted' }
		nodes[#nodes + 1] = {
			id = 'more:' .. spec.id,
			kind = 'more',
			level = 2,
			start_line = more_line,
			end_line = more_line,
			foldable = false,
			section_id = spec.id,
			remaining = remaining,
		}
	end

	local end_line = #lines
	local node_id = 'sec:' .. spec.id
	nodes[#nodes + 1] = {
		id = node_id,
		kind = 'section',
		level = 1,
		start_line = sec_line,
		end_line = end_line,
		foldable = end_line > sec_line,
		section_id = spec.id,
		yank = spec.yank,
	}
	if spec.auto_fold and #items > auto_fold_threshold then
		default_folded[node_id] = true
	end
end

local function diff_key_for(sec_id, path)
	return sec_id .. ':' .. path
end

local function is_inside_repo(root, file_path)
	if not file_path or file_path == '' then
		return false
	end
	local norm = normalize_dir(file_path)
	return norm == root or norm:sub(1, #root + 1) == root .. '/'
end

local function ensure_refresh_autocmds()
	if refresh_initialized then
		return
	end
	refresh_initialized = true
	local aug = api.nvim_create_augroup('BetterGitRefresh', { clear = true })
	api.nvim_create_autocmd('FocusGained', {
		group = aug,
		callback = function()
			for root, st in pairs(repos) do
				if api.nvim_buf_is_valid(st.buf) then
					M.refresh(root)
				end
			end
		end,
	})
	api.nvim_create_autocmd('BufWritePost', {
		group = aug,
		callback = function(ev)
			if not ev.file or ev.file == '' then
				return
			end
			for root, st in pairs(repos) do
				if api.nvim_buf_is_valid(st.buf) and is_inside_repo(root, ev.file) then
					local timer = write_timers[root]
					if timer then
						timer:stop()
						timer:close()
					end
					timer = assert(vim.uv.new_timer())
					write_timers[root] = timer
					timer:start(
						write_debounce_ms,
						0,
						vim.schedule_wrap(function()
							if write_timers[root] == timer then
								write_timers[root] = nil
							end
							timer:stop()
							timer:close()
							if repos[root] and api.nvim_buf_is_valid(repos[root].buf) then
								M.refresh(root)
							end
						end)
					)
				end
			end
		end,
	})
	api.nvim_create_autocmd('User', {
		group = aug,
		pattern = 'BetterGitChanged',
		callback = function(ev)
			local repo = ev.data and ev.data.repo
			if not repo then
				return
			end
			local key = normalize_dir(repo)
			if repos[key] and api.nvim_buf_is_valid(repos[key].buf) then
				M.refresh(key)
			end
		end,
	})
end

local function render_inline_diff(lines, hls, nodes, diff, dkey, item, sec_id, is_staged)
	if diff.submodule then
		local lno = #lines + 1
		local text = '    (submodule)'
		lines[lno] = text
		hls[#hls + 1] = { lno - 1, 0, #text, 'BetterGitMuted' }
		return
	end
	if diff.binary then
		local lno = #lines + 1
		local text = '    (binary file changed)'
		lines[lno] = text
		hls[#hls + 1] = { lno - 1, 0, #text, 'BetterGitFileBinary' }
		return
	end
	local hunks = diff.hunks or {}
	if #hunks == 0 then
		local lno = #lines + 1
		local text = item.status == 'conflict' and '    (conflicted file; resolve in worktree)' or '    (no textual diff)'
		lines[lno] = text
		hls[#hls + 1] = { lno - 1, 0, #text, 'BetterGitMuted' }
		return
	end

	for h_idx, hunk in ipairs(hunks) do
		local hline = #lines + 1
		local htext = '    ' .. buffer.display_text(hunk.header or '@@')
		lines[hline] = htext
		hls[#hls + 1] = { hline - 1, 4, #htext, 'BetterGitDiffHunkHeader' }
		local hstart_target = math.max(1, tonumber(hunk.new_start) or 1)
		local h_lines = hunk.lines or {}
		for l_idx, dl in ipairs(h_lines) do
			local origin = dl.origin or ' '
			local content = buffer.display_text(dl.content or '')
			local lno = #lines + 1
			local text = '    ' .. origin .. content
			lines[lno] = text
			local hl = 'BetterGitDiffContext'
			if origin == '+' then
				hl = 'BetterGitDiffAdd'
			elseif origin == '-' then
				hl = 'BetterGitDiffDelete'
			elseif origin ~= ' ' then
				hl = 'BetterGitDiffMeta'
			end
			hls[#hls + 1] = { lno - 1, 4, #text, hl }
			local new_l = dl.new_lineno ~= vim.NIL and tonumber(dl.new_lineno) or nil
			local old_l = dl.old_lineno ~= vim.NIL and tonumber(dl.old_lineno) or nil
			local target_line = math.max(1, new_l or old_l or hstart_target)
			nodes[#nodes + 1] = {
				id = ('dline:%s:%d:%d'):format(dkey, h_idx, l_idx),
				kind = 'diff_line',
				level = 4,
				start_line = lno,
				end_line = lno,
				foldable = false,
				section_id = sec_id,
				staged = is_staged,
				path = item.path,
				old_path = item.old_path ~= vim.NIL and item.old_path or nil,
				status = item.status,
				target_line = target_line,
				parent_hunk_line = hline,
				yank = item.path,
			}
		end
		local hend = #lines
		nodes[#nodes + 1] = {
			id = ('hunk:%s:%d'):format(dkey, h_idx),
			kind = 'hunk',
			level = 3,
			start_line = hline,
			end_line = hend,
			foldable = hend > hline,
			section_id = sec_id,
			staged = is_staged,
			path = item.path,
			old_path = item.old_path ~= vim.NIL and item.old_path or nil,
			status = item.status,
			target_line = hstart_target,
			yank = item.path,
		}
	end

	if diff.truncated then
		local lno = #lines + 1
		local text = '    … diff truncated (exceeded byte limit)'
		lines[lno] = text
		hls[#hls + 1] = { lno - 1, 0, #text, 'BetterGitMuted' }
	end
end

local function render_file(st, lines, hls, nodes, sec_id, is_staged, is_untracked)
	return function(item)
		local badge, badge_hl, text, path_col = format_file_row(item)
		local line_no = #lines + 1
		lines[line_no] = text
		hls[#hls + 1] = { line_no - 1, 2, 2 + #badge, badge_hl }
		hls[#hls + 1] = { line_no - 1, path_col, #text, 'BetterGitFilePath' }
		local dkey = diff_key_for(sec_id, item.path)
		if not is_untracked and not item.submodule and st.expanded_diffs[dkey] and st.diff_cache[dkey] then
			render_inline_diff(lines, hls, nodes, st.diff_cache[dkey], dkey, item, sec_id, is_staged)
		end
		local end_line = #lines
		nodes[#nodes + 1] = {
			id = ('file:%s:%s'):format(sec_id, item.path),
			kind = 'file',
			level = 2,
			start_line = line_no,
			end_line = end_line,
			foldable = end_line > line_no,
			section_id = sec_id,
			staged = is_staged,
			untracked = is_untracked,
			path = item.path,
			old_path = item.old_path ~= vim.NIL and item.old_path or nil,
			status = item.status,
			binary = item.binary == true,
			submodule = item.submodule == true,
			yank = item.path,
		}
	end
end

local build_doc

local function rerender(st, apply_defaults)
	local snap = buffer.snapshot_state(st.buf)
	local doc, defaults = build_doc(st)
	buffer.render(st.buf, doc, {
		snap = snap,
		default_folded = defaults,
		apply_defaults = apply_defaults,
	})
end

build_doc = function(st)
	local data = st.data
	if not data then
		return {
			lines = { 'Loading Git status for ' .. buffer.display_text(st.root) .. '…' },
			highlights = { { 0, 0, 8, 'BetterGitMuted' } },
			nodes = {},
		},
			{}
	end

	local lines = {}
	local hls = {}
	local nodes = {}
	local default_folded = {}

	local head = data.head or {}
	local head_parts = {}
	if head.kind == 'unborn' then
		head_parts[#head_parts + 1] = { (head.name or 'HEAD') .. ' (no commits yet)', 'BetterGitUnborn' }
	elseif head.kind == 'detached' then
		head_parts[#head_parts + 1] = { head.short_oid or '', 'BetterGitDetached' }
		if head.subject and head.subject ~= '' then
			head_parts[#head_parts + 1] = { ' ' .. buffer.display_text(head.subject), 'BetterGitCommitSubject' }
		end
	else
		head_parts[#head_parts + 1] = { head.name or 'HEAD', 'BetterGitBranch' }
		if head.subject and head.subject ~= '' then
			head_parts[#head_parts + 1] = { ' ' .. buffer.display_text(head.subject), 'BetterGitCommitSubject' }
		end
	end
	add_header(lines, hls, 'Head:     ', head_parts)

	local upstream = data.upstream ~= vim.NIL and data.upstream or nil
	if upstream then
		local parts = { { upstream.name, 'BetterGitUpstream' } }
		if (upstream.ahead or 0) > 0 then
			parts[#parts + 1] = { (' +%d'):format(upstream.ahead), 'BetterGitAhead' }
		end
		if (upstream.behind or 0) > 0 then
			parts[#parts + 1] = { (' -%d'):format(upstream.behind), 'BetterGitBehind' }
		end
		if (upstream.ahead or 0) == 0 and (upstream.behind or 0) == 0 then
			parts[#parts + 1] = { ' +0 -0', 'BetterGitMuted' }
		end
		add_header(lines, hls, 'Upstream: ', parts)
		nodes[#nodes + 1] = {
			id = 'hdr:upstream',
			kind = 'header',
			level = 0,
			start_line = #lines,
			end_line = #lines,
			foldable = false,
			ref = upstream.name,
			yank = upstream.name,
		}
	end

	local push = data.push ~= vim.NIL and data.push or nil
	if push and (not upstream or push.name ~= upstream.name) then
		local parts = { { push.name, 'BetterGitPush' } }
		if push.oid and push.oid ~= '' then
			if (push.ahead or 0) > 0 then
				parts[#parts + 1] = { (' +%d'):format(push.ahead), 'BetterGitAhead' }
			end
			if (push.behind or 0) > 0 then
				parts[#parts + 1] = { (' -%d'):format(push.behind), 'BetterGitBehind' }
			end
		end
		add_header(lines, hls, 'Push:     ', parts)
		nodes[#nodes + 1] = {
			id = 'hdr:push',
			kind = 'header',
			level = 0,
			start_line = #lines,
			end_line = #lines,
			foldable = false,
			ref = push.name,
			yank = push.name,
		}
	end

	if data.bare then
		lines[#lines + 1] = ''
		local notice = 'Bare repository (no working tree)'
		lines[#lines + 1] = notice
		hls[#hls + 1] = { #lines - 1, 0, #notice, 'BetterGitMuted' }
		return { lines = lines, highlights = hls, nodes = nodes }, default_folded
	end

	local untracked = data.untracked or {}
	local unstaged = data.unstaged or {}
	local staged = data.staged or {}
	if #untracked == 0 and #unstaged == 0 and #staged == 0 then
		lines[#lines + 1] = ''
		local clean = 'Working tree clean'
		lines[#lines + 1] = clean
		hls[#hls + 1] = { #lines - 1, 0, #clean, 'BetterGitClean' }
	end

	local function render_commit(sec_id)
		return function(commit)
			local short = commit.short_oid or ''
			local subject = buffer.display_text(commit.subject or '')
			local text = '  ' .. short .. ' ' .. subject
			local line_no = #lines + 1
			lines[line_no] = text
			hls[#hls + 1] = { line_no - 1, 2, 2 + #short, 'BetterGitHash' }
			hls[#hls + 1] = { line_no - 1, 3 + #short, #text, 'BetterGitCommitSubject' }
			nodes[#nodes + 1] = {
				id = ('commit:%s:%s'):format(sec_id, commit.oid or short),
				kind = 'commit',
				level = 2,
				start_line = line_no,
				end_line = line_no,
				foldable = false,
				oid = commit.oid,
				short_oid = short,
				subject = commit.subject,
				yank = commit.oid,
			}
		end
	end

	-- 1. Untracked files
	append_section(st, lines, hls, nodes, default_folded, {
		id = 'untracked',
		title = 'Untracked files',
		items = untracked,
		render_item = render_file(st, lines, hls, nodes, 'untracked', false, true),
	})

	-- 2. Unstaged changes (includes conflicted files with `conflict` badge)
	append_section(st, lines, hls, nodes, default_folded, {
		id = 'unstaged',
		title = 'Unstaged changes',
		items = unstaged,
		render_item = render_file(st, lines, hls, nodes, 'unstaged', false, false),
	})

	-- 3. Staged changes
	append_section(st, lines, hls, nodes, default_folded, {
		id = 'staged',
		title = 'Staged changes',
		items = staged,
		render_item = render_file(st, lines, hls, nodes, 'staged', true, false),
	})

	-- 4. Stashes
	append_section(st, lines, hls, nodes, default_folded, {
		id = 'stashes',
		title = 'Stashes',
		items = data.stashes or {},
		auto_fold = true,
		render_item = function(stash)
			local ref = ('stash@{%d}'):format(stash.index or 0)
			local msg = buffer.display_text(stash.message or '')
			local text = '  ' .. ref .. ' ' .. msg
			local line_no = #lines + 1
			lines[line_no] = text
			hls[#hls + 1] = { line_no - 1, 2, 2 + #ref, 'BetterGitStashRef' }
			nodes[#nodes + 1] = {
				id = 'stash:' .. ref,
				kind = 'stash',
				level = 2,
				start_line = line_no,
				end_line = line_no,
				foldable = false,
				ref = ref,
				oid = stash.oid,
				yank = ref,
			}
		end,
	})

	-- 5. Unpulled from <upstream>
	if upstream then
		append_section(st, lines, hls, nodes, default_folded, {
			id = 'unpulled',
			title = 'Unpulled from ' .. upstream.name,
			items = data.unpulled or {},
			auto_fold = true,
			yank = upstream.name,
			render_item = render_commit 'unpulled',
		})
	end

	-- 6. Unpushed to <upstream>
	if upstream then
		append_section(st, lines, hls, nodes, default_folded, {
			id = 'unpushed',
			title = 'Unpushed to ' .. upstream.name,
			items = data.unpushed or {},
			auto_fold = true,
			yank = upstream.name,
			render_item = render_commit 'unpushed',
		})
	end

	-- 7. Recent commits (10), always starts expanded
	append_section(st, lines, hls, nodes, default_folded, {
		id = 'recent',
		title = 'Recent commits',
		items = data.recent or {},
		auto_fold = false,
		render_item = render_commit 'recent',
	})

	return { lines = lines, highlights = hls, nodes = nodes }, default_folded
end

local function expand_more(st, node)
	local current = st.section_limits[node.section_id] or section_cap
	st.section_limits[node.section_id] = current + section_cap
	rerender(st, false)
end

local function fetch_diff(st, sec_id, item, cb)
	local dkey = diff_key_for(sec_id, item.path)
	local req = {
		path = item.path,
		old_path = item.old_path ~= vim.NIL and item.old_path or nil,
		staged = sec_id == 'staged',
		max_bytes = max_diff_bytes,
	}
	git_ffi.diff_file(st.root, req, function(diff, err)
		if repos[st.root] ~= st then
			return
		end
		if err then
			vim.notify('Failed to load diff for ' .. item.path .. ': ' .. err, vim.log.levels.WARN)
			if cb then
				cb(false)
			end
			return
		end
		st.diff_cache[dkey] = diff
		if cb then
			cb(true)
		end
	end)
end

local function toggle_tab(st)
	local buf = st.buf
	local node = buffer.node_at(buf)
	if not node then
		return
	end
	if node.kind == 'more' then
		expand_more(st, node)
		return
	end
	if node.kind == 'diff_line' and node.parent_hunk_line then
		local win = api.nvim_get_current_win()
		if api.nvim_win_get_buf(win) == buf then
			api.nvim_win_set_cursor(win, { node.parent_hunk_line, 0 })
			vim.cmd 'silent! normal! za'
		end
		return
	end
	if node.kind == 'file' and not node.untracked and not node.submodule then
		local dkey = diff_key_for(node.section_id, node.path)
		if st.expanded_diffs[dkey] and st.diff_cache[dkey] then
			if vim.fn.foldclosed(node.start_line) == node.start_line then
				buffer.toggle_fold_at(buf)
			else
				-- Remove inline diff lines while retaining diff_cache for instant re-expand.
				st.expanded_diffs[dkey] = nil
				rerender(st, false)
			end
			return
		end
		st.expanded_diffs[dkey] = true
		if st.diff_cache[dkey] then
			rerender(st, false)
			return
		end
		fetch_diff(st, node.section_id, node, function(ok)
			if ok and api.nvim_buf_is_valid(buf) then
				rerender(st, false)
			end
		end)
		return
	end
	buffer.toggle_fold_at(buf)
end

local function apply_visibility(st, level)
	local buf = st.buf
	local state = buffer.state(buf)
	if not state then
		return
	end
	local win = api.nvim_get_current_win()
	if api.nvim_win_get_buf(win) ~= buf then
		return
	end
	if level == 2 then
		st.expanded_diffs = {}
	end
	local snap = buffer.snapshot_state(buf)
	local doc = build_doc(st)
	local folded = {}
	if level == 1 then
		for _, n in ipairs(doc.nodes) do
			if n.kind == 'section' and n.foldable then
				folded[n.id] = true
			end
		end
	elseif level == 3 then
		for _, n in ipairs(doc.nodes) do
			if n.kind == 'hunk' and n.foldable then
				folded[n.id] = true
			end
		end
	end
	buffer.render(buf, doc, {
		snap = {
			cursor_id = snap and snap.cursor_id,
			cursor_line = snap and snap.cursor_line,
			cursor_col = snap and snap.cursor_col,
			folded_ids = folded,
		},
		apply_defaults = false,
	})
end

local function cycle_visibility(st)
	local next_level = ((st.vis_level or 2) % 4) + 1
	st.vis_level = next_level
	if next_level <= 2 then
		apply_visibility(st, next_level)
		return
	end
	-- Levels 3 (hunks) and 4 (full diff) ensure tracked file diffs are loaded
	-- lazily, capped at max_batch_diffs to keep large repositories responsive.
	local data = st.data or {}
	local pending_items = {}
	for _, spec in ipairs { { 'unstaged', data.unstaged or {} }, { 'staged', data.staged or {} } } do
		local sec_id, list = spec[1], spec[2]
		for _, item in ipairs(list) do
			if #pending_items >= max_batch_diffs then
				break
			end
			local dkey = diff_key_for(sec_id, item.path)
			if not item.submodule and not item.binary and not st.diff_cache[dkey] then
				st.expanded_diffs[dkey] = true
				pending_items[#pending_items + 1] = { sec_id = sec_id, item = item }
			elseif not item.submodule and not item.binary then
				st.expanded_diffs[dkey] = true
			end
		end
	end
	if #pending_items == 0 then
		apply_visibility(st, next_level)
		return
	end
	local remaining = #pending_items
	for _, req in ipairs(pending_items) do
		fetch_diff(st, req.sec_id, req.item, function()
			remaining = remaining - 1
			if remaining == 0 and repos[st.root] == st and api.nvim_buf_is_valid(st.buf) then
				apply_visibility(st, next_level)
			end
		end)
	end
end

local function open_worktree_file(st, rel_path, target_line, mode)
	local full = st.root .. '/' .. rel_path
	local stat = vim.uv.fs_stat(full)
	if not stat or stat.type ~= 'file' then
		if stat and stat.type == 'directory' then
			vim.notify('Submodule or directory: ' .. buffer.display_text(rel_path), vim.log.levels.INFO)
		else
			vim.notify('File does not exist in worktree: ' .. buffer.display_text(rel_path), vim.log.levels.WARN)
		end
		return
	end
	-- Use bufadd/bufload instead of :edit to preserve spaces, %, and newlines.
	local source_win = api.nvim_get_current_win()
	local target_buf = vim.fn.bufadd(full)
	vim.fn.bufload(target_buf)
	vim.bo[target_buf].buflisted = true
	if mode == 'split' then
		vim.cmd.split()
	elseif mode == 'vsplit' then
		vim.cmd.vsplit()
	elseif mode == 'tab' then
		vim.cmd.tabnew()
	end
	local win = api.nvim_get_current_win()
	api.nvim_win_set_buf(win, target_buf)
	buffer.restore_window(win, source_win)
	local line_count = api.nvim_buf_line_count(target_buf)
	local lno = math.min(math.max(1, line_count), math.max(1, target_line or 1))
	pcall(api.nvim_win_set_cursor, win, { lno, 0 })
end

local function visit(st, mode)
	local buf = st.buf
	local node = buffer.node_at(buf)
	if not node then
		return
	end
	if node.kind == 'more' then
		expand_more(st, node)
		return
	end
	if node.kind == 'section' then
		if mode == 'current' then
			buffer.toggle_fold_at(buf)
		end
		return
	end
	if node.kind == 'commit' then
		vim.notify('Commit view arrives in Stage 5 (full hash copied with yy)', vim.log.levels.INFO)
		return
	end
	if node.kind == 'hunk' and mode == 'current' then
		buffer.toggle_fold_at(buf)
		return
	end
	if node.path then
		open_worktree_file(st, node.path, node.target_line or 1, mode)
	end
end

local function fetch_repo_snapshot(key, cb)
	local result = {
		untracked = {},
		unstaged = {},
		staged = {},
		stashes = {},
		unpulled = {},
		unpushed = {},
		recent = {},
	}
	local pending = 3
	local failed = false

	local function finish_one(err)
		if failed then
			return
		end
		if err then
			failed = true
			cb(nil, err)
			return
		end
		pending = pending - 1
		if pending == 0 then
			cb(result, nil)
		end
	end

	git_ffi.head(key, function(head_info, err)
		if failed then
			return
		end
		if err or not head_info then
			finish_one(err or 'Failed to read repository HEAD')
			return
		end
		result.root = head_info.root
		result.git_dir = head_info.git_dir
		result.bare = head_info.bare
		result.head = head_info.head
		result.upstream = head_info.upstream
		result.push = head_info.push

		local head_oid = head_info.head and head_info.head.oid or ''
		if head_oid ~= '' then
			pending = pending + 1
			git_ffi.revwalk(key, { include = head_oid, limit = 10 }, function(commits, rerr)
				if not rerr and commits then
					result.recent = commits
				end
				finish_one(rerr)
			end)
		end

		local up = head_info.upstream ~= vim.NIL and head_info.upstream or nil
		if head_oid ~= '' and up and up.oid and up.oid ~= '' then
			if (up.behind or 0) > 0 then
				pending = pending + 1
				git_ffi.revwalk(key, { include = up.oid, exclude = head_oid, limit = 500 }, function(commits, rerr)
					if not rerr and commits then
						result.unpulled = commits
					end
					finish_one(rerr)
				end)
			end
			if (up.ahead or 0) > 0 then
				pending = pending + 1
				git_ffi.revwalk(key, { include = head_oid, exclude = up.oid, limit = 500 }, function(commits, rerr)
					if not rerr and commits then
						result.unpushed = commits
					end
					finish_one(rerr)
				end)
			end
		end

		finish_one(nil)
	end)

	git_ffi.changes(key, function(change_info, err)
		if failed then
			return
		end
		if err or not change_info then
			finish_one(err or 'Failed to read repository changes')
			return
		end
		result.untracked = change_info.untracked or {}
		result.unstaged = change_info.unstaged or {}
		result.staged = change_info.staged or {}
		finish_one(nil)
	end)

	git_ffi.stashes(key, function(stash_list, err)
		if failed then
			return
		end
		if err or not stash_list then
			finish_one(err or 'Failed to read repository stashes')
			return
		end
		result.stashes = stash_list
		finish_one(nil)
	end)
end

function M.refresh(root, opts)
	opts = opts or {}
	local key = normalize_dir(root)
	local st = repos[key]
	if not st or not api.nvim_buf_is_valid(st.buf) then
		return
	end
	st.generation = (st.generation or 0) + 1
	local gen = st.generation
	local snap = buffer.snapshot_state(st.buf)
	if not st.data then
		render_loading(st)
	end
	fetch_repo_snapshot(key, function(status_data, err)
		if repos[key] ~= st or st.generation ~= gen or not api.nvim_buf_is_valid(st.buf) then
			return
		end
		if err then
			local msg = 'Error loading status: ' .. buffer.display_text(err)
			buffer.render(st.buf, {
				lines = { msg },
				highlights = { { 0, 0, #msg, 'BetterGitFileConflict' } },
				nodes = {},
			}, {})
			if opts.on_done then
				opts.on_done(false, err)
			end
			return
		end
		local first_render = st.data == nil
		st.data = status_data

		-- Re-fetch diffs for currently expanded files still present after refresh.
		local active_diffs = {}
		local new_expanded = {}
		local new_cache = {}
		if not status_data.bare then
			for _, spec in ipairs { { 'unstaged', status_data.unstaged or {} }, { 'staged', status_data.staged or {} } } do
				local sec_id, list = spec[1], spec[2]
				for _, item in ipairs(list) do
					local dkey = diff_key_for(sec_id, item.path)
					if st.expanded_diffs[dkey] and not item.submodule then
						new_expanded[dkey] = true
						new_cache[dkey] = st.diff_cache[dkey]
						active_diffs[#active_diffs + 1] = { sec_id = sec_id, item = item }
					end
				end
			end
		end
		st.expanded_diffs = new_expanded
		st.diff_cache = new_cache

		local function finish_render()
			if repos[key] ~= st or st.generation ~= gen or not api.nvim_buf_is_valid(st.buf) then
				return
			end
			local doc, defaults = build_doc(st)
			buffer.render(st.buf, doc, {
				snap = not first_render and snap or nil,
				default_folded = defaults,
				apply_defaults = first_render,
			})
			if opts.on_done then
				opts.on_done(true, nil)
			end
		end

		if #active_diffs == 0 then
			finish_render()
			return
		end
		local remaining = #active_diffs
		for _, req in ipairs(active_diffs) do
			fetch_diff(st, req.sec_id, req.item, function()
				remaining = remaining - 1
				if remaining == 0 then
					finish_render()
				end
			end)
		end
	end)
end

local function install_keymaps(st)
	local buf = st.buf
	registry.apply(buf, {
		{
			lhs = '<Tab>',
			rhs = function()
				toggle_tab(st)
			end,
			desc = 'Toggle section or inline diff',
			group = 'Folding',
		},
		{
			lhs = '<S-Tab>',
			rhs = function()
				cycle_visibility(st)
			end,
			desc = 'Cycle visibility levels',
			group = 'Folding',
		},
		{
			lhs = ']]',
			rhs = function()
				buffer.jump_section(buf, 1)
			end,
			desc = 'Next section',
			group = 'Navigation',
		},
		{
			lhs = '[[',
			rhs = function()
				buffer.jump_section(buf, -1)
			end,
			desc = 'Previous section',
			group = 'Navigation',
		},
		{
			lhs = ']c',
			rhs = function()
				buffer.jump_hunk(buf, 1)
			end,
			desc = 'Next hunk',
			group = 'Navigation',
		},
		{
			lhs = '[c',
			rhs = function()
				buffer.jump_hunk(buf, -1)
			end,
			desc = 'Previous hunk',
			group = 'Navigation',
		},
		{
			lhs = '<CR>',
			rhs = function()
				visit(st, 'current')
			end,
			desc = 'Visit item or toggle section',
			group = 'Actions',
		},
		{
			lhs = 'o',
			rhs = function()
				visit(st, 'split')
			end,
			desc = 'Visit in horizontal split',
			group = 'Actions',
		},
		{
			lhs = 'gO',
			rhs = function()
				visit(st, 'vsplit')
			end,
			desc = 'Visit in vertical split',
			group = 'Actions',
		},
		{
			lhs = 'O',
			rhs = function()
				visit(st, 'tab')
			end,
			desc = 'Visit in new tab',
			group = 'Actions',
		},
		{
			lhs = 'gr',
			rhs = function()
				M.refresh(st.root)
			end,
			desc = 'Refresh status',
			group = 'Actions',
			nowait = true,
		},
		{
			lhs = 'yy',
			rhs = function()
				buffer.copy_at_point(buf)
			end,
			desc = 'Copy value at point',
			group = 'Actions',
		},
		{
			lhs = '$',
			rhs = function()
				process.open(st.root)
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
				buffer.close(buf)
			end,
			desc = 'Close status buffer',
			group = 'General',
		},
	})
end

local function open_for_root(root, opts)
	ensure_refresh_autocmds()
	local st = repos[root]
	if not st or not api.nvim_buf_is_valid(st.buf) then
		local buf = buffer.create {
			name = 'bettergit://' .. root .. '/Status',
			filetype = 'bettergitstatus',
			repo = root,
			view = 'Status',
		}
		st = {
			root = root,
			buf = buf,
			data = nil,
			generation = 0,
			section_limits = {},
			expanded_diffs = {},
			diff_cache = {},
			vis_level = 2,
		}
		repos[root] = st
		install_keymaps(st)
		api.nvim_create_autocmd('BufWipeout', {
			buffer = buf,
			once = true,
			callback = function()
				if repos[root] == st then
					repos[root] = nil
				end
			end,
		})
	end
	buffer.display(st.buf, opts)
	M.refresh(root, { on_done = opts.on_done })
	return st.buf
end

local function offer_git_init(dir, opts)
	local choices = { 'Cancel', 'Initialize Git repository' }
	vim.ui.select(choices, { prompt = 'Not a Git repository. Initialize here?' }, function(choice)
		if choice ~= 'Initialize Git repository' then
			if opts.on_done then
				opts.on_done(false, 'cancelled')
			end
			return
		end
		-- Use the git CLI instead of git2::Repository::init so init.defaultBranch,
		-- init.templateDir, and repository hooks match the user's Git installation.
		process.run_cli(dir, { 'git', 'init' }, { cwd = dir }, function(res)
			if not res.ok then
				vim.notify('git init failed: ' .. (res.stderr ~= '' and res.stderr or ('exit ' .. res.code)), vim.log.levels.ERROR)
				if opts.on_done then
					opts.on_done(false, res.stderr)
				end
				return
			end
			git_ffi.discover(dir, function(info, err)
				if err or not info then
					vim.notify('Failed to open initialized repository: ' .. tostring(err), vim.log.levels.ERROR)
					if opts.on_done then
						opts.on_done(false, err)
					end
					return
				end
				open_for_root(info.root, opts)
			end)
		end)
	end)
end

---@param opts? { dir?: string, vertical?: boolean, horizontal?: boolean, on_done?: fun(ok: boolean, err?: string) }
function M.open(opts)
	opts = opts or {}
	local dir = target_dir(opts)
	git_ffi.discover(dir, function(info, err)
		if err or not info then
			offer_git_init(dir, opts)
			return
		end
		open_for_root(info.root, opts)
	end)
end

---@param root string
---@return table?
function M.state(root)
	return repos[normalize_dir(root)]
end

return M
