-- Per-repository transient menu argument store with atomic JSON defaults.
-- Session overrides live in memory; `<C-s>` saves the current menu's arguments
-- to `stdpath('state')/better_git/menu_defaults.json`, and `<C-r>` resets them
-- to built-in defaults while removing the saved override for that menu/repo.
local M = {}

local path_lib = require 'lib.path'

local UNSET = {}
---@type string?
local override_dir = nil
---@type table<string, table<string, table<string, any>>>
local session = {}
---@type table<string, table<string, table<string, any>>>?
local disk_cache = nil

local function normalize_repo(repo)
	if not repo or repo == '' then
		return ''
	end
	return path_lib.normalize(repo)
end

local function state_dir()
	return override_dir or (vim.fn.stdpath 'state' .. '/better_git')
end

---@return string
function M.defaults_path()
	return state_dir() .. '/menu_defaults.json'
end

---@param dir string?
function M.set_state_dir(dir)
	override_dir = dir
	disk_cache = nil
end

local function read_disk(force_reload)
	if not force_reload and disk_cache ~= nil then
		return disk_cache
	end
	local filepath = M.defaults_path()
	if vim.fn.filereadable(filepath) == 0 then
		disk_cache = {}
		return disk_cache
	end
	local lines = vim.fn.readfile(filepath)
	local ok, decoded = pcall(vim.json.decode, table.concat(lines, '\n'))
	if not ok or type(decoded) ~= 'table' then
		disk_cache = {}
		return disk_cache
	end
	disk_cache = decoded
	return disk_cache
end

local function to_json_object(value)
	if type(value) ~= 'table' then
		return value
	end
	if next(value) == nil then
		return vim.empty_dict()
	end
	local out = {}
	for k, v in pairs(value) do
		out[k] = to_json_object(v)
	end
	return out
end

local function write_disk(data)
	local dir = state_dir()
	vim.fn.mkdir(dir, 'p', '0700')
	local filepath = M.defaults_path()
	local temp = filepath .. '.' .. vim.fn.getpid() .. '.tmp'
	local encoded = vim.json.encode(to_json_object(data))
	local ok, err = pcall(function()
		assert(vim.fn.writefile({ encoded }, temp) == 0, 'Cannot write ' .. temp)
		assert(vim.uv.fs_rename(temp, filepath))
	end)
	if not ok then
		vim.fn.delete(temp)
		error(err)
	end
	disk_cache = data
end

local function normalize_option_value(value)
	if value == nil or value == '' then
		return nil
	end
	return tostring(value)
end

local function builtin_default(def)
	if def.kind == 'switch' then
		return def.default == true
	end
	return normalize_option_value(def.default)
end

local function find_def(arg_defs, arg_id)
	if not arg_defs then
		return nil
	end
	for i = 1, #arg_defs do
		local def = arg_defs[i]
		if (def.id or def.key) == arg_id then
			return def
		end
	end
	return nil
end

local function ensure_session_menu(repo_key, menu_id)
	if not session[repo_key] then
		session[repo_key] = {}
	end
	if not session[repo_key][menu_id] then
		session[repo_key][menu_id] = {}
	end
	return session[repo_key][menu_id]
end

local function saved_menu(repo_key, menu_id)
	local all = read_disk()
	local repo_tbl = all[repo_key]
	if type(repo_tbl) ~= 'table' then
		return nil
	end
	local menu_tbl = repo_tbl[menu_id]
	if type(menu_tbl) ~= 'table' then
		return nil
	end
	return menu_tbl
end

---Resolve effective argument values for `(repo, menu_id)`.
---Precedence: session override > saved JSON default > built-in default.
---@param repo string
---@param menu_id string
---@param arg_defs table[]?
---@return table<string, boolean|string|nil>
function M.resolve(repo, menu_id, arg_defs)
	local repo_key = normalize_repo(repo)
	local sess = session[repo_key] and session[repo_key][menu_id] or nil
	local saved = saved_menu(repo_key, menu_id)
	local out = {}
	if arg_defs then
		for i = 1, #arg_defs do
			local def = arg_defs[i]
			local id = def.id or def.key
			if sess and sess[id] ~= nil then
				if sess[id] == UNSET then
					out[id] = nil
				else
					out[id] = sess[id]
				end
			elseif saved and saved[id] ~= nil then
				if def.kind == 'switch' then
					out[id] = saved[id] == true
				else
					out[id] = normalize_option_value(saved[id])
				end
			else
				out[id] = builtin_default(def)
			end
		end
	end
	return out
end

---@param repo string
---@param menu_id string
---@param arg_id string
---@param arg_defs table[]?
---@return boolean|string|nil
function M.get(repo, menu_id, arg_id, arg_defs)
	if arg_defs ~= nil then
		return M.resolve(repo, menu_id, arg_defs)[arg_id]
	end
	local repo_key = normalize_repo(repo)
	local sess = session[repo_key] and session[repo_key][menu_id] or nil
	if sess and sess[arg_id] ~= nil then
		if sess[arg_id] == UNSET then
			return nil
		end
		return sess[arg_id]
	end
	local saved = saved_menu(repo_key, menu_id)
	if saved and saved[arg_id] ~= nil then
		if type(saved[arg_id]) == 'boolean' then
			return saved[arg_id]
		end
		return normalize_option_value(saved[arg_id])
	end
	return nil
