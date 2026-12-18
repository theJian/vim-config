-- nvim --headless -u NONE -i NONE -l tests/indent.lua
local root = vim.fn.getcwd()
vim.opt.rtp:prepend(root)
vim.opt.rtp:append(root .. '/after')
package.path = root .. '/lua/?.lua;' .. package.path

vim.g.loaded_python3_provider = 0
vim.o.swapfile = false
vim.o.hidden = true

local api = vim.api
local temp = vim.fn.tempname()
vim.fn.mkdir(temp, 'p')
temp = vim.uv.fs_realpath(temp)

require 'options'
vim.o.undofile = false
vim.o.confirm = false

local indent = require 'indent'
-- Match normal startup, where Neovim registers ftplugins before init.lua.
vim.cmd 'filetype plugin indent on'
indent.setup()
vim.cmd 'runtime! plugin/editorconfig.lua'

local failures = {}

local function test(name, fn)
	local ok, err = xpcall(fn, debug.traceback)
	if not ok then
		failures[#failures + 1] = name .. ': ' .. err
	end
	print((ok and 'PASS ' or 'FAIL ') .. name)
end

local function expect_opts(buf, expected)
	buf = buf or 0
	for k, v in pairs(expected) do
		local actual = vim.bo[buf][k]
		assert(actual == v, string.format('expected %s=%s, got %s', k, tostring(v), tostring(actual)))
	end
end

local function expect_spaces(width, buf)
	expect_opts(buf, { expandtab = true, shiftwidth = width, softtabstop = -1, tabstop = width })
end

local function expect_tabs(width, buf)
	expect_opts(buf, { expandtab = false, tabstop = width, shiftwidth = 0, softtabstop = 0 })
end

local function write_file(rel, lines)
	local path = temp .. '/' .. rel
	vim.fn.mkdir(vim.fn.fnamemodify(path, ':h'), 'p')
	vim.fn.writefile(lines, path)
	return path
end

local function open_scratch_with_lines(lines)
	vim.cmd 'enew!'
	api.nvim_buf_set_lines(0, 0, -1, false, lines)
	return api.nvim_get_current_buf()
end

test('all 33 after/ftplugin defaults and undo_ftplugin cleanup', function()
	local two_spaces = {
		'javascript',
		'javascriptreact',
		'typescript',
		'typescriptreact',
		'css',
		'scss',
		'less',
		'html',
		'json',
		'jsonc',
		'astro',
		'yaml',
		'xml',
		'toml',
		'markdown',
		'elixir',
		'lisp',
		'fennel',
		'query',
		'vim',
	}
	local four_spaces = {
		'python',
		'rust',
		'c',
		'cpp',
		'c3',
		'solidity',
		'erlang',
		'sh',
		'bash',
	}
	local four_tabs = { 'lua', 'go', 'odin', 'make' }

	for _, ft in ipairs(two_spaces) do
		vim.cmd 'enew!'
		vim.bo.filetype = ft
		expect_spaces(2)
	end
	for _, ft in ipairs(four_spaces) do
		vim.cmd 'enew!'
		vim.bo.filetype = ft
		expect_spaces(4)
	end
	for _, ft in ipairs(four_tabs) do
		vim.cmd 'enew!'
		vim.bo.filetype = ft
		expect_tabs(4)
	end

	vim.cmd 'enew!'
	vim.bo.filetype = 'typescript'
	expect_spaces(2)
	assert((vim.b.undo_ftplugin or ''):find('setlocal expandtab< shiftwidth< softtabstop< tabstop<', 1, true))
	vim.bo.filetype = 'go'
	expect_tabs(4)
	vim.bo.filetype = 'python'
	expect_spaces(4)
	vim.bo.filetype = 'unknown_indent_test_ft'
	expect_tabs(4)
end)

test('indent.detect handles widths, dedents, comments, ties, and noise', function()
	local buf = open_scratch_with_lines {
		'function demo() {',
		'  if (a) {',
		'    if (b) {',
		'      work();',
		'    }',
		'  }',
		'  return true;',
		'}',
	}
	assert(vim.deep_equal(indent.detect(buf), { style = 'spaces', width = 2 }))

	buf = open_scratch_with_lines {
		'{',
		'    "a": 1,',
		'    "b": 2',
		'}',
	}
	assert(vim.deep_equal(indent.detect(buf), { style = 'spaces', width = 4 }))

	buf = open_scratch_with_lines {
		'if cond:',
		'        step_one()',
		'        step_two()',
	}
	assert(vim.deep_equal(indent.detect(buf), { style = 'spaces', width = 8 }))

	buf = open_scratch_with_lines {
		'func main() {',
		'\tfmt.Println("a")',
		'\tif ok {',
		'\t\tfmt.Println("b")',
		'\t}',
		'}',
	}
	assert(vim.deep_equal(indent.detect(buf), { style = 'tabs', width = 4 }))

	buf = open_scratch_with_lines {}
	assert(indent.detect(buf) == nil)

	buf = open_scratch_with_lines { 'const x = 1;', '  const y = 2;' }
	assert(indent.detect(buf) == nil)

	buf = open_scratch_with_lines {
		'a {',
		'  b',
		'}',
		'c {',
		'    d',
		'}',
	}
	assert(indent.detect(buf) == nil)

	buf = open_scratch_with_lines {
		'a {',
		'\tb',
		'\tc',
		'}',
		'd {',
		'    e',
		'    f',
		'}',
	}
	assert(indent.detect(buf) == nil)

	buf = open_scratch_with_lines {
		'/**',
		' *  four-space looking comment',
		' *      eight-space looking comment',
		' */',
		'/* single line block */',
		'function f() {',
		' 1;',
		'  const x = 1;',
		'  const y = 2;',
		'}',
	}
	assert(vim.deep_equal(indent.detect(buf), { style = 'spaces', width = 2 }))

	buf = open_scratch_with_lines {
		'def f():',
		' \tmixed_tab_after_space()',
		'   three_a()',
		'      three_b()',
	}
	assert(indent.detect(buf) == nil)
end)

test('new or empty ts file keeps after/ftplugin 2-space baseline', function()
	local path = write_file('empty/new.ts', {})
	vim.cmd.edit(vim.fn.fnameescape(path))
	assert(vim.bo.filetype == 'typescript')
	expect_spaces(2)
end)

test('existing 4-space ts file without config is sniffed to 4 spaces', function()
	local path = write_file('sniff_ts/four.ts', {
		'export function run() {',
		'    const value = 1;',
		'    return value;',
		'}',
	})
	vim.cmd.edit(vim.fn.fnameescape(path))
	expect_spaces(4)
end)

test('EditorConfig overrides detected indentation only for matching settings', function()
	write_file('ec_indent/.editorconfig', {
		'root = true',
		'',
		'[*.ts]',
		'indent_style = space',
		'indent_size = 3',
	})
	local path = write_file('ec_indent/app.ts', {
		'export function run() {',
		'    const value = 1;',
		'    return value;',
		'}',
	})
	vim.cmd.edit(vim.fn.fnameescape(path))
	assert(vim.bo.shiftwidth == 3)

	write_file('ec_eol/.editorconfig', {
		'root = true',
		'',
		'[*.ts]',
		'end_of_line = lf',
	})
	local eol_path = write_file('ec_eol/app.ts', {
		'export function run() {',
		'    const value = 1;',
		'    return value;',
		'}',
	})
	vim.cmd.edit(vim.fn.fnameescape(eol_path))
	expect_spaces(4)
end)

test('modeline overrides detected indentation', function()
	local path = write_file('modeline/app.ts', {
		'export function run() {',
		'    const value = 1;',
		'    return value;',
		'}',
		'// vim: set sw=3 ts=3 et:',
	})
	vim.cmd.edit(vim.fn.fnameescape(path))
	assert(vim.bo.expandtab == true)
	assert(vim.bo.shiftwidth == 3)
	assert(vim.bo.tabstop == 3)
end)

test('indent sniffing is not coupled to projects.lua', function()
	assert(package.loaded.projects == nil)
	local buf = open_scratch_with_lines {
		'export function run() {',
		'    const value = 1;',
		'    return value;',
		'}',
	}
	vim.b[buf].project_indent_options = true
	indent.apply(buf)
	expect_spaces(4, buf)
end)

test('FileType detects indentation without a matching ftplugin', function()
	local buf = open_scratch_with_lines { '    first', '    second' }
	vim.bo[buf].filetype = 'unknown_indent_test_ft'
	expect_spaces(4, buf)
end)

test('later project FileType callbacks override detection', function()
	local group = api.nvim_create_augroup('TestExrcFileType', { clear = true })
	api.nvim_create_autocmd('FileType', {
		group = group,
		pattern = 'typescript',
		callback = function()
			vim.bo.shiftwidth = 3
		end,
	})
	local ft_path = write_file('exrc_ft/app.ts', {
		'export function run() {',
		'    const value = 1;',
		'    return value;',
		'}',
	})
	vim.cmd.edit(vim.fn.fnameescape(ft_path))
	assert(vim.bo.shiftwidth == 3)
	api.nvim_del_augroup_by_id(group)
end)

test('manual :setlocal persists across buffer switches', function()
	local p1 = write_file('manual/one.ts', {
		'export function one() {',
		'  return 1;',
		'}',
	})
	local p2 = write_file('manual/two.ts', {
		'export function two() {',
		'  return 2;',
		'}',
	})
	vim.cmd.edit(vim.fn.fnameescape(p1))
	local b1 = api.nvim_get_current_buf()
	vim.cmd 'setlocal shiftwidth=6'
	vim.cmd.edit(vim.fn.fnameescape(p2))
	vim.cmd('buffer ' .. b1)
	assert(vim.bo.shiftwidth == 6)
end)

test('Makefile skips sniffing and preserves hard tabs', function()
	local path = write_file('make_skip/Makefile', {
		'# helper',
		'#   two space comment',
		'#   another comment',
		'build:',
		'\techo ok',
	})
	vim.cmd.edit(vim.fn.fnameescape(path))
	assert(vim.bo.filetype == 'make')
	expect_tabs(4)

	local space_heavy_make = write_file('make_skip/nested/Makefile', {
		'  # bad comment 1',
		'  # bad comment 2',
		'  # bad comment 3',
		'all:',
		'\techo ok',
	})
	vim.cmd.edit(vim.fn.fnameescape(space_heavy_make))
	assert(vim.bo.filetype == 'make')
	expect_tabs(4)
end)

test(':DetectIndent detects pasted lines and notifies result', function()
	local path = write_file('cmd/empty.ts', {})
	vim.cmd.edit(vim.fn.fnameescape(path))
	expect_spaces(2)

	local notices = {}
	local orig_notify = vim.notify
	vim.notify = function(msg)
		notices[#notices + 1] = msg
	end
	vim.cmd 'DetectIndent'
	vim.notify = orig_notify
	expect_spaces(2)
	assert(
		notices[1] == 'Indent: no clear indentation detected (keeping 2 spaces)',
		'unexpected fallback notice: ' .. tostring(notices[1])
	)

	api.nvim_buf_set_lines(0, 0, -1, false, {
		'function pasted() {',
		'    const a = 1;',
		'    return a;',
		'}',
	})
	vim.bo.modified = false

	notices = {}
	vim.notify = function(msg)
		notices[#notices + 1] = msg
	end
	vim.cmd 'DetectIndent'
	vim.notify = orig_notify

	expect_spaces(4)
	assert(notices[1] == 'Indent: 4 spaces', 'unexpected notice: ' .. tostring(notices[1]))
end)

test('projects.lua does not apply buffer options from .nvim-project.json', function()
	local store = require 'workspace_store'
	store.directory = function()
		return temp .. '/state'
	end
	local projects = require 'projects'
	projects.setup()

	write_file('proj_cfg/.nvim-project.json', {
		'{"options":{"shiftwidth":2,"tabstop":2,"softtabstop":2,"expandtab":true,"textwidth":100,"spell":true}}',
	})
	local path = write_file('proj_cfg/app.ts', {
		'export function run() {',
		'    const value = 1;',
		'    return value;',
		'}',
	})
	local other = write_file('proj_cfg/other.ts', {
		'export function other() {',
		'  return 2;',
		'}',
	})

	vim.wo.spell = false
	vim.cmd.edit(vim.fn.fnameescape(path))
	expect_spaces(4)
	assert(vim.bo.textwidth ~= 100)
	assert(not vim.wo.spell)
	assert(vim.b.project_indent_options == nil)

	vim.cmd 'setlocal shiftwidth=6 textwidth=72'
	local buf = api.nvim_get_current_buf()
	vim.cmd.edit(vim.fn.fnameescape(other))
	vim.cmd('buffer ' .. buf)
	assert(vim.bo.shiftwidth == 6)
	assert(vim.bo.textwidth == 72)
end)

pcall(api.nvim_del_augroup_by_name, 'NativeProjects')
vim.fn.delete(temp, 'rf')

if #failures > 0 then
	for _, failure in ipairs(failures) do
		api.nvim_err_writeln(failure)
	end
	vim.cmd.cquit()
end

print 'PASS: indent'
vim.cmd.qa { bang = true }
