-- Use fixed image heights to exercise Neovim's scrolling independently of fonts.
vim.opt.runtimepath:prepend(vim.fn.getcwd())
local api = vim.api
local view = require('curtain.view').new()
local doc = { objects = {}, assets = {} }
local docs = { [api.nvim_get_current_buf()] = doc }
vim.o.lines = 24
vim.o.scrolloff = 6
vim.o.mousescroll = 'ver:3,hor:6'

local function frame()
  vim.cmd.redraw()
  view:update(docs)
  vim.cmd.redraw()
end

local function priority(id)
  for _, item in pairs(doc.wanted) do
    if item.object == id then
      return item.priority
    end
  end
end

local function wheel(direction)
  api.nvim_feedkeys(vim.keycode('<ScrollWheel' .. direction .. '>'), 'nx', false)
  frame()
end

local function equation(first, last, kind)
  table.insert(doc.objects, {
    id = #doc.objects + 1,
    kind = kind or 'block',
    extent = { start = { row = first - 1, col = 0 }, ['end'] = { row = last - 1, col = 1 } },
  })
end

local function render()
  frame()
  for key, item in pairs(doc.wanted) do
    local rows = item.object == 2 and 8 or 1
    doc.assets[key] = { path = '/test.png', width = 20, height = rows * item.cell.height }
  end
  frame()
end

local lines = {}
for i = 1, 220 do
  lines[i] = 'x'
end
api.nvim_buf_set_lines(0, 0, -1, false, lines)
equation(2, 2, 'inline')
equation(3, 7)
for i = 0, 6 do
  equation(41 + i * 20, 60 + i * 20)
end

-- One of the three trailing virtual rows is still visible after the third
-- wheel event. Removing it lets scrolloff push topline back to line 7.
render()
wheel('Down')
wheel('Down')
wheel('Down')
assert(vim.fn.winsaveview().topfill == 1 and priority(2) == 'visible')
assert(not priority(1), 'offscreen inline image retained')
wheel('Down')
assert(vim.fn.line('w0') == 10 and priority(2) == 'prefetch')
wheel('Up')
assert(vim.fn.winsaveview().topfill == 1 and priority(2) == 'visible')

-- Seven consecutive 20-line blocks each collapse to one row. Only the
-- nearest six should be requested, from either side of the group.
vim.fn.winrestview({ topline = 41 - api.nvim_win_get_height(0), lnum = 34 })
frame()
assert(not priority(2) and priority(3) == 'prefetch' and priority(8) == 'prefetch' and not priority(9))
vim.fn.winrestview({ topline = 181, lnum = 187 })
render()
assert(not priority(3) and priority(4) == 'prefetch' and priority(9) == 'prefetch')
wheel('Up')
assert(vim.fn.screenpos(0, 181, 1).row == 4, 'expected three image rows above line 181')

-- The active split is drawn first. A visible request in the other split
-- must promote a prefetch, but a prefetch must never demote a preview.
vim.o.scrolloff = 0
vim.cmd.split()
vim.fn.winrestview({ topline = 1, lnum = 1 })
vim.cmd.wincmd('p')
vim.fn.winrestview({ topline = 10, lnum = 11 })
frame()
assert(priority(2) == 'visible')
vim.cmd.wincmd('p')
api.nvim_win_set_cursor(0, { 4, 0 })
frame()
assert(priority(2) == 'preview')
view:reset()
