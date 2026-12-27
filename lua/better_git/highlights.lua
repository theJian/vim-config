-- Lazy highlight definitions for Better Git buffers.
-- All groups link with `default = true` to standard Neovim groups so any
-- colorscheme works out of the box and user overrides are preserved.
local M = {}
local api = vim.api

local links = {
	BetterGitHeaderLabel = 'Title',
	BetterGitBranch = 'Identifier',
	BetterGitDetached = 'WarningMsg',
	BetterGitUnborn = 'Comment',
	BetterGitUpstream = 'Constant',
	BetterGitPush = 'Special',
	BetterGitAhead = 'DiffAdd',
	BetterGitBehind = 'DiffDelete',
	BetterGitSectionHeading = 'Title',
	BetterGitCount = 'Number',
	BetterGitClean = 'DiagnosticOk',
	BetterGitMuted = 'Comment',
	BetterGitFileModified = 'DiagnosticWarn',
	BetterGitFileNew = 'Added',
	BetterGitFileDeleted = 'Removed',
	BetterGitFileRenamed = 'Changed',
	BetterGitFileTypechange = 'Special',
	BetterGitFileBinary = 'Comment',
	BetterGitFileConflict = 'DiagnosticError',
	BetterGitFileSubmodule = 'Directory',
	BetterGitFilePath = 'Normal',
	BetterGitHash = 'Identifier',
	BetterGitCommitSubject = 'Normal',
	BetterGitStashRef = 'Special',
	BetterGitDiffHunkHeader = 'DiffText',
	BetterGitDiffAdd = 'DiffAdd',
	BetterGitDiffDelete = 'DiffDelete',
	BetterGitDiffContext = 'Normal',
	BetterGitDiffMeta = 'Comment',
	BetterGitProcessOk = 'DiagnosticOk',
	BetterGitProcessError = 'DiagnosticError',
	BetterGitProcessPending = 'DiagnosticWarn',
	BetterGitHelpKey = 'Special',
	BetterGitHelpGroup = 'Title',
	BetterGitMenuTitle = 'Title',
	BetterGitMenuRepo = 'Identifier',
	BetterGitMenuBranch = 'Constant',
	BetterGitMenuGroup = 'Title',
	BetterGitMenuKey = 'Special',
	BetterGitMenuSwitchOn = 'DiagnosticOk',
	BetterGitMenuSwitchOff = 'Comment',
	BetterGitMenuOptionValue = 'String',
	BetterGitMenuDisabled = 'Comment',
	BetterGitMenuReason = 'DiagnosticWarn',
	BetterGitMenuHint = 'Comment',
	BetterGitMenuCursor = 'Visual',
}

local initialized = false

local function apply()
	for group, target in pairs(links) do
		api.nvim_set_hl(0, group, { link = target, default = true })
	end
end

function M.ensure()
	if initialized then
		return
	end
	initialized = true
	apply()
	api.nvim_create_autocmd('ColorScheme', {
		group = api.nvim_create_augroup('BetterGitHighlights', { clear = true }),
		callback = apply,
	})
end

M.groups = links

return M
