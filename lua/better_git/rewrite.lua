local jobs = require 'better_git.jobs'
local status = require 'better_git.status'
local M = {}

local function head(repo)
	return vim.trim(jobs.git(repo, { 'rev-parse', '--verify', 'HEAD' }).stdout)
end

local function branch(repo)
	return jobs.git(repo, { 'symbolic-ref', '-q', 'HEAD' }, { allow_failure = true }).stdout
end

local function has_rebase_dir(repo)
	return vim.uv.fs_stat(repo.gitdir .. '/rebase-merge') ~= nil
		or vim.uv.fs_stat(repo.gitdir .. '/rebase-apply') ~= nil
end

---Read `rebase.updateRefs` boolean git config and return the matching rebase CLI flag or nil.
---@param repo table
---@return string?
function M.update_refs_flag(repo)
	local res = jobs.git(repo, { 'config', '--bool', '--get', 'rebase.updateRefs' }, { allow_failure = true })
	if res.code == 0 then
		local val = vim.trim(res.stdout)
		if val == 'true' then
			return '--update-refs'
		elseif val == 'false' then
			return '--no-update-refs'
		end
	end
	return nil
end

local function build_rebase_args(repo, base, extra)
	local args = { 'rebase', '-i', '--rebase-merges', '--autostash' }
	local uflag = M.update_refs_flag(repo)
	if uflag then
		table.insert(args, uflag)
	end
	if extra then
		vim.list_extend(args, extra)
	end
	table.insert(args, base or '--root')
	return args
end

