-- Minimal lazy entry point for Better Git. Feature submodules, highlights,
-- refresh autocmds, and native FFI bindings load only on first use.
local M = {}

local function check_version()
	if vim.fn.has 'nvim-0.13' == 1 then
		return true
	end
	vim.notify('Better Git requires Neovim 0.13+', vim.log.levels.WARN)
	return false
end

local function open_status(opts)
	if not check_version() then
		return
	end
	require('better_git.status').open(opts)
end

local function parse_args(args)
	local fargs = args.fargs or {}
	local opts = {
		vertical = args.smods and args.smods.vertical or false,
		horizontal = args.smods and args.smods.horizontal or false,
	}
	if #fargs == 0 then
		return opts
	end
	if fargs[1] == 'status' then
		if fargs[2] and fargs[2] ~= '' then
			opts.dir = vim.fn.expand(table.concat(fargs, ' ', 2))
		end
		return opts
	end
	opts.dir = vim.fn.expand(args.args)
	return opts
end

function M.setup()
	vim.keymap.set('n', '<Plug>(better-git-status)', function()
		open_status {}
	end, { desc = 'Open Better Git status' })

	vim.api.nvim_create_user_command('BetterGit', function(args)
		open_status(parse_args(args))
	end, {
		nargs = '*',
		complete = 'dir',
		desc = 'Open Better Git status buffer',
	})
end

return M
