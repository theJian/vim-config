local loader = require 'ffi.loader'
local inflight = {}
local next_id = 0
local shared_work

local function worker(id, path, cdef, directory, kind, rev, file, offset)
	local ok, result = pcall(function()
		local ffi = require 'ffi'
		if _G._better_git_read_cdef ~= cdef then
			ffi.cdef(cdef)
			_G._better_git_read_cdef = cdef
		end
		local libs = _G._better_git_read_libs
		if not libs then
			libs = {}
			_G._better_git_read_libs = libs
		end
		local lib = libs[path]
		if not lib then
			local loaded, handle = pcall(ffi.load, path)
			assert(
				loaded,
				'Cannot load ' .. path .. '. Run cargo build --release and restart Neovim. ' .. tostring(handle)
			)
			libs[path] = handle
			lib = handle
		end
		local symbol = kind == 'snapshot' and 'ffi_git_snapshot_v1' or 'ffi_git_read_v1'
		local present, call = pcall(function()
			return lib[symbol]
		end)
		assert(present, 'Missing ' .. symbol .. ' in ' .. path .. '. Run cargo build --release and restart Neovim.')
		local capacity = 65536
		while capacity <= 64 * 1024 * 1024 do
			local out = ffi.new('uint8_t[?]', capacity)
			local size
			if kind == 'snapshot' then
				size = tonumber(call(directory, out, capacity))
			else
				size = tonumber(call(directory, kind, rev, file, offset, out, capacity))
			end
			assert(size > 0, 'native status lookup failed: ' .. size)
			if size <= capacity then
				return ffi.string(out, size)
			end
			capacity = size
		end
		error 'Git response exceeds 64 MiB'
	end)
	return id, ok, tostring(result)
end

local function after_work(id, ok, result)
	local req = inflight[id]
	inflight[id] = nil
	if not req then
		return
	end
	vim.schedule(function()
		if not ok then
			return req.callback(nil, result)
		end
		if result:byte() == 0 then
			return req.callback(nil, result:sub(2))
		end
		req.callback(req.kind == 'snapshot' and result or result:sub(2))
	end)
end

local function ensure_work()
	if not shared_work then
		shared_work = assert(vim.uv.new_work(worker, after_work))
	end
	return shared_work
end

return function(directory, kind, rev, file, offset, callback)
	local fields = { directory, kind, rev, file }
	for i = 1, 4 do
		local value = fields[i]
		assert(type(value) == 'string' and not value:find('\0', 1, true), 'Expected a string without NUL')
	end
	assert(
		type(offset) == 'number' and offset >= 0 and offset < 2 ^ 53 and offset == math.floor(offset),
		'Invalid history offset'
	)
	assert(type(callback) == 'function', 'Expected a callback')
	directory = vim.fn.fnamemodify(directory, ':p')
	local work = ensure_work()
	next_id = next_id + 1
	local id = next_id
	inflight[id] = { kind = kind, callback = callback }
	local queued, err = work:queue(id, loader.path, loader.cdef, directory, kind, rev, file, offset)
	if not queued then
		inflight[id] = nil
		callback(nil, err)
	end
end
