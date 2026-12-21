-- Real editor + service with a simulated terminal. Track each live
-- terminal image ID so a stale preview, leaked grid or double release fails.
vim.opt.runtimepath:prepend(vim.fn.getcwd())
local api = vim.api
local root = vim.fn.tempname()
vim.env.XDG_CACHE_HOME = root
---@diagnostic disable-next-line: duplicate-set-field
require('curtain.terminal').check = function()
  return 'supported', 'Test terminal'
end
vim.o.termguicolors, vim.o.swapfile, vim.o.lines = true, false, 36
local live, errors = {}, {}
local sent, removed = 0, 0
---@diagnostic disable-next-line: duplicate-set-field
api.nvim_ui_send = function(batch)
  for command in batch:gmatch('\27_G(.-)\27\\') do
    local id = assert(tonumber(command:match('i=(%d+)')), 'missing image ID: ' .. command)
    if command:find('a=t', 1, true) then
      assert(not live[id])
      live[id] = vim.base64.decode(command:match(';(.+)$'))
      sent = sent + 1
    elseif command:find('a=d', 1, true) then
      assert(live[id])
      live[id] = nil
      removed = removed + 1
    end
  end
end
---@diagnostic disable-next-line: duplicate-set-field
vim.notify = function(err)
  errors[#errors + 1] = err
end
local curtain = require('curtain')
local Session = require('curtain.session')
local send, demands = Session.send, 0
function Session:send(doc, command)
  if command.op == 'demand' then
    demands = demands + 1
  end
  return send(self, doc, command)
end
local receive, revision = Session.receive, 0
function Session:receive(event)
  receive(self, event)
  -- Older indexes can still arrive after several synchronous edits.
  local doc = self.by_id[event.doc]
  if event.event == 'objects' and doc and event.revision == doc.revision then
    revision = event.revision
  end
end
local function wait(condition, msg)
  local ok = vim.wait(5000, function()
    return #errors > 0 or condition()
  end, 2)
  assert(#errors == 0, table.concat(errors, '\n'))
  assert(ok, 'timeout: ' .. msg)
end
local function marks(win)
  local ns = api.nvim_get_namespaces()['curtain.window.' .. win]
  return ns and api.nvim_buf_get_extmarks(0, ns, 0, -1, { details = true }) or {}
end
local function preview(win)
  for _, mark in ipairs(marks(win)) do
    local m = assert(mark[4], 'missing extmark details')
    if m.virt_lines and not m.right_gravity then
      local chunks = m.virt_lines[1]
      local id = api.nvim_get_hl(0, { name = chunks[#chunks][2] }).fg
      return assert(live[id]), m, mark[2]
    end
  end
end
local function concealed(win, row)
  local count = 0
  for _, mark in ipairs(marks(win)) do
    if mark[2] == row and mark[4].conceal then
      count = count + 1
    end
  end
  return count
end
local function move(row, col)
  api.nvim_win_set_cursor(0, { row + 1, col })
  api.nvim_exec_autocmds('CursorMoved', {})
end
local function edit(text)
  local previous = revision
  api.nvim_buf_set_lines(0, 0, 1, false, { text })
  wait(function()
    return revision > previous
  end, 'new object index')
  vim.wait(20)
end
local function image_path(win, row)
  for _, mark in ipairs(marks(win)) do
    local chunks = mark[4].virt_text
    if mark[2] == row and chunks then
      return assert(live[api.nvim_get_hl(0, { name = chunks[1][2] }).fg])
    end
  end
end

-- Read the actual window, compressing each Kitty image row to [1], [2], ...
-- by its first placeholder. The checks don't depend on which rows are virtual.
local codes = require('curtain.codes')
local image_rows = {}
for i, mark in ipairs(codes.diacritics) do
  image_rows[codes.placeholder .. mark .. codes.diacritics[1]] = '[' .. i .. ']'
end
local function screen(win)
  vim.cmd.redraw()
  local pos = api.nvim_win_get_position(win)
  local rows = {}
  for row = 1, api.nvim_win_text_height(win, {}).all do
    local cells = {}
    for col = 1, api.nvim_win_get_width(win) do
      local cell = vim.fn.screenstring(pos[1] + row, pos[2] + col)
      if vim.startswith(cell, codes.placeholder) then
        cell = image_rows[cell]
      end
      cells[#cells + 1] = cell
    end
    rows[row] = vim.trim(table.concat(cells))
  end
  return table.concat(rows, '|')
end

local function expect(win, expected)
  local actual = screen(win)
  assert(actual == expected, ('expected %s, got %s'):format(expected, actual))
end

local function check_boundaries(win, split)
  vim.cmd('wincmd =')
  local function fixture(source, expected)
    move(0, 0)
    api.nvim_buf_set_lines(0, 0, -1, false, source)
    wait(function()
      return screen(win) == expected and screen(split) == expected
    end, 'boundary fixture: ' .. expected)
  end
  local function both(expected)
    expect(win, expected)
    expect(split, expected)
  end

  local inline, display, prefix = 'α $x$ and $y$', '$ frac(1,2) $', 'Before $ z $'
  fixture({ 'Start', inline, display, prefix }, 'Start|α [1] and [1]|[1]|[2]|[3]|Before|[1]')
  local uploads, deletes, previous = sent, removed, revision
  api.nvim_buf_set_text(0, 1, #inline, 1, #inline, { 'β' })
  api.nvim_buf_set_text(0, 2, #display, 2, #display, { ' tail' })
  move(2, #display + 1)
  both('Start|α [1] and [1]β|[1]|[2]|[3]|tail|Before|[1]')
  api.nvim_buf_set_text(0, 2, #display + 5, 2, #display + 5, { 's' })
  move(2, #display + 5)
  both('Start|α [1] and [1]β|[1]|[2]|[3]|tails|Before|[1]')
  wait(function()
    return revision > previous
  end, 'suffix edits')
  move(0, 0)
  api.nvim_buf_set_text(0, 2, #display, 2, #display + 6, {})
  api.nvim_buf_set_text(0, 1, 0, 1, #'α', { 'βγ' })
  both('Start|βγ [1] and [1]β|[1]|[2]|[3]|Before|[1]')
  assert(sent == uploads and removed == deletes, 'exterior edits churned grids')

  -- The shifted closing delimiter is past the old extent. Enter it before
  -- a new index can arrive.
  move(1, #'βγ $x$ and $y')
  expect(win, 'Start|βγ [1] and $y$β|[1]|[2]|[3]|Before|[1]')
  move(0, 0)
  api.nvim_buf_set_text(0, 3, #prefix, 3, #prefix, { ' after' })
  api.nvim_buf_set_text(0, 1, #'βγ', 1, #'βγ $', {})
  expect(split, 'Start|βγx$ and [1]β|[1]|[2]|[3]|Before $ z $ after')

  local plain = 'Start|[1]|Before|[1]|[2]|[3]|End'
  fixture({ 'Start', '$ x +', 'y $', 'Before $', 'frac(1,2) +', 'z $', 'End' }, plain)
  uploads, deletes = sent, removed
  for _, row in ipairs({ 2, 5 }) do
    local label = ' <eq:label>'
    local function labeled(text)
      return row == 2 and 'Start|[1]|' .. text .. '|Before|[1]|[2]|[3]|End'
        or 'Start|[1]|Before|[1]|[2]|[3]|' .. text .. '|End'
    end
    previous = revision
    api.nvim_buf_set_text(0, row, 3, row, 3, { label })
    both(labeled('<eq:label>'))
    move(row, 5)
    local close = 3 + #label - 1
    api.nvim_buf_set_text(0, row, close, row, close, { 's' })
    both(labeled('<eq:labels>'))
    wait(function()
      return revision > previous
    end, 'multiline label edits')
    move(0, 0)
    both(labeled('<eq:labels>'))
    api.nvim_buf_set_text(0, row, 3, row, close + 2, {})
    both(plain)
  end
  api.nvim_buf_set_text(0, 1, 0, 1, 0, { '  ' })
  both(plain)
  move(1, 0)
  expect(win, 'Start||[1]|Before|[1]|[2]|[3]|End')
  expect(split, plain)
  move(0, 0)
  api.nvim_buf_set_text(0, 1, 0, 1, 2, { 'See ' })
  both('Start|See|[1]|Before|[1]|[2]|[3]|End')
  api.nvim_buf_set_text(0, 1, 4, 1, 4, { 'α ' })
  both('Start|See α|[1]|Before|[1]|[2]|[3]|End')
  api.nvim_buf_set_text(0, 1, 0, 1, #'See α ', {})
  both(plain)
  assert(sent == uploads and removed == deletes, 'prefix or label edits churned grids')

  fixture({ 'Start', 'Before $', '  x', '  + y', '$', 'Following paragraph' }, 'Start|Before|[1]|Following paragraph')
  move(4, 0)
  local snapshots = {}
  vim.keymap.set('i', '<F5>', function()
    -- feedkeys batches cursor events; present each insertion point explicitly.
    api.nvim_exec_autocmds('CursorMovedI', {})
    local text = screen(win)
    local pos = api.nvim_win_get_cursor(win)
    local cursor = vim.fn.screenpos(win, pos[1], pos[2] + 1)
    local following = vim.fn.screenpos(win, 6, 1)
    snapshots[#snapshots + 1] = { active = text, cursor = cursor.row, following = following.row, other = screen(split) }
  end, { buffer = true })
  local keys = 'A<F5>  <F5><lt>eq:label><F5><Esc>'
  api.nvim_feedkeys(api.nvim_replace_termcodes(keys, true, true, true), 'xt', false)
  vim.keymap.del('i', '<F5>', { buffer = true })
  assert(#snapshots == 3)
  for i, s in ipairs(snapshots) do
    local label = i == 3 and '<eq:label>' or ''
    assert(s.active == 'Start|Before|[1]|' .. label .. '|Following paragraph', s.active)
    assert(s.cursor > 0 and s.cursor + 1 == s.following, 'insertion cursor on following paragraph')
    assert(s.other == 'Start|Before|[1]|' .. (i == 3 and '<eq:label>|' or '') .. 'Following paragraph', s.other)
  end

  fixture({ 'Start', 'Before $', '  frac(1,2)', '$ after $b$', 'End' }, 'Start|Before|[1]|[2]|[3]|after [1]|End')
  move(3, #'$ after $')
  expect(win, 'Start|Before|[1]|[2]|[3]|[1]|after $b$|End')
end

local function check_reuse(win)
  move(0, 0)
  api.nvim_buf_set_lines(0, 0, -1, false, {
    '#set par(leading: 1em)',
    '$x$',
    '$mat(a,b;c,d;e,f)$',
    '$frac(1, sqrt(2))$',
    '$',
    '  x &= 1 \\',
    '  x &= 1 \\',
    '  x &= 1',
    '$',
  })
  vim.cmd('redraw')
  wait(function()
    return image_path(win, 1) and image_path(win, 2) and image_path(win, 3) and image_path(win, 4)
  end, 'shared assets')
  local requests = demands
  for _, row in ipairs({ 1, 2, 3, 4 }) do
    local path, uploads = image_path(win, row), sent
    move(row, 0)
    local full, mark = preview(win)
    assert(full and not image_path(win, row), 'preview must be available synchronously')
    assert((full ~= path) == (row == 3), 'only the clipped fraction needs a second PNG')
    if row == 1 or row == 4 then
      assert(sent == uploads, 'identical placement dimensions must reuse the Kitty grid')
    end
    if row == 4 then
      assert(#mark.virt_lines == 5, 'preview lost the custom spacing between rows')
    end
    move(0, 0)
    assert(image_path(win, row) == path and not preview(win))
  end
  assert(demands == requests, 'entering cached equations must not send another demand')
end

local function run()
  local w = api.nvim_get_current_win()
  api.nvim_buf_set_lines(0, 0, -1, false, {
    '$mat(a,b;c,d;e,f)$ tail',
    'A $x$ plus $y$ end',
    'before $ z $ after',
    '$',
    '  x + 2',
    '$',
    'End',
  })
  vim.bo.filetype = 'typst'
  curtain.setup({ offline = true, service = vim.env.CURTAIN_SERVICE })
  vim.cmd('redraw')
  wait(function()
    return preview(w) and concealed(w, 1) == 2
  end, 'initial preview')
  local path, mark = preview(w)
  assert(not mark.virt_lines_above and #mark.virt_lines == 3, 'full image below first row')
  assert(concealed(w, 0) == 0)
  edit('$mat(a,b;c,d;e,f)^$ tail')
  assert(preview(w) == path, 'syntax failure lost last image')
  move(1, 0)
  assert(not preview(w))
  move(0, 0)
  assert(preview(w) == path, 'leaving for ordinary text lost the last image')
  move(1, 2)
  wait(function()
    return preview(w) and preview(w) ~= path
  end, 'neighbor preview')
  move(0, 0)
  assert(not preview(w), 'broken equation inherited the neighboring preview')
  edit('$mat(a,b;c,d;e,f)$ tail')
  wait(function()
    return preview(w) == path
  end, 'syntax recovery')
  edit('$notDefined$ tail')
  assert(preview(w) == path and concealed(w, 0) == 0, 'evaluation failure lost last image')
  move(0, 12)
  assert(not preview(w) and concealed(w, 0) == 0, 'failed render concealed after cursor exit')
  move(0, 0)
  assert(preview(w) == path)
  edit('$y$ tail')
  wait(function()
    return preview(w) and preview(w) ~= path
  end, 'recovery')
  edit('no equation')
  assert(not preview(w), 'deleted equation kept its preview')
  edit('$notDefined$ tail')
  assert(not preview(w), 'new identity inherited the old preview')
  edit('$x$ tail')
  wait(function()
    return preview(w)
  end, 'new preview')
  move(2, 7)
  wait(function()
    return preview(w) and concealed(w, 2) == 0
  end, 'unconcealable sandwich preview')
  move(4, 2)
  wait(function()
    local _, opts, row = preview(w)
    return opts and opts.virt_lines_above and row == 3
  end, 'above multiline source')
  move(6, 0)
  vim.cmd('vsplit')
  local active = api.nvim_get_current_win()
  move(1, 0)
  wait(function()
    return concealed(active, 1) == 2 and concealed(w, 1) == 2
  end, 'split ready')
  vim.cmd('normal! v')
  move(1, 6)
  assert(concealed(active, 1) == 1 and concealed(w, 1) == 2 and not preview(active))
  move(1, 12)
  assert(concealed(active, 1) == 0 and concealed(w, 1) == 2 and not preview(active))
  vim.cmd('normal! ' .. string.char(27))
  move(1, 12)
  wait(function()
    return preview(active) and concealed(active, 1) == 1
  end, 'leave Visual')
  for i = 1, 80 do
    move(1, i % 2 == 0 and 12 or 2)
    api.nvim_win_resize(active, 14 + i % 20, -1, {})
    vim.cmd('redraw')
    if i % 5 == 0 then
      vim.wait(3)
    end
  end
  wait(function()
    return preview(active) and not preview(w)
  end, 'resize and cursor churn')
  local stable = sent
  vim.wait(80)
  assert(sent == stable, 'redraw loop in a stable viewport')
  check_boundaries(active, w)
  vim.cmd('only')
  check_reuse(active)
  -- Neither delimiter fits in the viewport. Virtual lines still belong to
  -- the active split only, and must follow the cursor inside this equation.
  local tall = { '$' }
  for i = 1, 90 do
    tall[#tall + 1] = i == 45 and ' x + y' or ' '
  end
  tall[#tall + 1] = '$'
  api.nvim_buf_set_lines(0, 0, -1, false, tall)
  move(45, 2)
  vim.cmd('normal! zz')
  vim.cmd('redraw')
  wait(function()
    local _, _, row = preview(active)
    return row == 45
  end, 'preview in a source larger than its viewport')
  curtain.disable()
  assert(not next(live) and sent == removed and sent > 5)
  assert(#marks(w) == 0 and #marks(active) == 0)
  assert(#errors == 0, table.concat(errors, '\n'))
end
local ok, err = xpcall(run, debug.traceback)
api.nvim_exec_autocmds('VimLeavePre', {})
vim.fn.delete(root, 'rf')
assert(ok, err)
print(('curtain: preview recovery, selection and cleanup passed (%d grids released)'):format(removed))
