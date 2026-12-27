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

local function sanitize_prompt(text)
	return tostring(text or ''):gsub('[\r\n]+', ' ')
end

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

local function copy_stack(stack)
	local out = {}
	if stack then
		for i = 1, #stack do
			out[i] = stack[i]
		end
	end
	return out
end

local function cached_target(source_buf)
	if not source_buf or not api.nvim_buf_is_valid(source_buf) then
		return nil
	end
	local panel_mod = package.loaded['lib.panel']
	if panel_mod and type(panel_mod.node_at) == 'function' then
		local ok, node = pcall(panel_mod.node_at, source_buf)
		if ok then
			return node
		end
	end
	return nil
end

local function build_ctx(session)
	local spec = session.spec
	local arg_defs = spec.arguments or {}
	local resolved_args = menu_store.resolve(session.repo, spec.id, arg_defs)
	local cli_args = menu_store.to_cli_args(session.repo, spec.id, arg_defs)
	local live_source_buf = session.source_buf and api.nvim_buf_is_valid(session.source_buf) and session.source_buf or nil
	local live_source_win = session.source_win and api.nvim_win_is_valid(session.source_win) and session.source_win or nil
	local target = session.target
	if target == nil and live_source_buf then
		target = cached_target(live_source_buf)
	end
	local saved_opts = {
		source_buf = session.source_buf,
		source_win = session.source_win,
		repo = session.repo,
		repo_data = session.repo_data,
		target = target,
		context = session.context,
		stack = copy_stack(session.stack),
		focus_index = session.focus_index,
	}

	local function reopen()
		M.open(spec, saved_opts)
	end

	local ctx = {
		repo = session.repo,
		repo_data = session.repo_data,
		args = resolved_args,
		cli_args = cli_args,
		source_buf = live_source_buf,
		source_win = live_source_win,
		target = target,
		context = session.context,
		reopen = reopen,
	}

	function ctx.input(prompt, default, on_value, opts)
		opts = opts or {}
		local clean = sanitize_prompt(prompt)
		local prompt_text = clean:match ':%s*$' and clean or (clean .. ': ')
		vim.ui.input({
			prompt = prompt_text,
			default = default or '',
			completion = opts.completion,
		}, function(value)
			if value == nil then
				vim.schedule(reopen)
				return
			end
			if opts.allow_empty == false and vim.trim(value) == '' then
				vim.schedule(reopen)
				return
			end
			if on_value then
				on_value(value)
			end
		end)
	end

	function ctx.select(items, opts, on_choice)
		opts = vim.tbl_extend('force', {}, opts or {})
		if opts.prompt then
			opts.prompt = sanitize_prompt(opts.prompt)
		end
		vim.ui.select(items, opts, function(choice, idx)
			local is_cancel = choice == nil
				or (opts.cancel_item ~= nil and choice == opts.cancel_item)
				or (opts.cancel_item == nil and choice == 'Cancel')
			if is_cancel then
				vim.schedule(reopen)
				return
			end
			if on_choice then
				on_choice(choice, idx)
			end
		end)
	end

	return ctx
end

local function eval_enabled(item, ctx)
	if type(item.enabled) ~= 'function' then
		return true, nil
	end
	local ok, enabled, reason = pcall(item.enabled, ctx)
	if not ok then
		return false, tostring(enabled)
	end
	if enabled == false then
		return false, reason or 'Action unavailable'
	end
	return true, nil
end

