-- From the repository root: CURTAIN_STRESS=1 nvim --headless --clean -l tests/stress.lua
if vim.env.CURTAIN_STRESS ~= '1' then
  return
end

vim.opt.runtimepath:prepend(vim.fn.getcwd())
local client = require('curtain.client')
local binary = vim.env.CURTAIN_SERVICE or 'service/target/release/curtain-service'
local root = vim.fn.tempname()
local cache = root .. '/cache'
local count, window, rounds, burst = 1024, 16, 500, 4
local service, job, failure
local replies = {}
local rendered, cancelled = 0, 0

-- Keep only outstanding requests. A superseded viewport can still return images.
local function receive(event)
  if event.event == 'ready' then
    return
  end
  local reply = replies[event.id]
  if event.event == 'error' or not reply then
    failure = vim.inspect(event)
  elseif event.event == 'done' then
    reply.status = event.status
  else
    reply[#reply + 1] = event
  end
end

local function send(command)
  local id = assert(service:send(command), failure or 'send failed')
  replies[id] = {}
  return id
end

local function wait(id, superseded)
  local reply = replies[id]
  local ok = vim.wait(30000, function()
    return failure ~= nil or reply.status ~= nil
  end, 1)
  assert(ok and not failure, failure or ('timeout waiting for request ' .. id))
  replies[id] = nil
  assert(superseded or reply.status == 'ok', 'unexpected cancellation: ' .. id)
  return reply
end

local function sample(label)
  local pid = tostring(vim.fn.jobpid(job))
  local rss = assert(tonumber(vim.system({ 'ps', '-p', pid, '-o', 'rss=' }):wait().stdout))
  local fds = 'n/a'
  if vim.fn.executable('lsof') == 1 then
    local result = vim.system({ 'lsof', '-nP', '-a', '-p', pid, '-Ff' }):wait()
    if result.code == 0 then
      fds = select(2, result.stdout:gsub('\nf%d+', ''))
    end
  end
  local files, bytes = 0, 0
  for name in vim.fs.dir(cache .. '/v1') do
    assert(name:match('%.png$'), name)
    files = files + 1
    bytes = bytes + assert(vim.uv.fs_stat(cache .. '/v1/' .. name)).size
  end
  collectgarbage('collect')
  local nvim = vim.uv.resident_set_memory() / 2 ^ 20
  local fmt = '%-12s service=%.1f MiB nvim=%.1f MiB fds=%s png=%d bytes=%d'
  print(fmt:format(label, rss / 1024, nvim, fds, files, bytes))
  return files
end

local function index(id, revision)
  local events = wait(id)
  local result = events[1]
  assert(#events == 1 and result.event == 'objects' and result.doc == 1)
  assert(result.revision == revision and #result.objects == count)
  return result
end

local function demand(snapshot, first, length)
  local items = {}
  for i = first, first + length - 1 do
    items[#items + 1] = {
      object = snapshot.objects[i].id,
      width_pt = 220,
      size_pt = 11,
      cell = { width = 10, height = 20 },
      priority = i < first + 12 and 'visible' or 'prefetch',
    }
  end
  return send({
    op = 'demand',
    doc = 1,
    revision = snapshot.revision,
    generation = snapshot.generation,
    items = items,
  })
end

local function viewport(snapshot, first, paths, editing)
  local previous
  if editing then
    previous = demand(snapshot, (first - 1 + window) % count + 1, window)
  end
  local id = demand(snapshot, first, window)
  if previous and wait(previous, true).status == 'cancelled' then
    cancelled = cancelled + 1
  end
  local expected = {}
  for i = first, first + window - 1 do
    expected[snapshot.objects[i].id] = i
  end
  for _, event in ipairs(wait(id)) do
    local i = assert(expected[event.object], 'duplicate or unexpected object')
    expected[event.object] = nil
    assert(event.doc == 1 and event.revision == snapshot.revision and event.generation == snapshot.generation)
    assert(event.render_revision == snapshot.objects[i].render_revision and event.origin == 'document')
    assert(event.width_pt == 220 and event.size_pt == 11 and event.cell.width == 10 and event.cell.height == 20)
    local path = event.asset.path
    assert(vim.fn.readblob(path, 0, 8) == '\137PNG\r\n\26\n', path)
    if editing and i == first then
      assert(path ~= paths[i], 'stale image after edit')
    elseif paths[i] then
      assert(path == paths[i], 'unchanged image got a different cache path')
    end
    paths[i] = path
    rendered = rendered + 1
  end
  assert(not next(expected), 'incomplete viewport')
end

local function check_retention(snapshot, paths)
  -- Cached results are delivered synchronously. More may race the cancellation.
  local all = demand(snapshot, 1, count)
  local clear = demand(snapshot, 1, 0)
  local hits = wait(all, true)
  wait(clear)
  print(('returned before cancellation=%d/%d'):format(#hits, count))
  local seen = {}
  for _, event in ipairs(hits) do
    seen[event.object] = event.asset.path
  end
  for i = count - 255, count do
    assert(seen[snapshot.objects[i].id] == paths[i], 'missing recent result ' .. i)
  end
end

local function run()
  service = client.start({ binary, '--cache-dir', cache }, receive, function(message)
    failure = message
  end)
  -- Identify only this test's child, even with other editors running.
  for _, channel in ipairs(vim.api.nvim_list_chans()) do
    if channel.argv and channel.argv[3] == cache then
      job = channel.id
    end
  end
  assert(job, 'could not start ' .. binary)
  local lines = { '#set math.equation(numbering: "(1)")' }
  for i = 1, count do
    lines[i + 1] = ('$ x_%d = %d $'):format(i, i)
  end
  local function open()
    local id = send({
      op = 'open',
      doc = 1,
      revision = 1,
      root = root,
      path = root .. '/main.typ',
      text = table.concat(lines, '\n'),
      settings = { offline = true },
    })
    return index(id, 1)
  end

  local snapshot = open()
  sample('indexed')
  -- Scroll past the 256-result memory cache, then revisit every image.
  local paths = {}
  for pass = 1, 2 do
    for first = 1, count, window do
      viewport(snapshot, first, paths)
    end
    assert(sample('sweep ' .. pass) == count)
  end
  check_retention(snapshot, paths)

  local original = vim.list_slice(paths)
  for round = 1, rounds do
    local first = (round - 1) * window % count + 1
    local revision = snapshot.revision
    local ids = {}
    -- Pipeline edits without waiting for intermediate full indices.
    for n = 1, burst do
      ids[n] = send({
        op = 'edit',
        doc = 1,
        base = revision + n - 1,
        revision = revision + n,
        first = first, -- zero-based row after the numbering directive
        last = first + 1,
        lines = { ('$ x_%d = %d $'):format(first, count + revision + n) },
      })
    end
    for n, id in ipairs(ids) do
      snapshot = index(id, revision + n)
    end
    viewport(snapshot, first, paths, true)
    if (round <= 50 and round % 10 == 0) or round % 100 == 0 then
      assert(sample('batch ' .. round) == count + round)
    end
  end
  wait(send({ op = 'close', doc = 1 }))
  sample('closed')
  for i = 1, 100 do
    viewport(open(), (i - 1) * window % count + 1, original)
    wait(send({ op = 'close', doc = 1 }))
    if i % 50 == 0 then
      assert(sample('reopen ' .. i) == count + rounds)
    end
  end
  wait(send({ op = 'shutdown' }))
  assert(vim.fn.jobwait({ job }, 5000)[1] == 0 and not failure, failure or 'shutdown failed')
  print(('edits=%d verified=%d cancelled=%d/%d'):format(rounds * burst, rendered, cancelled, rounds))
end

local ok, err = xpcall(run, debug.traceback)
if service then
  service:stop()
end
if not ok and job then
  pcall(vim.fn.jobstop, job)
  vim.fn.jobwait({ job }, 5000)
end
vim.fn.delete(root, 'rf')
assert(ok, err)
