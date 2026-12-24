local e = dofile('tests/helpers/editor.lua')
local api = vim.api
local binary = vim.fs.abspath(vim.env.CURTAIN_SERVICE or require('curtain.service').resolve())
local custom = e.root .. '/service'

local function job()
  for _, channel in ipairs(api.nvim_list_chans()) do
    if channel.argv and channel.argv[1] == custom then
      return channel.id
    end
  end
end

e.run(function(curtain, warnings)
  local file = e.root .. '/main.typ'
  vim.fn.writefile({ 'Heading', '$x$' }, file)
  vim.cmd.edit(file)
  e.setup({ service = custom })
  assert(e.screen() == 'Heading|$x$')
  assert(table.remove(warnings, 1):find(custom, 1, true))

  vim.fn.writefile({ '#!/bin/sh', 'read -r request', [[echo '{"v":1,"event":"ready","id":null}']] }, custom)
  assert(vim.fn.setfperm(custom, 'rwx------') == 1)
  curtain.rerender()
  assert(vim.wait(5000, function()
    return #warnings > 0
  end))
  local message = table.remove(warnings, 1)
  assert(message:find('v1') and message:lower():find('rebuild'), message)
  assert(e.screen() == 'Heading|$x$')
  vim.fn.delete(custom)
  assert(vim.uv.fs_symlink(binary, custom))
  curtain.rerender()
  local disk = e.expect('Heading|[img]')[1].png

  api.nvim_buf_set_lines(0, 1, 2, false, { '$y$' })
  local edited = e.expect('Heading|[img]')[1].png
  assert(edited ~= disk)
  local first = assert(job())
  vim.fn.jobstop(first)
  e.wait(function()
    return job() and job() ~= first
  end, 'renderer restart')
  assert(e.expect('Heading|[img]')[1].png == edited, 'lost unsaved edit after restart')
end)
