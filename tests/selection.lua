-- Run from the repository root: nvim --headless --clean -l tests/selection.lua
vim.opt.runtimepath:prepend(vim.fn.getcwd())
local api = vim.api
local selection = require('curtain.selection')

vim.cmd.new()
local other = api.nvim_get_current_win()
vim.cmd.wincmd('w')
vim.bo.tabstop = 4
api.nvim_buf_set_lines(0, 0, -1, true, {
  'before',
  'aβ界é!',
  '0123456789',
  '\t$x$ yz',
  'a界β$z$',
  'x',
  '',
  '0123456789',
  'after',
})

---@param keys string
---@param mode string
---@return curtain.Selection
local function capture(keys, mode)
  vim.cmd('normal! ' .. vim.keycode('<Esc>' .. keys))
  assert(vim.fn.mode() == vim.keycode(mode), keys)
  return assert(selection.current())
end

---@param selected curtain.Selection
---@param expected boolean
---@param row integer
---@param start integer
---@param stop integer
---@param end_row? integer
local function check(selected, expected, row, start, stop, end_row)
  local extent = { start = { row = row, col = start }, ['end'] = { row = end_row or row, col = stop } }
  local got = selected(extent)
  assert(got == expected, ('%s: expected %s, got %s'):format(vim.inspect(extent), expected, got))
end

assert(selection.current() == nil)
-- Forward Visual and reverse Select: β through e with its combining accent.
for _, selected in ipairs({ capture('2G0lv2l', 'v'), capture('2G03lv2h<C-g>', 's') }) do
  check(selected, false, 1, 0, 1)
  check(selected, true, 1, 1, #'aβ')
  check(selected, true, 1, #'aβ界', #'aβ界é')
  check(selected, false, 1, #'aβ界é', #'aβ界é!')
  check(selected, false, 1, 3, 3)
  check(selected, true, 0, 5, 1, 2)
end
vim.cmd('normal! ' .. vim.keycode('<Esc>'))
assert(selection.current() == nil) -- stale Visual marks

vim.o.selection = 'exclusive'
local chars = capture('3G03lvk0l', 'v')
check(chars, false, 1, 0, 1)
check(chars, true, 1, 1, 3)
check(chars, true, 2, 2, 3)
check(chars, false, 2, 3, 4)
check(capture('2G0lv', 'v'), true, 1, 1, 3) -- equal endpoints still select one character
check(capture('2G0lvl', 'v'), false, 1, #'aβ', #'aβ界')
check(capture('2G0vj0', 'v'), false, 2, 0, 1)

for _, selected in ipairs({ capture('5G0V2k', 'V'), capture('3G0V2j<C-g>', 'S') }) do
  check(selected, false, 1, 1, 0, 2)
  check(selected, true, 2, 9, 10)
  check(selected, true, 4, 0, 1)
  check(selected, false, 5, 0, 1)
  check(selected, true, 1, 1, 1, 5)
end

-- The later endpoint at cell 6 is excluded, including in reverse order.
local exclusive = capture('8G05l<C-v>5k02l', '<C-v>')
check(exclusive, true, 2, 4, 5)
check(exclusive, false, 2, 5, 6)
check(exclusive, false, 3, 2, 3)
check(capture('3G04l<C-v>5j02l', '<C-v>'), true, 7, 4, 5) -- bottom-left corner
check(capture('3G02l<C-v>j0', '<C-v>'), true, 2, 3, 4) -- corner on a tab spans cells 1..4

vim.o.selection = 'inclusive'
-- Cells 3..5: partial tab and wide glyph, different byte columns per line.
for _, selected in ipairs({ capture('3G02l<C-v>5j04l', '<C-v>'), capture('8G04l<C-v>5k02l<C-g>', '<C-s>') }) do
  check(selected, false, 2, 0, 2)
  check(selected, true, 2, 2, 3)
  check(selected, true, 3, 0, 1)
  check(selected, true, 3, 1, 2)
  check(selected, false, 3, 2, 4)
  check(selected, true, 4, 1, #'a界')
  check(selected, true, 4, #'a界β', #'a界β$')
  check(selected, false, 4, #'a界β$', #'a界β$z$')
  check(selected, false, 5, 0, 1)
  check(selected, false, 4, #'a界β$', 2, 7) -- short and empty interior rows
  check(selected, true, 2, 6, 1, 5) -- only interior rows overlap
  check(selected, false, 8, 2, 5)
  api.nvim_win_call(other, function()
    check(selected, true, 3, 1, 2)
  end)
end

local eol = capture('3G02l<C-v>2j$', '<C-v>')
check(eol, true, 2, 9, 10)
check(eol, false, 2, 0, 2)

-- With virtual editing the same tab can contain an endpoint at cell 3.
vim.o.virtualedit = 'block'
local partial = capture('3G02l<C-v>j', '<C-v>')
check(partial, false, 2, 0, 2)
check(partial, true, 2, 2, 3)
check(partial, false, 2, 3, 4)
check(partial, true, 3, 0, 1)

print('curtain: Visual and Select overlap checks passed')
