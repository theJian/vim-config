-- Better Git keymap policy built on `lib.keymap`.
-- Enforces the Interaction contract's protected keys across all Better Git buffers.
local M = {}
local keymap = require 'lib.keymap'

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

---@param buf integer
---@param entries table[]
function M.apply(buf, entries)
	keymap.apply(buf, entries, { forbidden = never_mapped })
end

---@param buf integer
---@return table[]
function M.get(buf)
	return keymap.get(buf)
end

M.never_mapped = never_mapped

return M
