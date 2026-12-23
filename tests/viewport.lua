local e = dofile('tests/helpers/editor.lua')
local api = vim.api

-- Let the editor react to the changed screen before inspecting it again.
local function redraw()
  vim.cmd.redraw()
  local done = false
  vim.schedule(function()
    done = true
  end)
  e.wait(function()
    return done
  end, 'redraw')
end

local function rendered(fragment)
  local text, images
  e.wait(function()
    text, images = e.screen()
    return text:find(fragment, 1, true)
  end, 'expected ' .. fragment)
  return images
end

-- Don't move the cursor to check it: that can repair a broken viewport.
-- A preview may sit on either side, but never on the source row itself.
local function check_edit(position, source, preview, neighbor)
  local function check()
    local text, images = e.screen()
    local cursor = api.nvim_win_get_cursor(0)
    assert(vim.deep_equal(cursor, position), 'rendering moved the cursor')
    local row = vim.fn.screenpos(0, cursor[1], cursor[2] + 1).row
    assert(row > 0, 'editing position scrolled off screen')
    assert(text:gsub('|', ''):find(source, 1, true), 'missing source: ' .. text)
    local found, inline
    for _, image in ipairs(images) do
      if image.row == row then
        inline = image.png
      elseif image.png == preview then
        found = true
      end
    end
    assert(found, 'missing or incorrect preview: ' .. text)
    assert(not neighbor or inline == neighbor, 'missing or incorrect neighbor: ' .. text)
  end
  check()
  redraw()
  check()
end

e.run(function()
  e.setup()
  vim.o.columns, vim.o.lines = 40, 14
  local height = api.nvim_win_get_height(0)
  local width = api.nvim_win_get_width(0)
  local row = height - 1
  local function bottom(source, display)
    local lines = {}
    for i = 1, row - 1 do
      lines[i] = i == 4 and display or 'line ' .. i
    end
    lines[row] = source
    e.document(lines)
  end

  -- Growing the preview while typing can displace even an unwrapped line.
  bottom('$a$')
  e.move(row, 1)
  rendered('[img]')
  local position = api.nvim_win_get_cursor(0)
  api.nvim_buf_set_text(0, row - 1, 2, row - 1, 2, { '/b' })
  local full = rendered('[img]|[img]')
  check_edit(position, '$a/b$', full[1].png)

  -- Scroll one row of the preview off the top and back. It should scroll
  -- with the source rather than jump to the other side.
  local scroll = vim.fn.screenpos(0, row, 1).row - #full
  vim.cmd('normal! ' .. scroll .. vim.keycode('<C-e>'))
  redraw()
  local partial, clipped = e.screen()
  assert(#clipped == #full - 1 and partial:find('[img]|$a/b$', 1, true), partial)
  vim.cmd('normal! ' .. vim.keycode('<C-y>'))
  redraw()
  local _, restored = e.screen()
  assert(#restored == #full and restored[1].png == full[1].png, 'expected the full preview back')

  -- An unrelated display grows while the same equation remains active.
  bottom('$a$', '$ x $')
  e.move(row, 1)
  local original
  e.wait(function()
    local text
    text, original = e.screen()
    return #original == 2 and text:find('$a$', 1, true)
  end, 'display and active preview')
  position = api.nvim_win_get_cursor(0)
  api.nvim_buf_set_lines(0, 3, 4, false, { '$ a/b $' })
  rendered('[img]|[img]')
  check_edit(position, '$a$', original[2].png)

  -- Entering a display expands its concealed source to two rows.
  local display = '$ frac(1 + 2 + 3 + 4 + 5, a + b + c + d+e) $'
  bottom(display)
  local equation = rendered('[img]')
  e.move(row, 1)
  check_edit({ row, 1 }, display, equation[1].png)

  -- Distinguish the active preview from the inline image beside its source.
  local wrapped = '$x$ and $y$ ' .. ('a'):rep(width)
  bottom(wrapped)
  local pair = rendered('[img] and [img]')
  e.move(row, 1)
  check_edit({ row, 1 }, '$x$ and [img]', pair[1].png, pair[2].png)

  -- Only the first wrap enters the bottom of the window on this scroll.
  local lines = { ('t'):rep(width * 2) }
  for i = 2, height - 1 do
    lines[i] = 'text'
  end
  lines[height] = wrapped
  e.document(lines)
  vim.wo.smoothscroll = true
  e.move(2)
  vim.cmd('normal! ' .. vim.keycode('<C-e>'))
  rendered('[img] and [img]')

  -- Neither delimiter is visible. The preview follows the editing line.
  local block = { '$' }
  for i = 1, height * 2 do
    block[#block + 1] = i .. ' +'
  end
  vim.list_extend(block, { 'a/b', '$' })
  e.document(block)
  e.move(height)
  rendered('[img]')
  e.move(height + 2)
  redraw()
  local text = e.screen()
  local source = block[height + 2]
  assert(text:find('[img]|' .. source, 1, true) or text:find(source .. '|[img]', 1, true), text)
end)
