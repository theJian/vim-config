-- Staging, unstaging, and discarding action engine for Better Git.
-- Runs all mutating Git staging, unstaging, and discarding via async `git` CLI
-- argv lists (never shell strings) so directories, deleted descendants,
-- `.gitattributes` filters, CRLF handling, and worktree restoration match Git
-- faithfully, while structured reads use `ffi.git`.
local M = {}

local api = vim.api
local git_ffi = require 'ffi.git'
local panel = require 'lib.panel'
local patch = require 'better_git.patch'
local path_lib = require 'lib.path'
local process = require 'better_git.process'

local function notify(msg, level)
	vim.notify(msg, level or vim.log.levels.INFO)
end

local function refresh_status(st)
	require('better_git.status').refresh(st.root)
end

local function emit_changed(root)
	api.nvim_exec_autocmds('User', {
		pattern = 'BetterGitChanged',
		data = { repo = path_lib.normalize(root) },
	})
end

local WORKTREE_SECTIONS = { untracked = true, unstaged = true, staged = true }

local function section_items(st, sec_id)
	if not WORKTREE_SECTIONS[sec_id] then
		return {}
	end
	return (st.data and st.data[sec_id]) or {}
end

local function find_item(st, sec_id, rel_path, status, old_path)
	local items = section_items(st, sec_id)
	local fallback
	for i = 1, #items do
		local it = items[i]
		if it.path == rel_path then
			if not status or (it.status == status and (old_path == nil or it.old_path == old_path)) then
				return it
			end
			if not fallback then
				fallback = it
			end
		end
	end
	return fallback
end

local function is_in_section(st, sec_id, rel_path)
	return find_item(st, sec_id, rel_path) ~= nil
end

local function is_worktree_section(sec_id)
	return WORKTREE_SECTIONS[sec_id] == true
end

local function whole_file_reason(diff, item)
	if diff then
		if diff.submodule then
			return 'Submodule changes can only be acted on as a whole'
		end
		if diff.binary then
			return 'Binary files can only be acted on as a whole'
		end
		if diff.is_dir then
			return 'Untracked directories can only be acted on as a whole'
		end
		if diff.is_symlink then
			return 'Symlink changes can only be acted on as a whole'
		end
		if diff.mode_only then
			return 'Mode-only changes can only be acted on as a whole'
		end
		if diff.status == 'renamed' and #(diff.hunks or {}) == 0 then
			return 'Pure renames can only be acted on as a whole'
		end
	end
	if item then
		if item.submodule then
			return 'Submodule changes can only be acted on as a whole'
		end
		if item.binary then
			return 'Binary files can only be acted on as a whole'
		end
		if item.status == 'typechange' then
			return 'Symlink/typechange files can only be acted on as a whole'
		end
		if item.status == 'conflict' then
			return 'Conflicted files can only be acted on as a whole'
		end
	end
	return nil
end

