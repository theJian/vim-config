local api = vim.api
local highlights = require 'better_git.highlights'
local jobs = require 'better_git.jobs'
local view = require 'better_git.view'
local M = {}

local section_defs = {
	{ name = 'Local branches', prefix = 'refs/heads/', hl = 'BetterGitBranch' },
	{ name = 'Remote branches', prefix = 'refs/remotes/', hl = 'BetterGitRemote' },
	{ name = 'Tags', prefix = 'refs/tags/', hl = 'BetterGitTag' },
	{ name = 'Shelved', prefix = 'refs/shelved/', hl = 'BetterGitStash' },
}

local function add_track_spans(spans, track, offset)
	table.insert(spans, { offset, offset + #track, 'Comment' })
	local as, ae = track:find 'ahead %d+'
	if as then
		table.insert(spans, { offset + as - 1, offset + ae, 'BetterGitAhead' })
	end
	local bs, be = track:find 'behind %d+'
	if bs then
		table.insert(spans, { offset + bs - 1, offset + be, 'BetterGitBehind' })
	end
end

function M.open(origin, base, counts)
	if origin.references then
		return origin.references(base, counts)
	end
	local v = view.open(origin.repo, 'References')
	local compare, scope, filter = 'HEAD', 'Hidden', ''
	local folded, grouped = {}, {}
	local generation = 0
	local function draw()
		local base_disp = jobs.display(compare)
		local title = 'References    base ' .. base_disp .. '    counts ' .. scope
		local title_spans = {
			{ 0, 10, 'BetterGitSectionHeading' },
			{ 14, 18, 'BetterGitHeaderKey' },
			{ 19, 19 + #base_disp, 'BetterGitBranch' },
			{ 19 + #base_disp + 4, 19 + #base_disp + 10, 'BetterGitHeaderKey' },
		}
		if filter ~= '' then
			local filter_disp = jobs.display(filter)
			local f_off = #title + 4
			title = title .. '    filter ' .. filter_disp
			table.insert(title_spans, { f_off, f_off + 6, 'BetterGitHeaderKey' })
		end
		local rows = { { text = title, spans = title_spans } }
		for _, sec in ipairs(section_defs) do
			local group = grouped[sec.name] or {}
			if #group > 0 then
				table.insert(rows, { text = '' })
				local marker = folded[sec.name] and '> ' or 'v '
				local count_str = ' (' .. #group .. ')'
				local heading = marker .. sec.name .. count_str
				table.insert(rows, {
					text = heading,
					section = sec.name,
					id = sec.name,
					spans = {
						{ 0, #marker + #sec.name, 'BetterGitSectionHeading' },
						{ #marker + #sec.name, #heading, 'Comment' },
					},
				})
				if not folded[sec.name] then
					for _, item in ipairs(group) do
						local lead = item.head == '*' and '  * ' or '    '
						local spans = {}
						if item.head == '*' then
							table.insert(spans, { 2, 3, 'BetterGitAhead' })
						end
						local ref_disp = jobs.display(item.ref)
						local text = lead .. ref_disp
						table.insert(spans, { #lead, #text, sec.hl })
						local short_disp = jobs.display(item.short)
						local short_off = #text + 2
						text = text .. '  ' .. short_disp
						table.insert(spans, { short_off, #text, 'BetterGitHash' })
						if item.upstream ~= '' then
							local up_disp = jobs.display(item.upstream)
							local up_off = #text + 2
							text = text .. '  ' .. up_disp
							table.insert(spans, { up_off, #text, 'BetterGitRemote' })
							if item.track ~= '' then
								local track_disp = jobs.display(item.track)
								local tr_off = #text + 1
								text = text .. ' ' .. track_disp
								add_track_spans(spans, track_disp, tr_off)
							end
						end
						if item.checkout ~= '' then
							local wt_disp = '[' .. jobs.display(item.checkout) .. ']'
							local wt_off = #text + 2
							text = text .. '  ' .. wt_disp
							table.insert(spans, { wt_off, #text, 'Special' })
						end
						if item.dist then
							local dist_off = #text + 2
							text = text .. '  ' .. item.dist
							highlights.add_divergence_spans(spans, item.dist, dist_off)
						end
						if item.subject ~= '' then
							text = text .. '  ' .. jobs.display(item.subject)
						end
						table.insert(rows, {
							text = text,
							spans = spans,
							ref = item.ref,
							id = item.ref,
							parent = sec.name,
						})
					end
				end
			end
		end
		view.render(v, rows)
	end
	local function refresh(new_base, new_scope)
		compare, scope = new_base or compare, new_scope or scope
		generation = generation + 1
		local request = generation
		local format = table.concat({
			'%(refname)',
			'%(objectname:short)',
			'%(upstream:short)',
			'%(upstream:track)',
			'%(worktreepath)',
			'%(HEAD)',
			'%(subject)',
		}, '%00')
		local base_id
		if scope ~= 'Hidden' then
			local result = jobs.git(
				v.repo,
				{ 'rev-parse', '--verify', '--end-of-options', compare .. '^{commit}' },
				{ allow_failure = true }
			)
			if result.code == 0 then
				base_id = vim.trim(result.stdout)
				format = format .. '%00%(ahead-behind:' .. base_id .. ')'
			elseif compare ~= 'HEAD' or v.repo.oid ~= '' then
				error('Cannot compare against ' .. jobs.display(compare), 0)
			end
		end
		local args = {
			'for-each-ref',
			'--format=' .. format .. '%00',
			'refs/heads',
			'refs/remotes',
			'refs/tags',
			'refs/shelved',
		}
		local raw = jobs.git(v.repo, args).stdout
		if generation ~= request or not api.nvim_buf_is_valid(v.buf) then
			return
		end
		grouped = {}
		for _, sec in ipairs(section_defs) do
			grouped[sec.name] = {}
		end
		for _, record in ipairs(vim.split(raw, '\0\n', { plain = true, trimempty = true })) do
			local fields = vim.split(record, '\0', { plain = true })
			local ref = fields[1]
			local short = fields[2] or ''
			local upstream = fields[3] or ''
			local track = fields[4] or ''
			local checkout = fields[5] or ''
			local head = fields[6] or ''
			local subject = fields[7] or ''
			local distance = fields[8] or ''
			if ref and ref:find(filter, 1, true) then
				local dist
				if base_id and (scope ~= 'Branches' or not vim.startswith(ref, 'refs/tags/')) then
					local ahead, behind = distance:match '^(%d+) (%d+)$'
					if ahead then
						dist = '+' .. ahead .. ' -' .. behind
					end
				end
				for _, sec in ipairs(section_defs) do
					if vim.startswith(ref, sec.prefix) then
						table.insert(grouped[sec.name], {
							ref = ref,
							short = short,
							upstream = upstream,
							track = track,
							checkout = checkout,
							head = head,
							subject = subject,
							dist = dist,
						})
						break
					end
				end
			end
		end
		draw()
	end
	v.references = refresh
	require('better_git.commands').bind(v)
	view.bind(v, '<Tab>', function()
		local row = view.row(v)
		if row and row.section then
			folded[row.section] = not folded[row.section]
			draw()
		end
	end)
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
			if row and row.section and key == '<CR>' then
				folded[row.section] = not folded[row.section]
				draw()
			elseif row and row.ref then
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
