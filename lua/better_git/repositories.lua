local api = vim.api
local jobs = require 'better_git.jobs'
local status = require 'better_git.status'
local view = require 'better_git.view'
local M = {}

function M.open(known)
	local roots = vim.tbl_keys(known)
	for _, path in ipairs(require('projects').list()) do
		if not vim.list_contains(roots, path) then
			table.insert(roots, path)
		end
	end
	table.sort(roots)
	local entries = {}
	local v = view.open({ root = vim.fn.getcwd(), common = vim.fn.getcwd() }, 'Repositories')
	local function draw()
		local rows = { { text = 'Repositories    m mark   u unmark   f fetch marked   <CR> visit', hl = 'Title' } }
		for _, item in ipairs(entries) do
			table.insert(
				rows,
				{
					id = item.repo.root,
					item = item,
					text = ('%s %-18s %s'):format(
						item.mark and '*' or ' ',
						jobs.display(item.repo.branch),
						jobs.display(item.repo.root)
					),
				}
			)
		end
		table.insert(rows, { text = 'Browse for directory...', browse = true })
		view.render(v, rows)
	end
	for _, path in ipairs(roots) do
		local repo = status.discover(path)
		if repo then
			table.insert(entries, { repo = repo })
		end
	end
	draw()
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
				row.item.mark = mark
				draw()
			end
		end)
	end
	view.bind(v, 'f', function()
		local selected = vim.tbl_filter(function(item)
			return item.mark
		end, entries)
		local row = view.row(v)
		if #selected == 0 and row and row.item then
			selected = { row.item }
		end
		for _, item in ipairs(selected) do
			jobs.git(item.repo, { 'fetch' }, { write = true })
			item.mark = false
		end
		draw()
	end)
	api.nvim_win_set_cursor(0, { 2, 0 })
end
return M
