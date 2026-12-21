-- Exercise real TermResponse handlers against simulated UIs and replies.
vim.opt.runtimepath:prepend(vim.fn.getcwd())
local api = vim.api
local terminal = require('curtain.terminal')
local curtain = require('curtain')
local Session = require('curtain.session')
local uis, queries = {}, {}
local attached = false
function Session:attach()
  attached = true
end
function Session:detach()
  attached = false
end
---@diagnostic disable-next-line: duplicate-set-field
api.nvim_list_uis = function()
  return uis
end
---@diagnostic disable-next-line: duplicate-set-field
api.nvim_ui_send = function(data)
  assert(data:find('a=q', 1, true) and data:sub(-3) == '\27[c')
  queries[#queries + 1] = assert(data:match('i=(%d+)'))
end
local function reply(chan, sequence)
  api.nvim_exec_autocmds('TermResponse', { data = { chan = chan, sequence = sequence } })
end
local function ui(chan)
  uis = chan and { { chan = chan, stdout_tty = true } } or {}
  api.nvim_exec_autocmds(chan and 'UIEnter' or 'UILeave', { group = 'Curtain' })
end
local exclusions = {
  'TMUX',
  'STY',
  'ZELLIJ',
  'ZELLIJ_SESSION_NAME',
  'SSH_TTY',
  'SSH_CONNECTION',
  'SSH_CLIENT',
  'MOSH_IP',
  'MOSH_PORT',
}
for _, key in ipairs(exclusions) do
  vim.env[key] = nil
end
vim.env.TERM_PROGRAM = 'UnknownTerminal'
vim.env.TERM = 'xterm-256color'
vim.o.termguicolors = true
assert(terminal.check() == 'unsupported')
uis = { { chan = 1, stdout_tty = false } }
assert(terminal.check() == 'unsupported')
uis[1].stdout_tty = true
for _, key in ipairs(exclusions) do
  vim.env[key] = '1'
  assert(terminal.check() == 'unsupported', key)
  vim.env[key] = nil
end
vim.env.TERM_PROGRAM = 'Apple_Terminal'
assert(terminal.check() == 'unsupported')
vim.env.TERM_PROGRAM = 'UnknownTerminal'
vim.o.termguicolors = false
assert(terminal.check() == 'unsupported' and #queries == 0)
vim.o.termguicolors = true
vim.bo.filetype = 'typst'
curtain.setup({ auto_attach = false })
curtain.enable()
assert(not attached and terminal.check() == 'pending' and #queries == 1)
reply(2, '\27[?62c')
reply(1, '\27_Gi=0;OK')
-- Neovim's OSC 52 probe can elicit a DA1 reply before our graphics reply.
reply(1, '\27[?62;52c')
assert(terminal.check() == 'pending')
reply(1, '\27_Gi=' .. queries[1] .. ';OK')
reply(1, '\27[?62;52c')
assert(vim.wait(500, function()
  return attached
end, 1))
assert(terminal.check() == 'supported' and #queries == 1)
ui(nil)
assert(not attached)
ui(2)
reply(2, '\27[?62;52c')
assert(terminal.check() == 'pending' and not attached)
assert(vim.wait(1500, function()
  return terminal.check() == 'unsupported'
end, 5))
assert(not attached)
ui(3)
reply(3, '\27[?62c')
reply(3, '\27[?62c')
assert(terminal.check() == 'pending')
reply(3, '\27_Gi=' .. queries[3] .. ';EINVAL: unsupported')
local status, detail = terminal.check()
assert(status == 'unsupported' and detail:find('EINVAL') and not attached)
ui(4)
ui(5)
reply(4, '\27_Gi=' .. queries[4] .. ';OK')
assert(terminal.check() == 'pending' and not attached)
assert(vim.wait(1500, function()
  return attached
end, 5))
assert(terminal.check() == 'unknown' and #queries == 5)
ui(6)
curtain.disable()
reply(6, '\27_Gi=' .. queries[6] .. ';OK')
vim.wait(10)
assert(not attached and terminal.check() == 'supported')
print('curtain.terminal: eligibility, probing and UI lifecycle checks passed')
