local e = dofile('tests/helpers/editor.lua')
local api = vim.api

e.run(function(curtain)
  e.setup()
  e.document({ 'α $x$ and $y$', 'End' })
  local rendered = 'α [img] and [img]|End'
  local original = e.expect(rendered)
  vim.cmd.vsplit()
  local other = vim.fn.win_getid(vim.fn.winnr('#'))
  e.move(1, #'α ') -- opening delimiter
  local editing = 'α $x$ and [img]|[img]|End'
  assert(e.expect(editing)[2].png == original[1].png)
  e.move(1, #'α $x') -- closing delimiter
  e.expect(editing)
  e.expect(rendered, other)
  e.move(1, #'α $x$')
  e.expect(rendered)

  for _, mode in ipairs({ 'v', 'v<C-g>' }) do
    vim.cmd('normal! ' .. vim.keycode('0' .. mode))
    e.move(1, #'α $x$ ')
    e.expect('α $x$ and [img]|End')
    e.move(1, #'α $x$ and $')
    e.expect('α $x$ and $y$|End')
    e.expect(rendered, other)
    vim.cmd('normal! ' .. vim.keycode('<Esc>'))
  end
  vim.wo.conceallevel = 1
  curtain.disable()
  e.expect('α $x$ and $y$|End')
  e.expect('α $x$ and $y$|End', other)
  assert(vim.wo.conceallevel == 1 and vim.wo[other].conceallevel == 0)
  vim.cmd.only()

  -- Compare the preview after a burst of edits with an independently rendered
  -- reference, not just the presence of an image.
  e.document({ '$x$', '$y$' })
  local initial = e.expect('$x$|[img]|[img]')
  local x, y = initial[1].png, initial[2].png
  assert(x ~= y)
  local function edit(text)
    api.nvim_buf_set_lines(0, 0, 1, false, { text })
  end
  edit('$x^$')
  -- A newly rendered neighbor confirms that the broken edit was processed.
  api.nvim_buf_set_lines(0, 1, 2, false, { '$z$' })
  e.wait(function()
    local text, images = e.screen()
    return text == '$x^$|[img]|[img]' and images[2].png ~= y
  end, 'neighbor after syntax error')
  assert(e.expect('$x^$|[img]|[img]')[1].png == x)
  edit('$z$')
  edit('$y$')
  e.wait(function()
    local text, images = e.screen()
    return text == '$y$|[img]|[img]' and images[1].png == y
  end, 'latest preview')
  edit('removed')
  e.expect('removed|[img]')
end)
