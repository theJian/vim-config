---@mod indent Filetype indentation baselines and buffer content sniffing
---@brief [[
---Apply language indentation baselines from filetype plugins, sniff indentation
---from existing buffer contents on FileType, and expose :DetectIndent.
---
---Filetype defaults run first, then detection, then EditorConfig and modelines.
---Call setup() once during startup (this repository calls it in init.lua).
---See |better-start-nvim-indent| for option semantics, baselines, precedence,
---and verification instructions.
---@brief ]]
local M = {}
local api = vim.api

local SKIP_FILETYPES = {
	make = true,
	gitcommit = true,
	gitrebase = true,
	diff = true,
	patch = true,
	help = true,
	oil = true,
	terminal = true,
}
local MAX_LINES = 512
local MIN_INDENTED_LINES = 2
local SUPPORTED_WIDTHS = { 2, 4, 8 }
local UNDO_FTPLUGIN = 'setlocal expandtab< shiftwidth< softtabstop< tabstop<'

local function resolve_buf(buf)
	if buf == nil or buf == 0 then
		return api.nvim_get_current_buf()
	end
	return buf
end

local function apply_values(buf, style, width)
	local values
	if style == 'spaces' then
		values = {
			expandtab = true,
			shiftwidth = width,
			softtabstop = -1,
			tabstop = width,
		}
	elseif style == 'tabs' then
		width = width or 4
		values = {
			expandtab = false,
			tabstop = width,
			shiftwidth = 0,
			softtabstop = 0,
		}
	else
		error('indent: unsupported style ' .. tostring(style), 2)
	end

	for opt, value in pairs(values) do
		vim.bo[buf][opt] = value
	end
end

local function format_result(style, width)
	if style == 'spaces' then
		return string.format('%d spaces', width)
	end
	return string.format('tabs (width %d)', width or 4)
end

---@alias IndentStyle 'spaces'|'tabs'

---Apply filetype indentation defaults and register b:undo_ftplugin cleanup.
---Spaces set expandtab=true, shiftwidth=width, softtabstop=-1, and tabstop=width.
---Tabs set expandtab=false, tabstop=width (default 4), shiftwidth=0, and softtabstop=0.
---Raises an error for unsupported style values when buf is valid.
---@param style IndentStyle Indentation style to apply.
---@param width? integer Indent width in columns; required for 'spaces', defaults to 4 for 'tabs'.
---@param buf? integer Target buffer handle; 0 or nil uses the current buffer.
---@return boolean applied True when applied; false when buf is not a valid buffer.
function M.ftplugin(style, width, buf)
	buf = resolve_buf(buf)
	if not api.nvim_buf_is_valid(buf) then
		return false
	end

	apply_values(buf, style, width)
	local undo = vim.b[buf].undo_ftplugin
	if type(undo) ~= 'string' or undo == '' then
		vim.b[buf].undo_ftplugin = UNDO_FTPLUGIN
	elseif not undo:find(UNDO_FTPLUGIN, 1, true) then
		vim.b[buf].undo_ftplugin = undo .. ' | ' .. UNDO_FTPLUGIN
	end
	return true
end

---@class IndentResult
---@field style IndentStyle Detected indentation style.
---@field width integer Detected width in columns (2, 4, or 8 for spaces; 4 for tabs).

