-- Installation failures should not spawn jobs or retry on unrelated events.
vim.opt.runtimepath:prepend(vim.fn.getcwd())
local api = vim.api
local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
vim.env.XDG_CACHE_HOME = root
local curtain = require('curtain')
local service = require('curtain.service')
local binary = vim.fs.abspath(vim.env.CURTAIN_SERVICE or service.default)
service.default = root .. '/missing'
require('curtain.terminal').check = function()
  return 'supported', 'Test terminal'
end
local jobs, warnings = 0, {}
local start = vim.fn.jobstart
vim.fn.jobstart = function(...)
  jobs = jobs + 1
  return start(...)
end
---@diagnostic disable-next-line: duplicate-set-field
vim.notify = function(message)
  warnings[#warnings + 1] = message
end
local rendered = false
---@diagnostic disable-next-line: duplicate-set-field
api.nvim_ui_send = function(batch)
  rendered = rendered or batch:find('a=t', 1, true) ~= nil
end

local function run()
  vim.bo.filetype = 'typst'
  api.nvim_buf_set_lines(0, 0, -1, false, { 'Heading', '$x$' })
  curtain.setup()
  assert(
    #warnings == 1 and warnings[1]:find('cargo build --manifest-path service/Cargo.toml --release --locked', 1, true)
  )
  assert(not warnings[1]:find('retry'))
  local custom = root .. '/custom'
  vim.fn.writefile({}, custom)
  curtain.setup({ service = custom, offline = true })
  assert(#warnings == 2 and warnings[2]:find(custom, 1, true) and warnings[2]:find('permissions'))
  assert(not warnings[2]:find('cargo'))
  api.nvim_exec_autocmds('FocusGained', { group = 'Curtain' })
  api.nvim_exec_autocmds('BufWritePost', { group = 'Curtain' })
  assert(jobs == 0 and #warnings == 2)
  vim.fn.delete(custom)
  assert(vim.uv.fs_symlink(binary, custom))
  curtain.rerender()
  assert(vim.wait(5000, function()
    return rendered or #warnings > 2
  end, 5))
  assert(rendered and jobs == 1 and #warnings == 2, vim.inspect(warnings))
end

local ok, err = xpcall(run, debug.traceback)
api.nvim_exec_autocmds('VimLeavePre', { group = 'Curtain' })
vim.fn.delete(root, 'rf')
assert(ok, err)
print('curtain: startup diagnostics and manual recovery passed')
