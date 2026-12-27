-- Bottom-split transient menu controller for Better Git.
-- Never runs Git synchronously while opening: renders immediately from cached
-- repository state and updates header/live labels asynchronously via `ffi.git.head`.
local M = {}

local api = vim.api
local highlights = require 'better_git.highlights'
local menu_layout = require 'better_git.menu_layout'
local menu_store = require 'better_git.menu_store'
local path_lib = require 'lib.path'
local registry = require 'better_git.registry'

local ns = api.nvim_create_namespace 'better-git-menu'
local cursor_ns = api.nvim_create_namespace 'better-git-menu-cursor'
local aug_name = 'BetterGitMenu'

---@type table?
local active = nil
local open_gen = 0

local function format_repo_name(repo)
	if not repo or repo == '' then
		return ''
	end
	local base = vim.fs.basename(repo)
	if base and base ~= '' then
		return base
	end
	return path_lib.display(repo)
end

local function format_branch(repo_data)
	if not repo_data or not repo_data.head then
		return ''
	end
	local head = repo_data.head
	if head.kind == 'unborn' then
		return (head.name or 'HEAD') .. ' (no commits yet)'
	elseif head.kind == 'detached' then
		return head.short_oid and ('detached @ ' .. head.short_oid) or 'detached'
	elseif head.name and head.name ~= '' then
		return head.name
	end
	return ''
end

local function cached_repo_data(repo)
	if not repo or repo == '' then
		return nil
	end
	local status_mod = package.loaded['better_git.status']
	if status_mod and type(status_mod.state) == 'function' then
		local st = status_mod.state(repo)
		if st and st.data then
			return st.data
		end
	end
	return nil
end

local function max_menu_height()
	local available = vim.o.lines - vim.o.cmdheight - 3
	return math.max(1, available)
end

local function clamp_height(content_height)
	return math.max(1, math.min(math.max(1, content_height or 1), max_menu_height()))
end

local function clear_augroup()
	pcall(api.nvim_del_augroup_by_name, aug_name)
end

local function focus_source_win(session)
	if not session then
		return
	end
	if session.source_win and api.nvim_win_is_valid(session.source_win) then
		pcall(api.nvim_set_current_win, session.source_win)
	end
end

local function build_model(session)
	local spec = session.spec
	local arg_defs = spec.arguments or {}
	local resolved_args = menu_store.resolve(session.repo, spec.id, arg_defs)
	local ctx = {
		repo = session.repo,
		repo_data = session.repo_data,
		args = resolved_args,
		cli_args = menu_store.to_cli_args(session.repo, spec.id, arg_defs),
		source_buf = session.source_buf and api.nvim_buf_is_valid(session.source_buf) and session.source_buf or nil,
		source_win = session.source_win and api.nvim_win_is_valid(session.source_win) and session.source_win or nil,
		target = session.target,
	}

	local args_model = {}
	for i = 1, #arg_defs do
		local def = arg_defs[i]
		local id = def.id or def.key
		local label = type(def.label) == 'function' and def.label(ctx) or def.label
		args_model[#args_model + 1] = {
			id = id,
			key = def.key,
			kind = def.kind,
			label = label,
			value = resolved_args[id],
			empty_label = def.empty_label,
			def = def,
		}
	end

	local groups_model = {}
	local groups = spec.groups or {}
	for i = 1, #groups do
		local g = groups[i]
		local items_out = {}
		local items = g.items or {}
		for j = 1, #items do
			local it = items[j]
			local ok_lbl, lbl = true, it.label
			if type(it.label) == 'function' then
				ok_lbl, lbl = pcall(it.label, ctx)
				if not ok_lbl then
					lbl = tostring(it.key)
				end
			end
			local disabled = false
			local reason = nil
			if type(it.enabled) == 'function' then
				local ok_en, enabled, r = pcall(it.enabled, ctx)
				if not ok_en then
					disabled = true
					reason = tostring(enabled)
				elseif enabled == false then
					disabled = true
					reason = r
				end
			end
			items_out[#items_out + 1] = {
				key = it.key,
				label = lbl,
				disabled = disabled,
				reason = reason,
				item = it,
			}
		end
		if #items_out > 0 then
			groups_model[#groups_model + 1] = {
				title = g.title,
				items = items_out,
			}
		end
	end

	return {
		title = spec.title,
		repo = format_repo_name(session.repo),
		branch = format_branch(session.repo_data),
		has_args = #args_model > 0,
		has_parent = #(session.stack or {}) > 0,
		arguments = args_model,
		groups = groups_model,
	}
