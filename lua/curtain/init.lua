local api = vim.api
local Session = require('curtain.session')
local M = {}

---@class curtain.Config
---@field service? string Path to the local curtain-service executable
---@field auto_attach? boolean
---@field offline? boolean Disable package downloads
---@field inputs? table<string,string> String-valued sys.inputs
---@field root? fun(buf:integer, path:string):string? Resolve absolute project root
---@field size_pt? integer Editor math baseline in points (default 11)

local plugin = vim.fs.abspath(vim.fs.dirname(debug.getinfo(1, 'S').source:sub(2)) .. '/../..')
local provider = api.nvim_create_namespace('curtain.redraw')
local session ---@type curtain.Session?
local disabled = {}

local function eligible(buf)
  -- Unicode placeholders encode an image ID in the exact RGB foreground.
  -- A remote terminal also cannot read the local file-backed assets.
  return vim.o.termguicolors
    and not vim.env.TMUX
    and not vim.env.SSH_TTY
    and api.nvim_buf_is_loaded(buf)
    and vim.bo[buf].buftype == ''
    and vim.bo[buf].filetype == 'typst'
    and not api.nvim_buf_get_name(buf):match('^%a[%w+.-]*://')
end

local function current(buf)
  return (buf and buf ~= 0) and buf or api.nvim_get_current_buf()
end

---@param buf? integer Defaults to the current buffer
function M.enable(buf)
  buf = current(buf)
  if session and eligible(buf) then
    disabled[buf] = nil
    session:attach(buf)
  end
end

---@param buf? integer
function M.disable(buf)
  buf = current(buf)
  if session then
    disabled[buf] = true
    session:detach(buf)
  end
end

---@param buf? integer
function M.toggle(buf)
  buf = current(buf)
  if session and session.docs[buf] then
    M.disable(buf)
  else
    M.enable(buf)
  end
end

function M.rerender()
  if session then
    session:refresh(false)
  end
end

local function configure(opts)
  local config = vim.tbl_extend('force', {
    auto_attach = true,
    offline = false,
    inputs = vim.empty_dict(),
    service = vim.fs.joinpath(vim.fs.normalize(plugin), 'service', 'target', 'release', 'curtain-service'),
  }, opts or {})
  vim.validate('auto_attach', config.auto_attach, 'boolean')
  vim.validate('offline', config.offline, 'boolean')
  vim.validate('inputs', config.inputs, 'table')
  vim.validate('service', config.service, 'string')
  vim.validate('root', config.root, 'function', true)
  vim.validate('size_pt', config.size_pt, function(n)
    return type(n) == 'number' and n >= 1 and n <= 256 and n % 1 == 0
  end, true)
  for key, value in pairs(config.inputs) do
    assert(type(key) == 'string' and type(value) == 'string', 'curtain: inputs must map strings to strings')
  end
  if not next(config.inputs) then
    config.inputs = vim.empty_dict()
  end
  return config
end

---@param opts? curtain.Config
function M.setup(opts)
  assert(
    vim.fn.has('nvim-0.13') == 1 and api.nvim__ns_set and api.nvim_ui_send,
    'curtain requires Neovim 0.13+ with scoped namespaces and UI send'
  )
  local config = configure(opts)
  if session then
    session:stop()
  end
  disabled = {}
  local s = Session.new(config)
  session = s
  local group = api.nvim_create_augroup('Curtain', { clear = true })
  local function on(events, callback)
    api.nvim_create_autocmd(events, { group = group, callback = callback })
  end
  local function sync(buf)
    if not eligible(buf) then
      s:detach(buf)
    elseif config.auto_attach and not disabled[buf] then
      s:attach(buf)
    end
  end

  local function sync_all()
    for _, buf in ipairs(api.nvim_list_bufs()) do
      sync(buf)
    end
  end
  on('UIEnter', sync_all)
  api.nvim_create_autocmd('OptionSet', { group = group, pattern = 'termguicolors', callback = sync_all })
  on({ 'FileType', 'BufWinEnter', 'BufEnter' }, function(ev)
    sync(ev.buf)
    s:schedule()
  end)
  on('BufFilePost', function(ev)
    if s.docs[ev.buf] then
      s:detach(ev.buf)
      s:attach(ev.buf)
    end
  end)
  on({ 'BufUnload', 'BufWipeout' }, function(ev)
    s:detach(ev.buf)
    disabled[ev.buf] = nil
  end)
  on({ 'BufLeave', 'BufWinLeave' }, function(ev)
    local win = api.nvim_get_current_win()
    if s.view.windows[win] and s.view.windows[win].buf == ev.buf then
      s.view:release(win)
    end
    s:schedule()
  end)
  on({ 'WinEnter', 'WinClosed', 'WinScrolled', 'WinResized', 'TabEnter' }, function()
    s:schedule()
  end)
  on({ 'CursorMoved', 'CursorMovedI', 'ModeChanged' }, function(ev)
    if s.docs[ev.buf] then
      s:present()
    end
  end)
  on({ 'FocusGained', 'BufWritePost' }, function()
    s:refresh(false)
  end)
  on('ColorScheme', function()
    s:refresh(true)
  end)
  on({ 'VimResume', 'VimResized' }, function()
    s.view:reset()
    s:schedule()
  end)
  on('VimLeavePre', function()
    s:stop()
  end)

  -- Some fold changes trigger neither a cursor move nor WinScrolled. Observe
  -- the redraw, but do all reconciliation outside the decoration provider.
  api.nvim_set_decoration_provider(provider, {
    on_win = function(_, _, buf)
      if s.docs[buf] then
        s:schedule()
      end
      return false
    end,
  })
  for _, name in ipairs({ 'Enable', 'Disable', 'Toggle', 'Rerender' }) do
    api.nvim_create_user_command('Curtain' .. name, function()
      M[name:lower()]()
    end, { force = true })
  end
  sync_all()
end

return M