local function build_model(session)
	local spec = session.spec
	local arg_defs = spec.arguments or {}
	local resolved_args = menu_store.resolve(session.repo, spec.id, arg_defs)
	local ctx = build_ctx(session)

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
			item = {
				_arg_def = def,
				key = def.key,
				kind = def.kind,
				label = label,
			},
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
			local is_enabled, reason = eval_enabled(it, ctx)
			items_out[#items_out + 1] = {
				key = it.key,
				label = lbl,
				disabled = not is_enabled,
				reason = not is_enabled and reason or nil,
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

local function move_focus(session, dir)
	local items = session.layout and session.layout.items or {}
	if #items == 0 then
		return
	end
	local cur_idx = math.max(1, math.min(session.focus_index or 1, #items))
	local cur = items[cur_idx]

	if dir == 'down' or dir == 'up' then
		local best_idx, best_dist
		for i = 1, #items do
			local it = items[i]
			if it.grid_col == cur.grid_col then
				local delta = dir == 'down' and (it.grid_row - cur.grid_row) or (cur.grid_row - it.grid_row)
				if delta > 0 and (not best_dist or delta < best_dist) then
					best_idx, best_dist = i, delta
				end
			end
		end
		if best_idx then
			session.focus_index = best_idx
		else
			local step = dir == 'down' and 1 or -1
			session.focus_index = ((cur_idx - 1 + step) % #items) + 1
		end
	else
		local target_col = dir == 'right' and (cur.grid_col + 1) or (cur.grid_col - 1)
		local best_idx, best_dist
		for i = 1, #items do
			local it = items[i]
			if it.grid_col == target_col then
				local dist = math.abs(it.grid_row - cur.grid_row)
				if not best_dist or dist < best_dist then
					best_idx, best_dist = i, dist
				end
			end
		end
		if best_idx then
			session.focus_index = best_idx
		else
			local step = dir == 'right' and 1 or -1
			session.focus_index = ((cur_idx - 1 + step) % #items) + 1
		end
	end
	apply_cursor_hl(session)
end

local function activate_arg(session, def)
	local spec = session.spec
	local arg_defs = spec.arguments or {}
	local id = def.id or def.key
	if def.kind == 'switch' then
		menu_store.toggle(session.repo, spec.id, id, arg_defs)
		render_session(session)
		return
	end
	local current = menu_store.get(session.repo, spec.id, id, arg_defs)
	local label = type(def.label) == 'function' and def.label(build_ctx(session)) or def.label
	local prompt = sanitize_prompt(def.prompt or label)
	local prompt_text = prompt:match ':%s*$' and prompt or (prompt .. ': ')
	vim.ui.input({
		prompt = prompt_text,
		default = current and tostring(current) or '',
	}, function(value)
		if value ~= nil then
			menu_store.set(session.repo, spec.id, id, value, arg_defs)
		end
		if active == session and not session.closed then
			render_session(session)
		end
	end)
end

local function activate_item(session, item)
	if not item or active ~= session or session.closed then
		return
	end
	if item._arg_def then
		activate_arg(session, item._arg_def)
		return
	end

	local ctx = build_ctx(session)
	local is_enabled, reason = eval_enabled(item, ctx)
	if not is_enabled then
		vim.notify(reason or 'Action unavailable', vim.log.levels.WARN)
		return
	end

	if item.submenu ~= nil then
		local next_target = type(item.submenu) == 'function' and item.submenu(ctx) or item.submenu
		local next_stack = copy_stack(session.stack)
		next_stack[#next_stack + 1] = {
			spec = session.spec,
			repo = session.repo,
			repo_data = session.repo_data,
			source_buf = session.source_buf,
			source_win = session.source_win,
			target = session.target,
			context = session.context,
			focus_index = session.focus_index,
		}
		M.open(next_target, {
			repo = session.repo,
			repo_data = session.repo_data,
			source_buf = session.source_buf,
			source_win = session.source_win,
			target = session.target,
			context = session.context,
			stack = next_stack,
		})
		return
	end

	-- Enabled actions close the menu before executing so prompts and views behave cleanly.
	M.close(true)
	if type(item.run) == 'function' then
		item.run(ctx)
	end
end

local function go_back(session)
	local stack = session.stack or {}
	if #stack == 0 then
		return
	end
	local parent = stack[#stack]
	local rest = {}
	for i = 1, #stack - 1 do
		rest[i] = stack[i]
	end
	M.open(parent.spec, {
		repo = parent.repo,
		repo_data = parent.repo_data,
		source_buf = parent.source_buf,
		source_win = parent.source_win,
		target = parent.target,
		context = parent.context,
		stack = rest,
		focus_index = parent.focus_index,
	})
end

local function install_keymaps(session)
	local buf = session.buf
	local spec = session.spec
	local mappings = {}
	local reserved = {}

	local function add(lhs, rhs, desc)
		if not lhs or lhs == '' then
			return
		end
		local raw = vim.keycode(lhs)
		if reserved[raw] then
			return
		end
		reserved[raw] = true
		mappings[#mappings + 1] = { lhs = lhs, rhs = rhs, desc = desc }
	end

	add('<Esc>', function()
		M.close(true)
	end, 'Close menu')
	add('q', function()
		M.close(true)
	end, 'Close menu')
	add('<BS>', function()
		go_back(session)
	end, 'Return to parent menu')
	add('<Up>', function()
		move_focus(session, 'up')
	end, 'Previous menu item')
	add('<Down>', function()
		move_focus(session, 'down')
	end, 'Next menu item')
	add('<Left>', function()
		move_focus(session, 'left')
	end, 'Previous menu column')
	add('<Right>', function()
		move_focus(session, 'right')
	end, 'Next menu column')
	add('<CR>', function()
		local items = session.layout and session.layout.items or {}
		local entry = items[session.focus_index or 1]
		if entry then
			activate_item(session, entry.item)
		end
	end, 'Activate focused item')

	local arg_defs = spec.arguments or {}
	if #arg_defs > 0 then
		add('<C-s>', function()
			menu_store.save_defaults(session.repo, spec.id, arg_defs)
			vim.notify('Saved defaults for ' .. spec.title, vim.log.levels.INFO)
		end, 'Save menu defaults for repository')
		add('<C-r>', function()
			menu_store.reset(session.repo, spec.id, arg_defs)
			render_session(session)
			vim.notify('Reset defaults for ' .. spec.title, vim.log.levels.INFO)
		end, 'Reset menu defaults')
	end

	for i = 1, #arg_defs do
		local def = arg_defs[i]
		local lbl = type(def.label) == 'function' and (def.id or def.key) or def.label
		local verb = def.kind == 'switch' and 'Toggle ' or 'Set '
		add(def.key, function()
			activate_arg(session, def)
		end, verb .. tostring(lbl))
	end

	local groups = spec.groups or {}
	for i = 1, #groups do
		local items = groups[i].items or {}
		for j = 1, #items do
			local it = items[j]
			if not reserved[vim.keycode(it.key)] then
				local lbl = type(it.label) == 'function' and (it.desc or it.key) or it.label
				add(it.key, function()
					activate_item(session, it)
				end, tostring(lbl))
			end
		end
	end

	-- Pressing a menu's own prefix key inside it is a safe no-op.
	if spec.prefix and spec.prefix ~= '' and not reserved[vim.keycode(spec.prefix)] then
		add(spec.prefix, function() end, 'Current menu prefix (no-op)')
	end

	-- Disable `nowait` only when another key in this menu extends the same prefix.
	local raws = {}
	for i = 1, #mappings do
		raws[i] = vim.keycode(mappings[i].lhs)
	end
	for i = 1, #mappings do
		local m = mappings[i]
		local r = raws[i]
		local is_prefix = false
		for j = 1, #mappings do
			if i ~= j then
				local other = raws[j]
				if #other > #r and other:sub(1, #r) == r then
					is_prefix = true
					break
				end
			end
		end
		vim.keymap.set('n', m.lhs, m.rhs, {
			buffer = buf,
			silent = true,
			nowait = not is_prefix,
			desc = m.desc,
		})
	end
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
---@param opts? { source_buf?: integer, source_win?: integer, repo?: string, repo_data?: table, target?: any, stack?: table[], context?: table, focus_index?: integer }
---@return table session
function M.open(menu_or_id, opts)
	opts = opts or {}
	local spec = type(menu_or_id) == 'table' and menu_or_id or registry.get_menu(menu_or_id)
	assert(spec, 'unknown Better Git menu: ' .. tostring(menu_or_id))

	highlights.ensure()

	-- Preserve the true origin when replacing an active menu so focus restoration
	-- and buffer-local repo metadata never point to the closing menu buffer.
	local prev = active
	local source_win = opts.source_win
	if not source_win or not api.nvim_win_is_valid(source_win) or (prev and source_win == prev.win) then
		if prev and prev.source_win and api.nvim_win_is_valid(prev.source_win) then
			source_win = prev.source_win
		else
			source_win = api.nvim_get_current_win()
		end
	end
	local source_buf = opts.source_buf
	if not source_buf or not api.nvim_buf_is_valid(source_buf) or (prev and source_buf == prev.buf) then
		if prev and prev.source_buf and api.nvim_buf_is_valid(prev.source_buf) then
			source_buf = prev.source_buf
		else
			source_buf = api.nvim_get_current_buf()
		end
	end

	local repo = opts.repo
	if (not repo or repo == '') and prev and prev.repo and prev.repo ~= '' then
		repo = prev.repo
	end
	if (not repo or repo == '') and api.nvim_buf_is_valid(source_buf) then
		repo = vim.b[source_buf].better_git_repo
	end
	if repo and repo ~= '' then
		repo = path_lib.normalize(repo)
	else
		repo = ''
	end

	-- Replace any already-open menu cleanly without jumping focus away from the target.
	if prev then
		M.close(false)
	end

	open_gen = open_gen + 1
	local gen = open_gen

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
		stack = copy_stack(opts.stack),
		buf = buf,
		win = nil,
		layout = nil,
		focus_index = opts.focus_index or 1,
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
	install_keymaps(session)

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