end

local function apply_cursor_hl(session)
	if not session or not session.buf or not api.nvim_buf_is_valid(session.buf) then
		return
	end
	api.nvim_buf_clear_namespace(session.buf, cursor_ns, 0, -1)
	local items = session.layout and session.layout.items or {}
	if #items == 0 then
		return
	end
	local idx = math.max(1, math.min(session.focus_index or 1, #items))
	session.focus_index = idx
	local entry = items[idx]
	local line = api.nvim_buf_get_lines(session.buf, entry.row, entry.row + 1, false)[1]
	if not line then
		return
	end
	local sc = math.max(0, math.min(entry.col, #line))
	local ec = math.max(sc, math.min(entry.end_col, #line))
	if ec > sc then
		api.nvim_buf_set_extmark(session.buf, cursor_ns, entry.row, sc, {
			end_col = ec,
			hl_group = 'BetterGitMenuCursor',
			priority = 50,
		})
	end
	if session.win and api.nvim_win_is_valid(session.win) then
		pcall(api.nvim_win_set_cursor, session.win, { entry.row + 1, sc })
	end
end

local function render_session(session)
	if not session or not session.buf or not api.nvim_buf_is_valid(session.buf) then
		return
	end
	local win_width = vim.o.columns
	if session.win and api.nvim_win_is_valid(session.win) then
		win_width = math.max(1, api.nvim_win_get_width(session.win))
	end
	local model = build_model(session)
	local layout = menu_layout.render(model, win_width)
	session.layout = layout

	vim.bo[session.buf].modifiable = true
	api.nvim_buf_set_lines(session.buf, 0, -1, false, layout.lines)
	api.nvim_buf_clear_namespace(session.buf, ns, 0, -1)
	for i = 1, #layout.highlights do
		local hl = layout.highlights[i]
		api.nvim_buf_set_extmark(session.buf, ns, hl[1], hl[2], {
			end_col = hl[3],
			hl_group = hl[4],
		})
	end
	vim.bo[session.buf].modifiable = false

	if session.win and api.nvim_win_is_valid(session.win) then
		local h = clamp_height(layout.height)
		pcall(api.nvim_win_set_height, session.win, h)
	end
	apply_cursor_hl(session)
end

---@param restore_focus? boolean
function M.close(restore_focus)
	local session = active
	if not session then
		return
	end
	active = nil
	open_gen = open_gen + 1
	session.closed = true
	clear_augroup()

	if session.win and api.nvim_win_is_valid(session.win) then
		pcall(api.nvim_win_close, session.win, true)
	end
	if session.buf and api.nvim_buf_is_valid(session.buf) then
		pcall(api.nvim_buf_delete, session.buf, { force = true })
	end
	if restore_focus ~= false then
		focus_source_win(session)
	end
end

function M.rerender()
	if active then
		render_session(active)
	end
end

---@return table?
function M.active()
	return active
end

local function fetch_async_head(session, gen)
	if not session.repo or session.repo == '' then
		return
	end
	local ok, git_ffi = pcall(require, 'ffi.git')
	if not ok or not git_ffi or type(git_ffi.head) ~= 'function' then
		return
	end
	git_ffi.head(session.repo, function(info, err)
		if err or not info then
			return
		end
		-- Ignore stale callbacks if the menu was closed or replaced.
		if active ~= session or session.closed or session.gen ~= gen then
			return
		end
		session.repo_data = info
		render_session(session)
	end)
end

---Open a transient menu in a bottom split sized to content.
---@param menu_or_id string|table Menu ID registered in `better_git.registry` or an inline menu spec
---@param opts? { source_buf?: integer, source_win?: integer, repo?: string, repo_data?: table, target?: any, stack?: table[], context?: table }
---@return table session
function M.open(menu_or_id, opts)
	opts = opts or {}
	local spec = type(menu_or_id) == 'table' and menu_or_id or registry.get_menu(menu_or_id)
	assert(spec, 'unknown Better Git menu: ' .. tostring(menu_or_id))

	highlights.ensure()

	local source_win = opts.source_win
	if not source_win or not api.nvim_win_is_valid(source_win) then
		source_win = api.nvim_get_current_win()
	end
	local source_buf = opts.source_buf
	if not source_buf or not api.nvim_buf_is_valid(source_buf) then
		source_buf = api.nvim_get_current_buf()
	end

	-- Replace any already-open menu cleanly without jumping focus away from the target.
	if active then
		M.close(false)
	end

	open_gen = open_gen + 1
	local gen = open_gen

	local repo = opts.repo
	if (not repo or repo == '') and api.nvim_buf_is_valid(source_buf) then
		repo = vim.b[source_buf].better_git_repo
	end
	if repo and repo ~= '' then
		repo = path_lib.normalize(repo)
	else
		repo = ''
	end

	local repo_data = opts.repo_data or cached_repo_data(repo)
	local buf = api.nvim_create_buf(false, true)
	vim.bo[buf].buftype = 'nofile'
	vim.bo[buf].bufhidden = 'wipe'
	vim.bo[buf].buflisted = false
	vim.bo[buf].swapfile = false
	vim.bo[buf].undofile = false
	vim.bo[buf].modifiable = false
	vim.bo[buf].filetype = 'bettergitmenu'

	local session = {
		gen = gen,
		spec = spec,
		repo = repo,
		repo_data = repo_data,
		source_buf = source_buf,
		source_win = source_win,
		target = opts.target,
		context = opts.context,
		stack = opts.stack or {},
		buf = buf,
		win = nil,
		layout = nil,
		focus_index = 1,
		closed = false,
	}

	local initial_model = build_model(session)
	local initial_layout = menu_layout.render(initial_model, vim.o.columns)
	local initial_height = clamp_height(initial_layout.height)

	local win = api.nvim_open_win(buf, true, {
		split = 'below',
		win = -1,
		height = initial_height,
	})
	vim.wo[win].wrap = false
	vim.wo[win].number = false
	vim.wo[win].relativenumber = false
	vim.wo[win].signcolumn = 'no'
	vim.wo[win].foldenable = false
	vim.wo[win].foldcolumn = '0'
	vim.wo[win].winfixheight = true
	vim.wo[win].cursorline = false

	session.win = win
	active = session
	render_session(session)

	for _, key in ipairs { '<Esc>', 'q' } do
		vim.keymap.set('n', key, function()
			M.close(true)
		end, { buffer = buf, silent = true, nowait = true, desc = 'Close menu' })
	end

	local aug = api.nvim_create_augroup(aug_name, { clear = true })
	api.nvim_create_autocmd('VimResized', {
		group = aug,
		callback = function()
			if active == session and not session.closed then
				render_session(session)
			end
		end,
	})
	api.nvim_create_autocmd('BufWipeout', {
		buffer = buf,
		once = true,
		callback = function()
			if active == session then
				active = nil
				open_gen = open_gen + 1
				session.closed = true
				clear_augroup()
			end
		end,
	})

	if not repo_data and repo ~= '' then
		fetch_async_head(session, gen)
	end

	return session
end

return M
