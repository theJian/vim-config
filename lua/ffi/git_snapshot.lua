local read = require 'ffi.git_read'
return function(directory, callback)
	read(directory, 'snapshot', '', '', 0, function(result, err)
		if not result then
			return callback(nil, err)
		end
		local fields = vim.split(result, '\0', { plain = true })
		local snapshot = {
			root = fields[1],
			common = fields[2],
			gitdir = fields[3],
			branch = fields[4],
			oid = fields[5],
			upstream = fields[6],
			divergence = fields[7],
			bare = fields[8] == 'Bare',
			operation = fields[9],
			entries = {},
		}
		for i = 10, #fields - 1, 4 do
			table.insert(snapshot.entries, {
				layer = fields[i],
				code = fields[i + 1],
				old = fields[i + 2],
				path = fields[i + 3],
			})
		end
		callback(snapshot)
	end)
end
