-- Run from the repository root: nvim --headless --clean -l tests/kitty.lua
vim.opt.runtimepath:prepend(vim.fn.getcwd())
local api = vim.api
local writes = {}
---@diagnostic disable-next-line: duplicate-set-field
api.nvim_ui_send = function(data)
  writes[#writes + 1] = data
end

local kitty = require('curtain.kitty')
local graphics = kitty.new()
local width, height = graphics:cell()
assert(width == 10 and height == 20)
assert(#writes == 0)

---@return string
local function flush()
  assert(#writes == 1, 'expected one UI write, got ' .. #writes)
  return table.remove(writes)
end

---@param grid curtain.Grid
local function check_highlight(grid)
  local hl = api.nvim_get_hl(0, { name = grid.hl })
  assert(hl.fg == grid.id and hl.nocombine)
end

---@param grid curtain.Grid
local function check_deleted(grid)
  assert(flush() == ('\x1b_Gq=2,a=d,d=I,i=%d\x1b\\'):format(grid.id))
  assert(next(api.nvim_get_hl(0, { name = grid.hl })) == nil)
end

-- Two windows, one local PNG upload and one Unicode virtual placement.
local path = '/tmp/curtain a,β.png'
graphics:begin()
local a = graphics:use(path, 2, 2)
assert(graphics:use(path, 2, 2) == a)
graphics:finish()
assert(a.id >= 1 and a.id <= 0xffffff and a.id % 1 == 0)
check_highlight(a)
local p = '\u{10EEEE}'
assert(#a.lines == 2)
assert(a.lines[1] == p .. '\u{0305}\u{0305}' .. p .. '\u{0305}\u{030D}')
assert(a.lines[2] == p .. '\u{030D}\u{0305}' .. p .. '\u{030D}\u{030D}')
local upload = ('\x1b_Gq=2,a=t,f=100,t=f,i=%d;%s\x1b\\'):format(a.id, vim.base64.encode(path))
local placement = ('\x1b_Gq=2,a=p,U=1,C=1,i=%d,c=2,r=2\x1b\\'):format(a.id)
assert(flush() == upload .. placement)

-- The complete key includes both dimensions and the path.
graphics:begin()
assert(graphics:use(path, 2, 2) == a)
local b = graphics:use(path, 3, 2)
local c = graphics:use('/tmp/other.png', 2, 2)
graphics:finish()
assert(a.id ~= b.id and a.id ~= c.id and b.id ~= c.id)
local changes = flush()
assert(changes:find('i=' .. b.id .. ',c=3,r=2', 1, true))
assert(changes:find('i=' .. c.id .. ',c=2,r=2', 1, true))
assert(not changes:find(upload, 1, true))

graphics:begin()
assert(graphics:use(path, 3, 2) == b)
assert(graphics:use('/tmp/other.png', 2, 2) == c)
assert(graphics:use(path, 2, 2) == a)
graphics:finish()
assert(#writes == 0)

graphics:begin()
graphics:use(path, 3, 2)
graphics:use('/tmp/other.png', 2, 2)
graphics:finish()
check_deleted(a)
check_highlight(b)
check_highlight(c)

-- Independent owners cannot overwrite or release one another's resources.
local other = kitty.new()
other:begin()
local d = other:use(path, 3, 2)
other:finish()
flush()
assert(d.id ~= b.id and d.id ~= c.id)
check_highlight(d)
graphics:reset()
local deleted = flush()
for _, grid in ipairs({ b, c }) do
  assert(deleted:find('d=I,i=' .. grid.id .. '\x1b', 1, true))
  assert(next(api.nvim_get_hl(0, { name = grid.hl })) == nil)
end
check_highlight(d)
graphics:reset()
assert(#writes == 0)

-- Changing only the height replaces the old placement in the same batch.
other:begin()
local taller = other:use(path, 3, 4)
other:finish()
local resized = flush()
assert(taller.id ~= d.id and #taller.lines == 4)
assert(resized:find('i=' .. taller.id .. ',c=3,r=4', 1, true))
assert(resized:find('d=I,i=' .. d.id .. '\x1b', 1, true))
other:reset()
check_deleted(taller)

-- Reset is reusable, and an empty frame sweeps the entire previous frame.
local limit = kitty.limit
assert(limit == 297, 'expected the complete Kitty row/column table')
graphics:begin()
assert(not pcall(graphics.use, graphics, path, limit + 1, 1))
assert(not pcall(graphics.use, graphics, path, 1, limit + 1))
local full = graphics:use(path, limit, limit)
graphics:finish()
assert(flush():find(vim.base64.encode(path), 1, true))
assert(#full.lines == limit)
assert(vim.endswith(full.lines[limit], p .. '\u{1D244}\u{1D244}'))
for _, line in ipairs(full.lines) do
  assert(api.nvim_strwidth(line) == limit)
end
check_highlight(full)
graphics:begin()
graphics:finish()
check_deleted(full)
print('curtain-kitty: placeholder, transmission, frame and cleanup checks passed')
