-- Interactive `?` dispatch menu for Better Git buffers.
-- Generates `"This buffer"` directly from `better_git.registry` metadata and
-- lists every registered menu prefix so pressing a key in `?` executes the same
-- behavior as pressing it directly in the source buffer.
local M = {}

local api = vim.api
local menu = require 'better_git.menu'
local registry = require 'better_git.registry'

---@param source_buf integer
---@param opts? { source_win?: integer, repo?: string, repo_data?: table }
---@return table session
function M.open(source_buf, opts)
	opts = opts or {}
	registry.ensure_builtin_menus()

	local valid_source = source_buf and api.nvim_buf_is_valid(source_buf)
	local source_win = opts.source_win
	if not source_win or not api.nvim_win_is_valid(source_win) then
		source_win = api.nvim_get_current_win()
	end
	local buf_info = valid_source and registry.get_buffer(source_buf) or nil
	local repo = opts.repo
	if (not repo or repo == '') and buf_info then
		repo = buf_info.repo
	end
	if (not repo or repo == '') and valid_source then
		repo = vim.b[source_buf].better_git_repo
	end

	local buf_items = {}
	local entries = buf_info and buf_info.entries or {}
	for i = 1, #entries do
		local entry = entries[i]
		-- Exclude auto-wired menu prefixes and `?` itself from "This buffer"
		-- so menus appear grouped below and `?` stays a safe no-op.
		if entry.menu_id == nil and entry.lhs ~= '?' then
			local target_rhs = entry.rhs
			local target_desc = entry.desc
			buf_items[#buf_items + 1] = {
				key = entry.lhs,
				label = entry.label or entry.desc,
				desc = target_desc,
				enabled = entry.enabled,
				run = function(ctx)
					if not ctx.source_buf or not api.nvim_buf_is_valid(ctx.source_buf) then
						vim.notify('Source buffer is no longer open', vim.log.levels.WARN)
						return
					end
					if api.nvim_get_current_buf() ~= ctx.source_buf then
						local win = vim.fn.bufwinid(ctx.source_buf)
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
						local keys = vim.api.nvim_replace_termcodes(target_rhs, true, false, true)
						vim.api.nvim_feedkeys(keys, 'm', false)
					end
				end,
			}
		end
	end

	local groups = {}
	if #buf_items > 0 then
		groups[#groups + 1] = {
			title = 'This buffer',
			items = buf_items,
		}
	end

	local menu_groups = {}
	local group_order = {}
	local all_menus = registry.list_menus()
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
			desc = spec.desc,
			submenu = spec.id,
		}
	end
	for i = 1, #group_order do
		local gname = group_order[i]
		groups[#groups + 1] = {
			title = gname,
			items = menu_groups[gname],
		}
	end

	local dispatch_spec = {
		id = 'dispatch',
		prefix = '?',
		title = 'Dispatch',
		desc = 'Open dispatch menu',
		groups = groups,
	}

	return menu.open(dispatch_spec, {
		source_buf = valid_source and source_buf or nil,
		source_win = source_win,
		repo = repo,
		repo_data = opts.repo_data,
	})
end

return M
