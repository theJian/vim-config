local api = vim.api
local jobs = require 'better_git.jobs'
local status = require 'better_git.status'
local view = require 'better_git.view'
local M = {}

function M.open(known)
	local entries, marked = {}, {}
	local filter, generation = '', 0
	local v = view.open({ root = vim.fn.getcwd(), common = vim.fn.getcwd() }, 'Repositories')
	local function draw()
		local title = 'Repositories    m mark   u unmark   f fetch   F filter   gr refresh'
		if filter ~= '' then
			title = title .. '   ' .. jobs.display(filter)
		end
		local rows = { { text = title, hl = 'Title' } }
		for _, item in ipairs(entries) do
			local repo = item.repo
			if repo.root:find(filter, 1, true) or repo.branch:find(filter, 1, true) then
				local label = ('%s %-18s %s  %s  %s'):format(
					marked[repo.root] and '*' or ' ',
					jobs.display(repo.branch),
					repo.oid == '' and '(unborn)' or repo.oid:sub(1, 10),
					item.state,
					jobs.display(repo.root)
				)
				table.insert(rows, { id = repo.root, item = item, text = label })
			end
		end
		table.insert(rows, { text = 'Browse for directory...', browse = true, id = 'browse' })
		view.render(v, rows)
	end
	local function refresh()
		generation = generation + 1
		local request = generation
		local roots = vim.tbl_keys(known)
		vim.list_extend(roots, require('projects').list())
		table.sort(roots)
		local fresh, seen = {}, {}
		for _, path in ipairs(roots) do
			if not seen[path] then
				local repo = status.discover(path)
				if request ~= generation or not api.nvim_buf_is_valid(v.buf) then
					return
				end
				if repo and not seen[repo.root] then
					local dirty = false
					for _, e in ipairs(repo.entries) do
						if e.code ~= '*' then
							dirty = true
							break
						end
					end
					local state = repo.operation ~= 'Clean' and repo.operation
						or repo.bare and 'bare'
						or dirty and 'modified'
						or 'clean'
					table.insert(fresh, { repo = repo, state = state })
					seen[repo.root] = true
				end
				seen[path] = true
			end
		end
		entries = fresh
		draw()
	end
	view.bind(v, 'gr', refresh)
	view.bind(v, 'F', function()
		local result = jobs.input('Filter by repository path or branch: ', filter)
		if result ~= nil then
			filter = result
			draw()
		end
	end)
	local function visit(place)
		local row = view.row(v)
		if not row then
			return
		end
		local dir = row.item and row.item.repo.root or row.browse and jobs.input('Directory: ', vim.fn.getcwd())
		if dir then
			return require('better_git').open(dir, place)
		end
	end
	view.bind(v, '<CR>', function()
		visit()
	end)
	view.bind(v, 'O', function()
		local row = view.row(v)
		if not row or not row.item then
			return
		end
		local repo = row.item.repo
		local paths = vim.split(jobs.git(repo, { 'ls-files', '-z' }).stdout, '\0', { plain = true, trimempty = true })
		local path = jobs.choose('Visit file in tab', paths, jobs.display)
		if path then
			vim.cmd.tabedit(vim.fn.fnameescape(repo.root .. '/' .. path))
		end
	end)
	for key, mark in pairs { m = true, u = false } do
		view.bind(v, key, function()
			local row = view.row(v)
			if row and row.item then
				marked[row.item.repo.root] = mark
				draw()
			end
		end)
	end
	view.bind(v, 'f', function()
		local selected = vim.tbl_filter(function(item)
			return marked[item.repo.root]
		end, entries)
		local row = view.row(v)
		if #selected == 0 and row and row.item then
			selected = { row.item }
		end
		for _, item in ipairs(selected) do
			jobs.git(item.repo, { 'fetch' }, { write = true })
			marked[item.repo.root] = nil
		end
		refresh()
	end)
	local win = api.nvim_get_current_win()
	refresh()
	if api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == v.buf then
		api.nvim_win_set_cursor(win, { 2, 0 })
	end
	return v
end
return M
