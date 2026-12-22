-- Simulate wire behavior that is difficult to force with the real renderer.
local ready = '{"v":3,"event":"ready","id":null}\n'
if arg[1] == 'split' then
  io.stdout:write(ready .. '{"v":')
  io.stdout:flush()
  local first = vim.json.decode(assert(io.read('*l')))
  local second = vim.json.decode(assert(io.read('*l')))
  io.stdout:write(('3,"event":"done","status":"ok","id":%d}\n'):format(second.id))
  io.stdout:write(('{"v":3,"event":"done","status":"cancelled","id":%d}\n'):format(first.id))
  io.stdout:flush()
  local request = vim.json.decode(assert(io.read('*l')))
  assert(request.op == 'shutdown' and io.read('*l') == nil)
  vim.fn.writefile({ 'closed' }, arg[2])
  return
elseif arg[1] == 'exit' then
  io.stdout:write(ready)
  assert(io.read('*l')) -- exit successfully without acknowledging the request
  return
elseif arg[1] == 'incompatible' then
  io.stdout:write('{"v":1,"event":"ready","id":null}\n')
  return
end

vim.opt.runtimepath:prepend(vim.fn.getcwd())
local marker = vim.fn.tempname()
local function peer(mode)
  local events = {}
  local client = require('curtain.client').start(
    { vim.v.progpath, '--headless', '--clean', '-l', 'tests/client.lua', mode, marker },
    function(event)
      table.insert(events, event)
    end,
    function(message, permanent)
      table.insert(events, { event = 'failure', message = message, permanent = permanent })
    end
  )
  local function receive(name)
    assert(
      vim.wait(5000, function()
        return #events > 0
      end),
      'timeout waiting for ' .. name
    )
    local event = table.remove(events, 1)
    assert(event.event == name, vim.inspect(event))
    return event
  end
  return client, receive
end

local client, receive = peer('split')
receive('ready')
local first = assert(client:send({ op = 'revalidate' }))
local second = assert(client:send({ op = 'revalidate' }))
local event = receive('done')
assert(first ~= second and event.id == second and event.status == 'ok')
event = receive('done')
assert(event.id == first and event.status == 'cancelled')
client:stop()
assert(
  vim.wait(5000, function()
    return vim.fn.filereadable(marker) == 1
  end),
  'expected shutdown then EOF'
)
vim.fn.delete(marker)

client, receive = peer('exit')
assert(client:send({ op = 'revalidate' }))
receive('ready')
assert(not receive('failure').permanent, 'unexpected exit should allow recovery')
client:stop()
client, receive = peer('incompatible')
assert(receive('failure').permanent, 'protocol mismatch should not retry automatically')
client:stop()
