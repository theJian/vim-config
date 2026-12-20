local api = vim.api
local jobs = require 'better_git.jobs'
local M = {}

local buckets = {}

local function get_bucket(repo)
	local b = buckets[repo.common]
	if not b then
		b = { oids = {}, set = {} }
		buckets[repo.common] = b
	end
	return b
end

local function emit_changed(repo)
	api.nvim_exec_autocmds('User', { pattern = 'BetterGitClipboard', data = { common = repo.common } })
end

---Return true when `oid` is currently marked on the cherry-pick clipboard for `repo`.
---@param repo table
---@param oid? string
---@return boolean
function M.is_marked(repo, oid)
	if not oid or oid == '' then
		return false
	end
	local b = buckets[repo.common]
	return b ~= nil and b.set[oid] == true
end

---Return a shallow copy of marked commit OIDs in selection order.
---@param repo table
---@return string[]
function M.list(repo)
	local b = buckets[repo.common]
	return b and vim.list_slice(b.oids) or {}
end

---Toggle one OID or a list of OIDs in/out of the per-repo cherry-pick clipboard.
---@param repo table
---@param target string|string[]
function M.toggle(repo, target)
	local list = type(target) == 'table' and target or { target }
	if #list == 0 then
		return
	end
	local bucket = get_bucket(repo)
	local seen = {}
	for _, oid in ipairs(list) do
		if oid and oid ~= '' and not seen[oid] then
			seen[oid] = true
			if bucket.set[oid] then
				bucket.set[oid] = nil
				for i, existing in ipairs(bucket.oids) do
					if existing == oid then
						table.remove(bucket.oids, i)
						break
					end
				end
			else
				bucket.set[oid] = true
				table.insert(bucket.oids, oid)
			end
		end
	end
	emit_changed(repo)
end

---Clear all marked commits from the cherry-pick clipboard for `repo`.
---@param repo table
function M.clear(repo)
	buckets[repo.common] = { oids = {}, set = {} }
	emit_changed(repo)
end

---Return marked commit OIDs ordered chronologically oldest-first, always placing ancestors before descendants.
---@param repo table
---@return string[]
function M.ordered(repo)
	local bucket = buckets[repo.common]
	if not bucket or #bucket.oids == 0 then
		return {}
	end
	if #bucket.oids == 1 then
		return { bucket.oids[1] }
	end
	local oids = vim.list_slice(bucket.oids)
	if #oids > 30 then
		local args = { 'rev-list', '--reverse', '--date-order' }
		vim.list_extend(args, oids)
		local sorted = {}
		for _, id in ipairs(jobs.lines(jobs.git(repo, args).stdout)) do
			if bucket.set[id] then
				table.insert(sorted, id)
			end
		end
		return sorted
	end
	local ts_args = { 'log', '--no-walk=unsorted', '--format=%H%x00%ct' }
	vim.list_extend(ts_args, oids)
	local ts_map = {}
	for _, line in ipairs(jobs.lines(jobs.git(repo, ts_args).stdout)) do
		local id, ts = line:match '^(%x+)%z(%d+)$'
		if id then
			ts_map[id] = tonumber(ts) or 0
		end
	end
	local n = #oids
	local adj, indeg = {}, {}
	for i = 1, n do
		adj[i] = {}
		indeg[i] = 0
	end
	for i = 1, n do
		for j = 1, n do
			if
				i ~= j
				and jobs.git(repo, { 'merge-base', '--is-ancestor', oids[i], oids[j] }, { allow_failure = true }).code
					== 0
			then
				adj[i][j] = true
				indeg[j] = indeg[j] + 1
			end
		end
	end
	local used, result = {}, {}
	for _ = 1, n do
		local best
		for i = 1, n do
			if not used[i] and indeg[i] == 0 then
				if
					not best
					or (ts_map[oids[i]] or 0) < (ts_map[oids[best]] or 0)
					or ((ts_map[oids[i]] or 0) == (ts_map[oids[best]] or 0) and i < best)
				then
					best = i
				end
			end
		end
		if not best then
			for i = 1, n do
				if not used[i] then
					best = i
					break
				end
			end
		end
		used[best] = true
		table.insert(result, oids[best])
		for j = 1, n do
			if adj[best][j] then
				indeg[j] = indeg[j] - 1
			end
		end
	end
	return result
end

---Cherry-pick all marked commits onto HEAD in chronological (oldest-first) order and clear the clipboard.
---@param repo table
function M.paste(repo)
	local oids = M.ordered(repo)
	assert(#oids > 0, 'Cherry-pick clipboard is empty')
	local shorts = {}
	for _, oid in ipairs(oids) do
		table.insert(shorts, oid:sub(1, 8))
	end
	local prompt = ('Cherry-pick %d marked commit(s) oldest-first? (%s)'):format(#oids, table.concat(shorts, ', '))
	if jobs.choose(prompt, { 'Cancel', 'Cherry-pick' }) ~= 'Cherry-pick' then
		return
	end
	if not require('better_git.status').saved(repo) then
		return
	end
	jobs.transaction(repo, function()
		local args = { 'cherry-pick' }
		vim.list_extend(args, oids)
		jobs.git(repo, args, { write = true, editor = true })
	end)
	M.clear(repo)
	vim.notify(('Cherry-picked %d commit(s)'):format(#oids), vim.log.levels.INFO)
end

return M
