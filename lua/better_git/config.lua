local M = {
	sections = {
		'Conflicts',
		'Untracked',
		'Unstaged',
		'Staged',
		'Stashes',
		'Incoming',
		'Outgoing',
		'Unpulled from pushRemote',
		'Unpushed to pushRemote',
		'Recent commits',
	},
	folded = {
		'Recent commits',
		'Incoming',
		'Outgoing',
		'Unpulled from pushRemote',
		'Unpushed to pushRemote',
		'Stashes',
	},
	page_size = 100,
	keys = {},
	defaults = {},
	custom_commands = {},
	browse_hosts = {},
}
local function path(root, family)
	return vim.fn.stdpath 'state' .. '/better-git/' .. vim.fn.sha256(vim.json.encode { root, family }) .. '.json'
end

function M.options(root, family)
	local defaults = vim.deepcopy(M.defaults[family] or {})
	local file = path(root, family)
	if vim.fn.filereadable(file) == 1 then
		local ok, value = pcall(vim.json.decode, table.concat(vim.fn.readfile(file), '\n'))
		if ok and type(value) == 'table' then
			return value
		end
		vim.notify('Could not read Better Git menu defaults: ' .. file, vim.log.levels.WARN)
	end
	return defaults
end

function M.persist(root, family, options)
	local file = path(root, family)
	vim.fn.mkdir(vim.fs.dirname(file), 'p')
	local temp = file .. '.' .. vim.fn.getpid() .. '.tmp'
	assert(vim.fn.writefile({ vim.json.encode(options) }, temp) == 0, 'Unable to save menu defaults')
	assert(vim.uv.fs_rename(temp, file))
end

---Remove any persisted menu defaults file for the repository and family.
---@param root string
---@param family string
function M.reset(root, family)
	local file = path(root, family)
	if vim.uv.fs_stat(file) then
		assert(vim.uv.fs_unlink(file))
	end
end

function M.configure(opts)
	for k, v in pairs(opts) do
		if k == 'page_size' then
			assert(
				type(v) == 'number' and v >= 1 and v <= 100 and v == math.floor(v),
				'page_size must be 1 through 100'
			)
		elseif k == 'placement' then
			assert(vim.tbl_contains({ 'current', 'tab', 'split', 'vsplit' }, v), 'Unknown placement')
		elseif k == 'executable' then
			require('better_git.jobs').executable = v
		elseif k == 'custom_commands' then
			require('better_git.custom').validate(v)
		elseif k == 'browse_hosts' then
			assert(type(v) == 'table', 'browse_hosts must be a table')
			local valid_forges = {
				github = true,
				gitlab = true,
				bitbucket = true,
				gitea = true,
				sourcehut = true,
				azure = true,
			}
			for host_key, spec in pairs(v) do
				assert(type(host_key) == 'string' and host_key ~= '', 'browse_hosts keys must be non-empty strings')
				assert(
					type(spec) == 'function' or (type(spec) == 'string' and valid_forges[spec]),
					'browse_hosts[' .. host_key .. '] must be a forge preset or builder function'
				)
			end
		elseif k ~= 'keys' and k ~= 'sections' and k ~= 'folded' and k ~= 'defaults' then
			error('Unknown Better Git option: ' .. k)
		end
		M[k] = vim.deepcopy(v)
	end
end
return M
