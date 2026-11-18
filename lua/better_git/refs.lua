local api = vim.api
local jobs = require 'better_git.jobs'
local view = require 'better_git.view'
local M = {}

function M.open(origin, base, counts)
	if origin.references then
		return origin.references(base, counts)
	end
	local v = view.open(origin.repo, 'References')
	local compare, scope, filter = 'HEAD', 'Hidden', ''
	local generation = 0
	local function refresh(new_base, new_scope)
		compare, scope = new_base or compare, new_scope or scope
		generation = generation + 1
		local request = generation
		local format = '%(refname)%00%(objectname:short)%00%(upstream:short)%00%(upstream:track)%00%(worktreepath)%00'
		local base_id
		if scope ~= 'Hidden' then
			local result = jobs.git(
				v.repo,
				{ 'rev-parse', '--verify', '--end-of-options', compare .. '^{commit}' },
				{ allow_failure = true }
			)
			if result.code == 0 then
				base_id = vim.trim(result.stdout)
				format = format .. '%(ahead-behind:' .. base_id .. ')'
			elseif compare ~= 'HEAD' or v.repo.oid ~= '' then
				error('Cannot compare against ' .. jobs.display(compare), 0)
			end
		end
		local args = { 'for-each-ref', '--format=' .. format .. '%00', 'refs/heads', 'refs/remotes', 'refs/tags' }
		local raw = jobs.git(v.repo, args).stdout
		if generation ~= request or not api.nvim_buf_is_valid(v.buf) then
			return
		end
		local title = 'References    base ' .. jobs.display(compare) .. '    counts ' .. scope
		if filter ~= '' then
			title = title .. '    filter ' .. jobs.display(filter)
		end
		local rows = { { text = title, hl = 'Title' } }
		for _, record in ipairs(vim.split(raw, '\0\n', { plain = true, trimempty = true })) do
			local fields = vim.split(record, '\0', { plain = true })
			local ref, short, upstream, track, checkout, distance = unpack(fields)
			if ref:find(filter, 1, true) then
				local parts = { ref, short }
				if upstream ~= '' then
					table.insert(parts, upstream .. (track ~= '' and ' ' .. track or ''))
				end
				if checkout ~= '' then
					table.insert(parts, '[' .. checkout .. ']')
				end
				if base_id and (scope ~= 'Branches' or not vim.startswith(ref, 'refs/tags/')) then
					local ahead, behind = distance:match '^(%d+) (%d+)$'
					if ahead then
						table.insert(parts, '+' .. ahead .. ' -' .. behind)
					end
				end
				table.insert(rows, { text = jobs.display(table.concat(parts, '  ')), ref = ref, id = ref })
			end
		end
		view.render(v, rows)
	end
	v.references = refresh
	view.bind(v, 'y', function()
		local commands = require 'better_git.commands'
		commands.menu(v, commands.families.References)
	end)
	view.bind(v, 'gr', function()
		refresh()
	end)
	view.bind(v, 'f', function()
		local value = jobs.input('Filter refs (empty clears): ', filter)
		if value ~= nil then
			filter = value
			refresh()
		end
	end)
	view.bind(v, 'yy', function()
		local row = view.row(v)
		if row and row.ref then
			vim.fn.setreg('"', row.ref)
		end
	end)
	for key, place in pairs { ['<CR>'] = false, o = 'split', O = 'tab' } do
		view.bind(v, key, function()
			local row = view.row(v)
			if row and row.ref then
				require('better_git.revision').open(v.repo, row.ref, place or nil)
			end
		end)
	end
	view.bind(v, 'l', function()
		local row = view.row(v)
		if row and row.ref then
			require('better_git.inspect').log(v.repo, { row.ref })
		end
	end)
	view.bind(v, 'd', function()
		local row = view.row(v)
		if row and row.ref then
			require('better_git.diff').open(v.repo, { 'diff', compare .. '..' .. row.ref })
		end
	end)
	refresh(base, counts)
	return v
end

return M
