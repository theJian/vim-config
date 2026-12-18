local jobs = require 'better_git.jobs'
local M = {}
local active = {}

function M.ref(repo)
	return 'refs/wip/better-git/' .. vim.fn.sha256(repo.root):sub(1, 16)
end

function M.enabled(repo)
	return active[repo.root] ~= nil
end

function M.capture(repo, reason)
	if repo.bare then
		return
	end
	return jobs.transaction(repo, function()
		local ref = M.ref(repo)
		local prev = jobs.git(repo, { 'rev-parse', '--verify', ref }, { allow_failure = true })
		local old = prev.code == 0 and vim.trim(prev.stdout) or ''
		local result = jobs.git(repo, { 'stash', 'create', reason }, { allow_failure = true })
		-- Git cannot stash an unresolved index or an unborn branch.
		if result.code ~= 0 or result.stdout == '' then
			return
		end
		local oid = vim.trim(result.stdout)
		if old ~= '' then
			local function trees(revision)
				return jobs.git(repo, { 'rev-parse', revision .. '^{tree}', revision .. '^2^{tree}', revision .. '^1' }).stdout
			end
			if trees(old) == trees(oid) then
				return
			end
		end
		jobs.git(
			repo,
			{ 'update-ref', '--create-reflog', '-m', reason, ref, oid, old },
			{ write = true, snapshot = true }
		)
		return oid
	end)
end

function M.toggle(repo)
	if active[repo.root] then
		vim.api.nvim_del_augroup_by_id(active[repo.root])
		active[repo.root] = nil
		return vim.notify('WIP snapshots disabled for ' .. repo.root)
	end
	local group = vim.api.nvim_create_augroup('BetterGitWIP' .. vim.fn.sha256(repo.root):sub(1, 16), { clear = true })
	active[repo.root] = group
	vim.api.nvim_create_autocmd('BufWritePost', {
		group = group,
		callback = function(ev)
			if jobs.is_locked(repo) then
				return
			end
			local status = require 'better_git.status'
			local name = vim.api.nvim_buf_get_name(ev.buf)
			local real = status.canonical(name)
			local real_root = status.canonical(repo.root)
			if vim.startswith(name, repo.root .. '/') or vim.startswith(real, real_root .. '/') then
				jobs.start(function()
					M.capture(repo, 'file saved')
				end)
			end
		end,
	})
	vim.notify('WIP snapshots enabled for ' .. repo.root)
end
return M
