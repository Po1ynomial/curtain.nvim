local api = vim.api
local M = {}

---@alias curtain.TerminalStatus 'supported'|'unsupported'|'unknown'|'pending'
---@class curtain.Probe
---@field status curtain.TerminalStatus
---@field detail string
---@field changed? fun()

---@type table<integer, curtain.Probe>
local probes = {}

local function excluded()
  local env = vim.env
  if vim.fn.has('win32') == 1 then
    return 'Windows is not supported'
  elseif not vim.o.termguicolors then
    return 'termguicolors is disabled'
  elseif env.TMUX then
    return 'Inside tmux'
  elseif env.ZELLIJ or env.ZELLIJ_SESSION_NAME then
    return 'Inside Zellij'
  elseif env.STY then
    return 'Inside GNU screen'
  elseif env.SSH_TTY or env.SSH_CONNECTION or env.SSH_CLIENT then
    return 'Inside SSH'
  elseif env.MOSH_IP or env.MOSH_PORT then
    return 'Inside mosh'
  elseif env.TERM_PROGRAM == 'Apple_Terminal' then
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

  -- Query a single RGB pixel without storing it. Per KGP, a DA1 reply
  -- preceding the graphics reply is negative evidence; silence alone isn't.
  local query = ('\27_Gi=%s,a=q,t=d,f=24,s=1,v=1;AAAA\27\\\27[c'):format(id)
  vim.tty.request(query, {
    chan = chan,
    timeout = 500,
    on_timeout = function()
      finish('unknown', 'No terminal response; allowing rendering')
    end,
  }, function(response)
    local fields, status = response:match('^\27_G([^;]+);(.*)$')
    if fields and (',' .. fields .. ','):find(',i=' .. id .. ',', 1, true) then
      if status == 'OK' then
        return finish('supported', 'Kitty graphics protocol detected')
      end
      return finish('unsupported', 'Kitty graphics query rejected: ' .. status)
    elseif response:match('^\27%[%?[%d;]+c$') then
      return finish('unsupported', 'Terminal answered DA1 but not the Kitty graphics query')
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
