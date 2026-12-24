-- Exercise the installer and service resolution against an offline release.
local root = vim.fn.tempname()
local host = assert(vim.uv.os_uname())
local arch = ({ arm64 = 'aarch64', amd64 = 'x86_64' })[host.machine] or host.machine
local target = arch .. (host.sysname == 'Darwin' and '-apple-darwin' or '-unknown-linux-gnu')
local release = root .. '/v0.1.0'
local archive = 'curtain-service-' .. target .. '.tar.gz'

local function run(cmd, opts)
  local result = vim.system(cmd, opts):wait()
  assert(result.code == 0, result.stderr)
  return result.stdout
end

local function git(...)
  run({ 'git', '-c', 'user.name=Test', '-c', 'user.email=test@example.org', ... }, {
    cwd = root,
    env = { GIT_CONFIG_GLOBAL = '/dev/null' },
  })
end

local function stub(name, lines)
  local path = root .. '/tools/' .. name
  vim.fn.writefile(vim.list_extend({ '#!/bin/sh', 'set -eu' }, lines), path)
  assert(vim.fn.setfperm(path, 'rwxr-xr-x') == 1)
end

local function install()
  return vim
    .system({ './scripts/install.sh' }, {
      cwd = root,
      env = { PATH = root .. '/tools:' .. vim.env.PATH, CURTAIN_BUILD_FROM_SOURCE = '0' },
    })
    :wait()
end

local function test()
  for _, file in ipairs({ 'scripts/install.sh', 'lua/curtain/service.lua' }) do
    vim.fn.mkdir(vim.fs.dirname(root .. '/' .. file), 'p')
    assert(vim.uv.fs_copyfile(file, root .. '/' .. file))
  end
  local service = dofile(root .. '/lua/curtain/service.lua')
  local path, source = service.resolve()
  assert(source == 'missing' and service.check(path):find('install.sh', 1, true))

  -- A direct Cargo build is the fallback, not an override.
  vim.fn.mkdir(vim.fs.dirname(service.local_build), 'p')
  vim.fn.writefile({ '#!/bin/sh', 'echo local' }, service.local_build)
  assert(vim.fn.setfperm(service.local_build, 'rwxr-xr-x') == 1)
  assert(service.resolve() == service.local_build)

  -- Use real Git tag selection, but keep downloads and builds offline.
  git('init', '-q')
  git('commit', '--allow-empty', '-m', 'release')
  git('tag', 'v0.1.0')
  vim.fn.mkdir(root .. '/tools', 'p')
  stub('curl', {
    'touch download-attempted',
    'base=https://github.com/Po1ynomial/curtain.nvim/releases/download/',
    'while [ "$#" -gt 0 ]; do',
    '  case "$1" in',
    '    "$base"*) file=${1#"$base"} ;;',
    '    -o) shift; out=$1 ;;',
    '  esac',
    '  shift',
    'done',
    'cp "$file" "$out"',
  })
  stub('cargo', { [[printf '#!/bin/sh\necho source\n' > service/target/release/curtain-service]] })
  vim.fn.mkdir(release, 'p')
  vim.fn.writefile({ '#!/bin/sh', 'echo installed' }, release .. '/curtain-service')
  run({ 'tar', '-czf', archive, 'curtain-service' }, { cwd = release })
  local sha = vim.fn.executable('sha256sum') == 1 and { 'sha256sum', archive } or { 'shasum', '-a', '256', archive }
  local digest = assert(run(sha, { cwd = release }):match('^%x+'))
  vim.fn.writefile({ digest .. '  ' .. archive }, release .. '/SHA256SUMS')

  local result = install()
  assert(result.code == 0, result.stderr)
  assert(service.resolve() == root .. '/bin/curtain-service')
  assert(run({ service.resolve(), '--version' }) == 'installed\n')
  assert(service.resolve(service.local_build) == service.local_build)

  -- Reject a different, corrupt release without replacing the working binary.
  vim.fn.writefile({ '#!/bin/sh', 'echo replacement' }, release .. '/curtain-service')
  run({ 'tar', '-czf', archive, 'curtain-service' }, { cwd = release })
  vim.fn.writefile({ string.rep('0', 64) .. '  ' .. archive }, release .. '/SHA256SUMS')
  result = install()
  assert(result.code ~= 0 and result.stderr:find('checksum mismatch', 1, true), result.stderr)
  assert(run({ service.resolve(), '--version' }) == 'installed\n')

  -- A commit past a release must build locally without trying any download.
  git('commit', '--allow-empty', '-m', 'development')
  assert(vim.fn.delete(root .. '/download-attempted') == 0)
  result = install()
  assert(result.code == 0, result.stderr)
  assert(not vim.uv.fs_stat(root .. '/download-attempted'))
  assert(run({ service.resolve(), '--version' }) == 'source\n')
end

local ok, err = xpcall(test, debug.traceback)
vim.fn.delete(root, 'rf')
assert(ok, err)
