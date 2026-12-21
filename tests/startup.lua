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
---@diagnostic disable-next-line: duplicate-set-field
require('curtain.terminal').check = function()
  return 'supported', 'Test terminal'
end
local jobs, warnings = 0, {}
local start = vim.fn.jobstart
---@diagnostic disable-next-line: duplicate-set-field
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
  -- An executable v1 peer is just as deterministic as a missing binary.
  vim.fn.writefile({ '#!/bin/sh', 'read -r request', [[echo '{"v":1,"event":"ready","id":null}']] }, custom)
  assert(vim.fn.setfperm(custom, 'rwx------') == 1)
  curtain.rerender()
  assert(vim.wait(5000, function()
    return #warnings == 3
  end, 5))
  assert(warnings[3]:find('expected v2, got v1') and warnings[3]:find('Rebuild'), warnings[3])
  api.nvim_exec_autocmds('FocusGained', { group = 'Curtain' })
  assert(jobs == 1)
  vim.fn.delete(custom)
  assert(vim.uv.fs_symlink(binary, custom))
  curtain.rerender()
  assert(vim.wait(5000, function()
    return rendered or #warnings > 3
  end, 5))
  assert(rendered and jobs == 2 and #warnings == 3, vim.inspect(warnings))
end

local ok, err = xpcall(run, debug.traceback)
api.nvim_exec_autocmds('VimLeavePre', { group = 'Curtain' })
vim.fn.delete(root, 'rf')
assert(ok, err)
print('curtain: startup diagnostics and manual recovery passed')
