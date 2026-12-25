-- Declarative buffer-local keymap registry.
-- Installs mappings and retains their metadata so help popups and menus can be
-- generated directly from the active registry without drift.
local M = {}
local api = vim.api

---@type table<integer, table[]>
local by_buf = {}

---Install buffer-local mappings and store their metadata for `buf`.
---@param buf integer
---@param entries table[] List of { mode?, lhs, rhs, desc, group?, nowait? }
---@param opts? { forbidden?: table<string, boolean> }
function M.apply(buf, entries, opts)
	local forbidden = opts and opts.forbidden or nil
	local stored = {}
	for _, entry in ipairs(entries) do
		assert(type(entry.lhs) == 'string' and entry.lhs ~= '', 'mapping lhs must be a non-empty string')
		assert(type(entry.desc) == 'string' and entry.desc ~= '', 'mapping desc is required for ' .. entry.lhs)
		if forbidden then
			assert(not forbidden[entry.lhs], 'refusing to map protected key: ' .. entry.lhs)
		end
		local mode = entry.mode or 'n'
		vim.keymap.set(mode, entry.lhs, entry.rhs, {
			buffer = buf,
			silent = true,
			nowait = entry.nowait == true,
			desc = entry.desc,
		})
		stored[#stored + 1] = {
			mode = mode,
			lhs = entry.lhs,
			desc = entry.desc,
			group = entry.group or 'General',
		}
	end
	by_buf[buf] = stored
	api.nvim_create_autocmd('BufWipeout', {
		buffer = buf,
		once = true,
		callback = function()
			by_buf[buf] = nil
		end,
	})
end

---Return registered mapping metadata for `buf`.
---@param buf integer
---@return table[]
function M.get(buf)
	return by_buf[buf] or {}
end

return M
