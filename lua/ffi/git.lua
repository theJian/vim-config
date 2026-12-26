---@mod ffi.git Asynchronous Git branch and status lookup through Rust
---@brief [[
---Retrieve Git information asynchronously so Neovim can continue working
---during repository lookup. Call require('ffi.git').status(dir, callback) to run
---the Rust lookup in a worker and receive its result on Neovim's main loop.
---
---To use the Rust implementation, build it with `cargo build --release` before
---importing this module. Importing requires Neovim with LuaJIT FFI and raises an
---error if the library cannot be loaded. See |better-start-nvim-ffi-build| for
---the library override.
---@brief ]]
local M = {}
local loader = require 'ffi.loader'
assert(loader.load())
local pending = {}
local initial_capacity = 256
local max_capacity = 65536

-- libuv workers have separate Lua states; pass declarations and copied values.
local function worker(library, cdef, directory, capacity, limit, include_status)
	local buffer_too_small = -2
	local ok, name, diagnostic, tracked, untracked, ahead, behind, conflicts = pcall(function()
		local ffi = require 'ffi'
		ffi.cdef(cdef)
		local lib = ffi.load(library)
		local counts = include_status and ffi.new 'FfiGitCounts[1]'
		while capacity <= limit do
			local out = ffi.new('char[?]', capacity)
			local size = include_status and lib.ffi_git_status(directory, out, capacity, counts)
				or lib.ffi_git_branch(directory, out, capacity)
			if size >= 0 then
				if include_status then
					local c = counts[0]
					-- libuv workers can return primitives, not tables or FFI cdata.
					return ffi.string(out, size),
						nil,
						tonumber(c.tracked),
						tonumber(c.untracked),
						tonumber(c.ahead),
						tonumber(c.behind),
						tonumber(c.conflicts)
				end
				return ffi.string(out, size)
			elseif size ~= buffer_too_small then
				return '', 'Git lookup failed (native status ' .. tonumber(size) .. ')'
			end
			capacity = capacity * 2
		end
		return '', 'Git branch exceeds the native buffer limit'
	end)
	if not ok then
		return '', tostring(name)
	end
	return name, diagnostic, tracked, untracked, ahead, behind, conflicts
end

local function request(dir, callback, include_status)
	assert(type(dir) == 'string' and not dir:find('\0', 1, true), 'dir must be a path without NUL bytes')
	assert(type(callback) == 'function', 'callback must be a function')
	dir = vim.fn.fnamemodify(dir, ':p')
	local work
	local created, creation_error = pcall(function()
		work = vim.uv.new_work(worker, function(name, diagnostic, tracked, untracked, ahead, behind, conflicts)
			pending[work] = nil
			vim.schedule(function()
				if include_status then
					local result
					if not diagnostic then
						result = {
							branch = name,
							tracked = tracked,
							untracked = untracked,
							ahead = ahead,
							behind = behind,
							conflicts = conflicts,
						}
					end
					callback(result, diagnostic)
				else
					callback(name, diagnostic)
				end
			end)
		end)
		assert(work, 'could not create native Git worker')
	end)
	if not created then
		return false, tostring(creation_error)
	end
	pending[work] = true
	local ok, result, queue_error =
		pcall(work.queue, work, loader.path, loader.cdef, dir, initial_capacity, max_capacity, include_status)
	if not ok or not result then
		pending[work] = nil
		return false, tostring(ok and queue_error or result)
	end
	return true
end

---Request a repository's branch name asynchronously.
---Discover the repository from dir, including parents and linked worktrees.
---Relative paths resolve against the current directory when called.
---Detached HEAD yields a unique commit abbreviation using core.abbrev (default seven digits).
---Unborn HEAD and non-repositories yield an empty string and callback error.
---Invalid argument types or embedded NUL bytes in dir raise an error.
---Queued requests invoke callback on Neovim's main loop and cannot be cancelled.
---@param dir string Directory path.
---@param callback fun(branch: string, error?: string) Receives the branch or an empty string and diagnostic on lookup failure.
---@return boolean queued
---@return string? error Present on worker creation or queue failure; no callback will run.
function M.branch(dir, callback)
	return request(dir, callback, false)
end

---@class FfiGitStatus
---@field branch string Branch name (including unborn branches) or detached commit ID.
---@field tracked integer Changed tracked files, staged or unstaged, excluding conflicts.
---@field untracked integer Untracked files, including individual files in new directories; excludes ignored files.
---@field ahead integer Commits ahead of the locally known upstream, or zero without one.
---@field behind integer Commits behind the locally known upstream, or zero without one.
---@field conflicts integer Conflicted files; each file appears in only one file count.

---Request repository-wide file counts and branch/upstream information asynchronously.
---Uses branch()'s discovery, path, queueing, and callback rules. Supports unborn HEAD.
---Counts saved changes only; never fetches or spawns Git commands.
---@param dir string Directory path.
---@param callback fun(status: FfiGitStatus?, error?: string) Receives nil and a diagnostic on lookup failure.
---@return boolean queued
---@return string? error Present on worker creation or queue failure; no callback will run.
function M.status(dir, callback)
	return request(dir, callback, true)
