-- Exercise the real service; delay one cursor reply across a cursor move.
local e = dofile('tests/helpers/editor.lua')
local api = vim.api
local Client = require('curtain.client')
local start = Client.start
local delay, delayed
Client.start = function(argv, receive, fail)
  return start(argv, function(event)
    if delay and event.cursor then
      delayed = function()
        receive(event)
      end
    else
      receive(event)
    end
  end, fail)
end

local function expect_preview(line, expected)
  e.wait(function()
    local text, images = e.screen()
    return text == 'head|[img]|' .. line .. '|end' and images[1].png == expected
  end, 'preview of ' .. line)
end

e.run(function()
  e.setup()
  -- An independently styled equation gives a reference for the configured
  -- color, not merely evidence that the renderer emitted a different PNG.
  local style = '#set text(fill: rgb("ff0000"))'
  e.document({ style, '$x$', 'end' })
  local red = e.expect(style .. '|[img]|end')[1].png
  e.document({ 'head', '$x$', 'end' })
  local plain = e.expect('head|[img]|end')[1].png
  assert(plain ~= red)
  e.move(2, 1)
  expect_preview('$x$', plain)

  api.nvim_set_hl(0, 'CurtainPreviewHighlight', { fg = '#ff0000' })
  e.setup({ preview_highlight = true })
  expect_preview('$x$', red)
  vim.cmd.vsplit()
  local other = vim.fn.win_getid(vim.fn.winnr('#'))
  e.move(2, 1)
  expect_preview('$x$', red)
  assert(e.expect('head|[img]|end', other)[1].png == plain)

  -- On the closing dollar only Insert and Replace use the preceding x.
  for _, key in ipairs({ 'i', 'R' }) do
    e.move(2, 2)
    expect_preview('$x$', plain)
    local checked = false
    vim.keymap.set('i', '<F3>', function()
      api.nvim_exec_autocmds('CursorMovedI', {})
      expect_preview('$x$', red)
      checked = true
    end, { buffer = true })
    api.nvim_feedkeys(vim.keycode(key .. '<F3><Esc>'), 'mx', false)
    assert(checked)
  end

  e.move(2, 0)
  expect_preview('$x$', plain)
  delay = true
  e.move(2, 1)
  e.wait(function()
    return delayed ~= nil
  end, 'delayed cursor reply')
  expect_preview('$x$', plain)
  e.move(2, 2)
  delay = false
  delayed()
  e.move(2, 2)
  expect_preview('$x$', plain)

  e.move(2, 1)
  expect_preview('$x$', red)
  api.nvim_buf_set_text(0, 1, 2, 1, 2, { '^' })
  expect_preview('$x^$', plain)
  e.move(3)
  e.expect('head|$x^$|end')
end)
