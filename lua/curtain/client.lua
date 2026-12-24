local service = require('curtain.service')
local M = {}
-- Compatibility policy: service/src/protocol.rs
local VERSION = 4
local MAX_ID = 2 ^ 53 - 1 -- Last safe integer in a Lua number.

local function valid_highlight(event)
  local cursor, cols = event.cursor, event.valid_cols
  if
    type(cursor) ~= 'table'
    or type(cursor.row) ~= 'number'
    or type(cursor.col) ~= 'number'
    or type(cursor.insert) ~= 'boolean'
    or type(cursor.color) ~= 'table'
    or #cursor.color ~= 3
  then
    return false
  end
  for _, channel in ipairs(cursor.color) do
    if type(channel) ~= 'number' then
      return false
    end
  end
  if event.status == 'unavailable' then
    return event.asset == nil
  end
  return event.status == 'highlight'
    and type(cols) == 'table'
    and type(cols[1]) == 'number'
    and type(cols[2]) == 'number'
    and cols[1] <= cursor.col
    and cursor.col < cols[2]
    and (event.asset == nil or type(event.asset) == 'table' and type(event.asset.path) == 'string')
end

---Check the envelope and event shape, not document or rendering semantics.
---@param event any
---@return boolean
local function valid(event)
  if type(event) ~= 'table' or type(event.v) ~= 'number' or event.id == nil then
    return false
  end
  local name, id = event.event, event.id
  if name == 'ready' then
    return id == vim.NIL
  elseif name == 'error' then
    return type(event.code) == 'string' and type(event.message) == 'string'
  elseif name == 'done' then
    return id ~= vim.NIL and (event.status == 'ok' or event.status == 'cancelled')
  end
  if type(event.doc) ~= 'number' or type(event.revision) ~= 'number' or type(event.generation) ~= 'number' then
    return false
  end
  if name == 'objects' then
    return vim.islist(event.objects)
  end
  return name == 'rendered'
    and id ~= vim.NIL
    and type(event.object) == 'number'
    and type(event.render_revision) == 'number'
    and type(event.width_pt) == 'number'
    and type(event.size_pt) == 'number'
    and (
      event.cursor ~= nil and valid_highlight(event)
      or event.cursor == nil
        and event.valid_cols == nil
        and (event.status == 'unavailable' or (event.status == 'ready' and type(event.asset) == 'table'))
    )
end

---@param job integer
---@param command table
---@param id integer
local function write(job, command, id)
  local request = vim.tbl_extend('force', command, { v = VERSION, id = id })
  local line = vim.json.encode(request) .. '\n'
  assert(vim.fn.chansend(job, line) == #line, 'could not write to service stdin')
end

---Start one service. Requests may be sent immediately, before ready.
---A transport failure is terminal; protocol errors are ordinary events.
---@param argv string[]
---@param on_event fun(event: table)
---@param on_failure fun(message: string, permanent?: boolean)
---@return curtain.Client
function M.start(argv, on_event, on_failure)
  ---@class curtain.Client
  local client = {}
  local job, shutdown ---@type integer?, integer?
  local pending = {} ---@type table<integer, boolean>
  local sequence = 0
  local ready, failed, stopped = false, false, false
  local parts = {} ---@type string[]
  local stderr = ''

  ---@param message string
  ---@param permanent? boolean
  local function fail(message, permanent)
    if stopped or failed then
      return
    end
    failed = true
    pending, parts = {}, {}
    if job then
      pcall(vim.fn.jobstop, job)
    end
    vim.schedule(function()
      if not stopped then
        on_failure(message, permanent)
      end
    end)
  end

  ---@param line string
  local function receive(line)
    local ok, event = pcall(vim.json.decode, line)
    if not ok or not valid(event) then
      return fail('Malformed curtain-service event: ' .. line:sub(1, 160))
    end
    if event.v ~= VERSION then
      return fail(
        ('Incompatible curtain-service protocol: expected v%d, got v%s. %s'):format(
          VERSION,
          event.v,
          service.rebuild(argv[1])
        ),
        true
      )
    end
    local name, id = event.event, event.id
    if name == 'ready' then
      if ready then
        return fail('Duplicate curtain-service ready event')
      end
      ready = true
    elseif not ready then
      return fail('Expected curtain-service ready before ' .. name)
    elseif id ~= vim.NIL and not pending[id] then
      return fail('Unexpected curtain-service request id: ' .. tostring(id))
    end
    if id ~= vim.NIL and (name == 'done' or name == 'error') then
      pending[id] = nil
      if id == shutdown and (name == 'error' or event.status ~= 'ok') then
        shutdown = nil
      end
    end
    -- Preserve wire order, even if the job exits before these callbacks run.
    vim.schedule(function()
      if not stopped then
        on_event(event)
      end
    end)
  end

  ---@param data string[]
  local function stdout(_, data)
    if stopped or failed then
      return
    end
    -- Only the last fragment lacks a newline. Join large indices just once.
    for i, fragment in ipairs(data) do
      if fragment ~= '' then
        parts[#parts + 1] = fragment
      end
      if i < #data then
        local line = table.concat(parts)
        parts = {}
        receive(line)
        if failed then
          return
        end
      end
    end
  end

  ---@param command table
  ---@return integer? id
  function client:send(command)
    if stopped or failed then
      return nil
    end
    if not job or shutdown then
      fail('Cannot send to a closing curtain-service')
      return nil
    end
    if sequence == MAX_ID then
      fail('Exhausted curtain-service request IDs')
      return nil
    end
    local id = sequence + 1
    local ok, err = pcall(write, job, command, id)
    if not ok then
      fail('Failed to send curtain-service request: ' .. tostring(err))
      return nil
    end
    sequence, pending[id] = id, true
    if command.op == 'shutdown' then
      shutdown = id
    end
    return id
  end

  ---Silence even queued callbacks. Give shutdown a chance to cancel active work.
  function client:stop()
    if stopped then
      return
    end
    if job and not failed and not shutdown then
      self:send({ op = 'shutdown' })
    end
    stopped = true
    pending, parts = {}, {}
    if job and not failed then
      pcall(vim.fn.chanclose, job, 'stdin')
      vim.defer_fn(function()
        if job then
          pcall(vim.fn.jobstop, job)
        end
      end, 1000)
    end
  end

  if not vim.islist(argv) or #argv == 0 then
    fail('Expected curtain-service argument list')
    return client
  end
  local ok, result = pcall(vim.fn.jobstart, argv, {
    -- Neovim also cleans up private variants if it kills the job on exit.
    env = { CURTAIN_PREVIEW_PARENT = vim.fs.dirname(vim.fn.tempname()) },
    on_stdout = stdout,
    on_stderr = function(_, data)
      stderr = (stderr .. table.concat(data, '\n')):sub(-2048)
    end,
    on_exit = function(_, code)
      job = nil
      if #parts > 0 then
        fail('Truncated curtain-service event at exit')
      elseif code ~= 0 or not shutdown or next(pending) then
        local detail = stderr ~= '' and ': ' .. vim.trim(stderr) or ''
        fail(('curtain-service exited unexpectedly (code %d)%s'):format(code, detail))
      end
    end,
  })
  if not ok or result <= 0 then
    fail(('Failed to start %s: %s'):format(argv[1], result))
  else
    job = result
  end
  return client
end

return M
