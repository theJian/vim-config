local api = vim.api
local jobs = require 'better_git.jobs'
local view = require 'better_git.view'
local M = {}

function M.open(repo, path, rev, reverse, position, removal)
	local args = { 'blame', '--line-porcelain' }
	if removal then
		table.insert(args, '--first-parent')
	end
	if reverse then
		table.insert(args, '--reverse')
	end
	if rev then
		table.insert(args, rev)
	end
	vim.list_extend(args, { '--', path })
	local raw = jobs.git(repo, args).stdout
	local lines, record = {}, nil
	for _, l in ipairs(jobs.lines(raw)) do
		local oid, original, final = l:match '^(%x+) (%d+) (%d+)'
		if oid then
			record = { oid = oid, original = tonumber(original), final = tonumber(final) }
		elseif record then
			if l:sub(1, 1) == '\t' then
				record.source = l:sub(2)
				table.insert(lines, record)
				record = nil
			elseif l:match '^author ' then
				record.author = l:sub(8)
			elseif l:match '^author%-time ' then
				record.date = os.date('%Y-%m-%d', tonumber(l:sub(13)))
			elseif l:match '^filename ' then
				record.path = jobs.unquote(l:sub(10))
			elseif l:match '^previous ' then
				local previous, old = l:match '^previous (%x+) (.*)$'
				record.previous, record.old = previous, jobs.unquote(old)
			end
		end
	end
	if removal then
		local start, finish = rev:match '^(%x+)%.%.(%x+)$'
		local child = {}
		local parent = start
		for _, record in
			ipairs(
				jobs.lines(
					jobs.git(repo, { 'log', '--first-parent', '--reverse', '--format=%H%x00%an%x00%as', rev }).stdout
				)
			)
		do
			local id, author, date = record:match '^(%x+)%z(.-)%z(.*)$'
			child[parent] = { oid = id, author = author, date = date }
			parent = id
		end
		for _, record in ipairs(lines) do
			local next_commit = child[record.oid]
			if next_commit then
				record.oid, record.author, record.date = next_commit.oid, next_commit.author, next_commit.date
			else
				assert(record.oid == finish, 'Choose a range on the same first-parent chain')
				record.survived = true
			end
		end
	end
	local v = view.open(repo, 'Blame')
	v.path, v.rev = path, rev
	local details = true
	local function draw()
		local rows = {}
		for _, r in ipairs(lines) do
			local label = details and ('%-12s %s  '):format(jobs.display(r.author or ''), r.date or '') or ''
			table.insert(
				rows,
				{
					text = (r.survived and 'survives   ' or r.oid:sub(1, 10)) .. '  ' .. label .. jobs.display(
						r.source
					),
					oid = r.oid,
					id = r.final,
				}
			)
		end
		view.render(v, rows)
	end
	local function current()
		return assert(lines[api.nvim_win_get_cursor(0)[1]], 'No attribution at cursor')
	end
	view.bind(v, '<CR>', function()
		local r = current()
		assert(not r.oid:match '^0+$', 'Line has uncommitted changes')
		require('better_git.revision').open(repo, r.oid)
	end)
	view.bind(v, 'p', function()
		local r = current()
		assert(r.previous, 'No earlier attribution')
		M.open(repo, r.old, r.previous, false, r.original)
	end)
	view.bind(v, 'yy', function()
		view.copy_revision(repo, current().oid)
	end)
	view.bind(v, 'm', function()
		details = not details
		draw()
	end)
	for k, step in pairs { [']c'] = 1, ['[c'] = -1, [']s'] = 1, ['[s'] = -1 } do
		view.bind(v, k, function()
			local r = current()
			local different = false
			for i = r.final + step, step > 0 and #lines or 1, step do
				if lines[i].oid ~= r.oid then
					different = true
				end
				if different and (k:sub(2) == 'c' or lines[i].oid == r.oid) then
					api.nvim_win_set_cursor(0, { i, 0 })
					return
				end
			end
		end)
	end
	draw()
	api.nvim_win_set_cursor(0, { math.max(1, math.min(position or 1, #lines)), 0 })
	return v
end
return M
