local loader = require 'ffi.loader'
local pending = {}

local function worker(path, cdef, directory, kind, rev, file, offset)
	local ok, result = pcall(function()
		local ffi = require 'ffi'
		ffi.cdef(cdef)
		local loaded, lib = pcall(ffi.load, path)
		assert(loaded, 'Cannot load ' .. path .. '. Run cargo build --release and restart Neovim. ' .. tostring(lib))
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
	return ok, tostring(result)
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
	local work
	work = assert(vim.uv.new_work(worker, function(ok, result)
		pending[work] = nil
		vim.schedule(function()
			if not ok then
				return callback(nil, result)
			end
			if result:byte() == 0 then
				return callback(nil, result:sub(2))
			end
			callback(kind == 'snapshot' and result or result:sub(2))
		end)
	end))
	pending[work] = true
	local queued, err = work:queue(loader.path, loader.cdef, directory, kind, rev, file, offset)
	if not queued then
		pending[work] = nil
		callback(nil, err)
	end
end
