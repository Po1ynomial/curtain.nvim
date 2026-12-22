-- Run from the repository root: nvim --headless --clean -l tests/client.lua
local ready = '{"v":3,"event":"ready","id":null}\n'

-- Run this script as a child for wire behavior the real service won't produce.
if arg[1] == 'emit' then
  io.stdout:write(arg[2])
  return
elseif arg[1] == 'incomplete' then
  io.stdout:write(ready)
  assert(io.read('*l')) -- exit successfully without acknowledging shutdown
  return
elseif arg[1] == 'split' then
  io.stderr:write('not part of the protocol\n')
  io.stdout:write(ready .. '{"v":')
  io.stdout:flush()
  local first = vim.json.decode(assert(io.read('*l')))
  local second = vim.json.decode(assert(io.read('*l')))
  local done = ('{"v":3,"event":"done","status":"cancelled","id":%d}\n'):format(first.id)
  io.stdout:write(('3,"event":"done","status":"ok","id":%d}\n'):format(second.id), done, done)
  return
elseif arg[1] == 'stop' then
  io.stdout:write(ready, '{"v":3,"id":null,"event":"objects","doc":1,"revision":1,"generation":1,"objects":[]}\n')
  io.stdout:flush()
  local request = vim.json.decode(assert(io.read('*l')))
  assert(request.op == 'shutdown' and request.v == 3 and type(request.id) == 'number')
  assert(io.read('*l') == nil)
  vim.fn.writefile({ 'closed' }, arg[2])
  return
end

vim.opt.runtimepath:prepend(vim.fn.getcwd())
local Client = require('curtain.client')
local root = vim.fn.tempname()
local binary = vim.env.CURTAIN_SERVICE or 'service/target/release/curtain-service'
local service = { binary, '--cache-dir', root .. '/cache with spaces' }
local events, failures = {}, {}
local client ---@type curtain.Client

---@param ... string
---@return string[]
local function peer(...)
  return { vim.v.progpath, '--headless', '--clean', '-l', 'tests/client.lua', ... }
end

