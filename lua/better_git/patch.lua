-- Reusable, context-independent unified diff patch builder.
-- Has zero dependency on `better_git.status` or UI state so diff, commit, and
-- stash views can call it directly.
local M = {}

local NO_NEWLINE_MARKER = '\\ No newline at end of file\n'

local function format_mode(mode)
	if not mode or mode == 0 then
		return '100644'
	end
	return ('%06o'):format(mode)
end

-- Quote paths containing characters that Git's patch parser treats specially
-- (quotes, backslashes, control chars, newlines).
local function quote_path(p)
	local needs_quote = false
	for i = 1, #p do
		local b = p:byte(i)
		if b < 0x20 or b == 0x7f or b == 0x22 or b == 0x5c then
			needs_quote = true
			break
		end
	end
	if not needs_quote then
		return p
	end
	local out = { '"' }
	for i = 1, #p do
		local b = p:byte(i)
		if b == 0x22 then
			out[#out + 1] = '\\"'
		elseif b == 0x5c then
			out[#out + 1] = '\\\\'
		elseif b == 0x0a then
			out[#out + 1] = '\\n'
		elseif b == 0x0d then
			out[#out + 1] = '\\r'
		elseif b == 0x09 then
			out[#out + 1] = '\\t'
		elseif b < 0x20 or b == 0x7f then
			out[#out + 1] = ('\\%03o'):format(b)
		else
			out[#out + 1] = p:sub(i, i)
		end
	end
	out[#out + 1] = '"'
	return table.concat(out)
end

local function header_path(prefix, p)
	local full = prefix .. '/' .. p
	local quoted = quote_path(full)
	if quoted:sub(1, 1) == '"' then
		return quoted
	end
	return full
end

local function emit_line(out, origin, line)
	local eol = line.eol
	if eol == nil then
		eol = '\n'
	end
	out[#out + 1] = origin
	out[#out + 1] = line.content or ''
	if eol == '' then
		out[#out + 1] = '\n'
		out[#out + 1] = NO_NEWLINE_MARKER
	else
		out[#out + 1] = eol
	end
end

local function flush_change_block(body, old_items, new_items, reverse)
	if #old_items == 0 and #new_items == 0 then
		return 0, 0, 0
	end
	local has_ctx = false
	if reverse then
		for i = 1, #new_items do
			if not new_items[i].selected then
				has_ctx = true
				break
			end
		end
	else
		for i = 1, #old_items do
			if not old_items[i].selected then
				has_ctx = true
				break
			end
		end
	end

	local old_count, new_count, changed = 0, 0, 0
	if not has_ctx then
		-- No lines converted to context: keep standard unified grouping (`-` then `+`).
		for i = 1, #old_items do
			local it = old_items[i]
			if it.selected then
				emit_line(body, '-', it.line)
				old_count = old_count + 1
				changed = changed + 1
			end
		end
		for i = 1, #new_items do
			local it = new_items[i]
			if it.selected then
				emit_line(body, '+', it.line)
				new_count = new_count + 1
				changed = changed + 1
			end
		end
		return old_count, new_count, changed
	end

	-- Pair by slot so unselected lines converted to context stay anchored in
	-- their original position relative to neighboring selected edits.
	local max_len = math.max(#old_items, #new_items)
	for j = 1, max_len do
		local o = old_items[j]
		local n = new_items[j]
		if reverse then
			if n and not n.selected then
				emit_line(body, ' ', n.line)
				old_count = old_count + 1
				new_count = new_count + 1
			end
			if o and o.selected then
				emit_line(body, '-', o.line)
				old_count = old_count + 1
				changed = changed + 1
			end
			if n and n.selected then
				emit_line(body, '+', n.line)
				new_count = new_count + 1
				changed = changed + 1
			end
		else
			if o and not o.selected then
				emit_line(body, ' ', o.line)
				old_count = old_count + 1
				new_count = new_count + 1
			end
			if o and o.selected then
				emit_line(body, '-', o.line)
				old_count = old_count + 1
				changed = changed + 1
			end
			if n and n.selected then
				emit_line(body, '+', n.line)
				new_count = new_count + 1
				changed = changed + 1
			end
		end
	end
	return old_count, new_count, changed
end

local function is_line_selected(h_idx, l_idx, opts)
	if opts.whole_file then
		return true
	end
	if opts.hunk_index then
		return h_idx == opts.hunk_index
	end
	local sel = opts.selected_lines
	return sel ~= nil and sel[h_idx] ~= nil and sel[h_idx][l_idx] == true
end

local function is_full_file_selection(diff, opts)
	if opts.whole_file then
		return true
	end
	local hunks = diff.hunks or {}
	if #hunks == 0 then
		return false
	end
	if opts.hunk_index then
		return #hunks == 1 and opts.hunk_index == 1
	end
	local sel = opts.selected_lines or {}
	for h_idx = 1, #hunks do
		local lines = hunks[h_idx].lines or {}
		local h_sel = sel[h_idx]
		for l_idx = 1, #lines do
			local origin = lines[l_idx].origin
			if (origin == '+' or origin == '-') and not (h_sel and h_sel[l_idx]) then
				return false
			end
		end
	end
	return true
end

---Count changed (`+` / `-`) lines selected by `opts`.
---@param diff table Result from `ffi.git.diff_file`
---@param opts { hunk_index?: integer, selected_lines?: table<integer, table<integer, boolean>>, whole_file?: boolean }
---@return integer
function M.count_selected_changes(diff, opts)
	local hunks = diff.hunks or {}
	local count = 0
	for h_idx = 1, #hunks do
		local lines = hunks[h_idx].lines or {}
		for l_idx = 1, #lines do
			local origin = lines[l_idx].origin
			if (origin == '+' or origin == '-') and is_line_selected(h_idx, l_idx, opts) then
				count = count + 1
			end
		end
	end
	return count
end

---Build an exact unified diff patch byte string from a `diff_file` record.
---
---Directions:
---  - `'stage'`:            forward patch applied with `git apply --cached`
---  - `'unstage'`:          reverse patch applied with `git apply --cached --reverse`
---  - `'discard_unstaged'`: reverse patch applied with `git apply --reverse`
---  - `'discard_staged'`:   reverse patch applied with `git apply --reverse --index`
---
---@param diff table Structured diff from `ffi.git.diff_file`
---@param opts { direction: 'stage'|'unstage'|'discard_unstaged'|'discard_staged', hunk_index?: integer, selected_lines?: table<integer, table<integer, boolean>>, whole_file?: boolean }
---@return string? patch_bytes
---@return string? err
function M.build(diff, opts)
	assert(type(diff) == 'table', 'diff must be a table')
	assert(type(opts) == 'table', 'opts must be a table')
	local direction = opts.direction
	local reverse = direction == 'unstage' or direction == 'discard_unstaged' or direction == 'discard_staged'
	if not reverse and direction ~= 'stage' then
		return nil, 'Invalid patch direction: ' .. tostring(direction)
	end
	if diff.truncated then
		return nil, 'Diff is truncated; act on the file as a whole'
	end

	local hunks = diff.hunks or {}
	local full_file = is_full_file_selection(diff, opts)
	local is_new = diff.status == 'new' or diff.untracked == true
	local is_deleted = diff.status == 'deleted'

	local new_path = diff.path
	local old_path = (diff.old_path and diff.old_path ~= '') and diff.old_path or new_path
	local is_rename = diff.status == 'renamed' and old_path ~= new_path
	local has_mode_change = diff.old_mode
		and diff.new_mode
		and diff.old_mode ~= 0
		and diff.new_mode ~= 0
		and diff.old_mode ~= diff.new_mode

	if #hunks == 0 then
		if opts.whole_file and (is_rename or has_mode_change) then
			local a_ref = header_path('a', old_path)
			local b_ref = header_path('b', new_path)
			local out = {
				('diff --git %s %s\n'):format(a_ref, b_ref),
			}
			if has_mode_change then
				out[#out + 1] = ('old mode %s\n'):format(format_mode(diff.old_mode))
				out[#out + 1] = ('new mode %s\n'):format(format_mode(diff.new_mode))
			end
			if is_rename then
				out[#out + 1] = ('rename from %s\n'):format(quote_path(old_path))
				out[#out + 1] = ('rename to %s\n'):format(quote_path(new_path))
			end
			return table.concat(out), nil
		end
		return nil, 'No textual hunks available'
	end

	-- `git apply --reverse` takes a forward-oriented patch and inverts it itself
	-- (reversing `new file mode` into deletion and `deleted file mode` into
	-- recreation), so full-file reverse patches keep their forward file headers.
	local emit_new_header = is_new and (full_file or direction == 'stage')
	local emit_del_header = is_deleted and (full_file or reverse)
	local emit_rename_header = is_rename and (full_file or direction == 'stage')

	local cum_delta = 0
	local hunk_chunks = {}
	local total_changed = 0

	for h_idx = 1, #hunks do
		local hunk = hunks[h_idx]
		local lines = hunk.lines or {}
		local body = {}
		local old_count = 0
		local new_count = 0
		local hunk_changed = 0

		local old_items = {}
		local new_items = {}

		local function flush()
			local oc, nc, ch = flush_change_block(body, old_items, new_items, reverse)
			old_count = old_count + oc
			new_count = new_count + nc
			hunk_changed = hunk_changed + ch
			old_items = {}
			new_items = {}
		end

		for l_idx = 1, #lines do
			local dl = lines[l_idx]
			local origin = dl.origin
			local selected = is_line_selected(h_idx, l_idx, opts)

			if origin == ' ' then
				flush()
				emit_line(body, ' ', dl)
				old_count = old_count + 1
				new_count = new_count + 1
			elseif origin == '-' then
				old_items[#old_items + 1] = { line = dl, selected = selected }
			elseif origin == '+' then
				new_items[#new_items + 1] = { line = dl, selected = selected }
			end
		end
		flush()

		if hunk_changed > 0 then
			total_changed = total_changed + hunk_changed
			local old_start, new_start
			if emit_new_header then
				old_start = 0
				old_count = 0
				new_start = 1
			elseif emit_del_header then
				old_start = 1
				new_start = 0
				new_count = 0
			-- Unified diffs store a 0-line range at `anchor - 1` (the preceding
			-- line, or 0 before line 1). Normalize the input hunk start to a
			-- 1-based anchor position before shifting by `cum_delta`, then
			-- convert back to unified-diff coordinates for the output counts.
			elseif reverse then
				local new_pos = (hunk.new_lines == 0) and ((hunk.new_start or 0) + 1) or (hunk.new_start or 1)
				local old_pos = new_pos - cum_delta
				new_start = (new_count == 0) and math.max(0, new_pos - 1) or new_pos
				old_start = (old_count == 0) and math.max(0, old_pos - 1) or old_pos
			else
				local old_pos = (hunk.old_lines == 0) and ((hunk.old_start or 0) + 1) or (hunk.old_start or 1)
				local new_pos = old_pos + cum_delta
				old_start = (old_count == 0) and math.max(0, old_pos - 1) or old_pos
				new_start = (new_count == 0) and math.max(0, new_pos - 1) or new_pos
			end

			cum_delta = cum_delta + (new_count - old_count)
			local header = ('@@ -%d,%d +%d,%d @@\n'):format(old_start, old_count, new_start, new_count)
			hunk_chunks[#hunk_chunks + 1] = header
			hunk_chunks[#hunk_chunks + 1] = table.concat(body)
		end
	end

	if total_changed == 0 then
		return nil, 'No changed lines selected'
	end

	local out = {}
	-- For partial reverse operations on a modified rename, target `new_path` on
	-- both sides so `git apply --reverse` edits the renamed file in place
	-- instead of undoing the rename itself.
	local a_path = (is_rename and not emit_rename_header) and new_path or old_path
	local a_ref = header_path('a', a_path)
	local b_ref = header_path('b', new_path)
	out[#out + 1] = ('diff --git %s %s\n'):format(a_ref, b_ref)

	if has_mode_change and opts.whole_file and not emit_new_header and not emit_del_header then
		out[#out + 1] = ('old mode %s\n'):format(format_mode(diff.old_mode))
		out[#out + 1] = ('new mode %s\n'):format(format_mode(diff.new_mode))
	end
	if emit_rename_header then
		out[#out + 1] = ('rename from %s\n'):format(quote_path(old_path))
		out[#out + 1] = ('rename to %s\n'):format(quote_path(new_path))
	end

	if emit_new_header then
		out[#out + 1] = ('new file mode %s\n'):format(format_mode(diff.new_mode))
		out[#out + 1] = '--- /dev/null\n'
		out[#out + 1] = ('+++ %s\n'):format(b_ref)
	elseif emit_del_header then
		out[#out + 1] = ('deleted file mode %s\n'):format(format_mode(diff.old_mode))
		out[#out + 1] = ('--- %s\n'):format(a_ref)
		out[#out + 1] = '+++ /dev/null\n'
	else
		out[#out + 1] = ('--- %s\n'):format(a_ref)
		out[#out + 1] = ('+++ %s\n'):format(b_ref)
	end

	for i = 1, #hunk_chunks do
		out[#out + 1] = hunk_chunks[i]
	end
	return table.concat(out), nil
end

return M
