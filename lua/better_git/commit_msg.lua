-- Commit message helpers: comment/scissors parsing, session-only per-repository
-- history (`<M-p>` / `<M-n>`), failed-commit draft recovery, and trailer helpers
-- (`<C-c><C-s>` Signed-off-by, `<C-c><C-t>` custom Key: Value trailer).
local M = {}

local api = vim.api
local path_lib = require 'lib.path'

local SCISSORS_SUFFIX = ' ------------------------ >8 ------------------------'
local MAX_SESSION_HISTORY = 50

---@type table<string, string[]>
local session_history = {}
---@type table<string, string>
local failed_drafts = {}

local function norm_repo(repo)
	return path_lib.normalize(repo or '')
end

local function trim_blank_edges(lines)
	local first = 1
	while first <= #lines and vim.trim(lines[first]) == '' do
		first = first + 1
	end
	local last = #lines
	while last >= first and vim.trim(lines[last]) == '' do
		last = last - 1
	end
	local out = {}
	for i = first, last do
		out[#out + 1] = lines[i]
	end
	return out
end

local function normalize_msg(msg)
	if type(msg) ~= 'string' then
		return ''
	end
	local text = msg:gsub('\r\n', '\n')
	local lines = trim_blank_edges(vim.split(text, '\n', { plain = true }))
	return table.concat(lines, '\n')
end

local function starts_with(str, prefix)
	return prefix ~= '' and str:sub(1, #prefix) == prefix
end

---Resolve the effective comment prefix from Git config and template lines.
---Honors `core.commentString`, then `core.commentChar` (including `'auto'`),
---defaulting to `'#'`.
---@param lines? string[]
---@param config? table<string, string>
---@return string
function M.resolve_comment_prefix(lines, config)
	config = config or {}
	local cstr = config['core.commentString']
	if cstr and cstr ~= '' then
		return cstr
	end
	local cchar = config['core.commentChar']
	if cchar and cchar ~= '' then
		if cchar == 'auto' then
			-- Git writes its template instructions using the chosen single-char prefix.
			local candidates = { '#', ';', '@', '!', '$', '%', '^', '&', '|', ':' }
			if lines then
				for i = #lines, 1, -1 do
					local line = lines[i]
					for j = 1, #candidates do
						local ch = candidates[j]
						if line:sub(1, 1) == ch and (line:sub(2, 2) == ' ' or line:sub(2, 2) == '\t') then
							if line:find('Please enter the commit message', 1, true)
								or line:find('Changes to be committed', 1, true)
								or line:find(' >8 ', 1, true)
							then
								return ch
							end
						end
					end
				end
			end
			return '#'
		end
		return cchar
	end
	return '#'
end

---Check whether `line` is Git's scissors separator (e.g. from `commit.verbose`).
---@param line string
---@param prefix string
---@return boolean
function M.is_scissors_line(line, prefix)
	local target = (prefix or '#') .. SCISSORS_SUFFIX
	return line == target
end

---Check whether `line` is a comment line using `prefix`.
---@param line string
---@param prefix string
---@return boolean
function M.is_comment_line(line, prefix)
	return starts_with(line, prefix or '#')
end

---Split buffer lines into `(message_lines, footer_lines)`.
---The footer starts at the scissors line (when present) or the first trailing
---comment line, keeping editable message text cleanly separated from Git's
---comments and verbose diff.
---@param lines string[]
---@param prefix string
---@return string[] msg_lines
---@return string[] footer_lines
function M.split_message_and_footer(lines, prefix)
	prefix = prefix or '#'
	local scissors_idx
	for i = 1, #lines do
		if M.is_scissors_line(lines[i], prefix) then
			scissors_idx = i
			break
		end
	end

	local limit = scissors_idx and (scissors_idx - 1) or #lines
	-- Walk backwards from limit to find the contiguous trailing comment/blank block.
	local footer_start = limit + 1
	local i = limit
	while i >= 1 do
		local line = lines[i]
		if M.is_comment_line(line, prefix) then
			footer_start = i
			i = i - 1
		elseif vim.trim(line) == '' and footer_start <= limit then
			footer_start = i
			i = i - 1
		else
			break
		end
	end
	if scissors_idx then
		-- Include any comment lines immediately preceding the scissors line.
		local j = footer_start
		while j > 1 and vim.trim(lines[j - 1]) == '' do
			j = j - 1
		end
		if j < footer_start then
			footer_start = j
		end
	end

	local msg_lines = {}
	for k = 1, footer_start - 1 do
		msg_lines[#msg_lines + 1] = lines[k]
	end
	local footer_lines = {}
	for k = footer_start, #lines do
		footer_lines[#footer_lines + 1] = lines[k]
	end
	return msg_lines, footer_lines
end

---Extract the clean submitted message text (stripping scissors+below and comments).
---@param lines string[]
---@param prefix string
---@return string
function M.extract_message(lines, prefix)
	prefix = prefix or '#'
	local out = {}
	for i = 1, #lines do
		local line = lines[i]
		if M.is_scissors_line(line, prefix) then
			break
		end
		if not M.is_comment_line(line, prefix) then
			out[#out + 1] = line
		end
	end
	return table.concat(trim_blank_edges(out), '\n')
end

---Replace the editable message area above Git's comment/scissors footer.
---@param buf integer
---@param msg string
---@param prefix string
function M.set_message(buf, msg, prefix)
	if not api.nvim_buf_is_valid(buf) then
		return
	end
	local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
	local _, footer = M.split_message_and_footer(lines, prefix)
	local body = msg == '' and { '' } or vim.split(msg:gsub('\r\n', '\n'), '\n', { plain = true })
	local next_lines = {}
	for i = 1, #body do
		next_lines[#next_lines + 1] = body[i]
	end
	if #footer > 0 then
		if vim.trim(footer[1]) ~= '' and #body > 0 and vim.trim(body[#body]) ~= '' then
			next_lines[#next_lines + 1] = ''
		end
		for i = 1, #footer do
			next_lines[#next_lines + 1] = footer[i]
		end
	end
	api.nvim_buf_set_lines(buf, 0, -1, false, next_lines)
end

---Record a submitted (or failed) message in the repository's session-only history.
---@param repo string
---@param msg string
function M.record_submitted(repo, msg)
	local key = norm_repo(repo)
	local cleaned = normalize_msg(msg)
	if key == '' or cleaned == '' then
		return
	end
	local list = session_history[key]
	if not list then
		list = {}
		session_history[key] = list
	end
	for i = #list, 1, -1 do
		if list[i] == cleaned then
			table.remove(list, i)
		end
	end
	table.insert(list, 1, cleaned)
	while #list > MAX_SESSION_HISTORY do
		table.remove(list)
	end
end

---Store a failed commit message for pre-fill on the next `cc`.
---@param repo string
---@param msg string
function M.set_failed(repo, msg)
	local key = norm_repo(repo)
	local cleaned = normalize_msg(msg)
	if key == '' or cleaned == '' then
		return
	end
	failed_drafts[key] = cleaned
	M.record_submitted(key, cleaned)
end

---@param repo string
---@return string?
function M.peek_failed(repo)
	return failed_drafts[norm_repo(repo)]
end

---@param repo string
function M.clear_failed(repo)
	failed_drafts[norm_repo(repo)] = nil
end

---Build deduplicated newest-first history combining session entries and recent repo commits.
---@param repo string
---@param repo_commits? table[] Entries from `ffi.git.commit_messages`
---@return string[]
function M.build_history(repo, repo_commits)
	local key = norm_repo(repo)
	local seen = {}
	local out = {}
	local function add(raw)
		local cleaned = normalize_msg(raw)
		if cleaned ~= '' and not seen[cleaned] then
			seen[cleaned] = true
			out[#out + 1] = cleaned
		end
	end
	local sess = session_history[key] or {}
	for i = 1, #sess do
		add(sess[i])
	end
	local commits = repo_commits or {}
	for i = 1, #commits do
		add(commits[i].message or commits[i].subject)
	end
	return out
end

---Clear session history and failed draft for `repo` (useful in tests).
---@param repo string
function M.clear_repo(repo)
	local key = norm_repo(repo)
	session_history[key] = nil
	failed_drafts[key] = nil
end

---Resolve committer/author identity from environment overrides then Git config.
---@param config? table<string, string>
---@return string? name
---@return string? email
function M.resolve_identity(config)
	config = config or {}
	local env = vim.env
	local name = (env.GIT_COMMITTER_NAME and env.GIT_COMMITTER_NAME ~= '' and env.GIT_COMMITTER_NAME)
		or (env.GIT_AUTHOR_NAME and env.GIT_AUTHOR_NAME ~= '' and env.GIT_AUTHOR_NAME)
		or (config['user.name'] and config['user.name'] ~= '' and config['user.name'])
		or nil
	local email = (env.GIT_COMMITTER_EMAIL and env.GIT_COMMITTER_EMAIL ~= '' and env.GIT_COMMITTER_EMAIL)
		or (env.GIT_AUTHOR_EMAIL and env.GIT_AUTHOR_EMAIL ~= '' and env.GIT_AUTHOR_EMAIL)
		or (config['user.email'] and config['user.email'] ~= '' and config['user.email'])
		or nil
	return name, email
end

local function is_trailer_line(line)
	return line:match '^[A-Za-z][A-Za-z0-9%-]*:%s+.+$' ~= nil
end

---Insert `trailer` (`Key: Value`) into the trailer block above comments.
---Returns `true` if inserted, `false` if already present.
---@param buf integer
---@param trailer string
---@param prefix string
---@return boolean inserted
function M.insert_trailer(buf, trailer, prefix)
	if not api.nvim_buf_is_valid(buf) then
		return false
	end
	local clean = vim.trim(trailer or '')
	if clean == '' then
		return false
	end
	local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
	local msg_lines, footer = M.split_message_and_footer(lines, prefix)
	-- Trim trailing blanks from the message section so placement is predictable.
	while #msg_lines > 0 and vim.trim(msg_lines[#msg_lines]) == '' do
		table.remove(msg_lines)
	end
	-- Avoid duplicating an identical trailer line in the message/trailer block.
	for i = 1, #msg_lines do
		if msg_lines[i] == clean then
			return false
		end
	end

	local last_line = msg_lines[#msg_lines]
	if #msg_lines == 0 then
		msg_lines[1] = ''
		msg_lines[2] = clean
	elseif is_trailer_line(last_line) then
		msg_lines[#msg_lines + 1] = clean
	else
		msg_lines[#msg_lines + 1] = ''
		msg_lines[#msg_lines + 1] = clean
	end

	local next_lines = {}
	for i = 1, #msg_lines do
		next_lines[#next_lines + 1] = msg_lines[i]
	end
	if #footer > 0 then
		if vim.trim(footer[1]) ~= '' then
			next_lines[#next_lines + 1] = ''
		end
		for i = 1, #footer do
			next_lines[#next_lines + 1] = footer[i]
		end
	end
	api.nvim_buf_set_lines(buf, 0, -1, false, next_lines)
	return true
end

---Validate `Key: Value` trailer input.
---@param raw string
---@return string? normalized
---@return string? err
function M.parse_trailer(raw)
	local trimmed = vim.trim(raw or '')
	local key, val = trimmed:match '^([A-Za-z][A-Za-z0-9%-]*):%s*(.+)$'
	if not key or not val or vim.trim(val) == '' then
		return nil, 'Trailer must use "Key: Value" format'
	end
	return key .. ': ' .. vim.trim(val), nil
end

---Attach `<M-p>`, `<M-n>`, `<C-c><C-s>`, and `<C-c><C-t>` mappings (Normal and Insert)
---to an editable commit message buffer.
---@param buf integer
---@param opts { repo: string, prefix?: string, config?: table<string, string>, repo_commits?: table[] }
---@return table state
function M.attach(buf, opts)
	local prefix = opts.prefix or '#'
	local state = {
		repo = norm_repo(opts.repo),
		prefix = prefix,
		config = opts.config or {},
		history = M.build_history(opts.repo, opts.repo_commits),
		index = 0, -- 0 = live draft, 1..#history = older messages
		saved_draft = nil,
	}

	local function cycle(delta)
		if #state.history == 0 then
			vim.notify('No commit message history', vim.log.levels.INFO)
			return
		end
		if state.index == 0 then
			local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
			state.saved_draft = M.extract_message(lines, state.prefix)
		end
		local next_idx = state.index + delta
		if next_idx < 0 then
			next_idx = 0
		elseif next_idx > #state.history then
			next_idx = #state.history
		end
		if next_idx == state.index then
			return
		end
		state.index = next_idx
		if next_idx == 0 then
			M.set_message(buf, state.saved_draft or '', state.prefix)
		else
			M.set_message(buf, state.history[next_idx], state.prefix)
		end
	end

	local function add_signoff()
		local name, email = M.resolve_identity(state.config)
		if not name or not email then
			vim.notify('Cannot add Signed-off-by: configure user.name and user.email', vim.log.levels.WARN)
			return
		end
		local trailer = ('Signed-off-by: %s <%s>'):format(name, email)
		M.insert_trailer(buf, trailer, state.prefix)
	end

	local function add_trailer()
		vim.ui.input({ prompt = 'Trailer (Key: Value): ' }, function(raw)
			if raw == nil or vim.trim(raw) == '' then
				return
			end
			local trailer, err = M.parse_trailer(raw)
			if not trailer then
				vim.notify(err, vim.log.levels.WARN)
				return
			end
			M.insert_trailer(buf, trailer, state.prefix)
		end)
	end

	vim.keymap.set({ 'n', 'i' }, '<M-p>', function()
		cycle(1)
	end, { buffer = buf, silent = true, desc = 'Previous commit message' })
	vim.keymap.set({ 'n', 'i' }, '<M-n>', function()
		cycle(-1)
	end, { buffer = buf, silent = true, desc = 'Next commit message' })
	vim.keymap.set({ 'n', 'i' }, '<C-c><C-s>', add_signoff, {
		buffer = buf,
		silent = true,
		desc = 'Insert Signed-off-by trailer',
	})
	vim.keymap.set({ 'n', 'i' }, '<C-c><C-t>', add_trailer, {
		buffer = buf,
		silent = true,
		desc = 'Insert custom trailer',
	})

	return state
end

return M
