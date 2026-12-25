-- Status cockpit buffer (`bettergit://<repo>/Status`).
-- Stage 1 is read-only: repository discovery, headers, sections, inline diffs,
-- navigation, visiting, process log access, help popup, and auto-refresh.
local M = {}

local api = vim.api
local buffer = require 'better_git.buffer'
local help = require 'better_git.help'
local native = require 'ffi.better_git'
local process = require 'better_git.process'
local registry = require 'better_git.registry'

---@type table<string, table>
local repos = {}

local section_cap = 200
local auto_fold_threshold = 10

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

local function build_doc(st)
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

	local function render_file(sec_id, is_staged, is_untracked)
		return function(item)
			local badge, badge_hl, text, path_col = format_file_row(item)
			local line_no = #lines + 1
			lines[line_no] = text
			hls[#hls + 1] = { line_no - 1, 2, 2 + #badge, badge_hl }
			hls[#hls + 1] = { line_no - 1, path_col, #text, 'BetterGitFilePath' }
			nodes[#nodes + 1] = {
				id = ('file:%s:%s'):format(sec_id, item.path),
				kind = 'file',
				level = 2,
				start_line = line_no,
				end_line = line_no,
				foldable = false,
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
		render_item = render_file('untracked', false, true),
	})

	-- 2. Unstaged changes (includes conflicted files with `conflict` badge)
	append_section(st, lines, hls, nodes, default_folded, {
		id = 'unstaged',
		title = 'Unstaged changes',
		items = unstaged,
		render_item = render_file('unstaged', false, false),
	})

	-- 3. Staged changes
	append_section(st, lines, hls, nodes, default_folded, {
		id = 'staged',
		title = 'Staged changes',
		items = staged,
		render_item = render_file('staged', true, false),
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
	local snap = buffer.snapshot_state(st.buf)
	local doc, defaults = build_doc(st)
	buffer.render(st.buf, doc, { snap = snap, default_folded = defaults, apply_defaults = false })
end

function M.refresh(root, opts)
	opts = opts or {}
	local st = repos[root]
	if not st or not api.nvim_buf_is_valid(st.buf) then
		return
	end
	st.generation = (st.generation or 0) + 1
	local gen = st.generation
	local snap = buffer.snapshot_state(st.buf)
	if not st.data then
		render_loading(st)
	end
	native.status(root, { max_recent = 10 }, function(status_data, err)
		if repos[root] ~= st or st.generation ~= gen or not api.nvim_buf_is_valid(st.buf) then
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
		local doc, defaults = build_doc(st)
		buffer.render(st.buf, doc, {
			snap = not first_render and snap or nil,
			default_folded = defaults,
			apply_defaults = first_render,
		})
		if opts.on_done then
			opts.on_done(true, nil)
		end
	end)
end

local function install_keymaps(st)
	local buf = st.buf
	registry.apply(buf, {
		{
			lhs = '<Tab>',
			rhs = function()
				local node = buffer.node_at(buf)
				if node and node.kind == 'more' then
					expand_more(st, node)
					return
				end
				buffer.toggle_fold_at(buf)
			end,
			desc = 'Toggle section or diff',
			group = 'Folding',
		},
		{
			lhs = '<CR>',
			rhs = function()
				local node = buffer.node_at(buf)
				if node and node.kind == 'more' then
					expand_more(st, node)
					return
				end
				if node and node.kind == 'section' then
					buffer.toggle_fold_at(buf)
				end
			end,
			desc = 'Visit item or toggle section',
			group = 'Actions',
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
			lhs = 'gr',
			rhs = function()
				M.refresh(st.root)
			end,
			desc = 'Refresh status',
			group = 'Actions',
			nowait = true,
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
			lhs = 'yy',
			rhs = function()
				buffer.copy_at_point(buf)
			end,
			desc = 'Copy value at point',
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
			rhs = function()
				buffer.close(buf)
			end,
			desc = 'Close status buffer',
			group = 'General',
		},
	})
end

local function open_for_root(root, opts)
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
			native.discover(dir, function(info, err)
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
	native.discover(dir, function(info, err)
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
