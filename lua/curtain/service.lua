-- Shared installation paths and diagnostics for startup and :checkhealth.
local M = {}
local plugin = vim.fs.normalize(vim.fs.abspath(vim.fs.dirname(debug.getinfo(1, 'S').source:sub(2)) .. '/../..'))
M.installed = vim.fs.joinpath(plugin, 'bin', 'curtain-service')
M.local_build = vim.fs.joinpath(plugin, 'service', 'target', 'release', 'curtain-service')

M.configured = nil ---@type string?

---@param configured? string
---@return string path, 'configured'|'installed'|'local'|'missing' source
function M.resolve(configured)
  if configured then
    return configured, 'configured'
  end
  if vim.fn.executable(M.installed) == 1 then
    return M.installed, 'installed'
  end
  if vim.fn.executable(M.local_build) == 1 then
    return M.local_build, 'local'
  end
  return M.installed, 'missing'
end

function M.cache_dir()
  return vim.fs.joinpath(vim.fn.stdpath('cache'), 'curtain')
end

function M.argv(path, cache)
  return { path, '--cache-dir', cache or M.cache_dir() }
end

function M.rebuild(path)
  if path == M.installed then
    return 'Run ./scripts/install.sh from the plugin directory (or CURTAIN_BUILD_FROM_SOURCE=1 ./scripts/install.sh to rebuild)'
  end
  if path == M.local_build then
    return 'Run from the plugin directory: cargo build --manifest-path service/Cargo.toml --release --locked (or ./scripts/install.sh)'
  end
  return 'Rebuild the configured service or check the service path: ' .. path
end

---@param path string
---@return string? error
function M.check(path)
  if vim.fn.executable(path) == 1 then
    return
  end
  if path == M.installed or path == M.local_build then
    return 'Missing or non-executable curtain-service at ' .. path .. '. ' .. M.rebuild(path)
  end
  return 'Configured service is not executable: ' .. path .. '. Check the service path and execute permissions.'
end

return M
