---@mod ffi.better_git Asynchronous structured Git queries through Rust git2
---@brief [[
---Lazily wraps the versioned `*_v1` Rust/git2 exports in the shared native
---library (`libffi`). All queries execute on libuv worker threads and decode
---their structured JSON payloads on Neovim's main loop.
---
---Nothing is loaded until the first query runs. Build the library with
---`cargo build --release` before invoking any API. See |better-start-nvim-ffi|
---for ABI details.
---@brief ]]
local M = {}

local pending = {}

local cdef = [[
	int32_t ffi_git_discover_v1(const char *path, char *out, size_t capacity, size_t *out_needed);
	int32_t ffi_git_status_v1(const char *path, size_t max_recent, char *out, size_t capacity, size_t *out_needed);
	int32_t ffi_git_diff_file_v1(
		const char *path,
		const char *file_path,
		const char *old_path,
		int32_t staged,
		size_t max_bytes,
		char *out,
		size_t capacity,
		size_t *out_needed
	);
]]

local library_path, load_error

local function ensure_library()
	if library_path or load_error then
		return library_path, load_error
	end
	local loader = require 'ffi.loader'
	local ok, err = pcall(function()
		local ffi = require 'ffi'
		ffi.cdef(cdef)
		local lib = ffi.load(loader.path)
		assert(lib.ffi_git_discover_v1, 'native library is missing ffi_git_discover_v1')
		assert(lib.ffi_git_status_v1, 'native library is missing ffi_git_status_v1')
		assert(lib.ffi_git_diff_file_v1, 'native library is missing ffi_git_diff_file_v1')
	end)
	if ok then
		library_path = loader.path
	else
		load_error = ('Cannot load Better Git native exports from %s: %s. Run cargo build --release and restart Neovim.'):format(
			loader.path,
			err
		)
	end
	return library_path, load_error
end

-- libuv workers execute in isolated Lua states, so pass primitives only and
-- perform at most one exact-size retry when the native call returns -2.
local function worker(lib_path, decls, kind, dir, arg1, arg2, flag, limit_bytes)
	local buffer_too_small = -2
	local init_cap = 4096
	local max_cap = 32 * 1024 * 1024
	local ok, payload, diagnostic = pcall(function()
		local ffi = require 'ffi'
		ffi.cdef(decls)
		local lib = ffi.load(lib_path)
		local needed = ffi.new 'size_t[1]'
		local capacity = init_cap
		local attempts = 0
		while capacity <= max_cap and attempts < 8 do
			attempts = attempts + 1
			local out = ffi.new('char[?]', capacity)
			local size
			if kind == 'discover' then
				size = lib.ffi_git_discover_v1(dir, out, capacity, needed)
			elseif kind == 'status' then
				size = lib.ffi_git_status_v1(dir, arg1, out, capacity, needed)
			else
				size = lib.ffi_git_diff_file_v1(dir, arg1, arg2 ~= '' and arg2 or nil, flag, limit_bytes, out, capacity, needed)
			end
			if size >= 0 then
				return ffi.string(out, size), nil
			elseif size ~= buffer_too_small then
				return '', 'Better Git lookup failed (native status ' .. tonumber(size) .. ')'
			end
			local req = tonumber(needed[0]) or 0
			if req > capacity and req <= max_cap then
				capacity = req
			elseif req > max_cap then
				return '', 'Better Git response exceeds the native buffer limit'
			else
				capacity = capacity * 2
			end
		end
		return '', 'Better Git response exceeds the native buffer limit'
	end)
	if not ok then
		return '', tostring(payload)
	end
	return payload, diagnostic
end

local function enqueue(kind, dir, arg1, arg2, flag, limit_bytes, callback)
	assert(type(dir) == 'string' and not dir:find('\0', 1, true), 'dir must be a string without NUL bytes')
	assert(type(callback) == 'function', 'callback must be a function')
	local lib_path, err = ensure_library()
	if not lib_path then
		vim.schedule(function()
			callback(nil, err)
		end)
		return false, err
	end
	dir = vim.fn.fnamemodify(dir, ':p')
	local work
	local created, create_err = pcall(function()
		work = vim.uv.new_work(worker, function(payload, diagnostic)
			pending[work] = nil
			vim.schedule(function()
				if diagnostic then
					callback(nil, diagnostic)
					return
				end
				local decoded_ok, decoded = pcall(vim.json.decode, payload)
				if not decoded_ok then
					callback(nil, 'Failed to decode Better Git response: ' .. tostring(decoded))
					return
				end
				callback(decoded, nil)
			end)
		end)
		assert(work, 'could not create Better Git native worker')
	end)
	if not created then
		return false, tostring(create_err)
	end
	pending[work] = true
	local ok, queued, queue_err = pcall(work.queue, work, lib_path, cdef, kind, dir, arg1, arg2, flag, limit_bytes)
	if not ok or not queued then
		pending[work] = nil
		return false, tostring(ok and queue_err or queued)
	end
	return true
end

---Discover the Git repository containing `dir`.
---@param dir string
---@param callback fun(info?: { root: string, git_dir: string, bare: boolean }, err?: string)
---@return boolean queued
---@return string? error
function M.discover(dir, callback)
	return enqueue('discover', dir, 0, '', 0, 0, callback)
end

---Fetch structured repository status asynchronously.
---@param dir string
---@param opts? { max_recent?: integer }|fun(status?: table, err?: string)
---@param callback? fun(status?: table, err?: string)
---@return boolean queued
---@return string? error
function M.status(dir, opts, callback)
	if type(opts) == 'function' then
		callback = opts
		opts = {}
	end
	opts = opts or {}
	local max_recent = tonumber(opts.max_recent) or 10
	return enqueue('status', dir, max_recent, '', 0, 0, callback)
end

---Fetch structured single-file diff asynchronously.
---@param dir string
---@param req { path: string, old_path?: string, staged?: boolean, max_bytes?: integer }
---@param callback fun(diff?: table, err?: string)
---@return boolean queued
---@return string? error
function M.diff_file(dir, req, callback)
	assert(type(req) == 'table', 'req must be a table')
	assert(type(req.path) == 'string' and not req.path:find('\0', 1, true), 'req.path must be a string without NUL bytes')
	local old_path = req.old_path or ''
	assert(type(old_path) == 'string' and not old_path:find('\0', 1, true), 'req.old_path must not contain NUL bytes')
	local staged = req.staged and 1 or 0
	local max_bytes = tonumber(req.max_bytes) or 0
	return enqueue('diff_file', dir, req.path, old_path, staged, max_bytes, callback)
end

return M
