-- Exercise the public client and real service with a simulated terminal.
-- Window state and extmarks are real Neovim objects.
local api = vim.api
local root = vim.fn.tempname()
vim.env.XDG_CACHE_HOME = root
vim.opt.runtimepath:prepend(vim.fn.getcwd())
vim.o.swapfile = false
vim.o.lines = 42
vim.o.columns = 200
vim.o.termguicolors = true
---@diagnostic disable-next-line: duplicate-set-field
require('curtain.terminal').check = function()
  return 'supported', 'Test terminal'
end
local writes, errors = {}, {}
---@diagnostic disable-next-line: duplicate-set-field
api.nvim_ui_send = function(data)
  writes[#writes + 1] = data
end
---@diagnostic disable-next-line: duplicate-set-field
vim.notify = function(err)
  errors[#errors + 1] = err
end
local curtain = require('curtain')

local function wait(fn, why)
  local ok = vim.wait(5000, function()
    return #errors > 0 or fn()
  end, 5)
  assert(#errors == 0, table.concat(errors, '\n'))
  assert(ok, 'timeout: ' .. why)
end

local function service()
  for _, chan in ipairs(api.nvim_list_chans()) do
    if chan.argv and chan.argv[1]:find('curtain-service', 1, true) then
      return chan.id
    end
  end
end

local function ns(win)
  return api.nvim_get_namespaces()['curtain.window.' .. win]
end

local function marks(win, row)
  if not ns(win) then
    return {}
  end
  local buf = api.nvim_win_get_buf(win)
  return api.nvim_buf_get_extmarks(buf, ns(win), row and { row, 0 } or 0, row and { row, -1 } or -1, { details = true })
end

local function move(win, row, col)
  api.nvim_win_set_cursor(win, { row + 1, col })
  api.nvim_exec_autocmds('CursorMoved', {})
end

local function image(win, row)
  for _, mark in ipairs(marks(win, row)) do
    if mark[4].virt_text then
      return mark[4].virt_text[1][1], mark[4].virt_text_win_col
    end
  end
end

local function preview(win, row)
  for _, mark in ipairs(marks(win, row)) do
    if mark[4].virt_lines and not mark[4].right_gravity then
      return mark[4]
    end
  end
end

local function virtual_buffers(config)
  local paths = {}
  curtain.setup(vim.tbl_extend('force', config, {
    root = function(buf, path)
      paths[buf] = path or false
    end,
  }))
  local win = api.nvim_get_current_win()
  for _, case in ipairs({ { '', '' }, { 'notes', 'nofile' }, { 'draft://paper', '' }, { 'custom', 'acwrite' } }) do
    local buf = api.nvim_create_buf(false, false)
    vim.bo[buf].buftype = case[2]
    if case[1] ~= '' then
      api.nvim_buf_set_name(buf, case[1])
    end
    api.nvim_buf_set_lines(buf, 0, -1, false, { '#let src = read("tests/fixtures/math.typ")', '$x$' })
    api.nvim_win_set_buf(win, buf)
    curtain.enable(buf)
    assert(paths[buf] == nil, 'must not attach before filetype is typst')
    vim.bo[buf].filetype = 'typst'
    assert(paths[buf] == false, 'virtual document must not have a filesystem path')
    wait(function()
      return image(win, 1)
    end, 'virtual document: ' .. case[1])
    if case[2] == 'nofile' then
      vim.bo[buf].buftype = ''
      assert(paths[buf] == api.nvim_buf_get_name(buf), 'normal buffer should regain its file path')
      vim.bo[buf].buftype = 'nofile'
      assert(paths[buf] == false, 'late buftype change should remove the path')
    end
    api.nvim_buf_delete(buf, { force = true })
  end
end

local function run()
  local config = { offline = true, service = vim.env.CURTAIN_SERVICE }
  curtain.setup(config)
  local public = vim.tbl_keys(curtain)
  table.sort(public)
  assert(vim.deep_equal(public, { 'disable', 'enable', 'rerender', 'setup' }))
  for name in pairs(api.nvim_get_commands({})) do
    assert(not name:match('^Curtain'), 'unexpected user command: ' .. name)
  end
  assert(not service())
  vim.cmd('edit tests/fixtures/math.typ')
  local buf, left = api.nvim_get_current_buf(), api.nvim_get_current_win()
  wait(function()
    return #marks(left, 2) == 4
      and image(left, 17)
      and image(left, 4)
      and image(left, 6)
      and #marks(left, 10) > 0
      and #marks(left, 12) > 0
  end, 'initial rendering')
  assert(vim.wo.conceallevel == 2 and vim.wo.concealcursor == 'nivc')
  assert(#marks(left, 14) == 0, 'sandwich block must remain source')
  -- At the default density, raster rounding can cost one column.
  local numbered, padding = image(left, 17)
  local cols = api.nvim_strwidth(numbered)
  assert(cols == 99 or cols == 100, 'numbering should span about 100 columns, got ' .. cols)
  assert(padding == math.floor((vim.o.columns - cols) / 2), 'numbered display must remain centered')
  assert(table.concat(writes):find('a=t', 1, true))
  local first_job = assert(service())
  local initial = #writes
  for _ = 1, 5 do
    vim.cmd('redraw')
  end
  vim.wait(30)
  assert(#writes == initial, 'unchanged redraw performed terminal I/O')

  vim.cmd('vsplit')
  local right = api.nvim_get_current_win()
  api.nvim_win_resize(right, 26, -1, {})
  move(right, 2, 7) -- opening delimiter
  wait(function()
    return #marks(right, 2) == 3 and preview(right, 2) and image(right, 17) and image(left, 17)
  end, 'split')
  assert(#marks(left, 2) == 4)
  for _, win in ipairs({ left, right }) do
    assert(vim.deep_equal(api.nvim__ns_get(ns(win)).wins, { win }))
  end
  wait(function()
    return image(left, 17) ~= image(right, 17)
  end, 'numbered layout per window')
  move(right, 2, 17) -- closing delimiter
  assert(#marks(right, 2) == 3 and preview(right, 2) and not preview(left, 2))
  move(right, 2, 18)
  assert(#marks(right, 2) == 4 and not preview(right, 2), 'cached concealment must return before redraw')
  move(right, 4, 2)
  assert(not image(right, 4), 'reveal must not wait for the preview')
  wait(function()
    return #marks(right, 4) == 1 and preview(right, 4) and image(left, 4)
  end, 'active only')
  api.nvim_set_current_win(left)
  wait(function()
    return image(right, 4) and not preview(right, 4)
  end, 'inactive window')

  vim.cmd('7,9fold')
  vim.cmd('redraw')
  wait(function()
    return not image(left, 6) and image(right, 6)
  end, 'closed fold')
  vim.cmd('normal! zR')
  vim.cmd('redraw')
  wait(function()
    return image(left, 6)
  end, 'open fold')

  move(left, 0, 0)
  for i = 1, 20 do
    api.nvim_buf_set_lines(buf, 2, 3, false, { 'Unsaved $x + ' .. i .. '$.' })
    assert(#marks(left, 2) == 0 and #marks(right, 2) == 0, 'an edit must reveal source synchronously')
  end
  wait(function()
    return #marks(left, 2) == 2 and #marks(right, 2) == 2
  end, 'latest edit')
  assert(service() == first_job)
  vim.fn.jobstop(first_job)
  wait(function()
    return service() and service() ~= first_job and image(left, 2)
  end, 'worker recovery')
  assert(#marks(left, 2) == 2, 'must reopen unsaved buffer, not disk')

  vim.wo[right][0].conceallevel = 1
  curtain.disable(buf)
  assert(#marks(left) == 0 and #marks(right) == 0)
  assert(vim.wo[left].conceallevel == 0 and vim.wo[left].concealcursor == '')
  assert(vim.wo[right].conceallevel == 1 and vim.wo[right].concealcursor == '')
  api.nvim_set_current_win(right)
  vim.wait(20)
  assert(#marks(right) == 0, 'manual disable must survive focus changes')
  curtain.enable(buf)
  wait(function()
    return image(right, 2)
  end, 're-enable')
  vim.cmd('only')
  vim.cmd('enew')
  assert(vim.wo.conceallevel == 0, 'options leaked to another buffer')
  vim.cmd('buffer ' .. buf)
  wait(function()
    return image(right, 2)
  end, 'return from unrelated buffer')
  curtain.setup(vim.tbl_extend('force', config, { auto_attach = false }))
  assert(#marks(right) == 0 and vim.wo.conceallevel == 1, 'repeat setup restores prior local options')
  curtain.enable()
  wait(function()
    return image(right, 2)
  end, 'manual attach')
  curtain.rerender()
  api.nvim_buf_set_lines(buf, 0, -1, false, { 'Heading', '#missing', '$x$' })
  vim.wait(100)
  assert(#marks(right) == 0, 'no image for unreached equation')
  local lines = { 'Start', '$x$' }
  for _ = 1, 80 do
    lines[#lines + 1] = 'text'
  end
  vim.list_extend(lines, { '$y$', 'End' })
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  move(right, 0, 0)
  wait(function()
    return image(right, 1)
  end, 'top viewport')
  assert(not image(right, 82))
  move(right, 83, 0)
  vim.cmd('normal! zb')
  vim.cmd('redraw')
  wait(function()
    return image(right, 82) and not image(right, 1)
  end, 'scrolled viewport')
  curtain.disable()
  virtual_buffers(config)
  assert(#errors == 0, table.concat(errors, '\n'))
end

local ok, err = xpcall(run, debug.traceback)
api.nvim_exec_autocmds('VimLeavePre', {})
vim.fn.delete(root, 'rf')
assert(ok, err)
print('curtain: graphical client and split-window checks passed')
