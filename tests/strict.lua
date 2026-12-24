local e = dofile('tests/helpers/editor.lua')
local api = vim.api
local Session = require('curtain.session')

e.run(function(curtain)
  -- An unchanged screen is also the expected result while IPC is pending.
  -- Wait for the actual demand to finish before checking retained images.
  local session
  local new = Session.new
  function Session.new(config)
    session = new(config)
    return session
  end
  e.setup()
  Session.new = new
  local function settle()
    e.wait(function()
      return not next(session.pending) and not session.scheduled
    end, 'strict rendering settled')
  end

  e.document({ '$x$ and $y$', 'End' })
  e.move(1, 1)
  local y = e.expect('$x$ and [img]|[img]|End')[1].png
  vim.cmd.vsplit()
  local other = vim.fn.win_getid(vim.fn.winnr('#'))
  e.expect('[img] and [img]|End', other)
  vim.cmd('normal! rs')
  vim.cmd('normal! ai') -- another splice before the replacement index arrives
  settle()
  assert(e.expect('$si$ and [img]|[img]|End')[1].png == y)
  e.expect('$si$ and [img]|End', other)
  vim.cmd('normal! an')
  settle()
  e.expect('$sin$ and [img]|[img]|End')
  e.expect('[img] and [img]|End', other)
  api.nvim_buf_set_text(0, 0, 1, 0, 4, { 'x^' }) -- incomplete preview anchor
  e.move(1, 1)
  settle()
  e.expect('$x^$ and [img]|[img]|End')
  api.nvim_buf_set_text(0, 0, 1, 0, 3, { 'si' })
  settle()
  e.expect('$si$ and [img]|[img]|End')
  e.move(2)
  e.expect('$si$ and $y$|End')
  e.expect('$si$ and $y$|End', other)
  vim.cmd.only()

  -- A newer edit can overtake the revalidation reply. It still must not
  -- preserve an image from before the dependency check.
  e.move(1, 1)
  api.nvim_buf_set_text(0, 0, 1, 0, 3, { 'x' })
  e.expect('$x$ and [img]|[img]|End')
  curtain.rerender()
  api.nvim_buf_set_text(0, 0, 1, 0, 2, { 'si' })
  e.expect('$si$ and $y$|[img]|End')

  -- Earlier equations can be traced, but a trace loses the show rule.
  local style = '#show math.equation: set text(fill: red)'
  e.document({ style, '$y$ and $x$' })
  e.move(2, 9)
  local red = e.expect(style .. '|[img]|[img] and $x$')[2].png
  api.nvim_buf_set_text(0, 1, 9, 1, 10, { 'si' })
  settle()
  local invalid = style .. '|[img]|[img] and $si$'
  assert(e.expect(invalid)[2].png == red)
  curtain.rerender()
  e.wait(function()
    local text, images = e.screen()
    return text == invalid and images[2].png ~= red
  end, 'revalidation allows strict trace fallback')

  -- Successful compilation is authoritative even when the active equation
  -- has no capture. Hiding it removes its state update from the document.
  local state = '#let col = state("c", red)'
  local rule = '#show math.equation: it => if not repr(it.body).contains("hide") { it }'
  local first = '$#col.update(blue) x$'
  e.document({ state, rule, first .. ' and $#context text(fill: col.get())[y]$' })
  e.move(3, 1)
  local prefix = state .. '|' .. rule .. '|[img]|'
  local blue = e.expect(prefix .. first .. ' and [img]')[2].png
  api.nvim_buf_set_text(0, 2, 1, 2, #first - 1, { '"hide"' })
  settle()
  assert(e.expect(prefix .. '$"hide"$ and [img]')[2].png ~= blue)
end)
