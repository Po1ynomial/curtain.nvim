-- From the repository root: nvim --headless --clean -l benchmarks/service.lua
-- Buffer callback to PNG publication, including both IPC round trips.
vim.opt.runtimepath:prepend(vim.fn.getcwd())
local api = vim.api
local root = vim.fn.tempname()
local binary = vim.env.CURTAIN_SERVICE or 'service/target/release/curtain-service'
local result, done, failure
local client = require('curtain.client').start({ binary, '--cache-dir', root }, function(event)
  if event.event == 'error' then
    failure = event.message
  elseif event.event == 'done' then
    done = event.id
  else
    result = event
  end
end, function(message)
  failure = message
end)

local function wait(id)
  assert(
    vim.wait(15000, function()
      return failure or done == id
    end, 1),
    'timeout'
  )
  assert(not failure, failure)
  return result
end

local function run()
  local buf = api.nvim_create_buf(false, true)
  local revision, pending = 1, nil
  wait(
    assert(
      client:send({ op = 'open', doc = buf, revision = revision, root = root, text = '', settings = { offline = true } })
    )
  )
  api.nvim_buf_attach(buf, false, {
    on_lines = function(_, _, _, first, last, stop)
      revision = revision + 1
      pending = assert(client:send({
        op = 'edit',
        doc = buf,
        revision = revision,
        base = revision - 1,
        first = first,
        last = last,
        lines = api.nvim_buf_get_lines(buf, first, stop, false),
      }))
    end,
  })
  for _, count in ipairs({ 1, 33, 129, 513 }) do
    local lines = { '#set math.equation(numbering: "(1)")' }
    for i = 1, count do
      lines[#lines + 1] = ('$ x_%d = %d $'):format(i, i)
    end
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    wait(pending)
    local samples = {}
    for i = 1, 110 do
      local start = vim.uv.hrtime()
      api.nvim_buf_set_lines(buf, 1, 2, false, { ('$ x = %d $'):format(1000 + 10 * count + i) })
      local index = wait(pending)
      local event = wait(assert(client:send({
        op = 'demand',
        doc = buf,
        revision = revision,
        generation = index.generation,
        items = {
          {
            object = index.objects[1].id,
            width_pt = 220,
            size_pt = 11,
            cell = { width = 10, height = 20 },
            priority = 'preview',
          },
        },
      })))
      assert(event.status == 'ready')
      if i > 10 then
        samples[#samples + 1] = (vim.uv.hrtime() - start) / 1e6
      end
    end
    table.sort(samples)
    print(('numbered=%d p50=%.2f ms p95=%.2f ms'):format(count, samples[50], samples[95]))
  end
  wait(assert(client:send({ op = 'shutdown' })))
end

local ok, err = xpcall(run, debug.traceback)
client:stop()
vim.fn.delete(root, 'rf')
assert(ok, err)
