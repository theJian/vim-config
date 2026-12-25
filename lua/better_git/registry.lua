-- Single buffer-local keymap registry for Better Git buffers.
-- Installs mappings and stores their metadata so the `?` help popup is
-- generated directly from the active registry and can never drift.
local M = {}
local api = vim.api

-- Interaction contract: keys Better Git must never map inside its buffers.
local never_mapped = {
	h = true,
	j = true,
	k = true,
	w = true,
	b = true,
	e = true,
	W = true,
	B = true,
	E = true,
	['0'] = true,
	['^'] = true,
	gg = true,
	G = true,
	H = true,
	M = true,
	L = true,
	['/'] = true,
	n = true,
	N = true,
	['*'] = true,
	['#'] = true,
	v = true,
	V = true,
	['<C-v>'] = true,
	y = true,
	z = true,
	zz = true,
	zt = true,
	zb = true,
	zh = true,
	zl = true,
	zH = true,
	zL = true,
	['<C-d>'] = true,
	['<C-u>'] = true,
	['<C-f>'] = true,
	['<C-b>'] = true,
	['<C-e>'] = true,
	['<C-y>'] = true,
	[':'] = true,
	[';'] = true,
}

---@type table<integer, table[]>
local by_buf = {}

---@param buf integer
---@param entries table[] List of { mode?, lhs, rhs, desc, group?, nowait? }
function M.apply(buf, entries)
	local stored = {}
	for _, entry in ipairs(entries) do
		assert(type(entry.lhs) == 'string' and entry.lhs ~= '', 'mapping lhs must be a non-empty string')
		assert(type(entry.desc) == 'string' and entry.desc ~= '', 'mapping desc is required for ' .. entry.lhs)
		assert(not never_mapped[entry.lhs], 'refusing to map protected key: ' .. entry.lhs)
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

---@param buf integer
---@return table[]
function M.get(buf)
	return by_buf[buf] or {}
end

M.never_mapped = never_mapped

return M
