local loader = require 'ffi.loader'
local pending = {}

local function worker(path, cdef, directory)
	local ok, result = pcall(function()
		local ffi = require 'ffi'
		ffi.cdef(cdef)
		local lib = ffi.load(path)
		local capacity = 65536
		while capacity <= 64 * 1024 * 1024 do
			local out = ffi.new('uint8_t[?]', capacity)
			local size = tonumber(lib.ffi_git_snapshot_v1(directory, out, capacity))
			assert(size > 0, 'native status lookup failed: ' .. size)
			if size <= capacity then return ffi.string(out, size) end
			capacity = size
		end
		error('Status snapshot exceeds 64 MiB')
	end)
	return ok, tostring(result)
end

return function(directory, callback)
	local work
	work = assert(vim.uv.new_work(worker, function(ok, result)
		pending[work] = nil
		vim.schedule(function()
			if not ok then return callback(nil, result) end
			if result:byte() == 0 then return callback(nil, result:sub(2)) end
			local fields = vim.split(result, '\0', { plain = true })
			local snapshot = {
				root = fields[1], common = fields[2], gitdir = fields[3], branch = fields[4],
				oid = fields[5], upstream = fields[6], divergence = fields[7],
				bare = fields[8] == 'Bare', operation = fields[9], entries = {},
			}
			for i = 10, #fields - 1, 4 do
				table.insert(snapshot.entries, {
					layer = fields[i], code = fields[i+1], old = fields[i+2], path = fields[i+3],
				})
			end
			callback(snapshot)
		end)
	end))
	pending[work] = true
	local queued, err = work:queue(loader.path, loader.cdef, directory)
	if not queued then pending[work] = nil; callback(nil, err) end
end

