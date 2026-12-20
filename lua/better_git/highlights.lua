local api = vim.api

local M = {}

M.groups = {
	BetterGitHeaderKey = 'Label',
	BetterGitBranch = 'Function',
	BetterGitRemote = 'Special',
	BetterGitTag = 'Constant',
	BetterGitHash = 'Identifier',
	BetterGitAhead = 'DiagnosticOk',
	BetterGitBehind = 'DiagnosticWarn',
	BetterGitSectionHeading = 'Title',
	BetterGitFileModified = 'DiagnosticWarn',
	BetterGitFileAdded = 'DiagnosticOk',
	BetterGitFileDeleted = 'DiagnosticError',
	BetterGitFileRenamed = 'Special',
	BetterGitFileUntracked = 'Comment',
	BetterGitFileConflict = 'DiagnosticError',
	BetterGitHunkHeader = 'Title',
	BetterGitDiffAdd = 'DiffAdd',
	BetterGitDiffDelete = 'DiffDelete',
	BetterGitDiffAddHighlight = 'DiffText',
	BetterGitDiffDeleteHighlight = 'DiffText',
	BetterGitDiffContext = 'Normal',
	BetterGitGraph1 = 'Function',
	BetterGitGraph2 = 'Type',
	BetterGitGraph3 = 'Special',
	BetterGitGraph4 = 'Constant',
	BetterGitGraph5 = 'Identifier',
	BetterGitGraph6 = 'Statement',
	BetterGitAuthor = 'Identifier',
	BetterGitDate = 'Comment',
	BetterGitStash = 'Constant',
	BetterGitProcessRunning = 'DiagnosticInfo',
	BetterGitProcessDone = 'DiagnosticOk',
	BetterGitProcessFailed = 'DiagnosticError',
	BetterGitBlameAge1 = 'DiagnosticWarn',
	BetterGitBlameAge2 = 'Identifier',
	BetterGitBlameAge3 = 'Special',
	BetterGitBlameAge4 = 'Comment',
	BetterGitBlameUncommitted = 'DiagnosticInfo',
	BetterGitBlameHeading = 'Title',
}

local function apply()
	for name, target in pairs(M.groups) do
		api.nvim_set_hl(0, name, { link = target, default = true })
	end
end

---Register theme-compatible default highlight links and refresh them on ColorScheme changes.
function M.setup()
	apply()
	local group = api.nvim_create_augroup('BetterGitHighlights', { clear = true })
	api.nvim_create_autocmd('ColorScheme', {
		group = group,
		callback = apply,
	})
end

---Ensure BetterGit highlight groups exist in the current highlight table.
function M.ensure()
	if not next(api.nvim_get_hl(0, { name = 'BetterGitHeaderKey', link = true })) then
		M.setup()
	end
end

local badge_groups = {
	M = 'BetterGitFileModified',
	T = 'BetterGitFileModified',
	A = 'BetterGitFileAdded',
	['?'] = 'BetterGitFileUntracked',
	D = 'BetterGitFileDeleted',
	R = 'BetterGitFileRenamed',
	C = 'BetterGitFileRenamed',
}

---Map a status badge code and section layer to its BetterGit highlight group.
---@param code string
---@param layer? string
---@return string
function M.file_badge(code, layer)
	if layer == 'Conflicts' then
		return 'BetterGitFileConflict'
	end
	return badge_groups[code] or 'BetterGitFileModified'
end

---Append highlight spans for `%D` comma-separated ref decorations starting at 0-based `offset`.
---@param spans table
---@param deco string
---@param offset integer
---@param remotes? table<string, boolean>
function M.add_decoration_spans(spans, deco, offset, remotes)
	if not deco or deco == '' then
		return
	end
	local pos = 1
	while pos <= #deco do
		local comma = deco:find(', ', pos, true)
		local item_end = comma and (comma - 1) or #deco
		local item = deco:sub(pos, item_end)
		local s, e = offset + pos - 1, offset + item_end
		local hl
		if vim.startswith(item, 'HEAD -> ') or item == 'HEAD' then
			hl = 'BetterGitBranch'
		elseif vim.startswith(item, 'tag: ') then
			hl = 'BetterGitTag'
		elseif item == 'refs/stash' then
			hl = 'BetterGitStash'
		else
			local remote = item:match '^([^/]+)/'
			hl = (remote and remotes and remotes[remote]) and 'BetterGitRemote' or 'BetterGitBranch'
		end
		table.insert(spans, { s, e, hl })
		if not comma then
			break
		end
		pos = comma + 2
	end
end

---Append highlight spans for `+N` / `-M` divergence tokens starting at 0-based `offset`.
---@param spans table
---@param text string
---@param offset integer
function M.add_divergence_spans(spans, text, offset)
	if not text or text == '' then
		return
	end
	local s1, e1, ahead = text:find '(%+%d+)'
	if s1 then
		table.insert(
			spans,
			{ offset + s1 - 1, offset + e1, tonumber(ahead:sub(2)) > 0 and 'BetterGitAhead' or 'Comment' }
		)
	end
	local s2, e2, behind = text:find '(%-%d+)'
	if s2 then
		table.insert(
			spans,
			{ offset + s2 - 1, offset + e2, tonumber(behind:sub(2)) > 0 and 'BetterGitBehind' or 'Comment' }
		)
	end
end

M.setup()

return M
