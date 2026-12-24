local health = vim.health
local terminal = require('curtain.terminal')
local M = {}

local function check_terminal()
  health.start('Environment')
  health.info('Platform: ' .. vim.uv.os_uname().sysname)
  local mux, remote = terminal.environment()
  health.info(('Multiplexer: %s; remote session: %s'):format(mux or 'none detected', remote or 'none detected'))
  local ttys = 0
  for _, ui in ipairs(vim.api.nvim_list_uis()) do
    if ui.stdout_tty then
      ttys = ttys + 1
    end
  end
  health.info(
    ('Terminal UIs: %d; TERM=%s; TERM_PROGRAM=%s'):format(
      ttys,
      vim.env.TERM or 'unset',
      vim.env.TERM_PROGRAM or 'unset'
    )
  )

  health.start('Graphics')
  local status, detail = terminal.check()
  if status == 'pending' then
    vim.wait(1000, function()
      status, detail = terminal.check()
      return status ~= 'pending'
    end, 10)
  end
  if status == 'supported' then
    health.ok(detail)
    health.info('The basic query does not verify Unicode placeholders or file-backed images.')
  elseif status == 'unsupported' then
    health.warn('Rendering disabled: ' .. detail)
  else
    health.info(detail)
  end
end

local function check_service()
  local service = require('curtain.service')
  local path, source = service.resolve(service.configured)
  health.start('Service')
  local cache = service.cache_dir()
  local existing = cache
  while not vim.uv.fs_stat(existing) do
    local parent = vim.fs.dirname(existing)
    if not parent or parent == existing then
      break
    end
    existing = parent
  end
  if vim.fn.filewritable(existing) == 2 then
    health.ok('Cache directory: ' .. cache .. (existing == cache and '' or ' (created on first use)'))
  else
    health.error('Cannot write cache directory: ' .. cache)
  end
  local issue = service.check(path)
  if issue then
    health.error(issue)
    return
  end
  local detail = source
  local ok, result = pcall(function()
    return vim.system({ path, '--version' }, { text = true, stdin = '' }):wait(1000)
  end)
  if ok and result.code == 0 and result.stdout then
    local line = vim.trim(result.stdout)
    if line ~= '' then
      detail = detail .. ', ' .. line
    end
  end
  health.ok(('Executable: %s (%s)'):format(path, detail))

  -- A normal startup can prune cached PNGs. Probe in isolation instead.
  local temp = vim.fn.tempname()
  local version, done, failure
  local client = require('curtain.client').start(service.argv(path, temp), function(event)
    if event.event == 'ready' then
      version = event.v
    elseif event.event == 'done' then
      done = event.status == 'ok'
    elseif event.event == 'error' then
      failure = event.message
    end
  end, function(message)
    failure = message
  end)
  client:send({ op = 'shutdown' })
  vim.wait(2000, function()
    return done ~= nil or failure ~= nil
  end, 10)
  client:stop()
  vim.fn.delete(temp, 'rf')
  if failure then
    health.error(failure)
  elseif not done then
    health.error('Service startup and shutdown did not complete within 2 seconds')
  else
    health.ok(('Service started and acknowledged shutdown (protocol v%d)'):format(version))
  end
end

function M.check()
  health.start('Neovim')
  local version = 'Neovim ' .. tostring(vim.version())
  local issue = terminal.requirement_error()
  if issue then
    health.error(version .. ': ' .. issue)
    return
  end
  health.ok(version .. ' with scoped namespaces and terminal APIs')
  if vim.o.termguicolors then
    health.ok('termguicolors enabled')
  else
    health.warn('Enable termguicolors to preserve image IDs')
  end
  check_terminal()
  check_service()
end

return M
