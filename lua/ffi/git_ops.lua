-- Lazily loaded libuv wrappers for structured Rust/git2 primitives exported
-- by `src/git.rs`. Callers use these through `require('ffi.git')`.
local M = {}

local pending = {}

local cdef = [[
	int32_t ffi_git_discover(const char *path, char *out, size_t capacity, size_t *out_needed);
	int32_t ffi_git_head(const char *path, char *out, size_t capacity, size_t *out_needed);
	int32_t ffi_git_changes(const char *path, char *out, size_t capacity, size_t *out_needed);
	int32_t ffi_git_stashes(const char *path, char *out, size_t capacity, size_t *out_needed);
	int32_t ffi_git_revwalk(
		const char *path,
		const char *include_ref,
		const char *exclude_ref,
		size_t limit,
		char *out,
		size_t capacity,
		size_t *out_needed
	);
	int32_t ffi_git_diff_file(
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
		assert(lib.ffi_git_discover, 'native library is missing ffi_git_discover')
		assert(lib.ffi_git_head, 'native library is missing ffi_git_head')
		assert(lib.ffi_git_changes, 'native library is missing ffi_git_changes')
		assert(lib.ffi_git_stashes, 'native library is missing ffi_git_stashes')
		assert(lib.ffi_git_revwalk, 'native library is missing ffi_git_revwalk')
		assert(lib.ffi_git_diff_file, 'native library is missing ffi_git_diff_file')
	end)
	if ok then
		library_path = loader.path
	else
		load_error = ('Cannot load Git native exports from %s: %s. Run cargo build --release and restart Neovim.'):format(
			loader.path,
			err
		)
	end
	return library_path, load_error
end

-- libuv workers execute in isolated Lua states, so pass at most 8 primitives
-- and perform an exact-size retry when the native call returns -2.
local function worker(lib_path, decls, kind, dir, arg1, arg2, flag, limit)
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
				size = lib.ffi_git_discover(dir, out, capacity, needed)
			elseif kind == 'head' then
				size = lib.ffi_git_head(dir, out, capacity, needed)
			elseif kind == 'changes' then
				size = lib.ffi_git_changes(dir, out, capacity, needed)
			elseif kind == 'stashes' then
				size = lib.ffi_git_stashes(dir, out, capacity, needed)
			elseif kind == 'revwalk' then
				size = lib.ffi_git_revwalk(dir, arg1 ~= '' and arg1 or nil, arg2 ~= '' and arg2 or nil, limit, out, capacity, needed)
			else
				size = lib.ffi_git_diff_file(dir, arg1, arg2 ~= '' and arg2 or nil, flag, limit, out, capacity, needed)
			end
			if size >= 0 then
				return ffi.string(out, size), nil
			elseif size ~= buffer_too_small then
				return '', 'Git lookup failed (native status ' .. tonumber(size) .. ')'
			end
			local req = tonumber(needed[0]) or 0
			if req > capacity and req <= max_cap then
				capacity = req
			elseif req > max_cap then
				return '', 'Git response exceeds the native buffer limit'
			else
				capacity = capacity * 2
			end
		end
		return '', 'Git response exceeds the native buffer limit'
	end)
	if not ok then
		return '', tostring(payload)
	end
	return payload, diagnostic
end

local function enqueue(kind, dir, arg1, arg2, flag, limit, callback)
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
					callback(nil, 'Failed to decode Git response: ' .. tostring(decoded))
					return
				end
				callback(decoded, nil)
			end)
		end)
		assert(work, 'could not create native Git worker')
	end)
	if not created then
		return false, tostring(create_err)
	end
	pending[work] = true
	local ok, queued, queue_err = pcall(work.queue, work, lib_path, cdef, kind, dir, arg1, arg2, flag, limit)
	if not ok or not queued then
		pending[work] = nil
		return false, tostring(ok and queue_err or queued)
	end
	return true
end

function M.discover(dir, callback)
	return enqueue('discover', dir, '', '', 0, 0, callback)
end

function M.head(dir, callback)
	return enqueue('head', dir, '', '', 0, 0, callback)
end

function M.changes(dir, callback)
	return enqueue('changes', dir, '', '', 0, 0, callback)
end

function M.stashes(dir, callback)
	return enqueue('stashes', dir, '', '', 0, 0, callback)
end

function M.revwalk(dir, opts, callback)
	if type(opts) == 'function' then
		callback = opts
		opts = {}
	end
	opts = opts or {}
	local include_ref = opts.include or ''
	local exclude_ref = opts.exclude or ''
	assert(type(include_ref) == 'string' and not include_ref:find('\0', 1, true), 'opts.include must not contain NUL bytes')
	assert(type(exclude_ref) == 'string' and not exclude_ref:find('\0', 1, true), 'opts.exclude must not contain NUL bytes')
	local limit = tonumber(opts.limit) or 0
	return enqueue('revwalk', dir, include_ref, exclude_ref, 0, limit, callback)
end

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
