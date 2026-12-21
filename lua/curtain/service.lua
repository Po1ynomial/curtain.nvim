-- Shared installation paths and diagnostics for startup and :checkhealth.
local M = {}
local plugin = vim.fs.abspath(vim.fs.dirname(debug.getinfo(1, 'S').source:sub(2)) .. '/../..')
M.default = vim.fs.joinpath(vim.fs.normalize(plugin), 'service', 'target', 'release', 'curtain-service')

function M.argv(path)
  return { path, '--cache-dir', vim.fs.joinpath(vim.fn.stdpath('cache'), 'curtain') }
end

function M.rebuild(path)
  if path == M.default then
    return 'Run from the plugin directory: cargo build --manifest-path service/Cargo.toml --release --locked'
  end
  return 'Rebuild the configured service or check the service path: ' .. path
end

---@param path string
---@return string? error
function M.check(path)
  if vim.fn.executable(path) == 1 then
    return
  end
  if path == M.default then
    return 'Missing or non-executable curtain-service at ' .. path .. '. ' .. M.rebuild(path)
  end
  return 'Configured service is not executable: ' .. path .. '. Check the service path and execute permissions.'
end

return M
