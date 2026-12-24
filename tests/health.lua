vim.opt.runtimepath:prepend(vim.fn.getcwd())
local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
vim.env.XDG_CACHE_HOME = root
local service = require('curtain.service')
local cache = service.cache_dir()
service.configured = vim.env.CURTAIN_SERVICE
local binary = service.resolve(service.configured)

local function report()
  vim.cmd('checkhealth curtain')
  local text
  assert(
    vim.wait(5000, function()
      text = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n')
      return text:find('protocol v') or text:find('not executable')
    end),
    text
  )
  vim.cmd('bwipeout!')
  return text
end

local function run()
  local text = report()
  assert(text:find('protocol v4') and text:find(binary, 1, true), text)
  assert(text:find('curtain%-service %d+%.%d+%.%d+'), text)
  assert(text:find(cache, 1, true) and not vim.uv.fs_stat(cache), text)
  assert(text:find('Rendering disabled'), text)

  local custom = root .. '/missing service'
  require('curtain').setup({ service = custom })
  vim.fn.mkdir(vim.fs.dirname(cache), 'p')
  vim.fn.writefile({}, cache)
  text = report()
  assert(text:find(custom, 1, true) and text:find('not executable'), text)
  assert(text:find('Cannot write cache') and text:find(cache, 1, true), text)
end

local ok, err = xpcall(run, debug.traceback)
vim.fn.delete(root, 'rf')
assert(ok, err)
