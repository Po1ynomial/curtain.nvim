-- Real editor + service. Only Kitty writes are intercepted. Track each live
-- terminal image ID so a stale preview, leaked grid or double release fails.
vim.opt.runtimepath:prepend(vim.fn.getcwd())
local api = vim.api
local root = vim.fn.tempname()
vim.env.XDG_CACHE_HOME = root
vim.env.TMUX, vim.env.SSH_TTY = nil, nil
vim.o.termguicolors, vim.o.swapfile, vim.o.lines = true, false, 36
local live, errors = {}, {}
local sent, removed = 0, 0
api.nvim_ui_send = function(batch)
  for command in batch:gmatch('\27_G(.-)\27\\') do
    local id = tonumber(command:match('i=(%d+)'))
    if command:find('a=t', 1, true) then
      assert(id and not live[id])
      live[id] = vim.base64.decode(command:match(';(.+)$'))
      sent = sent + 1
    elseif command:find('a=d', 1, true) then
      assert(live[id])
      live[id] = nil
      removed = removed + 1
    end
  end
end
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
  if event.event == 'objects' then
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
    local m = mark[4]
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

local function check_suffix(win, split)
  move(0, 0)
  local inline, display, prefix = 'α $x$ and $y$', '$ frac(1,2) $', 'Before $ z $'
  api.nvim_buf_set_lines(0, 0, -1, false, { 'Start', inline, display, prefix, '$ x +', 'y $', '$ frac(1,2) +', 'z $' })
  vim.cmd('redraw')
  local function ready(w)
    return concealed(w, 1) == 2 and image_path(w, 2) and concealed(w, 3) == 1 and image_path(w, 4) and image_path(w, 7)
  end
  wait(function()
    return ready(win) and ready(split)
  end, 'suffix fixtures')

  local uploads, deletes, previous = sent, removed, revision
  api.nvim_buf_set_text(0, 1, #inline, 1, #inline, { 'β' })
  api.nvim_buf_set_text(0, 2, #display, 2, #display, { ' tail' })
  move(2, #display + 1) -- present while the new index is still in flight
  local before = marks(win)
  for _, w in ipairs({ win, split }) do
    assert(concealed(w, 1) == 2 and concealed(w, 2) == 1 and not image_path(w, 2))
    for _, mark in ipairs(marks(w)) do
      if mark[2] == 2 then
        local m = mark[4]
        assert(m.virt_lines_above or m.conceal and m.end_col == #display, 'display concealed suffix text')
      end
    end
  end
  api.nvim_buf_set_text(0, 2, #display + 5, 2, #display + 5, { 's' })
  move(2, #display + 5)
  assert(vim.deep_equal(before, marks(win)), 'typing in the suffix recreated marks')
  wait(function()
    return revision >= previous + 3
  end, 'suffix edits')
  vim.wait(30)
  assert(vim.deep_equal(before, marks(win)) and sent == uploads and removed == deletes, 'unchanged grid churn')

  -- A multiline display's last row can be hidden (5) or carry image pixels (7).
  for _, row in ipairs({ 5, 7 }) do
    api.nvim_buf_set_text(0, row, 3, row, 3, { ' ' })
    api.nvim_buf_set_text(0, row, 4, row, 4, { '\t' })
    move(row, 4)
    assert(image_path(win, row - 1) and image_path(split, row - 1), 'whitespace dropped multiline display')
    for _, mark in ipairs(marks(win)) do
      if mark[2] == row and mark[4].conceal then
        assert(mark[4].end_col == 5, 'trailing tab escaped whole-row concealment')
      end
    end
    api.nvim_buf_set_text(0, row, 3, row, 5, {})
  end
  assert(vim.deep_equal(before, marks(win)) and sent == uploads and removed == deletes, 'multiline grid churn')
  move(0, 0)
  api.nvim_buf_set_text(0, 5, 3, 5, 3, { '<eq:label>' })
  assert(not image_path(win, 4), 'multiline display must not hide a label')
  api.nvim_buf_set_text(0, 2, #display, 2, #display + 6, {})
  assert(image_path(win, 2), 'deleting the suffix must restore the isolated display immediately')
  api.nvim_buf_set_text(0, 3, #prefix, 3, #prefix, { ' after' })
  assert(concealed(win, 3) == 0, 'a display between words must reveal source')
  api.nvim_buf_set_text(0, 1, #inline - 1, 1, #inline, {})
  assert(concealed(win, 1) == 1 and concealed(split, 1) == 1, 'only the edited equation must reveal source')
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
    api.nvim_win_set_width(active, 14 + i % 20)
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
  check_suffix(active, w)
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
