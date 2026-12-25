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

local function normalize_dir(path)
	local p = vim.fn.fnamemodify(path, ':p')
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
	local head_label = 'Head:     '
	local head_text, head_hl
	if head.kind == 'unborn' then
		head_text = (head.name or 'HEAD') .. ' (no commits yet)'
		head_hl = 'BetterGitUnborn'
	elseif head.kind == 'detached' then
		head_text = (head.short_oid or '') .. (head.subject and head.subject ~= '' and (' ' .. head.subject) or '')
		head_hl = 'BetterGitDetached'
	else
		head_text = (head.name or 'HEAD') .. (head.subject and head.subject ~= '' and (' ' .. head.subject) or '')
		head_hl = 'BetterGitBranch'
	end
	lines[#lines + 1] = head_label .. buffer.display_text(head_text)
	hls[#hls + 1] = { #lines - 1, 0, #head_label, 'BetterGitHeaderLabel' }
	hls[#hls + 1] = { #lines - 1, #head_label, #lines[#lines], head_hl }

	if data.bare then
		lines[#lines + 1] = ''
		local notice = 'Bare repository (no working tree)'
		lines[#lines + 1] = notice
		hls[#hls + 1] = { #lines - 1, 0, #notice, 'BetterGitMuted' }
		return { lines = lines, highlights = hls, nodes = nodes }, default_folded
	end

	return { lines = lines, highlights = hls, nodes = nodes }, default_folded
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
				buffer.toggle_fold_at(buf)
			end,
			desc = 'Toggle section or diff',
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
