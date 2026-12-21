local api = vim.api
local M = {}

---@alias curtain.TerminalStatus 'supported'|'unsupported'|'unknown'|'pending'
---@class curtain.Probe
---@field status curtain.TerminalStatus
---@field detail string
---@field changed? fun()

---@type table<integer, curtain.Probe>
local probes = {}

function M.requirement_error()
  if vim.fn.has('nvim-0.13') == 0 then
    return 'curtain requires Neovim 0.13+'
  end
  if not (api.nvim__ns_set and api.nvim_ui_send and vim.tty and vim.tty.request) then
    return 'curtain requires nvim__ns_set, nvim_ui_send and vim.tty.request'
  end
end

---@return string? multiplexer, string? remote
function M.environment()
  local env = vim.env
  local mux, remote
  if env.TMUX then
    mux = 'tmux'
  elseif env.ZELLIJ or env.ZELLIJ_SESSION_NAME then
    mux = 'Zellij'
  elseif env.STY then
    mux = 'GNU screen'
  end
  if env.MOSH_IP or env.MOSH_PORT then
    remote = 'mosh'
  elseif env.SSH_TTY or env.SSH_CONNECTION or env.SSH_CLIENT then
    remote = 'SSH'
  end
  return mux, remote
end

local function excluded()
  local mux, remote = M.environment()
  if vim.fn.has('win32') == 1 then
    return 'Windows is not supported'
  elseif not vim.o.termguicolors then
    return 'termguicolors is disabled'
  elseif mux or remote then
    return 'Inside ' .. (mux or remote)
  elseif vim.env.TERM_PROGRAM == 'Apple_Terminal' then
    -- Terminal.app echoes unknown APC sequences instead of ignoring them.
    return 'Apple Terminal does not support Kitty graphics'
  end
end

---@param chan integer
---@return curtain.Probe
local function probe(chan)
  ---@type curtain.Probe
  local result = { status = 'pending', detail = 'Waiting for a Kitty graphics response' }
  probes[chan] = result
  local id = tostring(vim.uv.hrtime() % 0x7fffffff + 1)
  ---@param status curtain.TerminalStatus
  local function finish(status, detail)
    if probes[chan] == result and result.status == 'pending' then
      result.status, result.detail = status, detail
      if result.changed then
        vim.schedule(result.changed)
        result.changed = nil
      end
    end
    return true
  end

  -- DA1 has no request ID and may answer another probe (e.g. Neovim's
  -- OSC 52 check). Give the matching graphics reply until the deadline.
  local saw_da1 = false
  local query = ('\27_Gi=%s,a=q,t=d,f=24,s=1,v=1;AAAA\27\\\27[c'):format(id)
  vim.tty.request(query, {
    chan = chan,
    timeout = 500,
    on_timeout = function()
      if saw_da1 then
        finish('unsupported', 'Terminal answered DA1 but not the Kitty graphics query')
      else
        finish('unknown', 'No terminal response; allowing rendering')
      end
    end,
  }, function(response)
    local fields, status = response:match('^\27_G([^;]+);(.*)$')
    if fields and (',' .. fields .. ','):find(',i=' .. id .. ',', 1, true) then
      if status == 'OK' then
        return finish('supported', 'Kitty graphics protocol detected')
      end
      return finish('unsupported', 'Kitty graphics query rejected: ' .. status)
    elseif response:match('^\27%[%?[%d;]+c$') then
      saw_da1 = true
    end
  end)
  return result
end

---Recheck when the attached UIs or true-color setting change. Graphics writes
---are broadcast, so each attached terminal must be able to show the same grid.
---@param changed? fun() Called outside TermResponse when a pending result changes
---@return curtain.TerminalStatus, string
function M.check(changed)
  local attached = {}
  for _, ui in ipairs(api.nvim_list_uis()) do
    if ui.stdout_tty then
      attached[ui.chan] = true
    end
  end
  for chan in pairs(probes) do
    if not attached[chan] then
      probes[chan] = nil
    end
  end
  local reason = excluded()
  if reason or not next(attached) then
    return 'unsupported', reason or 'No terminal UI attached'
  end
  local status, detail = 'supported', 'Kitty graphics protocol detected'
  for chan in pairs(attached) do
    local result = probes[chan] or probe(chan)
    if result.status == 'unsupported' then
      return result.status, result.detail
    elseif result.status == 'pending' then
      result.changed = changed or result.changed
      status, detail = result.status, result.detail
    elseif result.status == 'unknown' and status ~= 'pending' then
      status, detail = result.status, result.detail
    end
  end
  return status, detail
end

return M
