-- Lazily loaded libuv wrappers for structured Rust/git2 primitives exported
-- by `src/git.rs`. Workers return an 8-byte `uintptr_t` pointing at a
-- Rust-allocated `FfiBuf` containing MessagePack bytes so responses never copy
-- through libuv or trigger buffer-size retries; the main thread decodes with
-- Neovim's built-in C `vim.mpack.decode` and frees immediately via `ffi_git_free`.
local M = {}

local pending = {}

local cdef = [[
	typedef struct {
		const uint8_t *ptr;
		size_t len;
	} FfiBuf;

	void ffi_git_free(FfiBuf *buf);
	FfiBuf *ffi_git_discover(const char *path, int32_t *out_status);
	FfiBuf *ffi_git_head(const char *path, int32_t *out_status);
	FfiBuf *ffi_git_changes(const char *path, int32_t *out_status);
	FfiBuf *ffi_git_stashes(const char *path, int32_t *out_status);
	FfiBuf *ffi_git_revwalk(
		const char *path,
		const char *include_ref,
		const char *exclude_ref,
		size_t limit,
		int32_t *out_status
	);
	FfiBuf *ffi_git_diff_file(
		const char *path,
		const char *file_path,
		const char *old_path,
		int32_t staged,
		size_t max_bytes,
		int32_t *out_status
	);
]]

local required_symbols = {
	'ffi_git_free',
	'ffi_git_discover',
	'ffi_git_head',
	'ffi_git_changes',
	'ffi_git_stashes',
	'ffi_git_revwalk',
	'ffi_git_diff_file',
}

local library_path, load_error, ffi_mod, native_lib

local function ensure_library()
	if library_path or load_error then
		return library_path, load_error
	end
	local loader = require 'ffi.loader'
	local ok, err = pcall(function()
		local ffi = require 'ffi'
		ffi.cdef(cdef)
		local lib = ffi.load(loader.path)
		for _, sym in ipairs(required_symbols) do
			assert(lib[sym], 'native library is missing ' .. sym)
		end
		ffi_mod = ffi
		native_lib = lib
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

-- libuv workers execute in isolated Lua states, so pass at most 8 primitives.
-- Transfer the Rust-allocated pointer as raw `uintptr_t` bytes rather than a
-- Lua number so all 64 address bits are preserved without IEEE-754 rounding.
local function worker(lib_path, decls, kind, dir, arg1, arg2, flag, limit)
	local ok, payload, diagnostic = pcall(function()
		local ffi = require 'ffi'
		ffi.cdef(decls)
		local lib = ffi.load(lib_path)
		local status = ffi.new 'int32_t[1]'
		local buf
		if kind == 'discover' then
			buf = lib.ffi_git_discover(dir, status)
		elseif kind == 'head' then
			buf = lib.ffi_git_head(dir, status)
		elseif kind == 'changes' then
			buf = lib.ffi_git_changes(dir, status)
		elseif kind == 'stashes' then
			buf = lib.ffi_git_stashes(dir, status)
		elseif kind == 'revwalk' then
			buf = lib.ffi_git_revwalk(dir, arg1 ~= '' and arg1 or nil, arg2 ~= '' and arg2 or nil, limit, status)
		else
			buf = lib.ffi_git_diff_file(dir, arg1, arg2 ~= '' and arg2 or nil, flag, limit, status)
		end
		if buf == nil then
			return '', 'Git lookup failed (native status ' .. tonumber(status[0]) .. ')'
		end
		local ptr_box = ffi.new('uintptr_t[1]', ffi.cast('uintptr_t', buf))
		return ffi.string(ptr_box, ffi.sizeof 'uintptr_t'), nil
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
		work = vim.uv.new_work(worker, function(ptr_bytes, diagnostic)
			pending[work] = nil
			local decoded, read_err
			if diagnostic then
				read_err = diagnostic
			elseif type(ptr_bytes) ~= 'string' or #ptr_bytes ~= ffi_mod.sizeof 'uintptr_t' then
				read_err = 'Invalid native pointer size'
			else
				local ptr_box = ffi_mod.new 'uintptr_t[1]'
				ffi_mod.copy(ptr_box, ptr_bytes, #ptr_bytes)
				local buf = ffi_mod.cast('FfiBuf*', ptr_box[0])
				if buf == nil then
					read_err = 'Git lookup returned null buffer'
				else
					-- Always free immediately on the main thread before vim.schedule so
					-- Rust memory is reclaimed even if a scheduled callback is skipped.
					local decode_ok, result = pcall(function()
						assert(buf.ptr ~= nil and tonumber(buf.len) > 0, 'empty MessagePack buffer')
						return vim.mpack.decode(ffi_mod.string(buf.ptr, buf.len))
					end)
					native_lib.ffi_git_free(buf)
					if decode_ok then
						decoded = result
					else
						read_err = 'Failed to decode Git response: ' .. tostring(result)
					end
				end
			end
			vim.schedule(function()
				callback(decoded, read_err)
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
