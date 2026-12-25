-- Reusable filesystem path helpers.
-- Strictly lazy leaf module with no feature dependencies.
local M = {}

---Normalize a path to an absolute, symlink-resolved path without a trailing
---slash (except for the filesystem root `/`). Resolves the deepest existing
---ancestor when `path` does not yet exist on disk.
---@param path string
---@return string
function M.normalize(path)
	local p = vim.fn.fnamemodify(path, ':p')
	if #p > 1 then
		p = p:gsub('/+$', '')
	end
	local real = vim.uv.fs_realpath(p)
	if real then
		return #real > 1 and real:gsub('/+$', '') or real
	end
	local tail = {}
	local cur = p
	while true do
		local parent = vim.fs.dirname(cur)
		if not parent or parent == cur then
			break
		end
		tail[#tail + 1] = vim.fs.basename(cur)
		cur = parent
		local ancestor = vim.uv.fs_realpath(cur)
		if ancestor then
			ancestor = #ancestor > 1 and ancestor:gsub('/+$', '') or ancestor
			for i = #tail, 1, -1 do
				ancestor = (ancestor == '/' and '/' or (ancestor .. '/')) .. tail[i]
			end
			return ancestor
		end
	end
	return p
end

---Return true when `path` equals `root` or resides inside `root`.
---@param root string
---@param path string
---@return boolean
function M.is_inside(root, path)
	if not root or root == '' or not path or path == '' then
		return false
	end
	local norm_root = M.normalize(root)
	local norm_path = M.normalize(path)
	return norm_path == norm_root or norm_path:sub(1, #norm_root + 1) == norm_root .. '/'
end

---Escape control characters for safe single-line UI display while leaving raw
---paths untouched in structured metadata.
---@param text string
---@return string
function M.display(text)
	return (text:gsub('\r', '\\r'):gsub('\n', '\\n'):gsub('\t', '\\t'))
end

return M
