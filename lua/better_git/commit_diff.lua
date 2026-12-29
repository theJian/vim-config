-- Read-only, foldable staged-diff companion panel (`bettergit://<repo>/CommitDiff`)
-- shown beside the commit message editor for `cc`, `ca`, and `cs`.
-- Reuses `lib.panel`, `better_git.keymaps`, `better_git.help`, and structured
-- diffs from `ffi.git` so appearance and folding match the Status buffer.
local M = {}

local api = vim.api
local git_ffi = require 'ffi.git'
local help = require 'better_git.help'
local keymaps = require 'better_git.keymaps'
local panel = require 'lib.panel'
local path_lib = require 'lib.path'

local MAX_DIFF_BYTES = 256 * 1024
local MAX_INITIAL_DIFFS = 20

local function badge_info(item)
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

local function render_diff_body(lines, hls, nodes, diff, item)
	local key = 'staged:' .. item.path
	local function add_meta(text, hl)
		local lno = #lines + 1
		lines[lno] = text
		hls[#hls + 1] = { lno - 1, 0, #text, hl }
		nodes[#nodes + 1] = {
			id = 'cdiff:meta:' .. key,
			kind = 'diff_meta',
			level = 3,
			start_line = lno,
			end_line = lno,
			foldable = false,
			yank = item.path,
		}
	end

	if diff.submodule then
		add_meta('    (submodule)', 'BetterGitMuted')
		return
	end
	if diff.is_symlink then
		add_meta('    (symlink)', 'BetterGitMuted')
		return
	end
	if diff.binary then
		add_meta('    (binary file changed)', 'BetterGitFileBinary')
		return
	end
	if diff.mode_only then
		add_meta(('    (mode changed %06o -> %06o)'):format(diff.old_mode or 0, diff.new_mode or 0), 'BetterGitMuted')
		return
	end
	local hunks = diff.hunks or {}
	if #hunks == 0 then
		add_meta(item.status == 'renamed' and '    (renamed without textual changes)' or '    (no textual diff)', 'BetterGitMuted')
		return
	end

	for h_idx, hunk in ipairs(hunks) do
		local hline = #lines + 1
		local htext = '    ' .. path_lib.display(hunk.header or '@@')
		lines[hline] = htext
		hls[#hls + 1] = { hline - 1, 4, #htext, 'BetterGitDiffHunkHeader' }
		local h_lines = hunk.lines or {}
		for _, dl in ipairs(h_lines) do
			local origin = dl.origin or ' '
			local content = path_lib.display(dl.content or '')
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
		end
		local hend = #lines
		nodes[#nodes + 1] = {
			id = ('cdiff:hunk:%s:%d'):format(key, h_idx),
			kind = 'hunk',
			level = 3,
			start_line = hline,
			end_line = hend,
			foldable = hend > hline,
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

local function build_doc(state)
	local items = state.items or {}
	local lines = { ('Staged changes (%d)'):format(#items) }
	local hls = { { 0, 0, 14, 'BetterGitSectionHeading' }, { 0, 14, #lines[1], 'BetterGitCount' } }
	local nodes = {}

	if #items == 0 then
		lines[2] = ''
		local note = state.loading and 'Loading staged diff…' or 'No staged changes'
		lines[3] = note
		hls[#hls + 1] = { 2, 0, #note, 'BetterGitMuted' }
		return { lines = lines, highlights = hls, nodes = nodes }
	end

	for i = 1, #items do
		local item = items[i]
		local badge, badge_hl = badge_info(item)
		local pad = string.rep(' ', math.max(1, 13 - #badge))
		local display_path = item.status == 'renamed' and item.old_path and item.old_path ~= ''
				and (path_lib.display(item.old_path) .. ' -> ' .. path_lib.display(item.path))
			or path_lib.display(item.path)
		local lno = #lines + 1
		local text = '  ' .. badge .. pad .. display_path
		lines[lno] = text
		hls[#hls + 1] = { lno - 1, 2, 2 + #badge, badge_hl }
		hls[#hls + 1] = { lno - 1, 2 + #badge + #pad, #text, 'BetterGitFilePath' }
		local diff = state.expanded[item.path] and state.diff_cache[item.path] or nil
		if diff then
			render_diff_body(lines, hls, nodes, diff, item)
		end
		local end_line = #lines
		nodes[#nodes + 1] = {
			id = 'cdiff:file:' .. item.path,
			kind = 'file',
			level = 2,
			start_line = lno,
			end_line = end_line,
			foldable = end_line > lno,
			path = item.path,
			old_path = item.old_path,
			status = item.status,
			item = item,
			yank = item.path,
		}
	end
	return { lines = lines, highlights = hls, nodes = nodes }
end

---Open the read-only staged-diff companion in a vertical split beside `editor_win`.
---@param repo string Repository root
---@param editor_win integer Window hosting the commit message editor
---@return table handle `{ buf, win, close, state }`
function M.open(repo, editor_win)
	local root = path_lib.normalize(repo)
	require('better_git.highlights').ensure()

	local buf = panel.create {
		name = 'bettergit://' .. root .. '/CommitDiff',
		filetype = 'bettergitdiff',
		namespace = 'better-git-commit-diff',
		vars = { better_git_repo = root },
	}
	vim.b[buf].which_key_allow_unsafe = { 'c', 'd', 'r' }

	local state = {
		root = root,
		buf = buf,
		win = nil,
		closed = false,
		loading = true,
		items = {},
		diff_cache = {},
		expanded = {},
		all_folded = false,
	}

	local function rerender(snap)
		if state.closed or not api.nvim_buf_is_valid(buf) then
			return
		end
		panel.render(buf, build_doc(state), { snap = snap })
	end

	local function fetch_item(item, cb)
		git_ffi.diff_file(root, {
			path = item.path,
			old_path = item.old_path,
			staged = true,
			untracked = false,
			context_lines = 3,
			max_bytes = MAX_DIFF_BYTES,
		}, function(diff, err)
			if state.closed then
				return
			end
			if not err and diff then
				state.diff_cache[item.path] = diff
			end
			if cb then
				cb(not err and diff ~= nil)
			end
		end)
	end

	local function close()
		if state.closed then
			return
		end
		state.closed = true
		if state.win and api.nvim_win_is_valid(state.win) then
			local cur_tab = api.nvim_win_get_tabpage(state.win)
			if #api.nvim_tabpage_list_wins(cur_tab) > 1 then
				pcall(api.nvim_win_close, state.win, true)
			end
		end
		state.win = nil
		if api.nvim_buf_is_valid(buf) then
			pcall(api.nvim_buf_delete, buf, { force = true })
		end
	end

	keymaps.apply(buf, {
		{
			lhs = '<Tab>',
			rhs = function()
				local node = panel.node_at(buf)
				if not node then
					return
				end
				if node.kind == 'file' and node.item then
					local p = node.path
					if state.expanded[p] and state.diff_cache[p] then
						state.expanded[p] = nil
						rerender(panel.snapshot_state(buf))
						return
					end
					state.expanded[p] = true
					if state.diff_cache[p] then
						rerender(panel.snapshot_state(buf))
						return
					end
					fetch_item(node.item, function()
						rerender(panel.snapshot_state(buf))
					end)
					return
				end
				panel.toggle_fold_at(buf)
			end,
			desc = 'Toggle file or hunk fold',
			group = 'Folding',
		},
		{
			lhs = '<S-Tab>',
			rhs = function()
				if not state.win or not api.nvim_win_is_valid(state.win) then
					return
				end
				state.all_folded = not state.all_folded
				api.nvim_win_call(state.win, function()
					vim.cmd(state.all_folded and 'silent! normal! zM' or 'silent! normal! zR')
				end)
			end,
			desc = 'Toggle all folds',
			group = 'Folding',
		},
		{
			lhs = ']]',
			rhs = function()
				panel.jump_kind(buf, 'file', 1)
			end,
			desc = 'Next file',
			group = 'Navigation',
		},
		{
			lhs = '[[',
			rhs = function()
				panel.jump_kind(buf, 'file', -1)
			end,
			desc = 'Previous file',
			group = 'Navigation',
		},
		{
			lhs = ']c',
			rhs = function()
				panel.jump_kind(buf, 'hunk', 1)
			end,
			desc = 'Next hunk',
			group = 'Navigation',
		},
		{
			lhs = '[c',
			rhs = function()
				panel.jump_kind(buf, 'hunk', -1)
			end,
			desc = 'Previous hunk',
			group = 'Navigation',
		},
		{
			lhs = 'yy',
			rhs = function()
				panel.copy_at_point(buf)
			end,
			desc = 'Copy file path',
			group = 'Actions',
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
			rhs = close,
			desc = 'Close diff companion',
			group = 'General',
		},
	})

	if editor_win and api.nvim_win_is_valid(editor_win) then
		api.nvim_set_current_win(editor_win)
	end
	vim.cmd 'belowright vsplit'
	local win = api.nvim_get_current_win()
	api.nvim_win_set_buf(win, buf)
	state.win = win
	local win_lib = require 'lib.win'
	win_lib.apply(win, buf, editor_win)
	rerender()

	git_ffi.changes(root, function(changes, err)
		if state.closed then
			return
		end
		state.loading = false
		if err or not changes then
			rerender()
			return
		end
		local staged = changes.staged or {}
		state.items = staged
		local pending = 0
		for i = 1, math.min(#staged, MAX_INITIAL_DIFFS) do
			local item = staged[i]
			state.expanded[item.path] = true
			pending = pending + 1
			fetch_item(item, function()
				pending = pending - 1
				if pending == 0 then
					rerender()
				end
			end)
		end
		if pending == 0 then
			rerender()
		end
	end)

	return {
		buf = buf,
		win = win,
		close = close,
		state = state,
	}
end

return M
