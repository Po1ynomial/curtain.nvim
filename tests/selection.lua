vim.opt.runtimepath:prepend(vim.fn.getcwd())
local selection = require('curtain.selection')
vim.bo.tabstop = 4
vim.api.nvim_buf_set_lines(0, 0, -1, true, { 'aβ界é!', '0123456789', '\t$x$ yz', 'a界β$z$', 'after' })

local function select_range(keys)
  vim.cmd('normal! ' .. vim.keycode('<Esc>' .. keys))
  local selected = assert(selection.current())
  return function(row, start, stop, last)
    return selected({ start = { row = row, col = start }, ['end'] = { row = last or row, col = stop } })
  end
end

-- Reverse Select: include β through the accented e, but neither neighbor.
local chars = select_range('1G03lv2h<C-g>')
assert(not chars(0, 0, 1) and chars(0, 1, #'aβ'))
assert(chars(0, #'aβ界', #'aβ界é') and not chars(0, #'aβ界é', #'aβ界é!'))
local lines = select_range('2G0Vj')
assert(lines(1, 9, 10) and lines(2, 0, 1) and not lines(3, 0, 1))
assert(lines(0, 1, 1, 4), 'selection inside multiline equation')

-- Screen cells 3..5 intersect both a tab and a wide character.
local block = select_range('2G02l<C-v>2j03l')
assert(block(2, 0, 1) and block(2, 1, 2) and not block(2, 2, 4))
assert(block(3, 1, #'a界') and block(3, #'a界β', #'a界β$'))
vim.o.selection = 'exclusive'
chars = select_range('1G0lvl')
assert(chars(0, 1, #'aβ') and not chars(0, #'aβ', #'aβ界'))
block = select_range('4G03l<C-v>2k02l')
assert(block(1, 3, 4) and not block(1, 4, 5))
