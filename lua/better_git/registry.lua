-- Declarative registry for Better Git menus, view-buffer actions, and `?`
-- dispatch built on `which_key.open`. Buffer keymaps, `?` dispatch, and
-- transient menus share one source of truth so labels and keys cannot drift.
local M = {}

local api = vim.api
local keymaps = require 'better_git.keymaps'
local menu_store = require 'better_git.menu_store'
local path_lib = require 'lib.path'

---@type table<string, table>
local menus_by_id = {}
---@type table<string, string>
local menu_id_by_prefix = {}
local next_menu_seq = 0

---@type table<integer, table>
local buffers = {}

local reserved_menu_keys = {
	[vim.keycode '<Esc>'] = true,
	[vim.keycode '<C-c>'] = true,
	[vim.keycode '<BS>'] = true,
}

local function is_nonempty_string(v)
	return type(v) == 'string' and v ~= ''
end

local function check_reserved_key(key)
	assert(not reserved_menu_keys[vim.keycode(key)], 'refusing to bind reserved menu key: ' .. key)
end

local function validate_arguments(spec)
	local args = spec.arguments
	if args == nil then
		return {}
	end
	assert(type(args) == 'table', 'menu arguments must be a list: ' .. spec.id)
	local seen_keys = {}
	local seen_ids = {}
	for i = 1, #args do
		local arg = args[i]
		assert(type(arg) == 'table', 'menu argument must be a table: ' .. spec.id)
		assert(is_nonempty_string(arg.key), 'menu argument key must be non-empty: ' .. spec.id)
		if arg.kind == 'switch' then
			assert(arg.key:sub(1, 1) == '-', 'switch key must start with "-": ' .. arg.key)
		elseif arg.kind == 'option' then
			assert(arg.key:sub(1, 1) == '=', 'option key must start with "=": ' .. arg.key)
		else
			error('menu argument kind must be "switch" or "option": ' .. tostring(arg.kind))
		end
		check_reserved_key(arg.key)
		assert(
			(type(arg.label) == 'string' and arg.label ~= '') or type(arg.label) == 'function',
			'menu argument label is required: ' .. arg.key
		)
		local id = arg.id or arg.key
		assert(not seen_keys[arg.key], 'duplicate menu argument key: ' .. arg.key)
		assert(not seen_ids[id], 'duplicate menu argument id: ' .. id)
		seen_keys[arg.key] = true
		seen_ids[id] = true
	end
	return seen_keys
end

local function validate_groups(spec, arg_keys)
	local groups = spec.groups
	if groups == nil then
		return
	end
	assert(type(groups) == 'table', 'menu groups must be a list: ' .. spec.id)
	local seen_keys = {}
	for k in pairs(arg_keys or {}) do
		seen_keys[k] = true
	end
	for i = 1, #groups do
		local group = groups[i]
		assert(type(group) == 'table', 'menu group must be a table: ' .. spec.id)
		assert(is_nonempty_string(group.title), 'menu group title must be non-empty: ' .. spec.id)
		local items = group.items or {}
		assert(type(items) == 'table', 'menu group items must be a list: ' .. group.title)
		for j = 1, #items do
			local item = items[j]
			assert(type(item) == 'table', 'menu item must be a table: ' .. group.title)
			assert(is_nonempty_string(item.key), 'menu item key must be non-empty: ' .. group.title)
			check_reserved_key(item.key)
			assert(not seen_keys[item.key], 'duplicate menu item key: ' .. item.key)
			seen_keys[item.key] = true
			assert(
				(type(item.label) == 'string' and item.label ~= '') or type(item.label) == 'function',
				'menu item label is required: ' .. item.key
			)
		end
	end
end

---Register (or replace by identical `id`) a declarative Better Git menu spec.
---@param spec table { id, prefix, title, desc, group?, order?, arguments?, groups? }
---@return table spec
function M.define_menu(spec)
	assert(type(spec) == 'table', 'menu spec must be a table')
	assert(is_nonempty_string(spec.id), 'menu id must be a non-empty string')
	assert(is_nonempty_string(spec.prefix), 'menu prefix must be a non-empty string')
	assert(is_nonempty_string(spec.title), 'menu title must be a non-empty string')
	assert(is_nonempty_string(spec.desc), 'menu desc is required: ' .. spec.id)
	assert(spec.prefix ~= '?', 'refusing to register reserved dispatch prefix: ?')
	assert(spec.prefix ~= '!', 'refusing to register reserved run prefix: !')
	assert(not keymaps.never_mapped[spec.prefix], 'refusing to register protected menu prefix: ' .. spec.prefix)

	local existing_owner = menu_id_by_prefix[spec.prefix]
	if existing_owner and existing_owner ~= spec.id then
		error(('duplicate menu prefix %q (already owned by %s)'):format(spec.prefix, existing_owner))
	end

	local arg_keys = validate_arguments(spec)
	validate_groups(spec, arg_keys)

	local prev = menus_by_id[spec.id]
	if prev and prev.prefix ~= spec.prefix then
		menu_id_by_prefix[prev.prefix] = nil
	end
	if not prev then
		next_menu_seq = next_menu_seq + 1
	end

	local stored = vim.tbl_extend('force', {}, spec, {
		_seq = prev and prev._seq or next_menu_seq,
		_order = spec.order or 100,
		group = spec.group or 'Menus',
	})
	menus_by_id[spec.id] = stored
	menu_id_by_prefix[spec.prefix] = spec.id
	return stored
