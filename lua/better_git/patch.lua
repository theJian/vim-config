local jobs = require 'better_git.jobs'
local M = {}

function M.paths(entry)
	if entry.code == 'R' or entry.code == 'C' then
		return { entry.old, entry.path }
	end
	return { entry.path }
end

---Describe a whole-file change when a diff contains zero content hunks.
---@param entry table? File entry with optional `code`.
---@param raw? string Raw unified diff output.
---@return string label Parenthesized reason.
function M.describe_empty(entry, raw)
	raw = raw or ''
	if raw:match 'mode 120000' or raw:match 'index [^\n]+ 120000' or (entry and entry.code == 'T') then
		return '(symlink change)'
	end
	if raw:match 'mode 160000' or raw:match 'index [^\n]+ 160000' then
		return '(submodule change)'
	end
	if raw:match 'GIT binary patch' or raw:match 'Binary files ' then
		return '(binary file)'
	end
	if raw:match '\nold mode ' or raw:match '^old mode ' or raw:match '\nnew mode ' then
		return '(mode change)'
	end
	if (entry and entry.code == 'C') or raw:match '\ncopy from ' then
		return '(copied file)'
	end
	if (entry and entry.code == 'R') or raw:match '\nrename from ' then
		return '(renamed file)'
	end
	return '(empty file)'
end

function M.read(repo, entry, opts)
	local context = opts and opts.context or 3
	local args = {
		'diff',
		'--no-ext-diff',
		'--no-textconv',
		'--no-color',
		'--full-index',
		'--binary',
		'--no-indent-heuristic',
		'--src-prefix=a/',
		'--dst-prefix=b/',
		'--unified=' .. context,
	}
	if opts and opts.ignore_whitespace == true then
		table.insert(args, '-w')
	end
	if entry.layer == 'Untracked' then
		vim.list_extend(args, { '--no-index', '--', '/dev/null', entry.path })
		local res = jobs.git(repo, args, { allow_failure = true })
		assert(res.code == 0 or res.code == 1, res.stderr)
		return res.stdout
	end
	if entry.layer == 'Staged' then
		table.insert(args, '--cached')
	end
	table.insert(args, '--')
	vim.list_extend(args, M.paths(entry))
	return jobs.git(repo, args).stdout
end

function M.parse(raw)
	local header, hunks = {}, {}
	local hunk
	for _, line in ipairs(jobs.lines(raw)) do
		local old, new = line:match '^@@ %-(%d+),?%d* %+(%d+),?%d* @@'
		if old then
			hunk = { title = line, old = tonumber(old), new = tonumber(new), lines = {} }
			table.insert(hunks, hunk)
		elseif hunk then
			table.insert(hunk.lines, line)
		else
			table.insert(header, line)
		end
	end
	return header, hunks
end

