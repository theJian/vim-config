local api = vim.api
local jobs = require 'better_git.jobs'
local revision = require 'better_git.revision'
local status = require 'better_git.status'
local M = {}

local states = {}

local function get_state(repo)
	local s = states[repo.common]
	if not s then
		s = { root = repo.root, redo = {} }
		states[repo.common] = s
	end
	s.root = repo.root
	return s
end

local function sync_git_info(root)
	local function run(args)
		local cmd = { jobs.executable, '-C', root }
		vim.list_extend(cmd, args)
		return vim.system(cmd, { text = true }):wait()
	end
	local head_res = run { 'rev-parse', '--verify', '-q', 'HEAD' }
	local oid = head_res.code == 0 and vim.trim(head_res.stdout) or ''
	local br_res = run { 'symbolic-ref', '-q', '--short', 'HEAD' }
	local branch = br_res.code == 0 and vim.trim(br_res.stdout) or nil
	if branch == '' then
		branch = nil
	end
	local top_res = run { 'log', '-g', '-1', '--format=%H%x00%gs', 'HEAD' }
	local top = top_res.code == 0 and (top_res.stdout:gsub('\n$', '')) or ''
	return oid, branch, top
end

local function head_info(repo)
	local head_res = jobs.git(repo, { 'rev-parse', '--verify', '-q', 'HEAD' }, { allow_failure = true })
	local oid = head_res.code == 0 and vim.trim(head_res.stdout) or ''
	local br_res = jobs.git(repo, { 'symbolic-ref', '-q', '--short', 'HEAD' }, { allow_failure = true })
	local branch = br_res.code == 0 and vim.trim(br_res.stdout) or nil
	if branch == '' then
		branch = nil
	end
	local top_res = jobs.git(repo, { 'log', '-g', '-1', '--format=%H%x00%gs', 'HEAD' }, { allow_failure = true })
	local top = top_res.code == 0 and (top_res.stdout:gsub('\n$', '')) or ''
	return oid, branch, top
end

local function external_changed(state, oid, branch, top)
	if state.last_oid == nil then
		return false
	end
	return oid ~= state.last_oid or branch ~= state.last_branch or top ~= state.last_top
end

local function clear_history(state)
	state.timeline = nil
	state.cursor = nil
	state.redo = {}
	state.last_oid = nil
	state.last_branch = nil
	state.last_top = nil
end

local au_group = api.nvim_create_augroup('BetterGitUndo', { clear = true })
api.nvim_create_autocmd('User', {
	group = au_group,
	pattern = 'BetterGitChanged',
	callback = function(ev)
		local target = ev.data and ev.data.common
		for common, state in pairs(states) do
			if (not target or target == common) and not state.in_progress and state.last_oid ~= nil then
				local oid, branch, top = sync_git_info(state.root)
				if external_changed(state, oid, branch, top) then
					clear_history(state)
				end
			end
		end
	end,
})

local function guard_clean(repo)
	assert(not repo.bare, 'Undo/redo requires a working tree')
	local snap = status.discover(repo.root)
	if snap then
		for _, e in ipairs(snap.entries) do
			if e.layer == 'Conflicts' then
				error('Refusing to undo/redo with unresolved conflicts', 0)
			end
		end
		if snap.operation ~= 'Clean' and snap.operation ~= 'Bisect' then
			error('Refusing to undo/redo during ' .. snap.operation, 0)
		end
	end
	local st = jobs.git(repo, { 'status', '--porcelain=v1', '-z', '-uno' }).stdout
	if st ~= '' then
		local fields = vim.split(st, '\0', { plain = true })
		local i = 1
		while fields[i] and fields[i] ~= '' do
			local xy = fields[i]:sub(1, 2)
			if xy:find('U', 1, true) or xy == 'AA' or xy == 'DD' then
				error('Refusing to undo/redo with unresolved conflicts', 0)
			end
			local x, y = xy:sub(1, 1), xy:sub(2, 2)
			i = i + ((x == 'R' or x == 'C' or y == 'R' or y == 'C') and 2 or 1)
		end
		error('Refusing to undo/redo with uncommitted tracked or staged changes', 0)
	end
end

local function read_reflog(repo)
	local ok, raw = pcall(revision.read, repo, 'reflog', 'HEAD')
	if not ok or not raw or raw == '' then
		return {}
	end
	local fields = vim.split(raw, '\0', { plain = true })
	local list = {}
	for i = 1, #fields - 1, 7 do
		table.insert(list, {
			old_oid = fields[i],
			new_oid = fields[i + 1],
			msg = fields[i + 6] or '',
		})
	end
	return list
end

local function branch_matches(repo, name, expected_oid)
	if not name or name == '' then
		return false
	end
	local check = jobs.git(repo, { 'rev-parse', '--verify', '--quiet', 'refs/heads/' .. name }, { allow_failure = true })
	return check.code == 0 and vim.trim(check.stdout) == expected_oid
