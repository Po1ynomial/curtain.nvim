-- Run from the repository root: nvim --headless --clean -l tests/service.lua
-- A protocol client for tests only. No renderer, timers, or user config.
local api = vim.api
local root = vim.fn.tempname()
local binary = vim.env.CURTAIN_SERVICE or 'service/target/release/curtain-service'
local buf = api.nvim_create_buf(false, true)
local revision, sequence = 1, 0
local job, pending_edit
local events, partial, failure

---@param event string
---@param id? integer
---@return table
local function receive(event, id)
  local ok = vim.wait(15000, function()
    return failure ~= nil or #events > 0
  end, 1)
  assert(ok, 'timeout waiting for ' .. event)
  assert(not failure, failure)
  local response = table.remove(events, 1)
  if response.v ~= 1 or response.event ~= event or response.id ~= (id or vim.NIL) then
    error(vim.inspect(response))
  end
  return response
end

---@param command table
---@return integer
local function send(command)
  sequence = sequence + 1
  command.id, command.v = sequence, 1
  api.nvim_chan_send(job, vim.json.encode(command) .. '\n')
  return sequence
end

---@param id integer
local function done(id)
  assert(receive('done', id).status == 'ok')
end

---@param id integer
---@return table
local function index(id)
  local result = receive('objects', id)
  assert(result.revision == revision and result.doc == buf)
  done(id)
  return result
end

---@return table
local function start()
  events, partial, failure = {}, '', nil
  job = vim.fn.jobstart({ binary, '--cache-dir', root .. '/cache' }, {
    on_stdout = function(_, data)
      data[1] = partial .. data[1]
      partial = table.remove(data)
      for _, line in ipairs(data) do
        table.insert(events, vim.json.decode(line))
      end
    end,
    on_stderr = function(_, data)
      if #data > 1 or data[1] ~= '' then
        failure = table.concat(data, '\n')
      end
    end,
  })
  assert(job > 0, 'build curtain-service before running this test')
  receive('ready')
  return index(send({
    op = 'open',
    doc = buf,
    revision = revision,
    path = root .. '/main.typ',
    root = root,
    text = table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), '\n'),
    settings = { foreground = { 216, 218, 222 }, offline = true },
  }))
end

---@param snapshot table
---@return string
local function preview(snapshot)
  local object = snapshot.objects[1]
  local id = send({
    op = 'demand',
    doc = buf,
    revision = revision,
    generation = snapshot.generation,
    items = {
      {
        object = object.id,
        width_pt = 220,
        size_pt = 11,
        cell = { width = 10, height = 20 },
        canvas = 'preview',
        priority = 'preview',
      },
    },
  })
  local event = receive('rendered', id)
  done(id)
  if event.status ~= 'ready' or event.origin ~= 'document' then
    error(vim.inspect(event))
  end
  assert(event.generation == snapshot.generation and event.revision == revision)
  assert(event.object == object.id and event.render_revision == object.render_revision)
  return event.asset.path
end

-- Measure the actual two-request path including buffer callbacks, both JSON
-- round trips, and file publication. No terminal transfer or redraw.
local function benchmark()
  for _, count in ipairs({ 1, 33, 129, 513 }) do
    local lines = { '#set math.equation(numbering: "(1)")' }
    for i = 1, count do
      lines[#lines + 1] = ('$ x_%d = %d $'):format(i, i)
    end
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    index(pending_edit)
    local samples = {}
    for i = 1, 110 do
      local start = vim.uv.hrtime()
      api.nvim_buf_set_lines(buf, 1, 2, false, { ('$ x = %d $'):format(1000 + 10 * count + i) })
      preview(index(pending_edit))
      if i > 10 then
        samples[#samples + 1] = (vim.uv.hrtime() - start) / 1e6
      end
    end
    table.sort(samples)
    print(('numbered=%d p50=%.2f ms p95=%.2f ms'):format(count, samples[50], samples[95]))
  end
end

local function run()
  api.nvim_buf_set_lines(buf, 0, -1, false, { 'β $x$ tail', '$ y $ <eq>' })
  local first = start()
  local inline = first.objects[1]
  assert(inline.extent.start.col == #'β ' and inline.extent['end'].col == #'β $x$')
  assert(first.objects[2].kind == 'block')
  local original = preview(first)
  assert(vim.fn.readblob(original, 0, 8) == '\137PNG\r\n\26\n')

  assert(api.nvim_buf_attach(buf, false, {
    on_lines = function(_, b, _, start_row, old_end, new_end)
      revision = revision + 1
      pending_edit = send({
        op = 'edit',
        doc = b,
        revision = revision,
        base = revision - 1,
        first = start_row,
        last = old_end,
        lines = api.nvim_buf_get_lines(b, start_row, new_end, false),
      })
    end,
  }))
  api.nvim_buf_set_lines(buf, 0, 0, false, { '#let k = 13' })
  local moved = index(pending_edit).objects[1]
  assert(moved.extent.start.row == 1 and moved.id == inline.id)
  api.nvim_buf_set_lines(buf, 1, 2, false, { 'β $#k$ tail' })
  local changed = index(pending_edit)
  assert(changed.objects[1].id == inline.id)
  local edited = preview(changed)
  assert(edited ~= original)
  api.nvim_buf_set_lines(buf, 2, 3, false, {})
  assert(#index(pending_edit).objects == 1)

  -- A new process must reconstruct the unsaved buffer from a snapshot.
  vim.fn.jobstop(job)
  vim.fn.jobwait({ job }, 5000)
  assert(preview(start()) == edited)
  if vim.env.CURTAIN_BENCH then
    benchmark()
  end
  done(send({ op = 'shutdown' }))
  assert(vim.fn.jobwait({ job }, 5000)[1] == 0)
  job = nil
end

local ok, err = xpcall(run, debug.traceback)
if job then
  pcall(vim.fn.jobstop, job)
end
vim.fn.delete(root, 'rf')
assert(ok, err)
print('curtain-service: Neovim buffer, edit, PNG and restart checks passed')
