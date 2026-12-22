local e = dofile('tests/helpers/editor.lua')
local api = vim.api

e.run(function()
  -- An earlier ModeChanged handler can redraw and wait for input. Inspect
  -- the grid before it returns, without forcing a redraw via e.screen().
  local cell
  api.nvim_create_autocmd('ModeChanged', {
    pattern = 'n:V',
    once = true,
    callback = function()
      api.nvim__redraw({ valid = true, flush = true })
      vim.schedule(function()
        cell = api.nvim__inspect_cell(1, 0, 2)[1]
      end)
      vim.wait(1000, function()
        return cell ~= nil
      end)
    end,
  })
  e.setup()
  e.document({ 'a $x$' })
  e.expect('a [img]')
  vim.cmd('normal! V')
  assert(cell == '$', 'selection must reveal source while an earlier autocmd waits')
  vim.cmd('normal! ' .. vim.keycode('<Esc>'))
  e.expect('a [img]')

  e.document({ 'Start', 'β $mat(a,b;c,d;e,f)$ tail', 'Before $', 'x + y', '$ <eq>', 'a $ x $ b', 'End' })
  local plain = 'Start|β [img] tail|Before|[img]|<eq>|a $ x $ b|End'
  e.expect(plain)
  e.move(2, #'β ')
  e.wait(function()
    local screen = e.screen()
    return screen:find('β $mat(a,b;c,d;e,f)$ tail|[img]|[img]', 1, true)
  end, 'tall preview below the source')
  e.move(1)
  e.expect(plain)
  api.nvim_buf_set_text(0, 2, 0, 2, 0, { 'See ' })
  e.move(5, 2)
  vim.cmd('normal! C<sum>')
  e.expect('Start|β [img] tail|See Before|[img]|<sum>|a $ x $ b|End')
  local cursor = api.nvim_win_get_cursor(0)
  local position = vim.fn.screenpos(0, cursor[1], cursor[2] + 1)
  assert(position.row > 0 and position.row + 1 == vim.fn.screenpos(0, 6, 1).row, 'cursor left the label')
  e.move(1)
  vim.cmd('3,5fold')
  e.wait(function()
    local text, images = e.screen()
    return #images == 1 and text:find('End', 1, true)
  end, 'folded display')
  vim.cmd('normal! zR')
  e.expect('Start|β [img] tail|See Before|[img]|<sum>|a $ x $ b|End')

  e.document({ '#set math.equation(numbering: "(1)")', '$ x + y $', 'End' })
  local numbered = '#set math.equation(numbering: "(1)")|[img]|End'
  local image = e.expect(numbered)[1]
  assert(math.abs(image.width - 100) <= 1)
  assert(math.abs(2 * (image.col - 1) + image.width - api.nvim_win_get_width(0)) <= 1)
  vim.cmd.vsplit()
  vim.cmd('vertical resize 45')
  e.wait(function()
    local _, images = e.screen()
    return images[1] and images[1].width <= api.nvim_win_get_width(0) and images[1].png ~= image.png
  end, 'numbered display refits narrow split')
  vim.cmd.only()

  -- Break evaluation between two existing images. The unreached equation
  -- must return to source, while the first remains available.
  e.document({ 'Heading', '$x$', '', '$y$' })
  e.expect('Heading|[img]||[img]')
  api.nvim_buf_set_lines(0, 2, 3, false, { '#missing' })
  e.expect('Heading|[img]|#missing|$y$')

  local lines = { 'Start', 'Top $x$' }
  for _ = 1, vim.o.lines do
    table.insert(lines, 'text')
  end
  vim.list_extend(lines, { 'Bottom $y$', 'End' })
  e.document(lines)
  e.wait(function()
    return e.screen():find('Top [img]', 1, true)
  end, 'top viewport')
  e.move(#lines)
  vim.cmd('normal! zb')
  e.wait(function()
    return e.screen():find('Bottom [img]', 1, true)
  end, 'scrolled viewport')

  e.setup({ recovery = 'best_effort' })
  e.document({ 'Start', '$Au$ $x$ $Av$', '$x^$ $y$ $Aw$', '$z$' })
  e.expect('Start|$Au$ [img] $Av$|$x^$ [img] $Aw$|[img]')

  -- While the last equation is unfinished, earlier images must still update.
  e.document({ '#let k = 42', '#missing', '$#k$' })
  local before = e.expect('#let k = 42|#missing|[img]')[1].png
  api.nvim_buf_set_lines(0, -1, -1, false, { '$x' })
  api.nvim_buf_set_lines(0, 0, 1, false, { '#let k = 99' })
  e.wait(function()
    local screen, images = e.screen()
    return screen == '#let k = 99|#missing|[img]|$x' and images[1].png ~= before
  end, 'recovered equation follows binding edits')
  api.nvim_buf_set_lines(0, -2, -1, false, { '$x$' })
  e.expect('#let k = 99|#missing|[img]|[img]')
end)