-- A forward patch keeps skipped removals as context. A reverse patch keeps
-- skipped additions as context because its preimage is the new side.
function M.select(raw, index, first, last, reverse)
	local header, hunks = M.parse(raw)
	local hunk = assert(hunks[index], 'Hunk no longer present')
	for _, line in ipairs(header) do
		if line:match '^old mode' or line:match '^new mode' or line:match '^rename ' or line:match '^copy ' then
			error('Use a file action for mode changes and renames', 0)
		end
	end
	local has_subset = first ~= nil
	local is_set = type(first) == 'table'
	local body, changed, old_count, new_count = {}, 0, 0, 0
	local included = false
	for i, line in ipairs(hunk.lines) do
		local mark = line:sub(1, 1)
		if mark == '\\' then
			if included then
				table.insert(body, line)
			end
		else
			assert(mark == '+' or mark == '-' or mark == ' ', 'Unsupported patch')
			local selected = not has_subset
				or (is_set and first[i] == true)
				or (not is_set and i >= first and i <= last)
			included = true
			if mark ~= ' ' then
				if selected then
					changed = changed + 1
				elseif (reverse and mark == '+') or (not reverse and mark == '-') then
					mark, line = ' ', ' ' .. line:sub(2)
				else
					included = false
				end
			end
			if included then
				table.insert(body, line)
				if mark ~= '+' then
					old_count = old_count + 1
				end
				if mark ~= '-' then
					new_count = new_count + 1
				end
			end
		end
	end
	assert(changed > 0, 'Select at least one changed line')
	-- Reversing only part of an addition (or staging part of a deletion)
	-- edits an existing file on both sides. Git's whole-file header would
	-- otherwise request deleting the path outright.
	if has_subset and old_count > 0 and new_count > 0 then
		local oldname, newname
		for _, line in ipairs(header) do
			oldname = line:match '^%-%-%- (.+)' or oldname
			newname = line:match '^%+%+%+ (.+)' or newname
		end
		if oldname == '/dev/null' or newname == '/dev/null' then
			if oldname == '/dev/null' then
				oldname = newname:gsub('^("?)b/', '%1a/', 1)
			else
				newname = oldname:gsub('^("?)a/', '%1b/', 1)
			end
			header = { header[1], '--- ' .. oldname, '+++ ' .. newname }
		end
	end
	local old_start, new_start = hunk.old, hunk.new
	-- This patch contains one hunk. Earlier hunks remain in the preimage.
	if old_count > 0 and new_count > 0 then
		if reverse then
			old_start = new_start
		else
			new_start = old_start
		end
	end
	table.insert(header, ('@@ -%d,%d +%d,%d @@'):format(old_start, old_count, new_start, new_count))
	vim.list_extend(header, body)
	return table.concat(header, '\n') .. '\n'
end

function M.discard_staged(repo, text, opts)
	return jobs.transaction(repo, function()
		local function apply(args, write, allow_failure)
			local argv = { 'apply', '--whitespace=nowarn' }
			if opts and opts.context == 0 then
				table.insert(argv, '--unidiff-zero')
			end
			vim.list_extend(argv, args)
			return jobs.git(repo, argv, { stdin = text, write = write, allow_failure = allow_failure })
		end
		apply { '--reverse', '--cached', '--check' }
		apply { '--reverse', '--check' }
		apply({ '--reverse' }, true)
		local index = apply({ '--cached', '--reverse' }, true, true)
		if index.code ~= 0 then
			local restore = apply({}, true, true)
			error(index.stderr .. (restore.code == 0 and '' or '\nWorktree rollback failed: ' .. restore.stderr), 0)
		end
	end)
end

function M.apply(repo, entry, raw, index, first, last, action, final_hunk, opts)
	assert(not (opts and opts.ignore_whitespace), 'Disable ignore-whitespace (w) before partial or patch-based actions')
	local reverse = action ~= 'stage' and action ~= 'apply'
	local patch
	if final_hunk then
		assert(index <= final_hunk, 'Select a valid hunk range')
		local header, hunks = M.parse(raw)
		for _, line in ipairs(header) do
			if line:match '^old mode' or line:match '^new mode' or line:match '^rename ' or line:match '^copy ' then
				error('Use a file action for mode changes and renames', 0)
			end
		end
		for i = index, final_hunk do
			M.select(raw, i, nil, nil, reverse)
			table.insert(header, hunks[i].title)
			vim.list_extend(header, hunks[i].lines)
		end
		patch = table.concat(header, '\n') .. '\n'
	else
		patch = M.select(raw, index, first, last, reverse)
	end
	local args = { 'apply', '--whitespace=nowarn' }
	if opts and opts.context == 0 then
		table.insert(args, '--unidiff-zero')
	end
	if reverse then
		table.insert(args, '--reverse')
	end
	if action == 'stage' or action == 'unstage' then
		table.insert(args, '--cached')
	end
	return jobs.transaction(repo, function()
		assert(M.read(repo, entry, opts) == raw, 'The diff changed. Refresh and select again.')
		if action == 'discard' and entry.layer == 'Staged' then
			return M.discard_staged(repo, patch, opts)
		end
		jobs.git(repo, args, { write = true, stdin = patch })
	end)
end

return M
