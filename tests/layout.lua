-- Run from the repository root: nvim --headless --clean -l tests/layout.lua
vim.opt.runtimepath:prepend(vim.fn.getcwd())
local layout = require('curtain.layout')
local api = vim.api
local ns = api.nvim_create_namespace('curtain.test.layout')
vim.wo.conceallevel = 3
vim.wo.concealcursor = 'n'
vim.wo.wrap = true

local function eq(expected, actual)
  assert(vim.deep_equal(expected, actual), ('expected %s, got %s'):format(vim.inspect(expected), vim.inspect(actual)))
end

-- Source contains the delimiters. Only the first and last rows can also
-- contain text outside the object. Keep two unrelated rows above and one below.
---@param kind 'inline'|'block'
---@param source string[]
---@return curtain.Object, table<integer, string>
local function fixture(kind, source)
  local lines, fragments = {}, {}
  for i, line in ipairs(source) do
    local row = i + 1
    lines[row] = line
    local start_col = i == 1 and assert(line:find('$', 1, true)) - 1 or 0
    local end_col = i == #source and assert(line:match('.*()%$')) or #line
    if end_col > start_col then
      fragments[#fragments + 1] = { start = { row = row, col = start_col }, ['end'] = { row = row, col = end_col } }
    end
  end
  local object = {
    id = 1,
    kind = kind,
    render_revision = 1,
    extent = { start = fragments[1].start, ['end'] = fragments[#fragments]['end'] },
    fragments = fragments,
  }
  return object, lines
end

local function classify(kind, source)
  return layout.classify(fixture(kind, source))
end

eq('inline', classify('inline', { '$x$' }))
eq('inline', classify('inline', { '  $x$\t' }))
eq('isolated', classify('block', { '\t$ x $  ' }))
eq(nil, classify('inline', { '$x +', 'y$' }))
eq(nil, classify('block', { 'a $ x $ b' }))
eq(nil, classify('block', { 'a $ x', 'y $' }))
eq(nil, classify('block', { '$ x', 'y $ <eq>' }))
eq(nil, classify('block', { 'a $ x', 'y $ b' }))

local function fit(kind, w, h, width, limit)
  local asset = { width = w, height = h, path = '/test.png' }
  return { layout.fit(kind, asset, width, 10, 20, limit) }
end

eq({ 5, 1 }, fit('inline', 90, 40, 80, 100))
eq({ 4, 1 }, fit('inline', 20, 10, 80, 100))
eq({ 40, 1 }, fit('inline', 200, 10, 7, 100))
eq({ 3, 1 }, fit('inline', 200, 10, 80, 3))
eq({ 10, 3 }, fit('isolated', 100, 60, 80, 100))
eq({ 8, 2 }, fit('isolated', 400, 200, 8, 100))
eq({ 6, 3 }, fit('prefix', 400, 400, 80, 6))
eq({ 2, 8 }, fit('suffix', 100, 800, 80, 8))
eq({ 1, 1 }, fit('isolated', 1, 1, 1, 100))

-- Each test row takes four columns but eight bytes. Center in 11 columns.
local graphic = { id = 1, hl = 'Special', lines = { 'αβγδ', 'εζηθ' } }
local inline = { id = 2, hl = 'Special', lines = { 'αβγδ' } }

local function place(kind, source, expected, height)
  local object, lines = fixture(kind, source)
  local role = layout.classify(object, lines)
  eq(expected, role)
  local marks = layout.marks(role, object, lines, 11, kind == 'inline' and inline or graphic, 4)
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

local function check_range(mark, start_col, end_col)
  eq({ 2, start_col, 2, end_col, '' }, { mark.row, mark.col, mark.opts.end_row, mark.opts.end_col, mark.opts.conceal })
  assert(not mark.opts.virt_text and not mark.opts.virt_lines and not mark.opts.conceal_lines)
end

do
  local marks = place('inline', { 'β $α$ →' }, 'inline', 1)
  eq(2, #marks)
  check_range(marks[1], #'β ', #'β $α$')
  local image = marks[2]
  eq({ 2, #'β ', 'inline' }, { image.row, image.col, image.opts.virt_text_pos })
  eq({ { inline.lines[1], inline.hl } }, image.opts.virt_text)
  assert(not image.opts.conceal and image.opts.priority > marks[1].opts.priority)
end

do
  -- Never apply a whole-row plan after unrelated text appears.
  local object, lines = fixture('block', { 'a $ x $ b' })
  eq({}, layout.marks('isolated', object, lines, 11, graphic, 4))
  eq({}, layout.marks(nil, object, lines, 11, graphic, 4))
end

local padded = {
  { { '   ', '' }, { graphic.lines[1], graphic.hl } },
  { { '   ', '' }, { graphic.lines[2], graphic.hl } },
}
for _, case in ipairs({ { 'prefix', '文: ', '  ' }, { 'suffix', '\t', ' <eq>' } }) do
  local role, before, after = unpack(case)
  local marks = place('block', { before .. '$ x $' .. after }, role, 3)
  eq(2, #marks)
  check_range(marks[1], #before, #before + #'$ x $')
  eq(role == 'suffix', marks[2].opts.virt_lines_above)
  eq(padded, marks[2].opts.virt_lines)
end

do
  local source = string.rep(' ', 200) .. '$ x $\t'
  local marks = place('block', { source }, 'isolated', 2)
  eq(3, #marks)
  check_range(marks[1], 0, #source)
  eq(3, marks[2].opts.virt_text_win_col)
  eq({ { graphic.lines[1], graphic.hl } }, marks[2].opts.virt_text)
  eq(2, marks[3].row)
  eq(false, marks[3].opts.virt_lines_above)
  eq({ padded[2] }, marks[3].opts.virt_lines)
end

do
  -- The second carrier has no protocol fragment. Both remaining source
  -- rows must disappear without collapsing the following line.
  local marks = place('block', { '  $', '', '  x', '$  ' }, 'isolated', 2)
  eq(4, #marks)
  check_range(marks[1], 0, #'  $')
  for i = 1, 2 do
    local image = marks[i + 1]
    eq({ i + 1, 0, 3 }, { image.row, image.col, image.opts.virt_text_win_col })
    eq({ { graphic.lines[i], graphic.hl } }, image.opts.virt_text)
  end
  eq({ 4, 5, '' }, { marks[4].row, marks[4].opts.end_row, marks[4].opts.conceal_lines })
end

print('curtain-layout: classification, fitting and extmarks passed')
