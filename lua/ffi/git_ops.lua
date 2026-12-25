-- Lazily loaded libuv wrappers for structured Rust/git2 primitives exported
-- by `src/git.rs`. Workers return an 8-byte `uintptr_t` pointing at a
-- Rust-allocated `#[repr(C)]` struct so large responses never copy through
-- libuv or JSON serialization; the main thread reads the struct directly and
-- immediately frees it with the matching `ffi_git_free_*` destructor.
local M = {}

local pending = {}

local cdef = [[
	typedef struct {
		const uint8_t *ptr;
		size_t len;
	} FfiGitStr;

	typedef struct {
		FfiGitStr root;
		FfiGitStr git_dir;
		uint8_t bare;
	} FfiGitDiscover;

	typedef struct {
		uint8_t present;
		FfiGitStr name;
		FfiGitStr oid;
		size_t ahead;
		size_t behind;
	} FfiGitRefInfo;

	typedef struct {
		FfiGitStr root;
		FfiGitStr git_dir;
		uint8_t bare;
		uint8_t head_kind;
		FfiGitStr head_name;
		FfiGitStr head_oid;
		FfiGitStr head_short_oid;
		FfiGitStr head_subject;
		FfiGitRefInfo upstream;
		FfiGitRefInfo push;
	} FfiGitHead;

	typedef struct {
		FfiGitStr path;
		FfiGitStr old_path;
		uint8_t status;
		uint8_t binary;
		uint8_t submodule;
	} FfiGitFileEntry;

	typedef struct {
		const FfiGitFileEntry *untracked;
		size_t untracked_len;
		const FfiGitFileEntry *unstaged;
		size_t unstaged_len;
		const FfiGitFileEntry *staged;
		size_t staged_len;
	} FfiGitChanges;

	typedef struct {
		size_t index;
		FfiGitStr oid;
		FfiGitStr short_oid;
		FfiGitStr message;
	} FfiGitStashEntry;

	typedef struct {
		const FfiGitStashEntry *entries;
		size_t len;
	} FfiGitStashes;

	typedef struct {
		FfiGitStr oid;
		FfiGitStr short_oid;
		FfiGitStr subject;
	} FfiGitCommitEntry;

	typedef struct {
		const FfiGitCommitEntry *entries;
		size_t len;
	} FfiGitRevwalk;

	typedef struct {
		FfiGitStr content;
		uint32_t old_lineno;
		uint32_t new_lineno;
		uint8_t origin;
		uint8_t has_old_lineno;
		uint8_t has_new_lineno;
	} FfiGitDiffLine;

	typedef struct {
		FfiGitStr header;
		uint32_t old_start;
		uint32_t old_lines;
		uint32_t new_start;
		uint32_t new_lines;
		size_t lines_offset;
		size_t lines_len;
	} FfiGitDiffHunk;

	typedef struct {
		FfiGitStr path;
		FfiGitStr old_path;
		uint8_t status;
		uint8_t binary;
		uint8_t submodule;
		uint8_t truncated;
		size_t total_lines;
		const FfiGitDiffHunk *hunks;
		size_t hunks_len;
		const FfiGitDiffLine *lines;
		size_t lines_len;
	} FfiGitDiffFile;

	FfiGitDiscover *ffi_git_discover(const char *path, int32_t *out_status);
	void ffi_git_free_discover(FfiGitDiscover *ptr);

	FfiGitHead *ffi_git_head(const char *path, int32_t *out_status);
	void ffi_git_free_head(FfiGitHead *ptr);

	FfiGitChanges *ffi_git_changes(const char *path, int32_t *out_status);
	void ffi_git_free_changes(FfiGitChanges *ptr);

	FfiGitStashes *ffi_git_stashes(const char *path, int32_t *out_status);
	void ffi_git_free_stashes(FfiGitStashes *ptr);

	FfiGitRevwalk *ffi_git_revwalk(
		const char *path,
		const char *include_ref,
		const char *exclude_ref,
		size_t limit,
		int32_t *out_status
	);
	void ffi_git_free_revwalk(FfiGitRevwalk *ptr);

	FfiGitDiffFile *ffi_git_diff_file(
		const char *path,
		const char *file_path,
		const char *old_path,
		int32_t staged,
		size_t max_bytes,
		int32_t *out_status
	);
	void ffi_git_free_diff_file(FfiGitDiffFile *ptr);
]]

