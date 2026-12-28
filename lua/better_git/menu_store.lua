-- Per-repository in-memory menu argument store for Better Git.
-- Precedence: session override > `vim.g.better_git_defaults` (settable via `.nvim.lua`)
-- > built-in argument default. No JSON state files or save/reset bindings are used.
local M = {}

local path_lib = require 'lib.path'

local UNSET = {}
---@type table<string, table<string, table<string, any>>>
local session = {}

local function normalize_repo(repo)
	if not repo or repo == '' then
		return ''
	end
	return path_lib.normalize(repo)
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

-- Supports both repo-keyed (`{ ['/path/to/repo'] = { commit = { ... } } }`)
-- and flat (`{ commit = { ... } }`) forms on `vim.g.better_git_defaults`.
local function configured_defaults(repo_key, menu_id)
	local defaults = vim.g.better_git_defaults
	if type(defaults) ~= 'table' then
		return nil
	end
	if repo_key ~= '' then
		local direct = defaults[repo_key]
		if type(direct) == 'table' and type(direct[menu_id]) == 'table' then
			return direct[menu_id]
		end
		for k, v in pairs(defaults) do
			if type(k) == 'string' and type(v) == 'table' and (k:sub(1, 1) == '/' or k:sub(1, 1) == '~') then
				if normalize_repo(k) == repo_key and type(v[menu_id]) == 'table' then
					return v[menu_id]
				end
			end
		end
	end
	if type(defaults[menu_id]) == 'table' then
		return defaults[menu_id]
	end
	return nil
end

---Resolve effective argument values for `(repo, menu_id)`.
---@param repo string
---@param menu_id string
---@param arg_defs table[]?
---@return table<string, boolean|string|nil>
function M.resolve(repo, menu_id, arg_defs)
	local repo_key = normalize_repo(repo)
	local sess = session[repo_key] and session[repo_key][menu_id] or nil
	local cfg = configured_defaults(repo_key, menu_id)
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
			elseif cfg and cfg[id] ~= nil then
				if def.kind == 'switch' then
					out[id] = cfg[id] == true
				else
					out[id] = normalize_option_value(cfg[id])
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
	local cfg = configured_defaults(repo_key, menu_id)
	if cfg and cfg[arg_id] ~= nil then
		if type(cfg[arg_id]) == 'boolean' then
			return cfg[arg_id]
		end
		return normalize_option_value(cfg[arg_id])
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
	-- Store UNSET sentinel so clearing an option overrides a non-nil default.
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

---Clear in-memory session overrides (primarily for tests).
function M.clear_session()
	session = {}
end

return M
