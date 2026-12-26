-- Lazily loaded libuv wrappers for structured Rust/git2 primitives exported
-- by `src/git.rs`. Workers return a raw 16-byte `FfiBuf` descriptor (`{ ptr, len }`)
-- pointing at Rust-allocated MessagePack bytes so responses never copy through
-- libuv or trigger buffer-size retries; the main thread decodes with Neovim's
-- built-in C `vim.mpack.decode` and frees immediately via `ffi_git_free`.
local M = {}

local pending = {}

local cdef = [[
	typedef struct {
		const uint8_t *ptr;
		size_t len;
	} FfiBuf;

	void ffi_git_free(FfiBuf *buf);
	int32_t ffi_git_discover(const char *path, FfiBuf *out);
	int32_t ffi_git_head(const char *path, FfiBuf *out);
	int32_t ffi_git_changes(const char *path, FfiBuf *out);
	int32_t ffi_git_stashes(const char *path, FfiBuf *out);
	int32_t ffi_git_revwalk(
		const char *path,
		const char *include_ref,
		const char *exclude_ref,
		size_t limit,
		FfiBuf *out
	);
	int32_t ffi_git_diff_file(
		const char *path,
		const char *file_path,
		const char *old_path,
		int32_t staged,
		size_t max_bytes,
		FfiBuf *out
	);
	int32_t ffi_git_file_fingerprint_v1(
		const char *path,
		const char *file_path,
		FfiBuf *out
	);
	int32_t ffi_git_diff_file_v1(
		const char *path,
		const char *file_path,
		const char *old_path,
		int32_t staged,
		int32_t untracked,
		uint32_t context_lines,
		size_t max_bytes,
		FfiBuf *out
	);
	int32_t ffi_git_stage_paths_v1(
		const char *path,
		const uint8_t *paths_mpack,
		size_t paths_len,
		FfiBuf *out
	);
	int32_t ffi_git_stage_all_v1(const char *path, FfiBuf *out);
	int32_t ffi_git_unstage_paths_v1(
		const char *path,
		const uint8_t *paths_mpack,
		size_t paths_len,
		FfiBuf *out
	);
	int32_t ffi_git_unstage_all_v1(const char *path, FfiBuf *out);
]]

local required_symbols = {
	'ffi_git_free',
	'ffi_git_discover',
	'ffi_git_head',
	'ffi_git_changes',
	'ffi_git_stashes',
	'ffi_git_revwalk',
	'ffi_git_diff_file',
	'ffi_git_file_fingerprint_v1',
	'ffi_git_diff_file_v1',
	'ffi_git_stage_paths_v1',
	'ffi_git_stage_all_v1',
	'ffi_git_unstage_paths_v1',
	'ffi_git_unstage_all_v1',
}