local function commit_parents(repo, revision)
	local fields = vim.split(vim.trim(jobs.git(repo, { 'rev-list', '-1', '--parents', revision, '--' }).stdout), ' ')
	assert(#fields <= 2 and fields[1] ~= '', 'Choose a non-merge commit')
	return fields[1], fields[2]
end

-- Git may abbreviate verbs and OIDs, or add labels and reset instructions.
-- Match only actual pick instructions and preserve the rest of Git's todo.
local function pick(lines, oid)
	for i, line in ipairs(lines) do
		local verb, id = line:match '^(%S+)%s+(%x+)%f[%s%z]'
		if (verb == 'p' or verb == 'pick') and id and vim.startswith(oid, id) then
			return i
		end
	end
	error('Selected commit is absent from the rebase todo', 0)
end

---Rewrite commit `revision` using interactive rebase with `verb`.
---@param repo table
---@param revision string
---@param verb string
---@param accept? boolean When true, accept the generated rebase todo without opening the todo editor.
function M.run(repo, revision, verb, accept)
	local target, parent = commit_parents(repo, revision)
	local original, ref = head(repo), branch(repo)
	jobs.git(repo, { 'merge-base', '--is-ancestor', target, original })
	local instant = verb == 'fixup' or verb == 'squash'
	local preview = ('%s %s in %s from %s through %s'):format(
		verb,
		target:sub(1, 12),
		jobs.display(repo.root),
		parent and parent:sub(1, 12) or 'root',
		original:sub(1, 12)
	)
	if jobs.choose(preview, { 'Cancel', 'Rewrite' }) ~= 'Rewrite' or not status.saved(repo) then
		return
	end
	return jobs.transaction(repo, function()
		assert(head(repo) == original and branch(repo) == ref, 'HEAD changed. Select the target again.')
		local added
		local ok, result = pcall(function()
			if instant then
				jobs.git(repo, { 'commit', '--no-edit', '--' .. verb .. '=' .. target }, { write = true })
				added = head(repo)
				assert(
					vim.trim(jobs.git(repo, { 'rev-parse', added .. '^' }).stdout) == original,
					'HEAD changed while committing'
				)
			end
			local sequence = function(lines)
				if added then
					local amendment = table.remove(lines, pick(lines, added))
					table.insert(lines, pick(lines, target) + 1, (amendment:gsub('^%S+', verb, 1)))
				else
					local at = pick(lines, target)
					lines[at] = lines[at]:gsub('^%S+', verb, 1)
				end
				return lines
			end
			return jobs.git(repo, build_rebase_args(repo, parent, { '--no-autosquash' }), {
				write = true,
				editor = true,
				sequence = sequence,
				accept_sequence = instant or accept == true,
			})
		end)
		if not ok then
			if added then
				if has_rebase_dir(repo) then
					jobs.git(repo, { 'rebase', '--abort' }, { write = true, allow_failure = true })
				end
				if head(repo) == added then
					jobs.git(repo, { 'reset', '--soft', original }, { write = true, allow_failure = true })
				end
			end
			error(result, 0)
		end
		return result
	end)
end

local function meld_down(repo, revision, verb)
	local target, parent = commit_parents(repo, revision)
	assert(parent and parent ~= '', ('Cannot %s root commit'):format(verb))
	local p_oid, grandparent = commit_parents(repo, parent)
	local original, ref = head(repo), branch(repo)
	jobs.git(repo, { 'merge-base', '--is-ancestor', target, original })
	local preview = ('%s %s into %s in %s'):format(verb, target:sub(1, 12), p_oid:sub(1, 12), jobs.display(repo.root))
	if jobs.choose(preview, { 'Cancel', 'Rewrite' }) ~= 'Rewrite' or not status.saved(repo) then
		return
	end
	return jobs.transaction(repo, function()
		assert(head(repo) == original and branch(repo) == ref, 'HEAD changed. Select the target again.')
		local sequence = function(lines)
			local p_idx = pick(lines, p_oid)
			local t_idx = pick(lines, target)
			local entry = table.remove(lines, t_idx)
			entry = entry:gsub('^%S+', verb, 1)
			local insert_at = (t_idx > p_idx and p_idx or p_idx - 1) + 1
			table.insert(lines, insert_at, entry)
			return lines
		end
		return jobs.git(repo, build_rebase_args(repo, grandparent, { '--no-autosquash' }), {
			write = true,
			editor = true,
			sequence = sequence,
			accept_sequence = true,
		})
	end)
end

---Squash `revision` into its immediate parent `revision^`, opening the editor for the combined message.
---@param repo table
---@param revision string
function M.squash_down(repo, revision)
	return meld_down(repo, revision, 'squash')
end

---Fixup `revision` into its immediate parent `revision^`, keeping the parent commit message.
---@param repo table
---@param revision string
function M.fixup_down(repo, revision)
	return meld_down(repo, revision, 'fixup')
end

---Move `revision` one commit `'up'` (toward HEAD) or `'down'` (toward parent) via interactive rebase.
---@param repo table
---@param revision string
---@param direction 'up'|'down'
function M.move(repo, revision, direction)
	assert(direction == 'up' or direction == 'down', 'Move direction must be up or down')
	local target, parent = commit_parents(repo, revision)
	local original, ref = head(repo), branch(repo)
	jobs.git(repo, { 'merge-base', '--is-ancestor', target, original })
	local first_oid, second_oid, base
	if direction == 'down' then
		assert(parent and parent ~= '', 'Cannot move root commit down')
		local p_oid, grandparent = commit_parents(repo, parent)
		first_oid, second_oid, base = p_oid, target, grandparent
	else
		assert(target ~= original, 'Cannot move HEAD commit up')
		local chain =
			jobs.lines(jobs.git(repo, { 'rev-list', '--reverse', '--ancestry-path', target .. '..' .. original }).stdout)
		local child = chain[1]
		assert(child and child ~= '', 'Cannot move HEAD commit up')
		local c_oid, c_parent = commit_parents(repo, child)
		assert(c_parent == target, 'Choose a non-merge commit')
		first_oid, second_oid, base = target, c_oid, parent
	end
	local preview = ('move %s %s (swap %s and %s) in %s'):format(
		target:sub(1, 12),
		direction,
		first_oid:sub(1, 12),
		second_oid:sub(1, 12),
		jobs.display(repo.root)
	)
	if jobs.choose(preview, { 'Cancel', 'Rewrite' }) ~= 'Rewrite' or not status.saved(repo) then
		return
	end
	return jobs.transaction(repo, function()
		assert(head(repo) == original and branch(repo) == ref, 'HEAD changed. Select the target again.')
		local sequence = function(lines)
			local i1, i2 = pick(lines, first_oid), pick(lines, second_oid)
			local lo, hi = math.min(i1, i2), math.max(i1, i2)
			for idx = lo + 1, hi - 1 do
				local w = lines[idx]:match '^(%S+)'
				if w and w ~= 'u' and w ~= 'update-ref' and not vim.startswith(lines[idx], '#') then
					error('Selected commits are not adjacent in the rebase todo', 0)
				end
			end
			lines[i1], lines[i2] = lines[i2], lines[i1]
			return lines
		end
		return jobs.git(repo, build_rebase_args(repo, base, { '--no-autosquash' }), {
			write = true,
			editor = true,
			sequence = sequence,
			accept_sequence = true,
		})
	end)
end

return M
