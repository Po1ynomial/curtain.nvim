-- Drive real TermResponse handlers with simulated UIs.
vim.opt.runtimepath:prepend(vim.fn.getcwd())
local api = vim.api
local terminal = require('curtain.terminal')
local Session = require('curtain.session')
local attached, uis, queries = false, {}, {}
function Session:attach()
  attached = true
end
function Session:detach()
  attached = false
end
api.nvim_list_uis = function()
  return uis
end
api.nvim_ui_send = function(data)
  assert(data:find('a=q', 1, true) and data:sub(-3) == '\27[c')
  queries[uis[1].chan] = assert(data:match('i=(%d+)'))
end
local function reply(chan, status)
  local sequence = status and '\27_Gi=' .. queries[chan] .. ';' .. status or '\27[?62c'
  api.nvim_exec_autocmds('TermResponse', { data = { chan = chan, sequence = sequence } })
end
local function ui(chan)
  uis = chan and { { chan = chan, stdout_tty = true } } or {}
  api.nvim_exec_autocmds(chan and 'UIEnter' or 'UILeave', { group = 'Curtain' })
end
for _, key in ipairs({
  'TMUX',
  'STY',
  'ZELLIJ',
  'ZELLIJ_SESSION_NAME',
  'SSH_TTY',
  'SSH_CONNECTION',
  'SSH_CLIENT',
  'MOSH_IP',
  'MOSH_PORT',
}) do
  vim.env[key] = nil
end
vim.env.TERM_PROGRAM = 'UnknownTerminal'
vim.o.termguicolors = true
assert(terminal.check() == 'unsupported')
uis = { { chan = 1, stdout_tty = true } }
for _, key in ipairs({ 'TMUX', 'STY', 'ZELLIJ', 'SSH_TTY', 'MOSH_IP' }) do
  vim.env[key] = '1'
  assert(terminal.check() == 'unsupported', key)
  vim.env[key] = nil
end
vim.o.termguicolors = false
assert(terminal.check() == 'unsupported' and not next(queries))
vim.o.termguicolors = true
vim.bo.filetype = 'typst'
local curtain = require('curtain')
curtain.setup({ auto_attach = false })
curtain.enable()
reply(1) -- an unrelated device attributes reply may precede the graphics reply
assert(not attached)
reply(1, 'OK')
assert(vim.wait(1000, function()
  return attached
end))
ui(nil)
assert(not attached)
ui(2)
reply(2)
assert(vim.wait(1500, function()
  return terminal.check() == 'unsupported'
end))
assert(not attached)
ui(3)
reply(3, 'EINVAL: unsupported')
assert(terminal.check() == 'unsupported' and not attached)
ui(4)
ui(5)
reply(4, 'OK') -- stale reply must not authorize the new UI
assert(terminal.check() == 'pending' and not attached)
assert(
  vim.wait(1500, function()
    return attached
  end),
  'silent terminal should allow rendering'
)