local library_path, load_error, native_lib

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
-- Transfer the `{ ptr, len }` `FfiBuf` descriptor as raw bytes rather than Lua
-- numbers so all 64 address bits are preserved without IEEE-754 rounding.
local function worker(lib_path, decls, kind, dir, arg1, arg2, flag, limit)
	local ok, payload, diagnostic = pcall(function()
		local ffi = require 'ffi'
		ffi.cdef(decls)
		local lib = ffi.load(lib_path)
		local out = ffi.new 'FfiBuf[1]'
		local rc
		if kind == 'discover' then
			rc = lib.ffi_git_discover(dir, out)
		elseif kind == 'head' then
			rc = lib.ffi_git_head(dir, out)
		elseif kind == 'changes' then
			rc = lib.ffi_git_changes(dir, out)
		elseif kind == 'stashes' then
			rc = lib.ffi_git_stashes(dir, out)
		elseif kind == 'revwalk' then
			rc = lib.ffi_git_revwalk(dir, arg1 ~= '' and arg1 or nil, arg2 ~= '' and arg2 or nil, limit, out)
		elseif kind == 'file_fingerprint_v1' then
			rc = lib.ffi_git_file_fingerprint_v1(dir, arg1, out)
		elseif kind == 'diff_file_v1' then
			local staged = flag % 2
			local untracked = math.floor(flag / 2) % 2
			local context_lines = math.floor(flag / 4)
			rc = lib.ffi_git_diff_file_v1(
				dir,
				arg1,
				arg2 ~= '' and arg2 or nil,
				staged,
				untracked,
				context_lines,
				limit,
				out
			)
		elseif kind == 'stage_paths_v1' then
			local ptr = limit > 0 and ffi.cast('const uint8_t *', arg1) or nil
			rc = lib.ffi_git_stage_paths_v1(dir, ptr, limit, out)
		elseif kind == 'stage_all_v1' then
			rc = lib.ffi_git_stage_all_v1(dir, out)
		elseif kind == 'unstage_paths_v1' then
			local ptr = limit > 0 and ffi.cast('const uint8_t *', arg1) or nil
			rc = lib.ffi_git_unstage_paths_v1(dir, ptr, limit, out)
		elseif kind == 'unstage_all_v1' then
			rc = lib.ffi_git_unstage_all_v1(dir, out)
		else
			rc = lib.ffi_git_diff_file(dir, arg1, arg2 ~= '' and arg2 or nil, flag, limit, out)
		end
		if rc ~= 0 then
			return '', 'Git lookup failed (native status ' .. tonumber(rc) .. ')'
		end
		return ffi.string(out, ffi.sizeof 'FfiBuf'), nil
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
		work = vim.uv.new_work(worker, function(buf_bytes, diagnostic)
			pending[work] = nil
			local decoded, read_err
			if diagnostic then
				read_err = diagnostic
			elseif type(buf_bytes) ~= 'string' then
				read_err = 'Invalid native buffer descriptor size'
			else
				local ffi = require 'ffi'
				if #buf_bytes ~= ffi.sizeof 'FfiBuf' then
					read_err = 'Invalid native buffer descriptor size'
				else
					local buf = ffi.new 'FfiBuf[1]'
					ffi.copy(buf, buf_bytes, #buf_bytes)
					-- Always free immediately on the main thread before vim.schedule so
					-- Rust memory is reclaimed even if a scheduled callback is skipped.
					local decode_ok, result = pcall(function()
						assert(buf[0].ptr ~= nil and tonumber(buf[0].len) > 0, 'empty MessagePack buffer')
						return vim.mpack.decode(ffi.string(buf[0].ptr, buf[0].len))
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

function M.file_fingerprint_v1(dir, file_path, callback)
	assert(
		type(file_path) == 'string' and not file_path:find('\0', 1, true),
		'file_path must be a string without NUL bytes'
	)
	return enqueue('file_fingerprint_v1', dir, file_path, '', 0, 0, callback)
end

function M.diff_file_v1(dir, req, callback)
	assert(type(req) == 'table', 'req must be a table')
	assert(type(req.path) == 'string' and not req.path:find('\0', 1, true), 'req.path must be a string without NUL bytes')
	local old_path = req.old_path or ''
	assert(type(old_path) == 'string' and not old_path:find('\0', 1, true), 'req.old_path must not contain NUL bytes')
	local staged = req.staged and 1 or 0
	local untracked = req.untracked and 1 or 0
	local context_lines = req.context_lines
	if context_lines == nil then
		context_lines = 3
	end
	assert(type(context_lines) == 'number' and context_lines >= 0, 'req.context_lines must be a non-negative integer')
	local flag = staged + (untracked * 2) + (math.floor(context_lines) * 4)
	local max_bytes = tonumber(req.max_bytes) or 0
	return enqueue('diff_file_v1', dir, req.path, old_path, flag, max_bytes, callback)
end

local function encode_paths(paths)
	assert(type(paths) == 'table', 'paths must be a list of strings')
	if #paths == 0 then
		return '', 0
	end
	local cleaned = {}
	for i = 1, #paths do
		local p = paths[i]
		assert(type(p) == 'string' and not p:find('\0', 1, true), 'path must be a string without NUL bytes')
		cleaned[i] = p
	end
	local payload = vim.mpack.encode(cleaned)
	return payload, #payload
end

function M.stage_paths_v1(dir, paths, callback)
	local payload, len = encode_paths(paths)
	return enqueue('stage_paths_v1', dir, payload, '', 0, len, callback)
end

function M.stage_all_v1(dir, callback)
	return enqueue('stage_all_v1', dir, '', '', 0, 0, callback)
end

function M.unstage_paths_v1(dir, paths, callback)
	local payload, len = encode_paths(paths)
	return enqueue('unstage_paths_v1', dir, payload, '', 0, len, callback)
end

function M.unstage_all_v1(dir, callback)
	return enqueue('unstage_all_v1', dir, '', '', 0, 0, callback)
end

return M