end

---@param repo string
---@param menu_id string
---@param arg_id string
---@param value boolean|string|nil
---@param arg_defs table[]?
---@return boolean|string|nil
function M.set(repo, menu_id, arg_id, value, arg_defs)
	local repo_key = normalize_repo(repo)
	local sess = ensure_session_menu(repo_key, menu_id)
	local def = find_def(arg_defs, arg_id)
	if def and def.kind == 'switch' then
		local b = value == true
		sess[arg_id] = b
		return b
	end
	if type(value) == 'boolean' then
		sess[arg_id] = value
		return value
	end
	local norm = normalize_option_value(value)
	-- Store UNSET sentinel so clearing an option overrides a saved non-empty default.
	sess[arg_id] = norm == nil and UNSET or norm
	return norm
end

---@param repo string
---@param menu_id string
---@param arg_id string
---@param arg_defs table[]?
---@return boolean
function M.toggle(repo, menu_id, arg_id, arg_defs)
	local cur = M.get(repo, menu_id, arg_id, arg_defs)
	local next_val = not (cur == true)
	M.set(repo, menu_id, arg_id, next_val, arg_defs)
	return next_val
end

---Persist the current effective arguments for `(repo, menu_id)` as defaults.
---@param repo string
---@param menu_id string
---@param arg_defs table[]?
---@return table<string, boolean|string>
function M.save_defaults(repo, menu_id, arg_defs)
	local repo_key = normalize_repo(repo)
	local resolved = arg_defs and M.resolve(repo_key, menu_id, arg_defs) or nil
	-- Refresh from disk before mutating so concurrent Neovim sessions keep their entries.
	local all = vim.deepcopy(read_disk(true))
	local entry = {}
	if arg_defs and resolved then
		for i = 1, #arg_defs do
			local def = arg_defs[i]
			local id = def.id or def.key
			local val = resolved[id]
			if def.kind == 'switch' then
				entry[id] = val == true
			elseif val ~= nil and val ~= '' then
				entry[id] = tostring(val)
			elseif builtin_default(def) ~= nil then
				-- Persist '' so clearing an option with a non-nil built-in default
				-- resolves back to nil instead of reverting after reload.
				entry[id] = ''
			end
		end
	else
		local sess = session[repo_key] and session[repo_key][menu_id] or nil
		if sess then
			for id, val in pairs(sess) do
				if val == UNSET then
					entry[id] = ''
				else
					entry[id] = val
				end
			end
		end
	end
	if not all[repo_key] or type(all[repo_key]) ~= 'table' then
		all[repo_key] = {}
	end
	all[repo_key][menu_id] = entry
	write_disk(all)
	return vim.deepcopy(entry)
end

---Reset `(repo, menu_id)` to built-in defaults and remove only its saved
---override from `menu_defaults.json`.
---@param repo string
---@param menu_id string
---@param arg_defs table[]?
---@return table<string, boolean|string|nil>
function M.reset(repo, menu_id, arg_defs)
	local repo_key = normalize_repo(repo)
	if session[repo_key] then
		session[repo_key][menu_id] = nil
		if next(session[repo_key]) == nil then
			session[repo_key] = nil
		end
	end
	-- Refresh from disk before mutating so concurrent Neovim sessions keep their entries.
	local all = vim.deepcopy(read_disk(true))
	if type(all[repo_key]) == 'table' and all[repo_key][menu_id] ~= nil then
		all[repo_key][menu_id] = nil
		if next(all[repo_key]) == nil then
			all[repo_key] = nil
		end
		write_disk(all)
	end
	return M.resolve(repo_key, menu_id, arg_defs)
end

---Build CLI argv flags from resolved argument values.
---@param repo string
---@param menu_id string
---@param arg_defs table[]?
---@return string[]
function M.to_cli_args(repo, menu_id, arg_defs)
	local argv = {}
	if not arg_defs then
		return argv
	end
	local resolved = M.resolve(repo, menu_id, arg_defs)
	for i = 1, #arg_defs do
		local def = arg_defs[i]
		local id = def.id or def.key
		local flag = def.flag
		local val = resolved[id]
		if flag and flag ~= '' then
			if def.kind == 'switch' then
				if val == true then
					argv[#argv + 1] = flag
				end
			elseif val ~= nil and val ~= '' then
				if def.separate then
					argv[#argv + 1] = flag
					argv[#argv + 1] = tostring(val)
				elseif flag:sub(-1) == '=' then
					argv[#argv + 1] = flag .. tostring(val)
				elseif flag:sub(1, 2) == '--' then
					argv[#argv + 1] = flag .. '=' .. tostring(val)
				else
					argv[#argv + 1] = flag .. tostring(val)
				end
			end
		end
	end
	return argv
end

---Clear in-memory session overrides and cached disk reads (primarily for tests).
function M.clear_session()
	session = {}
	disk_cache = nil
end

return M