end

---@param id string
---@return table?
function M.get_menu(id)
	return menus_by_id[id]
end

---@param prefix string
---@return table?
function M.get_menu_by_prefix(prefix)
	local id = menu_id_by_prefix[prefix]
	return id and menus_by_id[id] or nil
end

---Return registered menus sorted by `order`, then registration order.
---@return table[]
function M.list_menus()
	local list = {}
	for _, spec in pairs(menus_by_id) do
		list[#list + 1] = spec
	end
	table.sort(list, function(a, b)
		if a._order ~= b._order then
			return a._order < b._order
		end
		return a._seq < b._seq
	end)
	return list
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

local function format_title(spec, repo, repo_data)
	local parts = { spec.title }
	if repo and repo ~= '' then
		parts[#parts + 1] = vim.fs.basename(repo)
	end
	if repo_data and repo_data.head then
		local head = repo_data.head
		if head.kind == 'unborn' then
			parts[#parts + 1] = '(' .. (head.name or 'HEAD') .. ' no commits yet)'
		elseif head.kind == 'detached' then
			parts[#parts + 1] = head.short_oid and ('(detached @ ' .. head.short_oid .. ')') or '(detached)'
		elseif head.name and head.name ~= '' then
			parts[#parts + 1] = '(' .. head.name .. ')'
		end
	end
	return table.concat(parts, '  ')
end

local function build_menu_ctx(spec, repo, repo_data, source_buf, context)
	local arg_defs = spec.arguments or {}
	return {
		repo = repo,
		repo_data = repo_data,
		args = menu_store.resolve(repo, spec.id, arg_defs),
		cli_args = menu_store.to_cli_args(repo, spec.id, arg_defs),
		source_buf = source_buf and api.nvim_buf_is_valid(source_buf) and source_buf or nil,
		context = context,
	}
end

local function to_which_key_spec(spec, opts)
	opts = opts or {}
	local repo = opts.repo or ''
	if repo ~= '' then
		repo = path_lib.normalize(repo)
	end
	local source_buf = opts.source_buf
	local repo_data = opts.repo_data or cached_repo_data(repo)
	local context = opts.context
	local arg_defs = spec.arguments or {}

	local wk_args = {}
	for i = 1, #arg_defs do
		local def = arg_defs[i]
		local id = def.id or def.key
		wk_args[#wk_args + 1] = {
			key = def.key,
			kind = def.kind,
			label = def.label,
			prompt = def.prompt,
			empty_label = def.empty_label,
			value = function()
				return menu_store.get(repo, spec.id, id, arg_defs)
			end,
			on_toggle = function()
				menu_store.toggle(repo, spec.id, id, arg_defs)
			end,
			on_set = function(val)
				menu_store.set(repo, spec.id, id, val, arg_defs)
			end,
		}
	end

	local wk_groups = {}
	local groups = spec.groups or {}
	for i = 1, #groups do
		local g = groups[i]
		local wk_items = {}
		local items = g.items or {}
		for j = 1, #items do
			local it = items[j]
			if it.submenu ~= nil then
				local target_sub = it.submenu
				wk_items[#wk_items + 1] = {
					key = it.key,
					label = function()
						local ctx = build_menu_ctx(spec, repo, repo_data, source_buf, context)
						return type(it.label) == 'function' and it.label(ctx) or it.label
					end,
					submenu = function()
						local ctx = build_menu_ctx(spec, repo, repo_data, source_buf, context)
						local resolved = type(target_sub) == 'function' and target_sub(ctx) or target_sub
						if type(resolved) == 'string' then
							local sub_spec = menus_by_id[resolved]
							return sub_spec and to_which_key_spec(sub_spec, opts) or nil
						end
						return resolved
					end,
				}
			else
				wk_items[#wk_items + 1] = {
					key = it.key,
					label = function()
						local ctx = build_menu_ctx(spec, repo, repo_data, source_buf, context)
						return type(it.label) == 'function' and it.label(ctx) or it.label
					end,
					run = function()
						local ctx = build_menu_ctx(spec, repo, repo_data, source_buf, context)
						if type(it.enabled) == 'function' then
							local ok, enabled, reason = pcall(it.enabled, ctx)
							if not ok then
								vim.notify(tostring(enabled), vim.log.levels.WARN)
								return
							end
							if enabled == false then
								vim.notify(reason or 'Action unavailable', vim.log.levels.WARN)
								return
							end
						end
						if type(it.run) == 'function' then
							it.run(ctx)
						end
					end,
				}
			end
		end
		if #wk_items > 0 then
			wk_groups[#wk_groups + 1] = {
				title = g.title,
				items = wk_items,
			}
		end
	end

	return {
		title = format_title(spec, repo, repo_data),
		prefix = spec.prefix,
		arguments = wk_args,
		groups = wk_groups,
	}
end

---Open a registered Better Git menu via `which_key.open`.
---@param id string|table
---@param opts? { source_buf?: integer, repo?: string, repo_data?: table, context?: table }
function M.open_menu(id, opts)
	opts = opts or {}
	local spec = type(id) == 'table' and id or menus_by_id[id]
	assert(spec, 'unknown Better Git menu: ' .. tostring(id))
	local source_buf = opts.source_buf or api.nvim_get_current_buf()
	local repo = opts.repo
	if (not repo or repo == '') and api.nvim_buf_is_valid(source_buf) then
		repo = vim.b[source_buf].better_git_repo
	end
	local wk_spec = to_which_key_spec(spec, {
		source_buf = source_buf,
		repo = repo,
		repo_data = opts.repo_data,
		context = opts.context,
	})
	require('which_key').open(wk_spec)
end

---Open the interactive `?` dispatch menu for `source_buf` via `which_key.open`.
---@param source_buf integer
---@param opts? { repo?: string, repo_data?: table }
function M.open_dispatch(source_buf, opts)
	opts = opts or {}
	local valid_source = source_buf and api.nvim_buf_is_valid(source_buf)
	local buf_info = valid_source and buffers[source_buf] or nil
	local repo = opts.repo
	if (not repo or repo == '') and buf_info then
		repo = buf_info.repo
	end
	if (not repo or repo == '') and valid_source then
		repo = vim.b[source_buf].better_git_repo
	end
	if repo and repo ~= '' then
		repo = path_lib.normalize(repo)
	else
		repo = ''
	end
	local repo_data = opts.repo_data or cached_repo_data(repo)

	local buf_items = {}
	local entries = buf_info and buf_info.entries or {}
	for i = 1, #entries do
		local entry = entries[i]
		if entry.menu_id == nil and entry.lhs ~= '?' then
			local target_rhs = entry.rhs
			buf_items[#buf_items + 1] = {
				key = entry.lhs,
				label = entry.label or entry.desc,
				run = function()
					if not source_buf or not api.nvim_buf_is_valid(source_buf) then
						vim.notify('Source buffer is no longer open', vim.log.levels.WARN)
						return
					end
					if api.nvim_get_current_buf() ~= source_buf then
						local win = vim.fn.bufwinid(source_buf)
						if win ~= -1 and api.nvim_win_is_valid(win) then
							api.nvim_set_current_win(win)
						else
							vim.notify('Source buffer is no longer visible', vim.log.levels.WARN)
							return
						end
					end
					if type(target_rhs) == 'function' then
						target_rhs()
					elseif type(target_rhs) == 'string' then
						local keys = api.nvim_replace_termcodes(target_rhs, true, false, true)
						api.nvim_feedkeys(keys, 'm', false)
					end
				end,
			}
		end
	end

	local groups = {}
	if #buf_items > 0 then
		groups[#groups + 1] = { title = 'This buffer', items = buf_items }
	end

	local menu_groups = {}
	local group_order = {}
	local all_menus = M.list_menus()
	for i = 1, #all_menus do
		local spec = all_menus[i]
		local gname = spec.group or 'Menus'
		if not menu_groups[gname] then
			menu_groups[gname] = {}
			group_order[#group_order + 1] = gname
		end
		local list = menu_groups[gname]
		list[#list + 1] = {
			key = spec.prefix,
			label = spec.desc,
			submenu = function()
				return to_which_key_spec(spec, {
					source_buf = source_buf,
					repo = repo,
					repo_data = repo_data,
					context = buf_info and buf_info.context or nil,
				})
			end,
		}
	end
	for i = 1, #group_order do
		local gname = group_order[i]
		groups[#groups + 1] = { title = gname, items = menu_groups[gname] }
	end

	require('which_key').open {
		title = format_title({ title = 'Dispatch' }, repo, repo_data),
		prefix = '?',
		groups = groups,
	}
end

---Bind declarative view-buffer actions atomically through `better_git.keymaps.apply`,
---auto-wiring registered menu prefixes, `!` (run git command), and `?` dispatch.
---@param buf integer
---@param entries table[]
---@param opts? { view?: string, repo?: string, context?: table, include_menus?: boolean, include_run?: boolean, include_dispatch?: boolean }
---@return table[] stored
function M.bind_buffer(buf, entries, opts)
	opts = opts or {}
	local repo = opts.repo or vim.b[buf].better_git_repo or ''
	local context = opts.context
	local combined = {}
	local seen_lhs = {}

	-- Validate all entries up front so failures are atomic and leave no partial bindings.
	for i = 1, #entries do
		local entry = entries[i]
		assert(type(entry) == 'table', 'buffer action entry must be a table')
		assert(is_nonempty_string(entry.lhs), 'buffer action lhs must be a non-empty string')
		assert(is_nonempty_string(entry.desc), 'buffer action desc is required for ' .. entry.lhs)
		assert(not keymaps.never_mapped[entry.lhs], 'refusing to map protected key: ' .. entry.lhs)
		assert(not seen_lhs[entry.lhs], 'duplicate buffer action lhs: ' .. entry.lhs)
		assert(
			type(entry.rhs) == 'function' or (type(entry.rhs) == 'string' and entry.rhs ~= ''),
			'buffer action rhs must be a function or non-empty string for ' .. entry.lhs
		)
		seen_lhs[entry.lhs] = true
		combined[#combined + 1] = {
			lhs = entry.lhs,
			rhs = entry.rhs,
			mode = entry.mode or 'n',
			desc = entry.desc,
			label = entry.label,
			group = entry.group or 'General',
			nowait = entry.nowait,
			enabled = entry.enabled,
			target = entry.target,
			menu_id = entry.menu_id,
		}
	end

	if opts.include_menus ~= false then
		local menus = M.list_menus()
		for i = 1, #menus do
			local spec = menus[i]
			if not seen_lhs[spec.prefix] then
				seen_lhs[spec.prefix] = true
				local menu_id = spec.id
				combined[#combined + 1] = {
					lhs = spec.prefix,
					rhs = function()
						M.open_menu(menu_id, {
							source_buf = buf,
							repo = repo ~= '' and repo or (vim.b[buf].better_git_repo or ''),
							context = context,
						})
					end,
					mode = 'n',
					desc = spec.desc,
					label = spec.title,
					group = spec.group or 'Menus',
					nowait = true,
					menu_id = menu_id,
				}
			end
		end
	end

	if opts.include_run ~= false and not seen_lhs['!'] then
		seen_lhs['!'] = true
		combined[#combined + 1] = {
			lhs = '!',
			rhs = function()
				local target_repo = repo ~= '' and repo or (vim.b[buf].better_git_repo or '')
				require('better_git.run').prompt(target_repo)
			end,
			mode = 'n',
			desc = 'Run git command',
			group = 'Actions',
			nowait = true,
		}
	end

	if opts.include_dispatch ~= false and not seen_lhs['?'] then
		combined[#combined + 1] = {
			lhs = '?',
			rhs = function()
				M.open_dispatch(buf)
			end,
			mode = 'n',
			desc = 'Open dispatch menu',
			group = 'General',
			nowait = true,
		}
	end

	local km_entries = {}
	for i = 1, #combined do
		local entry = combined[i]
		km_entries[#km_entries + 1] = {
			mode = entry.mode,
			lhs = entry.lhs,
			rhs = entry.rhs,
			desc = entry.desc,
			group = entry.group,
			nowait = entry.nowait,
		}
	end
	keymaps.apply(buf, km_entries)

	buffers[buf] = {
		buf = buf,
		view = opts.view or vim.bo[buf].filetype,
		repo = repo,
		context = context,
		entries = combined,
	}

	api.nvim_create_autocmd('BufWipeout', {
		buffer = buf,
		once = true,
		callback = function()
			buffers[buf] = nil
		end,
	})

	return combined
end

---@param buf integer
---@return table?
function M.get_buffer(buf)
	return buffers[buf]
end

---@param buf integer
---@return table[]
function M.buffer_entries(buf)
	local info = buffers[buf]
	return info and info.entries or {}
end

---Reset registered menus (primarily for isolated unit tests).
function M.clear_menus_for_test()
	menus_by_id = {}
	menu_id_by_prefix = {}
	next_menu_seq = 0
end

return M
