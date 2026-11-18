-- Git starts this short-lived client for commit messages and sequence files.
local channel = vim.fn.sockconnect('pipe', assert(vim.env.BETTER_GIT_SERVER), { rpc = true })
assert(channel > 0, 'Better Git editor session has ended')
local id = vim.rpcrequest(channel, 'nvim_get_api_info')[1]
vim.rpcrequest(channel, 'nvim_exec_lua',
	"return require('better_git.editor').open(...)", { vim.env.BETTER_GIT_JOB, arg[1], id })
while vim.g.better_git_editor_exit == nil do
	vim.wait(250, function() return vim.g.better_git_editor_exit ~= nil end)
	if vim.tbl_isempty(vim.api.nvim_get_chan_info(channel)) then os.exit(1) end
end
os.exit(vim.g.better_git_editor_exit)

