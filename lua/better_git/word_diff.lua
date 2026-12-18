local M = {}

local MAX_BLOCK_LINES = 20
local MAX_LINE_BYTES = 512
local MAX_DP_CELLS = 40000

local function tokenize(s)
	local tokens, i, n = {}, 1, #s
	while i <= n do
		local b = s:byte(i)
		local j
		if (b >= 48 and b <= 57) or (b >= 65 and b <= 90) or (b >= 97 and b <= 122) or b == 95 then
			local next_non = s:find('[^%w_]', i + 1)
			j = next_non and (next_non - 1) or n
		elseif b == 32 or b == 9 or b == 13 then
			local next_non = s:find('[^ \t\r]', i + 1)
			j = next_non and (next_non - 1) or n
		elseif b >= 192 then
			local next_non = s:find('[^\128-\191]', i + 1)
			j = next_non and (next_non - 1) or n
		else
			j = i
		end
		table.insert(tokens, { text = s:sub(i, j), start = i - 1, finish = j })
		i = j + 1
	end
	return tokens
end

local function unmatched_ranges(tokens, first, last, matched)
	local ranges = {}
	for idx = first, last do
		if not matched[idx] then
			local tok = tokens[idx]
			local prev = ranges[#ranges]
			if prev and prev[2] == tok.start then
				prev[2] = tok.finish
			elseif tok.start < tok.finish then
				table.insert(ranges, { tok.start, tok.finish })
			end
		end
	end
	return ranges
end

---Compute changed byte ranges `[start_col, end_col)` (0-based) between two line contents.
---@param old_line string Line content without leading `-`.
---@param new_line string Line content without leading `+`.
---@return table old_ranges
---@return table new_ranges
function M.pair_spans(old_line, new_line)
	if old_line == new_line then
		return {}, {}
	end
	if old_line == '' then
		return {}, { { 0, #new_line } }
	end
	if new_line == '' then
		return { { 0, #old_line } }, {}
	end
	local a, b = tokenize(old_line), tokenize(new_line)
	local na, nb = #a, #b
	local p = 0
	while p < na and p < nb and a[p + 1].text == b[p + 1].text do
		p = p + 1
	end
	local s = 0
	while s < (na - p) and s < (nb - p) and a[na - s].text == b[nb - s].text do
		s = s + 1
	end
	local m, k = na - p - s, nb - p - s
	if m == 0 and k == 0 then
		return {}, {}
	end
	if m == 0 then
		return {}, { { b[p + 1].start, b[nb - s].finish } }
	end
	if k == 0 then
		return { { a[p + 1].start, a[na - s].finish } }, {}
	end
	if m * k > MAX_DP_CELLS then
		return { { a[p + 1].start, a[na - s].finish } }, { { b[p + 1].start, b[nb - s].finish } }
	end
	local stride = k + 1
	local dp = {}
	for idx = 1, (m + 1) * stride do
		dp[idx] = 0
	end
	for i = m - 1, 0, -1 do
		local ai = a[p + i + 1].text
		local row, next_row = i * stride, (i + 1) * stride
		for j = k - 1, 0, -1 do
			if ai == b[p + j + 1].text then
				dp[row + j + 1] = dp[next_row + j + 2] + 1
			else
				local down, right = dp[next_row + j + 1], dp[row + j + 2]
				dp[row + j + 1] = down >= right and down or right
			end
		end
	end
	local matched_a, matched_b = {}, {}
	local i, j = 0, 0
	while i < m and j < k do
		if a[p + i + 1].text == b[p + j + 1].text then
			matched_a[p + i + 1] = true
			matched_b[p + j + 1] = true
			i = i + 1
			j = j + 1
		elseif dp[(i + 1) * stride + j + 1] >= dp[i * stride + j + 2] then
			i = i + 1
		else
			j = j + 1
		end
	end
	return unmatched_ranges(a, p + 1, na - s, matched_a), unmatched_ranges(b, p + 1, nb - s, matched_b)
end

local function append_spans(target, index, ranges, offset, hl)
	if #ranges == 0 then
		return
	end
	local list = target[index] or {}
	for _, r in ipairs(ranges) do
		if r[1] < r[2] then
			table.insert(list, { offset + r[1], offset + r[2], hl })
		end
	end
	if #list > 0 then
		target[index] = list
	end
end

---Compute inline word-diff highlight spans for 1-for-1 `-`/`+` blocks inside a hunk.
---@param lines string[] Hunk lines starting with `-`, `+`, or ` `.
---@param prefix_bytes integer? Byte offset prepended before each hunk line when rendered (default 0).
---@param enabled boolean? When false, skips refinement and returns an empty table.
---@return table<integer, table[]> spans_by_line_index
function M.refine_hunk(lines, prefix_bytes, enabled)
	if enabled == false or not lines or #lines == 0 then
		return {}
	end
	local offset = (prefix_bytes or 0) + 1
	local spans, i, n = {}, 1, #lines
	while i <= n do
		if lines[i]:sub(1, 1) == '-' then
			local dels, adds = {}, {}
			while i <= n and lines[i]:sub(1, 1) == '-' do
				table.insert(dels, i)
				i = i + 1
			end
			if i <= n and lines[i]:sub(1, 1) == '\\' then
				i = i + 1
			end
			while i <= n and lines[i]:sub(1, 1) == '+' do
				table.insert(adds, i)
				i = i + 1
			end
			if #dels > 0 and #dels == #adds and #dels <= MAX_BLOCK_LINES then
				local within_limit = true
				for k = 1, #dels do
					if (#lines[dels[k]] - 1) > MAX_LINE_BYTES or (#lines[adds[k]] - 1) > MAX_LINE_BYTES then
						within_limit = false
						break
					end
				end
				if within_limit then
					for k = 1, #dels do
						local di, ai = dels[k], adds[k]
						local old_r, new_r = M.pair_spans(lines[di]:sub(2), lines[ai]:sub(2))
						append_spans(spans, di, old_r, offset, 'BetterGitDiffDeleteHighlight')
						append_spans(spans, ai, new_r, offset, 'BetterGitDiffAddHighlight')
					end
				end
			end
		else
			i = i + 1
		end
	end
	return spans
end

---Parse `[-...-]` and `{+...+}` markers produced by `git diff --word-diff=plain`.
---@param text string
---@return table[] spans 0-based `{ start_col, end_col, hl_group }` list.
function M.parse_word_diff_line(text)
	if not text:find('[-', 1, true) and not text:find('{+', 1, true) then
		return {}
	end
	local spans, pos, len = {}, 1, #text
	while pos <= len do
		local ds = text:find('[-', pos, true)
		local as = text:find('{+', pos, true)
		if not ds and not as then
			break
		end
		if ds and (not as or ds < as) then
			local de = text:find('-]', ds + 2, true)
			local stop = de and (de + 1) or len
			table.insert(spans, { ds - 1, stop, 'BetterGitDiffDelete' })
			pos = stop + 1
		else
			local ae = text:find('+}', as + 2, true)
			local stop = ae and (ae + 1) or len
			table.insert(spans, { as - 1, stop, 'BetterGitDiffAdd' })
			pos = stop + 1
		end
	end
	return spans
end

return M