local function unique_paths(items, include_old)
	local seen = {}
	local out = {}
	local function add(p)
		if p and p ~= '' and not seen[p] then
			seen[p] = true
			out[#out + 1] = p
		end
	end
	for i = 1, #items do
		local it = items[i]
		if include_old and it.old_path and it.old_path ~= '' then
			add(it.old_path)
		end
		add(it.path)
	end
	return out
end

local function build_args_with_paths(prefix, paths)
	local argv = {}
	for i = 1, #prefix do
		argv[i] = prefix[i]
	end
	argv[#argv + 1] = '--'
	for i = 1, #paths do
		argv[#argv + 1] = paths[i]
	end
	return argv
end

local function file_label(items)
	if #items == 1 then
		return path_lib.display(items[1].path)
	end
	return ('%d files'):format(#items)
end

local function prompt_select(prompt, confirm_label, on_confirm)
	local clean_prompt = prompt:gsub('[\r\n]+', ' ')
	vim.ui.select({ 'Cancel', confirm_label }, { prompt = clean_prompt }, function(choice)
		if choice == confirm_label then
			on_confirm()
		end
	end)
end

local function reload_buffers(root, rel_paths)
	if not rel_paths or #rel_paths == 0 then
		return
	end
	local targets = {}
	for i = 1, #rel_paths do
		local full = path_lib.normalize(root .. '/' .. rel_paths[i])
		targets[full] = true
		local real = vim.uv.fs_realpath(full)
		if real then
			targets[path_lib.normalize(real)] = true
		end
	end
	for _, buf in ipairs(api.nvim_list_bufs()) do
		if api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == '' then
			local name = api.nvim_buf_get_name(buf)
			if name ~= '' then
				local norm = path_lib.normalize(name)
				local real = vim.uv.fs_realpath(name)
				if targets[norm] or (real and targets[path_lib.normalize(real)]) then
					api.nvim_buf_call(buf, function()
						vim.cmd 'silent! checktime'
					end)
				end
			end
		end
	end
end

local function check_unsaved_buffers(root, rel_paths, on_ready)
	local targets = {}
	for i = 1, #rel_paths do
		local full = path_lib.normalize(root .. '/' .. rel_paths[i])
		targets[full] = rel_paths[i]
		local real = vim.uv.fs_realpath(full)
		if real then
			targets[path_lib.normalize(real)] = rel_paths[i]
		end
	end
	local dirty = {}
	local dirty_names = {}
	for _, buf in ipairs(api.nvim_list_bufs()) do
		if api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == '' and vim.bo[buf].modified then
			local name = api.nvim_buf_get_name(buf)
			if name ~= '' then
				local norm = path_lib.normalize(name)
				local real = vim.uv.fs_realpath(name)
				local rel = targets[norm] or (real and targets[path_lib.normalize(real)])
				if rel then
					dirty[#dirty + 1] = buf
					dirty_names[#dirty_names + 1] = rel
				end
			end
		end
	end
	if #dirty == 0 then
		on_ready(false)
		return
	end
	local prompt
	if #dirty == 1 then
		prompt = ('Save modified buffer %s before continuing?'):format(path_lib.display(dirty_names[1]))
	else
		prompt = ('Save %d modified buffers before continuing?'):format(#dirty)
	end
	prompt_select(prompt, 'Save and continue', function()
		local failed = {}
		for i = 1, #dirty do
			local buf = dirty[i]
			if api.nvim_buf_is_valid(buf) then
				pcall(api.nvim_buf_call, buf, function()
					vim.cmd 'silent update'
				end)
				if vim.bo[buf].modified then
					failed[#failed + 1] = dirty_names[i]
				end
			end
		end
		if #failed > 0 then
			local msg
			if #failed == 1 then
				msg = ('Failed to save modified buffer: %s'):format(path_lib.display(failed[1]))
			else
				msg = ('Failed to save %d modified buffers'):format(#failed)
			end
			notify(msg, vim.log.levels.ERROR)
			return
		end
		on_ready(true)
	end)
end

local function has_conflict_markers(full_path)
	local f = io.open(full_path, 'rb')
	if not f then
		return false
	end
	local found = false
	for line in f:lines() do
		if line:match '^<<<<<<<' or line:match '^=======\r?$' or line:match '^>>>>>>>' then
			found = true
			break
		end
	end
	f:close()
	return found
end

local function check_conflict_markers(root, items, on_ready)
	local flagged = {}
	for i = 1, #items do
		local it = items[i]
		if it.status == 'conflict' and has_conflict_markers(root .. '/' .. it.path) then
			flagged[#flagged + 1] = it
		end
	end
	if #flagged == 0 then
		on_ready()
		return
	end
	local prompt
	if #flagged == 1 then
		prompt = ('%s still has conflict markers. Stage anyway?'):format(path_lib.display(flagged[1].path))
	else
		prompt = ('%d files still have conflict markers. Stage anyway?'):format(#flagged)
	end
	prompt_select(prompt, 'Stage anyway', on_ready)
end

local function build_cursor_fallback(st, target)
	local ids = {}
	if target.kind == 'partial' then
		local sec_id = target.section_id
		local dkey = target.diff_key
		local diff = st.diff_cache and st.diff_cache[dkey]
		local hunks = diff and diff.hunks or {}
		local first_h = target.hunk_index
		local last_h = target.hunk_index
		if target.selected_lines then
			for h_idx in pairs(target.selected_lines) do
				if not first_h or h_idx < first_h then
					first_h = h_idx
				end
				if not last_h or h_idx > last_h then
					last_h = h_idx
				end
			end
		end
		first_h = first_h or 1
		last_h = last_h or first_h
		-- Hunk node IDs are 1-based positional; when `first_h` disappears,
		-- the next surviving hunk shifts down to `first_h`.
		ids[#ids + 1] = ('hunk:%s:%d'):format(dkey, first_h)
		if last_h ~= first_h then
			ids[#ids + 1] = ('hunk:%s:%d'):format(dkey, last_h)
		end
		for h_idx = last_h + 1, #hunks do
			ids[#ids + 1] = ('hunk:%s:%d'):format(dkey, h_idx)
		end
		for h_idx = 1, math.min(first_h - 1, #hunks) do
			ids[#ids + 1] = ('hunk:%s:%d'):format(dkey, h_idx)
		end
		local items = section_items(st, sec_id)
		local file_pos
		for i = 1, #items do
			if items[i].path == target.path then
				file_pos = i
				break
			end
		end
		if file_pos then
			for i = file_pos + 1, #items do
				ids[#ids + 1] = ('file:%s:%s'):format(sec_id, items[i].path)
			end
			for i = 1, file_pos - 1 do
				ids[#ids + 1] = ('file:%s:%s'):format(sec_id, items[i].path)
			end
		end
		ids[#ids + 1] = 'sec:' .. sec_id
		return ids
	end

	if target.kind == 'files' then
		local sec_id = target.section_id
		local removed = {}
		local items = target.items or {}
		for i = 1, #items do
			local it = items[i]
			removed[(it.section_id or sec_id) .. ':' .. it.path] = true
		end
		local sec_list = section_items(st, sec_id)
		local last_idx = 0
		for i = 1, #sec_list do
			if removed[sec_id .. ':' .. sec_list[i].path] then
				last_idx = i
			end
		end
		for i = last_idx + 1, #sec_list do
			if not removed[sec_id .. ':' .. sec_list[i].path] then
				ids[#ids + 1] = ('file:%s:%s'):format(sec_id, sec_list[i].path)
			end
		end
		for i = 1, last_idx - 1 do
			if not removed[sec_id .. ':' .. sec_list[i].path] then
				ids[#ids + 1] = ('file:%s:%s'):format(sec_id, sec_list[i].path)
			end
		end
		ids[#ids + 1] = 'sec:' .. sec_id
	end

	for _, sid in ipairs { 'untracked', 'unstaged', 'staged' } do
		if sid ~= target.section_id then
			ids[#ids + 1] = 'sec:' .. sid
		end
	end
	return ids
end

local function read_range(st, opts)
	if opts and opts.visual_range then
		local r = opts.visual_range
		local l1, l2 = math.min(r[1], r[2]), math.max(r[1], r[2])
		return l1, l2, true
	end
	local mode = api.nvim_get_mode().mode
	if mode:match '^[vV\22]' then
		local a = vim.fn.line 'v'
		local b = vim.fn.line '.'
		local l1, l2 = math.min(a, b), math.max(a, b)
		-- Exit visual mode automatically so the user never has to press <Esc>.
		api.nvim_feedkeys(vim.keycode '<Esc>', 'nx', false)
		return l1, l2, true
	end
	local win = api.nvim_get_current_win()
	if api.nvim_win_get_buf(win) ~= st.buf then
		return nil, nil, false
	end
	local cur = api.nvim_win_get_cursor(win)[1]
	return cur, cur, false
end

local function resolve_target(st, action, l1, l2, is_visual)
	local pstate = panel.state(st.buf)
	if not pstate then
		return nil, nil
	end
	local line_nodes = pstate.line_nodes or {}

	if not is_visual then
		local node = line_nodes[l1]
		if not node then
			return nil, nil
		end
		if node.kind == 'section' then
			if not is_worktree_section(node.section_id) then
				return nil, 'Nothing to ' .. action .. ' in this section'
			end
			if action == 'stage' and node.section_id == 'staged' then
				return nil, 'Already staged'
			end
			if action == 'unstage' and node.section_id ~= 'staged' then
				return nil, 'Nothing to unstage in this section'
			end
			local items = section_items(st, node.section_id)
			local tagged = {}
			for i = 1, #items do
				tagged[i] = vim.tbl_extend('force', {}, items[i], { section_id = node.section_id })
			end
			return {
				kind = 'section',
				section_id = node.section_id,
				items = tagged,
				untracked_items = node.section_id == 'untracked' and tagged or {},
				unstaged_items = node.section_id == 'unstaged' and tagged or {},
				staged_items = node.section_id == 'staged' and tagged or {},
			},
				nil
		end
		if node.kind == 'file' then
			if not is_worktree_section(node.section_id) then
				return nil, 'Nothing to ' .. action .. ' here'
			end
			if action == 'stage' and node.section_id == 'staged' then
				return nil, 'Already staged'
			end
			if action == 'unstage' and node.section_id ~= 'staged' then
				return nil, 'Not staged'
			end
			local item = find_item(st, node.section_id, node.path, node.status, node.old_path)
			if not item then
				return nil, 'Item is no longer present; refresh status'
			end
			local tagged = vim.tbl_extend('force', {}, item, { section_id = node.section_id })
			return {
				kind = 'files',
				section_id = node.section_id,
				items = { tagged },
				untracked_items = node.section_id == 'untracked' and { tagged } or {},
				unstaged_items = node.section_id == 'unstaged' and { tagged } or {},
				staged_items = node.section_id == 'staged' and { tagged } or {},
			},
				nil
		end
		if node.kind == 'diff_meta' then
			return nil, node.whole_file_reason or 'This item can only be acted on as a whole'
		end
		if node.kind == 'hunk' or node.kind == 'diff_line' then
			if action == 'stage' and node.section_id == 'staged' then
				return nil, 'Already staged'
			end
			if action == 'unstage' and node.section_id ~= 'staged' then
				return nil, 'Not staged'
			end
			local item = find_item(st, node.section_id, node.path, node.status, node.old_path)
			local dkey = node.diff_key or (node.section_id .. ':' .. node.path)
			local diff = st.diff_cache and st.diff_cache[dkey]
			local reason = whole_file_reason(diff, item)
			if reason then
				return nil, reason
			end
			return {
				kind = 'partial',
				section_id = node.section_id,
				path = node.path,
				old_path = node.old_path,
				diff_key = dkey,
				hunk_index = node.hunk_index,
				staged = node.section_id == 'staged',
				untracked = node.section_id == 'untracked',
				item = item,
			},
				nil
		end
		return nil, nil
	end

	-- Visual selection: check if it covers diff lines inside a single file.
	local has_diff = false
	local has_non_diff = false
	local diff_sec, diff_path, diff_old_path, diff_key
	local single_file_diff = true
	local selected_lines = {}
	local selected_count = 0
	local meta_reason

	local files_seen = {}
	local untracked_items = {}
	local unstaged_items = {}
	local staged_items = {}
	local all_files = {}
	local has_staged, has_unstaged, has_untracked = false, false, false
	local crossed_sections = {}
	local bad_section = false

	for l = l1, l2 do
		local node = line_nodes[l]
		if node then
			if node.kind == 'diff_line' or node.kind == 'hunk' or node.kind == 'diff_meta' then
				has_diff = true
				if not diff_sec then
					diff_sec = node.section_id
					diff_path = node.path
					diff_old_path = node.old_path
					diff_key = node.diff_key or (node.section_id .. ':' .. node.path)
				elseif diff_sec ~= node.section_id or diff_path ~= node.path then
					single_file_diff = false
				end
				if node.kind == 'diff_meta' then
					meta_reason = node.whole_file_reason or 'This item can only be acted on as a whole'
				elseif node.kind == 'diff_line' and (node.origin == '+' or node.origin == '-') then
					local h_idx = node.hunk_index
					local l_idx = node.line_index
					if h_idx and l_idx then
						if not selected_lines[h_idx] then
							selected_lines[h_idx] = {}
						end
						if not selected_lines[h_idx][l_idx] then
							selected_lines[h_idx][l_idx] = true
							selected_count = selected_count + 1
						end
					end
				end
			elseif node.kind == 'file' then
				has_non_diff = true
				if not is_worktree_section(node.section_id) then
					bad_section = true
				else
					local key = node.section_id .. ':' .. (node.status or '') .. ':' .. (node.old_path or '') .. ':' .. node.path
					if not files_seen[key] then
						files_seen[key] = true
						local item = find_item(st, node.section_id, node.path, node.status, node.old_path)
						if item then
							local tagged = vim.tbl_extend('force', {}, item, { section_id = node.section_id })
							all_files[#all_files + 1] = tagged
							if node.section_id == 'untracked' then
								has_untracked = true
								untracked_items[#untracked_items + 1] = tagged
							elseif node.section_id == 'unstaged' then
								has_unstaged = true
								unstaged_items[#unstaged_items + 1] = tagged
							elseif node.section_id == 'staged' then
								has_staged = true
								staged_items[#staged_items + 1] = tagged
							end
						end
					end
				end
			elseif node.kind == 'section' then
				if not is_worktree_section(node.section_id) then
					bad_section = true
				else
					crossed_sections[node.section_id] = true
					if node.section_id == 'untracked' then
						has_untracked = true
					elseif node.section_id == 'unstaged' then
						has_unstaged = true
					elseif node.section_id == 'staged' then
						has_staged = true
					end
				end
			else
				bad_section = true
			end
		end
	end

	-- Single-file partial line selection (even across multiple hunks).
	if has_diff and single_file_diff and not (has_non_diff and #all_files > 1) then
		if bad_section then
			return nil, 'Incompatible selection'
		end
		for sec_id in pairs(crossed_sections) do
			if sec_id ~= diff_sec then
				return nil, 'Incompatible selection spanning multiple sections'
			end
		end
		if has_non_diff and #all_files == 1 then
			if all_files[1].section_id ~= diff_sec or all_files[1].path ~= diff_path then
				return nil, 'Incompatible selection spanning multiple files'
			end
		end
		if meta_reason then
			return nil, meta_reason
		end
		if action == 'stage' and diff_sec == 'staged' then
			return nil, 'Already staged'
		end
		if action == 'unstage' and diff_sec ~= 'staged' then
			return nil, 'Not staged'
		end
		local item = find_item(st, diff_sec, diff_path)
		local diff = st.diff_cache and st.diff_cache[diff_key]
		local reason = whole_file_reason(diff, item)
		if reason then
			return nil, reason
		end
		if selected_count == 0 then
			return nil, 'No changed lines selected'
		end
		return {
			kind = 'partial',
			section_id = diff_sec,
			path = diff_path,
			old_path = diff_old_path,
			diff_key = diff_key,
			selected_lines = selected_lines,
			selected_count = selected_count,
			staged = diff_sec == 'staged',
			untracked = diff_sec == 'untracked',
			item = item,
		},
			nil
	end

	if has_diff and not single_file_diff then
		return nil, 'Line selection must stay within a single file'
	end
	if bad_section or #all_files == 0 then
		return nil, 'Incompatible selection'
	end
	if has_staged and (has_unstaged or has_untracked) then
		return nil, 'Cannot mix Staged changes with Unstaged/Untracked files'
	end
	if action == 'stage' and has_staged then
		return nil, 'Already staged'
	end
	if action == 'unstage' and not has_staged then
		return nil, 'Selected files are not staged'
	end

	local primary_sec = has_staged and 'staged' or (has_unstaged and 'unstaged' or 'untracked')
	return {
		kind = 'files',
		section_id = primary_sec,
		items = all_files,
		untracked_items = untracked_items,
		unstaged_items = unstaged_items,
		staged_items = staged_items,
	},
		nil
end

local function encode_pathspecs(paths)
	return table.concat(paths, '\0') .. '\0'
end

local function run_cli_action(st, argv, opts, action_name, on_done)
	process.run_cli(st.root, argv, opts, function(res)
		if not res.ok then
			notify(process.format_error(action_name, res), vim.log.levels.ERROR)
		end
		if on_done then
			on_done(res.ok, res)
		end
	end)
end

local function stage_paths_cli(st, paths, label, action_name, opts, on_done)
	if #paths == 0 then
		if on_done then
			on_done(true)
		end
		return
	end
	-- A single `git --literal-pathspecs add -A --pathspec-from-file=- --pathspec-file-nul`
	-- handles huge path lists, directories (including deleted descendants),
	-- `-`-prefixed and glob-metacharacter paths, `.gitignore`, `.gitattributes`
	-- filters, and CRLF faithfully in one process.
	run_cli_action(
		st,
		{ 'git', '--literal-pathspecs', 'add', '-A', '--pathspec-from-file=-', '--pathspec-file-nul' },
		{
			stdin = encode_pathspecs(paths),
			text = false,
			label = label,
			notify = opts and opts.notify,
		},
		action_name,
		on_done
	)
end

local function unstage_paths_cli(st, paths, label, action_name, opts, on_done)
	if #paths == 0 then
		if on_done then
			on_done(true)
		end
		return
	end
	-- A single `git --literal-pathspecs reset -q --pathspec-from-file=- --pathspec-file-nul`
	-- handles huge path lists, renames, directories, and both committed and
	-- unborn branches in one process.
	run_cli_action(
		st,
		{ 'git', '--literal-pathspecs', 'reset', '-q', '--pathspec-from-file=-', '--pathspec-file-nul' },
		{
			stdin = encode_pathspecs(paths),
			text = false,
			label = label,
			notify = opts and opts.notify,
		},
		action_name,
		on_done
	)
end

local function checkout_paths_cli(st, ref, paths, label, action_name, opts, on_done)
	if #paths == 0 then
		if on_done then
			on_done(true)
		end
		return
	end
	-- Use `git --literal-pathspecs checkout [ref] --pathspec-from-file=- --pathspec-file-nul`
	-- so glob metacharacters, `-`-prefixed paths, huge path lists, `.gitattributes`
	-- filters, and CRLF handling match Git faithfully without reverting unrelated files.
	local argv = { 'git', '--literal-pathspecs', 'checkout' }
	if ref and ref ~= '' then
		argv[#argv + 1] = ref
	end
	argv[#argv + 1] = '--pathspec-from-file=-'
	argv[#argv + 1] = '--pathspec-file-nul'
	run_cli_action(
		st,
		argv,
		{
			stdin = encode_pathspecs(paths),
			text = false,
			label = label,
			notify = opts and opts.notify,
		},
		action_name,
		on_done
	)
end

local function apply_patch_cli(st, argv, patch_bytes, label, action_name, opts, on_done)
	-- Use git apply via argv+stdin (text = false) so .gitattributes filters,
	-- exact CRLF bytes, and Git patch semantics match the user's Git install.
	process.run_cli(st.root, argv, {
		stdin = patch_bytes,
		text = false,
		label = label,
		notify = opts and opts.notify,
	}, function(res)
		if not res.ok then
			notify(process.format_error(action_name, res), vim.log.levels.ERROR)
			if opts and opts.notify == false then
				refresh_status(st)
			end
		end
		if on_done then
			on_done(res.ok, res)
		end
	end)
end

local function apply_discard_staged_mixed(st, patch_bytes, label, opts, on_done)
	local should_notify = not opts or opts.notify ~= false
	-- git apply --index rejects files whose worktree differs from the index.
	-- Pre-check both index and worktree before mutating either so overlapping
	-- unstaged edits fail cleanly with zero partial corruption.
	process.run_cli(
		st.root,
		{ 'git', 'apply', '--reverse', '--cached', '--check', '--unidiff-zero', '-' },
		{ stdin = patch_bytes, text = false, label = label .. ' (check index)', notify = false },
		function(chk_idx)
			if not chk_idx.ok then
				notify(process.format_error('Discard staged', chk_idx), vim.log.levels.ERROR)
				if should_notify then
					refresh_status(st)
				end
				on_done(false)
				return
			end
			process.run_cli(
				st.root,
				{ 'git', 'apply', '--reverse', '--check', '--unidiff-zero', '-' },
				{ stdin = patch_bytes, text = false, label = label .. ' (check worktree)', notify = false },
				function(chk_wt)
					if not chk_wt.ok then
						notify(process.format_error('Discard staged', chk_wt), vim.log.levels.ERROR)
						if should_notify then
							refresh_status(st)
						end
						on_done(false)
						return
					end
					process.run_cli(
						st.root,
						{ 'git', 'apply', '--reverse', '--cached', '--unidiff-zero', '-' },
						{ stdin = patch_bytes, text = false, label = label .. ' (index)', notify = false },
						function(res_idx)
							if not res_idx.ok then
								notify(process.format_error('Discard staged', res_idx), vim.log.levels.ERROR)
								if should_notify then
									refresh_status(st)
								end
								on_done(false)
								return
							end
							process.run_cli(
								st.root,
								{ 'git', 'apply', '--reverse', '--unidiff-zero', '-' },
								{ stdin = patch_bytes, text = false, label = label .. ' (worktree)', notify = should_notify },
								function(res_wt)
									if not res_wt.ok then
										notify(process.format_error('Discard staged', res_wt), vim.log.levels.ERROR)
									end
									on_done(res_wt.ok)
								end
							)
						end
					)
				end
			)
		end
	)
end

local function execute_partial(st, action, target)
	local diff = st.diff_cache and st.diff_cache[target.diff_key]
	if not diff then
		notify('Diff is not loaded; press <Tab> to expand first', vim.log.levels.WARN)
		return
	end
	local reason = whole_file_reason(diff, target.item)
	if reason then
		notify(reason, vim.log.levels.WARN)
		return
	end
	local direction
	if action == 'stage' then
		direction = 'stage'
	elseif action == 'unstage' then
		direction = 'unstage'
	elseif target.staged then
		direction = 'discard_staged'
	else
		direction = 'discard_unstaged'
	end
	local patch_opts = {
		direction = direction,
		hunk_index = target.hunk_index,
		selected_lines = target.selected_lines,
	}
	local patch_bytes, perr = patch.build(diff, patch_opts)
	if not patch_bytes then
		notify(perr or 'No changed lines selected', vim.log.levels.INFO)
		return
	end
	local function proceed()
		if st.set_cursor_fallback then
			st.set_cursor_fallback(build_cursor_fallback(st, target))
		end
		local label = ('git apply (%s) %s'):format(direction, target.path)
		if direction == 'stage' then
			apply_patch_cli(st, { 'git', 'apply', '--cached', '--unidiff-zero', '-' }, patch_bytes, label, 'Stage', {})
		elseif direction == 'unstage' then
			apply_patch_cli(
				st,
				{ 'git', 'apply', '--cached', '--reverse', '--unidiff-zero', '-' },
				patch_bytes,
				label,
				'Unstage',
				{}
			)
		elseif direction == 'discard_unstaged' then
			apply_patch_cli(
				st,
				{ 'git', 'apply', '--reverse', '--unidiff-zero', '-' },
				patch_bytes,
				label,
				'Discard',
				{},
				function(ok)
					if ok then
						reload_buffers(st.root, { target.path })
					end
				end
			)
		else
			local has_unstaged = is_in_section(st, 'unstaged', target.path)
			local done = function(ok)
				if ok then
					reload_buffers(st.root, { target.path })
				end
			end
			if has_unstaged then
				apply_discard_staged_mixed(st, patch_bytes, label, { notify = true }, done)
			else
				apply_patch_cli(
					st,
					{ 'git', 'apply', '--reverse', '--index', '--unidiff-zero', '-' },
					patch_bytes,
					label,
					'Discard staged',
					{},
					done
				)
			end
		end
	end

	check_unsaved_buffers(st.root, { target.path }, function(saved_any)
		if saved_any and direction ~= 'unstage' then
			refresh_status(st)
			notify('Saved modified buffer; status refreshed — retry on the updated diff', vim.log.levels.INFO)
			return
		end
		if action == 'discard' then
			local n = patch.count_selected_changes(diff, patch_opts)
			local prompt = ('Discard %d changed line(s) in %s?'):format(n, path_lib.display(target.path))
			prompt_select(prompt, 'Discard lines', proceed)
		else
			proceed()
		end
	end)
end

local function delete_untracked_items(st, items, opts, on_done)
	if type(opts) == 'function' then
		on_done = opts
		opts = {}
	end
	opts = opts or {}
	local should_notify = opts.notify ~= false
	if #items == 0 then
		if on_done then
			on_done(true)
		end
		return
	end
	local start_ns = vim.uv.hrtime()
	local errors = {}
	local deleted = {}
	for i = 1, #items do
		local rel = items[i].path
		local full = st.root .. '/' .. rel
		local rc = vim.fn.delete(full, 'rf')
		if rc ~= 0 then
			errors[#errors + 1] = rel
		else
			deleted[#deleted + 1] = rel
		end
	end
	local duration_ms = (vim.uv.hrtime() - start_ns) / 1e6
	local label = 'delete untracked ' .. file_label(items)
	if #errors > 0 then
		local err = 'failed to delete: ' .. table.concat(errors, ', ')
		process.record_native(st.root, label, {
			ok = false,
			duration_ms = duration_ms,
			error = err,
			notify = should_notify,
		})
		notify(process.format_error('Discard', { error = err }), vim.log.levels.ERROR)
		if on_done then
			on_done(false)
		end
		return
	end
	process.record_native(st.root, label, {
		ok = true,
		duration_ms = duration_ms,
		output = 'deleted ' .. table.concat(deleted, ', '),
		notify = should_notify,
	})
	reload_buffers(st.root, deleted)
	if on_done then
		on_done(true)
	end
end

local function discard_unstaged_items(st, items, opts, on_done)
	if type(opts) == 'function' then
		on_done = opts
		opts = {}
	end
	opts = opts or {}
	local should_notify = opts.notify ~= false
	if #items == 0 then
		if on_done then
			on_done(true)
		end
		return
	end
	local normal_paths = {}
	local conflict_paths = {}
	local reload_paths = {}
	local extra_items = {}
	for i = 1, #items do
		local it = items[i]
		reload_paths[#reload_paths + 1] = it.path
		if it.status == 'conflict' then
			conflict_paths[#conflict_paths + 1] = it.path
		elseif it.status == 'renamed' and it.old_path and it.old_path ~= '' then
			normal_paths[#normal_paths + 1] = it.old_path
			reload_paths[#reload_paths + 1] = it.old_path
			extra_items[#extra_items + 1] = { path = it.path }
		else
			normal_paths[#normal_paths + 1] = it.path
		end
	end

	local function finish(ok)
		if ok then
			if #extra_items > 0 then
				delete_untracked_items(st, extra_items, { notify = false }, function(ok_del)
					reload_buffers(st.root, reload_paths)
					if should_notify then
						emit_changed(st.root)
					end
					if on_done then
						on_done(ok_del)
					end
				end)
				return
			end
			reload_buffers(st.root, reload_paths)
		end
		if should_notify then
			emit_changed(st.root)
		end
		if on_done then
			on_done(ok)
		end
	end

	local function run_conflicts()
		if #conflict_paths == 0 then
			finish(true)
			return
		end
		-- Use git --literal-pathspecs checkout -m via argv so conflict stages
		-- are restored cleanly matching Git's native index/worktree handling.
		local argv = build_args_with_paths({ 'git', '--literal-pathspecs', 'checkout', '-m' }, conflict_paths)
		process.run_cli(st.root, argv, { notify = false }, function(res)
			if not res.ok then
				notify(process.format_error('Discard conflict', res), vim.log.levels.ERROR)
			end
			finish(res.ok)
		end)
	end

	if #normal_paths == 0 then
		run_conflicts()
		return
	end
	checkout_paths_cli(st, nil, normal_paths, 'git checkout ' .. file_label(items), 'Discard', { notify = false }, function(ok)
		if not ok then
			finish(false)
			return
		end
		run_conflicts()
	end)
end

local function discard_staged_items(st, items, on_done)
	if #items == 0 then
		on_done(true)
		return
	end
	local mixed = {}
	local new_items = {}
	local renamed_items = {}
	local head_items = {}
	local head_paths = {}
	local reload_paths = {}
	local mutated = false

	for i = 1, #items do
		local it = items[i]
		reload_paths[#reload_paths + 1] = it.path
		if it.old_path and it.old_path ~= '' then
			reload_paths[#reload_paths + 1] = it.old_path
		end
		if is_in_section(st, 'unstaged', it.path) then
			mixed[#mixed + 1] = it
		elseif it.status == 'new' then
			new_items[#new_items + 1] = it
		elseif it.status == 'renamed' and it.old_path and it.old_path ~= '' then
			renamed_items[#renamed_items + 1] = it
		else
			head_items[#head_items + 1] = it
			head_paths[#head_paths + 1] = it.path
		end
	end

	local function finish(ok)
		if ok or mutated then
			reload_buffers(st.root, reload_paths)
		end
		emit_changed(st.root)
		on_done(ok)
	end

	local function step_mixed(idx)
		if idx > #mixed then
			finish(true)
			return
		end
		local it = mixed[idx]
		git_ffi.diff_file(
			st.root,
			{ path = it.path, old_path = it.old_path, staged = true, context_lines = 3, max_bytes = 0 },
			function(diff, err)
				if err or not diff then
					notify(process.format_error('Discard staged', { error = err or 'diff failed' }), vim.log.levels.ERROR)
					step_mixed(idx + 1)
					return
				end
				local patch_bytes, perr = patch.build(diff, { direction = 'discard_staged', whole_file = true })
				if not patch_bytes then
					notify(perr or 'Cannot reverse staged diff for ' .. it.path, vim.log.levels.WARN)
					step_mixed(idx + 1)
					return
				end
				apply_discard_staged_mixed(
					st,
					patch_bytes,
					'git apply (discard_staged) ' .. it.path,
					{ notify = false },
					function(ok_mix)
						if ok_mix then
							mutated = true
						end
						step_mixed(idx + 1)
					end
				)
			end
		)
	end

	local function step_new()
		if #new_items == 0 then
			step_mixed(1)
			return
		end
		local paths = unique_paths(new_items, false)
		unstage_paths_cli(st, paths, 'git reset ' .. file_label(new_items), 'Discard staged', { notify = false }, function(ok)
			if not ok then
				finish(false)
				return
			end
			mutated = true
			delete_untracked_items(st, new_items, { notify = false }, function(ok_del)
				if not ok_del then
					finish(false)
					return
				end
				step_mixed(1)
			end)
		end)
	end

	local function step_renamed()
		if #renamed_items == 0 then
			step_new()
			return
		end
		local old_paths = {}
		local new_paths = {}
		for i = 1, #renamed_items do
			old_paths[#old_paths + 1] = renamed_items[i].old_path
			new_paths[#new_paths + 1] = renamed_items[i].path
		end
		checkout_paths_cli(
			st,
			'HEAD',
			old_paths,
			'git checkout HEAD (rename source)',
			'Discard rename',
			{ notify = false },
			function(ok_src)
				if not ok_src then
					finish(false)
					return
				end
				mutated = true
				unstage_paths_cli(st, new_paths, 'git reset rename target(s)', 'Discard rename', { notify = false }, function(ok)
					if not ok then
						finish(false)
						return
					end
					-- Check which rename destinations remain tracked in the index
					-- (e.g. `git mv -f a b` over an existing tracked file) so we
					-- restore them from HEAD instead of deleting them.
					local ls_argv = build_args_with_paths({ 'git', '--literal-pathspecs', 'ls-files', '-z' }, new_paths)
					vim.system(
						ls_argv,
						{ cwd = st.root, text = false },
						vim.schedule_wrap(function(ls_res)
							if ls_res.code ~= 0 then
								notify(process.format_error('Discard rename', ls_res), vim.log.levels.ERROR)
								finish(false)
								return
							end
							local tracked_set = {}
							local stdout = ls_res.stdout or ''
							if stdout ~= '' then
								local parts = vim.split(stdout, '\0', { plain = true })
								for i = 1, #parts do
									if parts[i] ~= '' then
										tracked_set[parts[i]] = true
									end
								end
							end
							local tracked_new = {}
							local untracked_new = {}
							for i = 1, #renamed_items do
								local it = renamed_items[i]
								if tracked_set[it.path] then
									tracked_new[#tracked_new + 1] = it.path
								else
									untracked_new[#untracked_new + 1] = it
								end
							end
							local function after_restore()
								if #untracked_new == 0 then
									step_new()
									return
								end
								delete_untracked_items(st, untracked_new, { notify = false }, function(ok_del)
									if not ok_del then
										finish(false)
										return
									end
									step_new()
								end)
							end
							if #tracked_new == 0 then
								after_restore()
								return
							end
							checkout_paths_cli(
								st,
								nil,
								tracked_new,
								'git checkout (restore overwritten rename target)',
								'Discard rename',
								{ notify = false },
								function(ok_rest)
									if not ok_rest then
										finish(false)
										return
									end
									after_restore()
								end
							)
						end)
					)
				end)
			end
		)
	end

	if #head_paths == 0 then
		step_renamed()
		return
	end
	checkout_paths_cli(
		st,
		'HEAD',
		head_paths,
		'git checkout HEAD ' .. file_label(head_items),
		'Discard staged',
		{ notify = false },
		function(ok)
			if not ok then
				finish(false)
				return
			end
			mutated = true
			step_renamed()
		end
	)
end

local function execute_files(st, action, target)
	local items = target.items or {}
	if #items == 0 then
		return
	end
	local all_paths = unique_paths(items, true)

	check_unsaved_buffers(st.root, all_paths, function()
		if action == 'stage' then
			check_conflict_markers(st.root, items, function()
				if st.set_cursor_fallback then
					st.set_cursor_fallback(build_cursor_fallback(st, target))
				end
				stage_paths_cli(st, all_paths, 'git add ' .. file_label(items), 'Stage', {})
			end)
			return
		end

		if action == 'unstage' then
			if st.set_cursor_fallback then
				st.set_cursor_fallback(build_cursor_fallback(st, target))
			end
			unstage_paths_cli(st, all_paths, 'git reset ' .. file_label(items), 'Unstage', {})
			return
		end

		-- Discard always confirms with a single-line prompt and Cancel first.
		local prompt
		if target.section_id == 'untracked' and #target.unstaged_items == 0 then
			prompt = ('Delete untracked %s?'):format(file_label(items))
		elseif target.section_id == 'staged' then
			prompt = ('Discard staged changes in %s (index and worktree)?'):format(file_label(items))
		else
			prompt = ('Discard changes in %s?'):format(file_label(items))
		end
		local btn = (target.section_id == 'untracked' and #target.unstaged_items == 0) and 'Delete untracked'
			or 'Discard changes'
		prompt_select(prompt, btn, function()
			if st.set_cursor_fallback then
				st.set_cursor_fallback(build_cursor_fallback(st, target))
			end
			if #target.staged_items > 0 then
				discard_staged_items(st, target.staged_items, function() end)
				return
			end
			local has_unstaged = #(target.unstaged_items or {}) > 0
			local has_untracked = #(target.untracked_items or {}) > 0
			if has_unstaged and has_untracked then
				discard_unstaged_items(st, target.unstaged_items, { notify = false }, function(ok)
					if not ok then
						emit_changed(st.root)
						return
					end
					delete_untracked_items(st, target.untracked_items, {}, function() end)
				end)
			elseif has_unstaged then
				discard_unstaged_items(st, target.unstaged_items, {}, function() end)
			else
				delete_untracked_items(st, target.untracked_items or {}, {}, function() end)
			end
		end)
	end)
end

local function run_action(st, action, opts)
	local l1, l2, is_visual = read_range(st, opts)
	if not l1 then
		return
	end
	local target, err = resolve_target(st, action, l1, l2, is_visual)
	if err then
		notify(err, vim.log.levels.WARN)
		return
	end
	if not target then
		return
	end
	if target.kind == 'partial' then
		execute_partial(st, action, target)
	else
		execute_files(st, action, target)
	end
end

function M.stage(st, opts)
	run_action(st, 'stage', opts)
end

function M.unstage(st, opts)
	run_action(st, 'unstage', opts)
end

function M.discard(st, opts)
	run_action(st, 'discard', opts)
end

function M.stage_all(st)
	local untracked = section_items(st, 'untracked')
	local unstaged = section_items(st, 'unstaged')
	local all_items = {}
	for i = 1, #untracked do
		all_items[#all_items + 1] = untracked[i]
	end
	for i = 1, #unstaged do
		all_items[#all_items + 1] = unstaged[i]
	end
	if #all_items == 0 then
		notify('Nothing to stage', vim.log.levels.INFO)
		return
	end
	local paths = unique_paths(all_items, true)
	check_unsaved_buffers(st.root, paths, function()
		check_conflict_markers(st.root, unstaged, function()
			if st.set_cursor_fallback then
				st.set_cursor_fallback { 'sec:staged', 'sec:unstaged', 'sec:untracked' }
			end
			-- Use `git add -A` so directories, deletions, `.gitignore`, and filters match Git.
			run_cli_action(st, { 'git', 'add', '-A' }, { label = 'git add -A' }, 'Stage all')
		end)
	end)
end

function M.unstage_all(st)
	local staged = section_items(st, 'staged')
	if #staged == 0 then
		notify('Nothing to unstage', vim.log.levels.INFO)
		return
	end
	local paths = unique_paths(staged, true)
	check_unsaved_buffers(st.root, paths, function()
		if st.set_cursor_fallback then
			st.set_cursor_fallback { 'sec:unstaged', 'sec:untracked', 'sec:staged' }
		end
		-- Use `git reset -q` to unstage everything on both committed and unborn branches.
		run_cli_action(st, { 'git', 'reset', '-q' }, { label = 'git reset -q' }, 'Unstage all')
	end)
end

---Declarative Status buffer action entries for staging, unstaging, and discarding.
---@param st table Status state
---@return table[]
function M.actions(st)
	return {
		{
			lhs = 's',
			mode = { 'n', 'x' },
			rhs = function()
				M.stage(st)
			end,
			desc = 'Stage',
			group = 'Actions',
			target = 'item',
		},
		{
			lhs = 'u',
			mode = { 'n', 'x' },
			rhs = function()
				M.unstage(st)
			end,
			desc = 'Unstage',
			group = 'Actions',
			target = 'item',
		},
		{
			lhs = 'x',
			mode = { 'n', 'x' },
			rhs = function()
				M.discard(st)
			end,
			desc = 'Discard',
			group = 'Actions',
			target = 'item',
		},
		{
			lhs = 'S',
			rhs = function()
				M.stage_all(st)
			end,
			desc = 'Stage all',
			group = 'Actions',
		},
		{
			lhs = 'U',
			rhs = function()
				M.unstage_all(st)
			end,
			desc = 'Unstage all',
			group = 'Actions',
		},
	}
end

return M
