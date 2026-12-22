local e = dofile('tests/helpers/editor.lua')
local api = vim.api
local root = e.root .. '/paper'
local sub = root .. '/chapters'
vim.fn.mkdir(sub .. '/.git', 'p')
vim.fn.writefile({}, root .. '/typst.toml')
local defs = root .. '/defs.typ'
vim.fn.writefile({ '#let k = 1' }, defs)
local source = { '#import "/defs.typ": k', '$#k$' }
local rendered = source[1] .. '|[img]'

e.run(function(curtain)
  -- First :write changes document identity but preserves a manual enable.
  local paths = {}
  local function record_path(_, path)
    paths[#paths + 1] = path or ''
  end
  e.setup({ auto_attach = false, root = record_path })
  local draft = e.document({ 'Draft', '$x$' })
  curtain.enable()
  e.expect('Draft|[img]')
  vim.cmd('silent write ' .. vim.fn.fnameescape(sub .. '/draft.typ'))
  assert(#paths == 2 and paths[1] == '' and paths[2] == api.nvim_buf_get_name(draft))
  e.expect('Draft|[img]')
  vim.cmd('silent write')
  vim.cmd('silent write ' .. vim.fn.fnameescape(sub .. '/copy.typ'))
  assert(#paths == 2, 'ordinary writes and copies must not reopen the document')
  api.nvim_buf_set_lines(draft, 0, -1, false, source)
  e.expect(rendered)
  api.nvim_buf_delete(draft, { force = true })

  -- A manual disable must survive the rename even on the next BufEnter.
  paths = {}
  e.setup({ root = record_path })
  local disabled = e.document({ 'Disabled', '$x$' })
  curtain.disable()
  vim.cmd('silent write ' .. vim.fn.fnameescape(sub .. '/disabled.typ'))
  vim.cmd.enew()
  api.nvim_set_current_buf(disabled)
  assert(#paths == 1, 'first write lost the manual disable')
  api.nvim_buf_delete(disabled, { force = true })

  -- The outer Typst root takes precedence over a nearer Git repository.
  e.setup({ auto_attach = false })
  local manual = e.document({ 'Manual', '$a$' })
  vim.cmd.vsplit()
  local other = vim.fn.win_getid(vim.fn.winnr('#'))
  local main = e.document(source, sub .. '/main.typ')
  curtain.enable()
  local disk = e.expect(rendered)[1].png
  assert(e.screen(other) == 'Manual|$a$', 'auto_attach=false should leave other buffers alone')
  vim.cmd.only()
  api.nvim_buf_delete(manual, { force = true })
  local function changed(previous)
    local image
    e.wait(function()
      local text, images = e.screen()
      image = images[1]
      return text == rendered and image.png ~= previous
    end, 'imported value changed')
    return image.png
  end
  -- Change disk only after opening the virtual document. Seeing the new
  -- value proves both that rerender read the file and that it wasn't shadowed.
  local buffer = e.document({ '#let k = 1', '$#k$' }, defs, 'nofile')
  curtain.enable()
  e.expect('#let k = 1|[img]')
  api.nvim_set_current_buf(main)
  vim.fn.writefile({ '#let k = 2' }, defs)
  curtain.rerender()
  local refreshed = changed(disk)
  vim.bo[buffer].buftype = ''
  assert(changed(refreshed) == disk)
  api.nvim_buf_set_lines(buffer, 0, 1, false, { '#let k = 2' })
  assert(changed(disk) == refreshed)
  api.nvim_buf_delete(buffer, { force = true })
  api.nvim_buf_delete(main, { force = true })

  e.setup({
    root = function(_, path)
      assert(path == nil, 'virtual document has a filesystem path')
      return root
    end,
    inputs = { mode = 'editor' },
  })
  local check = '#assert(sys.inputs.mode == "editor")'
  e.document({ check, '#import "defs.typ": k', '$#k$' }, 'draft://paper')
  assert(e.expect(check .. '|#import "defs.typ": k|[img]')[1].png == refreshed)

  -- An absolute Typst length occupies fewer cells at a larger baseline.
  local sized = { 'Size', '$#box(width: 80pt)[x]$' }
  e.document(sized)
  local width = e.expect('Size|[img]')[1].width
  e.setup({ size_pt = 18 })
  assert(e.expect('Size|[img]')[1].width < width)

  -- Identical source can use different recovery policies in two buffers.
  e.setup({
    recovery = function(_, path)
      return path and 'strict' or 'best_effort'
    end,
  })
  local broken = { 'Start', '$x$', '#missing', '$y$' }
  e.document(broken, sub .. '/example.typ')
  local strict = api.nvim_get_current_win()
  vim.cmd.vsplit()
  e.document(broken)
  e.expect('Start|[img]|#missing|[img]')
  e.expect('Start|[img]|#missing|$y$', strict)
end)