---@param argv string[]
---@param hook? fun()
local function start(argv, hook)
  events, failures = {}, {}
  client = Client.start(argv, function(event)
    events[#events + 1] = event
    if hook then
      hook()
    end
  end, function(message)
    failures[#failures + 1] = message
  end)
  assert(#events == 0 and #failures == 0, 'synchronous callback from start')
end

---@param name string
---@param id? integer
---@return table
local function receive(name, id)
  assert(
    vim.wait(15000, function()
      return #events > 0 or #failures > 0
    end, 1),
    'timeout waiting for ' .. name
  )
  local event = table.remove(events, 1)
  assert(event, failures[1])
  assert(event.v == 3 and event.event == name and event.id == (id or vim.NIL), vim.inspect(event))
  return event
end

-- Wait for process teardown and drain scheduled callbacks, without sleeping.
---@param failure? string
local function finished(failure)
  assert(
    vim.wait(5000, function()
      for _, chan in ipairs(vim.api.nvim_list_chans()) do
        if chan.stream == 'job' then
          return false
        end
      end
      return true
    end, 1),
    'service still running'
  )
  local drained = false
  vim.schedule(function()
    drained = true
  end)
  assert(vim.wait(1000, function()
    return drained
  end, 1))
  assert(#events == 0, vim.inspect(events[1]))
  if failure then
    assert(#failures == 1 and failures[1]:find(failure), vim.inspect(failures))
    assert(client:send({ op = 'revalidate' }) == nil)
  else
    assert(#failures == 0, vim.inspect(failures))
  end
  client:stop()
end

---@param command table
---@return integer
local function send(command)
  return assert(client:send(command), 'send failed')
end

---@param id integer
local function done(id)
  assert(receive('done', id).status == 'ok')
end

local function real_service()
  vim.fn.mkdir(root, 'p')
  vim.fn.writefile({ '#let radius = 1' }, root .. '/notation.typ')
  start(service)
  local open = {
    op = 'open',
    doc = 1,
    revision = 1,
    root = root,
    path = root .. '/main.typ',
    text = '#import "notation.typ": radius\nβ $#radius$',
    settings = { offline = true },
  }
  local id = send(open)
  local duplicate = send(open)
  assert(id ~= duplicate and not open.id and not open.v)
  assert(#events == 0 and #failures == 0)
  receive('ready')
  local index = receive('objects', id)
  done(id)
  assert(receive('error', duplicate).code == 'already_open')

  local demand = send({
    op = 'demand',
    doc = 1,
    revision = 1,
    generation = index.generation,
    items = { { object = index.objects[1].id, width_pt = 220, size_pt = 11 } },
  })
  local rendered = receive('rendered', demand)
  assert(rendered.status == 'ready' and vim.fn.filereadable(rendered.asset.path) == 1)
  done(demand)

  local overlay = send({
    op = 'open',
    doc = 2,
    revision = 1,
    root = root,
    path = root .. '/notation.typ',
    text = '#let radius = 2',
    settings = { offline = true },
  })
  assert(receive('objects', overlay).doc == 2)
  local unsolicited = receive('objects')
  assert(unsolicited.doc == 1 and unsolicited.generation ~= index.generation)
  done(overlay)

  -- An index much larger than one channel read, followed by another line.
  local replace = send({ op = 'replace', doc = 1, revision = 2, text = ('$x$\n'):rep(1000) })
  assert(#receive('objects', replace).objects == 1000)
  done(replace)
  done(send({ op = 'shutdown' }))
  finished()
end

local function lifecycle()
  start(peer('split'))
  receive('ready')
  local first = send({ op = 'revalidate' })
  local second = send({ op = 'revalidate' })
  done(second)
  assert(receive('done', first).status == 'cancelled')
  finished('request id') -- duplicate terminal response

  local marker = root .. '/closed'
  start(peer('stop', marker), function()
    client:stop()
  end)
  receive('ready')
  client:stop()
  assert(client:send({ op = 'revalidate' }) == nil)
  finished()
  assert(vim.fn.filereadable(marker) == 1, 'expected shutdown then EOF')

  start({ root .. '/missing' })
  assert(client:send({ op = 'revalidate' }) == nil)
  finished('start')
  start({ root .. '/missing' })
  client:stop() -- suppress even an already scheduled failure
  finished()

  start({ binary }) -- missing required arguments
  finished('usage: curtain%-service')
  start(peer('emit', ready))
  receive('ready')
  finished('code 0')
  start(peer('incomplete'))
  send({ op = 'shutdown' })
  receive('ready')
  finished('code 0')
  start(peer('emit', ready .. '{'))
  receive('ready')
  finished('Truncated')
  for _, version in ipairs({ 2, 4 }) do
    start(peer('emit', ('{"v":%d,"id":null,"event":"ready"}\n'):format(version)))
    finished('expected v3, got v' .. version)
  end
  for _, line in ipairs({ 'not json', '[]', '{"id":null,"event":"ready"}', '{"v":3,"event":"done"}' }) do
    start(peer('emit', line .. '\n' .. ready))
    finished('Malformed')
  end

  -- Exercise both normal sends and local encoding failures under textlock.
  start(service)
  receive('ready')
  local buf = vim.api.nvim_create_buf(false, true)
  local command = { op = 'revalidate' }
  local id
  assert(vim.api.nvim_buf_attach(buf, false, {
    on_lines = function()
      id = client:send(command)
    end,
  }))
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'first' })
  done(assert(id))
  command = { op = 'invalid', value = function() end }
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'second' })
  assert(not id and #failures == 0, 'expected asynchronous failure')
  finished('send')
end

local ok, err = xpcall(function()
  real_service()
  lifecycle()
end, debug.traceback)
if client then
  client:stop()
end
vim.fn.delete(root, 'rf')
assert(ok, err)
print('curtain.client: protocol, framing, completion, failure and shutdown checks passed')