---Inspect up to the first 512 lines of a buffer and infer its indentation.
---Ignores blank lines, /* ... */ block comments, leading * lines, 1-space
---alignment, and mixed leading spaces followed by a tab. Requires at least
---two indented lines and a strict majority of tabs or spaces, plus a unique
---winning positive adjacent-line delta in { 2, 4, 8 } for spaces.
---@param buf? integer Target buffer handle; 0 or nil uses the current buffer.
---@return IndentResult? detected Detected style and width, or nil when buf is invalid or indentation is absent, unsupported, or ambiguous.
function M.detect(buf)
	buf = resolve_buf(buf)
	if not api.nvim_buf_is_valid(buf) then
		return nil
	end

	local lines = api.nvim_buf_get_lines(buf, 0, MAX_LINES, false)
	local tab_lines = 0
	local space_lines = 0
	local deltas = { [2] = 0, [4] = 0, [8] = 0 }
	local prev_spaces = 0
	local in_block_comment = false

	for i = 1, #lines do
		local line = lines[i]
		if not line:match '^%s*$' then
			local trimmed = line:match '^%s*(.*)$'
			if in_block_comment then
				if trimmed:find('%*/', 1, false) then
					in_block_comment = false
				end
			elseif trimmed:sub(1, 2) == '/*' then
				if not trimmed:find('%*/', 3, false) then
					in_block_comment = true
				end
			elseif trimmed:sub(1, 1) ~= '*' then
				local first = line:sub(1, 1)
				if first == '\t' then
					tab_lines = tab_lines + 1
					prev_spaces = 0
				elseif first == ' ' then
					local spaces = #(line:match '^ +')
					if line:sub(spaces + 1, spaces + 1) ~= '\t' and spaces >= 2 then
						space_lines = space_lines + 1
						local delta = spaces - prev_spaces
						if delta == 2 or delta == 4 or delta == 8 then
							deltas[delta] = deltas[delta] + 1
						end
						prev_spaces = spaces
					end
				else
					prev_spaces = 0
				end
			end
		end
	end

	if tab_lines >= MIN_INDENTED_LINES and tab_lines > space_lines then
		return { style = 'tabs', width = 4 }
	end

	if space_lines >= MIN_INDENTED_LINES and space_lines > tab_lines then
		local best_width
		local best_count = 0
		local tied = false
		for _, width in ipairs(SUPPORTED_WIDTHS) do
			local count = deltas[width]
			if count > best_count then
				best_width = width
				best_count = count
				tied = false
			elseif count > 0 and count == best_count then
				tied = true
			end
		end
		if best_count > 0 and not tied then
			return { style = 'spaces', width = best_width }
		end
	end

	return nil
end

---@class IndentApplyOpts
---@field force? boolean Bypass special-buffer and excluded-filetype checks when true.

---Detect and apply indentation options to an eligible buffer.
---Skips non-empty buftype, nomodifiable, binary, and excluded filetypes
---(make, gitcommit, gitrebase, diff, patch, help, oil, terminal) unless
---opts.force is true. Leaves buffer options untouched when skipped or when
---detect() returns nil.
---@param buf? integer Target buffer handle; 0 or nil uses the current buffer.
---@param opts? IndentApplyOpts Optional behavior overrides.
---@return IndentResult? detected Applied detection result, or nil when buf is invalid, skipped, or ambiguous.
function M.apply(buf, opts)
	buf = resolve_buf(buf)
	opts = opts or {}
	if not api.nvim_buf_is_valid(buf) then
		return nil
	end

	if not opts.force then
		if vim.bo[buf].buftype ~= '' or not vim.bo[buf].modifiable or vim.bo[buf].binary then
			return nil
		end
		if SKIP_FILETYPES[vim.bo[buf].filetype] then
			return nil
		end
	end

	local detected = M.detect(buf)
	if not detected then
		return nil
	end

	apply_values(buf, detected.style, detected.width)
	return detected
end

---Register automatic FileType indentation detection and the :DetectIndent command.
---Creates or clears the NativeIndent augroup with a FileType callback calling
---apply(ev.buf), so it runs after Neovim's filetype plugins when setup() is
---called during startup. Also defines :DetectIndent, which runs
---apply(current_buf, { force = true }) and notifies the detected or retained
---indentation setting.
function M.setup()
	local group = api.nvim_create_augroup('NativeIndent', { clear = true })
	api.nvim_create_autocmd('FileType', {
		group = group,
		callback = function(ev)
			M.apply(ev.buf)
		end,
	})

	api.nvim_create_user_command('DetectIndent', function()
		local buf = api.nvim_get_current_buf()
		local detected = M.apply(buf, { force = true })
		if detected then
			vim.notify('Indent: ' .. format_result(detected.style, detected.width))
			return
		end
		local current
		if vim.bo[buf].expandtab then
			local sw = vim.bo[buf].shiftwidth
			current = format_result('spaces', sw > 0 and sw or vim.bo[buf].tabstop)
		else
			current = format_result('tabs', vim.bo[buf].tabstop)
		end
		vim.notify('Indent: no clear indentation detected (keeping ' .. current .. ')')
	end, { desc = 'Detect and apply indentation from current buffer contents' })
end

return M