end

local function format_state(oid, branch)
	local short = oid ~= '' and oid:sub(1, 10) or '(none)'
	if branch and branch ~= '' then
		return short .. ' (' .. jobs.display(branch) .. ')'
	end
	return short .. ' (detached)'
end

local function execute_transition(repo, state, cur_branch, target_oid, target_branch)
	if not status.saved(repo) then
		return false
	end
	state.in_progress = true
	local ok, err = pcall(jobs.transaction, repo, function()
		guard_clean(repo)
		if target_branch and target_branch ~= cur_branch and branch_matches(repo, target_branch, target_oid) then
			jobs.git(repo, { 'switch', '--', target_branch }, { write = true })
		elseif not target_branch and cur_branch then
			jobs.git(repo, { 'switch', '--detach', target_oid }, { write = true })
		else
			jobs.git(repo, { 'reset', '--keep', target_oid }, { write = true })
		end
	end)
	state.in_progress = nil
	if not ok then
		error(err, 0)
	end
	local oid, branch, top = sync_git_info(repo.root)
	state.last_oid = oid
	state.last_branch = branch
	state.last_top = top
	return true
end

local function resolve_undo_target(repo, cur_oid, cur_branch, entry)
	local target_oid = entry.old_oid
	if not target_oid or target_oid == '' or target_oid:match '^0+$' then
		return nil
	end
	local from_ref = entry.msg:match '^checkout: moving from (.+) to .+$'
	local target_branch
	if from_ref then
		if branch_matches(repo, from_ref, target_oid) then
			target_branch = from_ref
		else
			target_branch = nil
		end
	else
		target_branch = cur_branch
	end
	return target_oid, target_branch
end

---Undo the most recent chronological reflog transition on HEAD after explicit confirmation.
---@param repo table Repository handle.
function M.undo(repo)
	guard_clean(repo)
	local cur_oid, cur_branch, cur_top = head_info(repo)
	assert(cur_oid ~= '', 'Nothing to undo')
	local state = get_state(repo)
	if external_changed(state, cur_oid, cur_branch, cur_top) then
		clear_history(state)
	end
	if not state.timeline then
		state.timeline = read_reflog(repo)
		state.cursor = #state.timeline
	end
	local idx = state.cursor or 0
	local entry, target_oid, target_branch
	while idx >= 1 do
		local cand = state.timeline[idx]
		local toid, tbranch = resolve_undo_target(repo, cur_oid, cur_branch, cand)
		if not toid then
			break
		end
		if toid ~= cur_oid or tbranch ~= cur_branch then
			entry, target_oid, target_branch = cand, toid, tbranch
			break
		end
		idx = idx - 1
	end
	assert(entry and target_oid, 'Nothing to undo')
	local preview = ('%s -> %s  %s'):format(
		format_state(cur_oid, cur_branch),
		format_state(target_oid, target_branch),
		jobs.display(entry.msg)
	)
	if jobs.choose('Undo: ' .. preview, { 'Cancel', 'Undo' }) ~= 'Undo' then
		return
	end
	if not execute_transition(repo, state, cur_branch, target_oid, target_branch) then
		return
	end
	table.insert(state.redo, {
		from_oid = target_oid,
		from_branch = target_branch,
		to_oid = cur_oid,
		to_branch = cur_branch,
		msg = entry.msg,
		cursor = idx,
	})
	state.cursor = idx - 1
end

---Redo the most recently undone reflog transition after explicit confirmation.
---@param repo table Repository handle.
function M.redo(repo)
	guard_clean(repo)
	local cur_oid, cur_branch, cur_top = head_info(repo)
	local state = get_state(repo)
	if external_changed(state, cur_oid, cur_branch, cur_top) then
		clear_history(state)
	end
	local item = state.redo[#state.redo]
	assert(item, 'Nothing to redo')
	local target_branch = item.to_branch
	if target_branch and target_branch ~= cur_branch and not branch_matches(repo, target_branch, item.to_oid) then
		target_branch = nil
	end
	local preview = ('%s -> %s  %s'):format(
		format_state(cur_oid, cur_branch),
		format_state(item.to_oid, target_branch),
		jobs.display(item.msg)
	)
	if jobs.choose('Redo: ' .. preview, { 'Cancel', 'Redo' }) ~= 'Redo' then
		return
	end
	if not execute_transition(repo, state, cur_branch, item.to_oid, target_branch) then
		return
	end
	table.remove(state.redo)
	state.cursor = item.cursor
end

---Return the redo stack depth for a repository (for inspection/testing).
---@param repo table
---@return integer
function M.redo_count(repo)
	local s = states[repo.common]
	return s and #s.redo or 0
end

return M