end

---Discover the Git repository containing `dir` asynchronously.
---Lazily loads `ffi.git_ops` on first call so startup parses no extra cdefs.
---@param dir string Directory path.
---@param callback fun(info?: { root: string, git_dir: string, bare: boolean }, error?: string)
---@return boolean queued
---@return string? error
function M.discover(dir, callback)
	return require('ffi.git_ops').discover(dir, callback)
end

---Fetch HEAD, repository paths, upstream, and distinct push target asynchronously.
---@param dir string Directory path.
---@param callback fun(info?: table, error?: string)
---@return boolean queued
---@return string? error
function M.head(dir, callback)
	return require('ffi.git_ops').head(dir, callback)
end

---Fetch categorized `{ untracked, unstaged, staged }` entries asynchronously.
---@param dir string Directory path.
---@param callback fun(changes?: { untracked: table[], unstaged: table[], staged: table[] }, error?: string)
---@return boolean queued
---@return string? error
function M.changes(dir, callback)
	return require('ffi.git_ops').changes(dir, callback)
end

---Fetch stash entries asynchronously.
---@param dir string Directory path.
---@param callback fun(stashes?: table[], error?: string)
---@return boolean queued
---@return string? error
function M.stashes(dir, callback)
	return require('ffi.git_ops').stashes(dir, callback)
end

---Walk commits asynchronously from `opts.include` (default `"HEAD"`), optionally
---excluding `opts.exclude`, up to `opts.limit` (default 500).
---@param dir string Directory path.
---@param opts? { include?: string, exclude?: string, limit?: integer }|fun(commits?: table[], error?: string)
---@param callback? fun(commits?: table[], error?: string)
---@return boolean queued
---@return string? error
function M.revwalk(dir, opts, callback)
	return require('ffi.git_ops').revwalk(dir, opts, callback)
end

---Fetch a structured single-file diff asynchronously using literal path matching.
---@param dir string Directory path.
---@param req { path: string, old_path?: string, staged?: boolean, max_bytes?: integer }
---@param callback fun(diff?: table, error?: string)
---@return boolean queued
---@return string? error
function M.diff_file(dir, req, callback)
	return require('ffi.git_ops').diff_file(dir, req, callback)
end

---Fetch the current workdir and index fingerprint for `file_path` asynchronously.
---@param dir string Directory path.
---@param file_path string Repository-relative path.
---@param callback fun(fp?: { workdir_oid?: string, index_oid?: string, workdir_mode: integer, index_mode: integer }, error?: string)
---@return boolean queued
---@return string? error
function M.file_fingerprint_v1(dir, file_path, callback)
	return require('ffi.git_ops').file_fingerprint_v1(dir, file_path, callback)
end

---Fetch an enriched structured single-file diff asynchronously (raw `eol`,
---modes, untracked synthetic diffs, configurable `context_lines`, fingerprint).
---@param dir string Directory path.
---@param req { path: string, old_path?: string, staged?: boolean, untracked?: boolean, context_lines?: integer, max_bytes?: integer }
---@param callback fun(diff?: table, error?: string)
---@return boolean queued
---@return string? error
function M.diff_file_v1(dir, req, callback)
	return require('ffi.git_ops').diff_file_v1(dir, req, callback)
end

---Stage a batch of repository-relative paths in one native index write.
---@param dir string Directory path.
---@param paths string[] Raw repository-relative paths.
---@param callback fun(res?: { ok: boolean, count: integer, error?: string }, error?: string)
---@return boolean queued
---@return string? error
function M.stage_paths_v1(dir, paths, callback)
	return require('ffi.git_ops').stage_paths_v1(dir, paths, callback)
end

---Stage all unstaged tracked changes, conflicts, and untracked files natively.
---@param dir string Directory path.
---@param callback fun(res?: { ok: boolean, count: integer, error?: string }, error?: string)
---@return boolean queued
---@return string? error
function M.stage_all_v1(dir, callback)
	return require('ffi.git_ops').stage_all_v1(dir, callback)
end

---Unstage a batch of repository-relative paths in one native index write.
---@param dir string Directory path.
---@param paths string[] Raw repository-relative paths.
---@param callback fun(res?: { ok: boolean, count: integer, error?: string }, error?: string)
---@return boolean queued
---@return string? error
function M.unstage_paths_v1(dir, paths, callback)
	return require('ffi.git_ops').unstage_paths_v1(dir, paths, callback)
end

---Unstage all staged changes in one native index write (clears on unborn HEAD).
---@param dir string Directory path.
---@param callback fun(res?: { ok: boolean, count: integer, error?: string }, error?: string)
---@return boolean queued
---@return string? error
function M.unstage_all_v1(dir, callback)
	return require('ffi.git_ops').unstage_all_v1(dir, callback)
end

return M
