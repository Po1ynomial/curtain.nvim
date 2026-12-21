vim.opt.runtimepath:prepend(vim.fn.getcwd())
local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
vim.env.XDG_CACHE_HOME = root
vim.o.termguicolors = true
local service = require('curtain.service')
local cache = service.cache_dir()
local binary = vim.fs.abspath(vim.env.CURTAIN_SERVICE or service.default)
service.default = binary

local function report()
  vim.cmd('checkhealth curtain')
  local text
  assert(
    vim.wait(5000, function()
      text = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n')
      return text:find('Service ~', 1, true) ~= nil or text:find('ERROR', 1, true) ~= nil
    end, 10),
    text
  )
  vim.cmd('bwipeout!')
  return text
end

local function run()
  -- Health should work before setup without attaching or touching the real cache.
  local text = report()
  assert(text:find('protocol v2') and text:find(binary, 1, true), text)
  assert(text:find(cache, 1, true) and not vim.uv.fs_stat(cache), text)
  assert(text:find('Rendering disabled') and text:find('Terminal UIs: 0'), text)
  assert(not package.loaded.curtain)

  local curtain = require('curtain')
  vim.env.TMUX = 'test'
  local custom = root .. '/custom service'
  curtain.setup({ service = custom })
  vim.fn.mkdir(vim.fs.dirname(cache), 'p')
  vim.fn.writefile({}, cache)
  text = report()
  assert(text:find('Multiplexer: tmux') and text:find('Cannot write cache directory'), text)
  assert(text:find(custom, 1, true) and text:find('not executable'), text)
  vim.fn.delete(cache)

  vim.fn.writefile({ '#!/bin/sh', 'read -r request', [[echo '{"v":1,"event":"ready","id":null}']] }, custom)
  assert(vim.fn.setfperm(custom, 'rwx------') == 1)
  text = report()
  assert(text:find('expected v2, got v1'), text)
  vim.fn.writefile({ '#!/bin/sh', 'exec sleep 10' }, custom)
  text = report()
  assert(text:find('did not complete'), text)
  vim.fn.delete(custom)
  assert(vim.uv.fs_symlink(binary, custom))
  text = report()
  assert(text:find(custom, 1, true) and text:find('protocol v2'), text)
end

local ok, err = xpcall(run, debug.traceback)
vim.fn.delete(root, 'rf')
assert(ok, err)
print('curtain: health, cache and service handshake checks passed')