local status_names = {
	[0] = 'modified',
	[1] = 'new',
	[2] = 'deleted',
	[3] = 'renamed',
	[4] = 'copied',
	[5] = 'typechange',
	[6] = 'conflict',
}

local head_kinds = {
	[0] = 'branch',
	[1] = 'detached',
	[2] = 'unborn',
}

local origin_chars = {
	[32] = ' ',
	[43] = '+',
	[45] = '-',
}

local required_symbols = {
	'ffi_git_discover',
	'ffi_git_free_discover',
	'ffi_git_head',
	'ffi_git_free_head',
	'ffi_git_changes',
	'ffi_git_free_changes',
	'ffi_git_stashes',
	'ffi_git_free_stashes',
	'ffi_git_revwalk',
	'ffi_git_free_revwalk',
	'ffi_git_diff_file',
	'ffi_git_free_diff_file',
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

local function read_str(s)
	if s.ptr == nil or s.len == 0 then
		return ''
	end
	return ffi_mod.string(s.ptr, s.len)
end

local function read_opt_str(s)
	if s.ptr == nil then
		return nil
	end
	if s.len == 0 then
		return ''
	end
	return ffi_mod.string(s.ptr, s.len)
end

local function read_ref_info(r)
	if r.present == 0 then
		return nil
	end
	return {
		name = read_str(r.name),
		oid = read_str(r.oid),
		ahead = tonumber(r.ahead),
		behind = tonumber(r.behind),
	}
end

local function read_file_entries(ptr, len)
	local n = tonumber(len)
	local out = {}
	if ptr == nil or n == 0 then
		return out
	end
	for i = 0, n - 1 do
		local entry = ptr[i]
		out[i + 1] = {
			path = read_str(entry.path),
			old_path = read_opt_str(entry.old_path),
			status = status_names[tonumber(entry.status)] or 'modified',
			binary = entry.binary ~= 0,
			submodule = entry.submodule ~= 0,
		}
	end
	return out
end

local decoders = {
	discover = {
		ctype = 'FfiGitDiscover*',
		free = 'ffi_git_free_discover',
		read = function(p)
			return {
				root = read_str(p.root),
				git_dir = read_str(p.git_dir),
				bare = p.bare ~= 0,
			}
		end,
	},
	head = {
		ctype = 'FfiGitHead*',
		free = 'ffi_git_free_head',
		read = function(p)
			return {
				root = read_str(p.root),
				git_dir = read_str(p.git_dir),
				bare = p.bare ~= 0,
				head = {
					kind = head_kinds[tonumber(p.head_kind)] or 'branch',
					name = read_str(p.head_name),
					oid = read_str(p.head_oid),
					short_oid = read_str(p.head_short_oid),
					subject = read_str(p.head_subject),
				},
				upstream = read_ref_info(p.upstream),
				push = read_ref_info(p.push),
			}
		end,
	},
	changes = {
		ctype = 'FfiGitChanges*',
		free = 'ffi_git_free_changes',
		read = function(p)
			return {
				untracked = read_file_entries(p.untracked, p.untracked_len),
				unstaged = read_file_entries(p.unstaged, p.unstaged_len),
				staged = read_file_entries(p.staged, p.staged_len),
			}
		end,
	},
	stashes = {
		ctype = 'FfiGitStashes*',
		free = 'ffi_git_free_stashes',
		read = function(p)
			local n = tonumber(p.len)
			local out = {}
			if p.entries ~= nil and n > 0 then
				for i = 0, n - 1 do
					local entry = p.entries[i]
					out[i + 1] = {
						index = tonumber(entry.index),
						oid = read_str(entry.oid),
						short_oid = read_str(entry.short_oid),
						message = read_str(entry.message),
					}
				end
			end
			return out
		end,
	},
	revwalk = {
		ctype = 'FfiGitRevwalk*',
		free = 'ffi_git_free_revwalk',
		read = function(p)
			local n = tonumber(p.len)
			local out = {}
			if p.entries ~= nil and n > 0 then
				for i = 0, n - 1 do
					local entry = p.entries[i]
					out[i + 1] = {
						oid = read_str(entry.oid),
						short_oid = read_str(entry.short_oid),
						subject = read_str(entry.subject),
					}
				end
			end
			return out
		end,
	},
	diff_file = {
		ctype = 'FfiGitDiffFile*',
		free = 'ffi_git_free_diff_file',
		read = function(p)
			local hunks = {}
			local nh = tonumber(p.hunks_len)
			local lines_ptr = p.lines
			if p.hunks ~= nil and nh > 0 then
				for hi = 0, nh - 1 do
					local h = p.hunks[hi]
					local h_lines = {}
					local offset = tonumber(h.lines_offset)
					local count = tonumber(h.lines_len)
					if lines_ptr ~= nil and count > 0 then
						for li = 0, count - 1 do
							local l = lines_ptr[offset + li]
							local ob = tonumber(l.origin)
							h_lines[li + 1] = {
								origin = origin_chars[ob] or string.char(ob),
								old_lineno = l.has_old_lineno ~= 0 and tonumber(l.old_lineno) or nil,
								new_lineno = l.has_new_lineno ~= 0 and tonumber(l.new_lineno) or nil,
								content = read_str(l.content),
							}
						end
					end
					hunks[hi + 1] = {
						header = read_str(h.header),
						old_start = tonumber(h.old_start),
						old_lines = tonumber(h.old_lines),
						new_start = tonumber(h.new_start),
						new_lines = tonumber(h.new_lines),
						lines = h_lines,
					}
				end
			end
			return {
				path = read_str(p.path),
				old_path = read_opt_str(p.old_path),
				status = status_names[tonumber(p.status)] or 'modified',
				binary = p.binary ~= 0,
				submodule = p.submodule ~= 0,
				truncated = p.truncated ~= 0,
				total_lines = tonumber(p.total_lines),
				hunks = hunks,
			}
		end,
	},
}

-- libuv workers execute in isolated Lua states, so pass at most 8 primitives.
-- Transfer the Rust-allocated pointer as raw `uintptr_t` bytes rather than a
-- Lua number so all 64 address bits are preserved without IEEE-754 rounding.
local function worker(lib_path, decls, kind, dir, arg1, arg2, flag, limit)
	local ok, payload, diagnostic = pcall(function()
		local ffi = require 'ffi'
		ffi.cdef(decls)
		local lib = ffi.load(lib_path)
		local status = ffi.new 'int32_t[1]'
		local ptr
		if kind == 'discover' then
			ptr = lib.ffi_git_discover(dir, status)
		elseif kind == 'head' then
			ptr = lib.ffi_git_head(dir, status)
		elseif kind == 'changes' then
			ptr = lib.ffi_git_changes(dir, status)
		elseif kind == 'stashes' then
			ptr = lib.ffi_git_stashes(dir, status)
		elseif kind == 'revwalk' then
			ptr = lib.ffi_git_revwalk(dir, arg1 ~= '' and arg1 or nil, arg2 ~= '' and arg2 or nil, limit, status)
		else
			ptr = lib.ffi_git_diff_file(dir, arg1, arg2 ~= '' and arg2 or nil, flag, limit, status)
		end
		if ptr == nil then
			return '', 'Git lookup failed (native status ' .. tonumber(status[0]) .. ')'
		end
		local ptr_box = ffi.new('uintptr_t[1]', ffi.cast('uintptr_t', ptr))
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
	local spec = assert(decoders[kind], 'unknown Git native query: ' .. tostring(kind))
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
				local ptr = ffi_mod.cast(spec.ctype, ptr_box[0])
				if ptr == nil then
					read_err = 'Git lookup returned null pointer'
				else
					-- Always free immediately on the main thread before vim.schedule so
					-- Rust memory is reclaimed even if a scheduled callback is skipped.
					local read_ok, result = pcall(spec.read, ptr)
					native_lib[spec.free](ptr)
					if read_ok then
						decoded = result
					else
						read_err = 'Failed to read native Git result: ' .. tostring(result)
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
