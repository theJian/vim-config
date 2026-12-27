-- Declarative registry for Better Git transient menus and view-buffer actions.
-- Buffer keymaps, `?` dispatch entries, and transient menus are generated from
-- the same declarations so labels, keys, and availability predicates cannot drift.
local M = {}

local api = vim.api
local keymaps = require 'better_git.keymaps'

---@type table<string, table>
local menus_by_id = {}
---@type table<string, string>
local menu_id_by_prefix = {}
---@type integer
local next_menu_seq = 0

---@type table<integer, table>
local buffers = {}

local function is_nonempty_string(v)
	return type(v) == 'string' and v ~= ''
end

local reserved_menu_keys = {
	[vim.keycode '<Esc>'] = true,
	[vim.keycode 'q'] = true,
	[vim.keycode '<BS>'] = true,
	[vim.keycode '<Up>'] = true,
	[vim.keycode '<Down>'] = true,
	[vim.keycode '<Left>'] = true,
	[vim.keycode '<Right>'] = true,
	[vim.keycode '<CR>'] = true,
}

local reserved_arg_menu_keys = {
	[vim.keycode '<C-s>'] = true,
	[vim.keycode '<C-r>'] = true,
}

local function check_menu_control_key(key, has_args)
	local raw = vim.keycode(key)
	assert(not reserved_menu_keys[raw], 'refusing to bind reserved menu control key: ' .. key)
	if has_args then
		assert(not reserved_arg_menu_keys[raw], 'refusing to bind reserved menu control key: ' .. key)
	end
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
		local kind = arg.kind
		if kind == 'switch' then
			assert(arg.key:sub(1, 1) == '-', 'switch key must start with "-": ' .. arg.key)
		elseif kind == 'option' then
			assert(arg.key:sub(1, 1) == '=', 'option key must start with "=": ' .. arg.key)
		else
			error('menu argument kind must be "switch" or "option": ' .. tostring(kind))
		end
		assert(
			type(arg.label) == 'string' and arg.label ~= '' or type(arg.label) == 'function',
			'menu argument label is required: ' .. arg.key
		)
		local id = arg.id or arg.key
		check_menu_control_key(arg.key, true)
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
	local has_args = spec.arguments ~= nil and #spec.arguments > 0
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
			check_menu_control_key(item.key, has_args)
			assert(not seen_keys[item.key], 'duplicate menu item key: ' .. item.key)
			seen_keys[item.key] = true
			assert(
				type(item.label) == 'string' and item.label ~= '' or type(item.label) == 'function',
				'menu item label is required: ' .. item.key
			)
		end
	end
end

---Register (or replace by identical `id`) a declarative transient menu spec.
---@param spec table { id, prefix, title, desc, group?, order?, arguments?, groups?, live_context? }
---@return table spec
function M.define_menu(spec)
	assert(type(spec) == 'table', 'menu spec must be a table')
	assert(is_nonempty_string(spec.id), 'menu id must be a non-empty string')
	assert(is_nonempty_string(spec.prefix), 'menu prefix must be a non-empty string')
	assert(is_nonempty_string(spec.title), 'menu title must be a non-empty string')
	assert(is_nonempty_string(spec.desc), 'menu desc is required: ' .. spec.id)
	assert(spec.prefix ~= '?', 'refusing to register reserved dispatch prefix: ?')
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

---Lazily ensure built-in menus (such as `!` Run) are registered if present.
function M.ensure_builtin_menus()
	if package.loaded['better_git.run'] == nil and #api.nvim_get_runtime_file('lua/better_git/run.lua', false) == 0 then
		return
	end
	local run = require 'better_git.run'
	if type(run) == 'table' and type(run.ensure) == 'function' then
		run.ensure()
	end
end

---Bind declarative view-buffer actions through `better_git.keymaps.apply`,
---enforcing `never_mapped` protection and retaining full metadata for `?`
---dispatch so bindings and menus share a single source of truth.
---@param buf integer
---@param entries table[]
---@param opts? { view?: string, repo?: string, context?: table, include_menus?: boolean, include_dispatch?: boolean }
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
		M.ensure_builtin_menus()
		local menus = M.list_menus()
		for i = 1, #menus do
			local spec = menus[i]
			if not seen_lhs[spec.prefix] then
				seen_lhs[spec.prefix] = true
				local menu_id = spec.id
				combined[#combined + 1] = {
					lhs = spec.prefix,
					rhs = function()
						require('better_git.menu').open(menu_id, {
							source_buf = buf,
							source_win = api.nvim_get_current_win(),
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

	if opts.include_dispatch ~= false and not seen_lhs['?'] then
		combined[#combined + 1] = {
			lhs = '?',
			rhs = function()
				require('better_git.dispatch').open(buf)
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
