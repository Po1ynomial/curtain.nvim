-- Run from the repository root: nvim --headless --clean -l tests/layout.lua
vim.opt.runtimepath:prepend(vim.fn.getcwd())
local layout = require('curtain.layout')
local api = vim.api
local ns = api.nvim_create_namespace('curtain.test.layout')
vim.wo.conceallevel = 2
vim.wo.concealcursor = 'n'
vim.wo.wrap = true

local function eq(expected, actual)
  assert(vim.deep_equal(expected, actual), ('expected %s, got %s'):format(vim.inspect(expected), vim.inspect(actual)))
end

-- Source contains the delimiters. Only the first and last rows can also
-- contain text outside the object. Keep two unrelated rows above and one below.
---@param kind 'inline'|'block'
---@param source string[]
local function plan(kind, source)
  local opening, closing = source[1], source[#source]
  local extent = {
    start = { row = 2, col = assert(opening:find('$', 1, true)) - 1 },
    ['end'] = { row = #source + 1, col = assert(closing:match('.*()%$')) },
  }
  return layout.plan(kind, extent, opening, closing)
end

assert(plan('inline', { '$x$' }))
assert(plan('inline', { '  $x$\t' }))
eq(nil, plan('inline', { '$x +', 'y$' }))
eq(nil, plan('block', { 'a $ x $ b' }))

local function fit(kind, w, h, width, limit)
  local asset = { width = w, height = h, path = '/test.png' }
  return { layout.fit(kind, asset, width, 10, 20, limit) }
end

eq({ 5, 1 }, fit('inline', 90, 40, 80, 100))
eq({ 4, 1 }, fit('inline', 20, 10, 80, 100))
eq({ 40, 1 }, fit('inline', 200, 10, 7, 100))
eq({ 3, 1 }, fit('inline', 200, 10, 80, 3))
eq({ 10, 3 }, fit('block', 100, 60, 80, 100))
eq({ 8, 2 }, fit('block', 400, 200, 8, 100))
eq({ 6, 3 }, fit('block', 400, 400, 80, 6))
eq({ 2, 8 }, fit('block', 100, 800, 80, 8))
eq({ 1, 1 }, fit('block', 1, 1, 1, 100))

-- Each test row takes four columns but eight bytes. Center in 11 columns.
local graphic = { id = 1, hl = 'Special', lines = { 'αβγδ', 'εζηθ' } }
local inline = { id = 2, hl = 'Special', lines = { 'αβγδ' } }

local function place(kind, source, height)
  local marks = layout.marks(assert(plan(kind, source)), 11, kind == 'inline' and inline or graphic, 4)
  local buffer = vim.list_extend({ 'before', 'before' }, source)
  buffer[#buffer + 1] = 'after'
  api.nvim_buf_clear_namespace(0, ns, 0, -1)
  api.nvim_buf_set_lines(0, 0, -1, false, buffer)
  api.nvim_win_set_cursor(0, { 1, 0 })
  for _, mark in ipairs(marks) do
    api.nvim_buf_set_extmark(0, ns, mark.row, mark.col, mark.opts)
  end
  vim.cmd.redraw()
  eq(height + 3, api.nvim_win_text_height(0, {}).all)
  return marks
end

do
  local marks = place('inline', { 'β $α$ →' }, 1)
  eq(2, #marks)
  local mark = marks[1]
  eq({ 2, #'β ', 2, #'β $α$', '' }, { mark.row, mark.col, mark.opts.end_row, mark.opts.end_col, mark.opts.conceal })
  local image = marks[2]
  eq({ 2, #'β ', 'inline' }, { image.row, image.col, image.opts.virt_text_pos })
  eq({ { inline.lines[1], inline.hl } }, image.opts.virt_text)
  assert(not image.opts.conceal and image.opts.priority > marks[1].opts.priority)
end

-- Check what Neovim draws, including the rows on either side of the block.
local function check_display(source, expected)
  place('block', source, #expected)
  local rows = vim.list_extend({ 'before', 'before' }, expected)
  rows[#rows + 1] = 'after'
  for row, text in ipairs(rows) do
    local cells = {}
    for col = 1, api.nvim_win_get_width(0) do
      cells[col] = vim.fn.screenstring(row, col)
    end
    eq(text, (table.concat(cells):gsub(' +$', '')))
  end
end

local upper, lower = '   αβγδ', '   εζηθ'
check_display({ 'Before $ x', 'y $' }, { 'Before', upper, lower })
check_display({ '$ x', 'y $ <eq>' }, { upper, lower, ' <eq>' })
check_display({ 'Before $', 'x', '$ <eq>' }, { 'Before', upper, lower, ' <eq>' })
check_display({ 'Before $ x', 'y $ <eq>' }, { 'Before', upper, lower, ' <eq>' })
check_display({ 'Before $', 'x', '+ y', '+ z', '$ <eq>' }, { 'Before', upper, lower, ' <eq>' })
check_display({ '文: $ x $  ' }, { '文:', upper, lower })
check_display({ '\t$ x $ <eq>' }, { upper, lower, '         <eq>' })
check_display({ string.rep(' ', 200) .. '$ x $\t' }, { upper, lower })
check_display({ '  $', '', '  x', '$  ' }, { upper, lower })

print('curtain-layout: display geometry, fitting and extmarks passed')
