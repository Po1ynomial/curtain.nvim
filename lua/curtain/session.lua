-- One editor session owns the service, attached buffers and presentation.
-- The service sees fresh IDs on reopen. A response for a previous lifetime
-- must never be applied to another buffer with the same number or revision.
local api = vim.api
local Client = require('curtain.client')
local service = require('curtain.service')
local View = require('curtain.view')

---@class curtain.Splice
---@field tick integer
---@field row integer
---@field col integer
---@field old_end integer Exclusive byte column before the edit
---@field new_end integer Exclusive byte column after the edit

---@class curtain.LastPreview
---@field id integer
---@field asset curtain.Asset
---@field incomplete? curtain.Extent Syntax range if this equation is currently broken

---@class curtain.LocalEdit
---@field id integer
---@field extent curtain.Extent
---@field keys table<string,boolean> Previously rendered keys eligible for retention

---@class curtain.Document
---@field id integer
---@field buf integer
---@field path? string Absent for virtual documents
---@field root string
---@field recovery curtain.Recovery
---@field revision integer
---@field splice? curtain.Splice|false Single-line byte edit, or false for a batch
---@field edit? curtain.LocalEdit
---@field generation? integer
---@field objects? curtain.Object[]
---@field last? curtain.LastPreview Last successful full image
---@field assets table<string,curtain.Rendering|false>
---@field renders table<integer,integer> Object ID to render revision
---@field wanted table<string,table>
---@field showing table<string,string|false> Common visible PNG path, if any
---@field requested? table<string,table>
---@field demand? integer

---@class curtain.Session
---@field docs table<integer,curtain.Document>
---@field by_id table<integer,curtain.Document>
---@field pending table<integer,curtain.Document>
---@field config curtain.Config
---@field client? curtain.Client
---@field view curtain.View
---@field serial integer
---@field scheduled? boolean
---@field stopped? boolean
---@field retried? boolean
---@field failed? boolean
local Session = {}
Session.__index = Session

local function warn(message)
  vim.notify('curtain: ' .. message, vim.log.levels.WARN)
end

---@param config curtain.Config
function Session.new(config)
  return setmetatable(
    { docs = {}, by_id = {}, pending = {}, serial = 0, config = config, view = View.new(config.size_pt) },
    Session
  )
end

local function foreground()
  local color = api.nvim_get_hl(0, { name = 'Normal', link = false }).fg
    or (vim.o.background == 'light' and 0x202020 or 0xe0e0e0)
  return { math.floor(color / 65536), math.floor(color / 256) % 256, color % 256 }
end

local function text(buf)
  return table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
end

---@param doc curtain.Document
---@param edit? curtain.LocalEdit
local function invalidate(doc, edit)
  doc.edit = edit
  doc.splice = nil
  doc.objects, doc.generation, doc.requested, doc.demand = nil, nil, nil, nil
  doc.assets, doc.renders = {}, {}
  if doc.last then
    doc.last.incomplete = nil
  end
end

---@param doc curtain.Document
---@param command table
---@return integer?
function Session:send(doc, command)
  if not self.client then
    return
  end
  command.doc = doc.id
  local id = self.client:send(command)
  if id then
    self.pending[id] = doc
  end
  return id
end

---@param doc curtain.Document
function Session:open(doc)
  -- A new service assigns new object IDs, even for the same buffer text.
  doc.last = nil
  invalidate(doc)
  self:send(doc, {
    op = 'open',
    path = doc.path,
    root = doc.root,
    text = text(doc.buf),
    revision = doc.revision,
    settings = {
      offline = self.config.offline,
      foreground = foreground(),
      inputs = self.config.inputs,
      recovery = doc.recovery == 'best_effort' and 'best_effort' or nil,
    },
  })
end

---@param doc curtain.Document
function Session:replace(doc)
  if self.docs[doc.buf] ~= doc then
    return
  end
  self.view:changed(doc.buf, 0, math.huge, 0)
  doc.revision = doc.revision + 1
  invalidate(doc)
  self:send(doc, { op = 'replace', revision = doc.revision, text = text(doc.buf) })
end

---@param event table
function Session:receive(event)
  if event.event == 'done' or event.event == 'error' then
    local doc = self.pending[event.id]
    self.pending[event.id] = nil
    if event.event == 'error' then
      if doc and self.docs[doc.buf] ~= doc then
        return
      end
      if doc and event.code == 'resync' and api.nvim_buf_is_loaded(doc.buf) then
        self:replace(doc)
      elseif event.code ~= 'stale_demand' and event.code ~= 'stale_revision' then
        if doc and doc.demand == event.id then
          for key in pairs(doc.wanted) do
            doc.assets[key] = doc.assets[key] or false
          end
          self:schedule()
        end
        warn(event.code .. ': ' .. event.message)
      end
    end
    return
  end
  local doc = self.by_id[event.doc]
  if not doc then
    return
  end
  -- Dependency notifications and session-wide revalidation aren't replies
  -- to this buffer's edits. Even if a newer splice overtook that index,
  -- placements from before the invalidation are no longer eligible.
  if event.event == 'objects' and self.pending[event.id] ~= doc then
    doc.edit = nil
  end
  if doc.revision ~= event.revision then
    return
  end
  if event.event == 'objects' then
    local edit, extent = doc.edit, nil
    invalidate(doc)
    doc.objects, doc.generation = event.objects, event.generation
    for _, object in ipairs(event.objects) do
      doc.renders[object.id] = object.render_revision
      if edit and object.id == edit.id then
        extent = object.extent
      end
    end
    -- Rust can still recognize a broken expression by its opening delimiter.
    -- Never let its old image transfer to a new object at the same position.
    local last = doc.last
    for _, anchor in ipairs(event.incomplete or {}) do
      if last and anchor.id == last.id then
        last.incomplete = anchor.extent
      end
      if edit and anchor.id == edit.id then
        extent = anchor.extent
      end
    end
    if last and not doc.renders[last.id] and not last.incomplete then
      doc.last = nil
    end
    -- The parser must agree that the same equation still owns both ends,
    -- even if there's no preview for it yet.
    if extent and vim.deep_equal(extent, edit.extent) then
      doc.edit = edit
    end
  elseif event.event == 'rendered' then
    if
      event.id ~= doc.demand
      or event.generation ~= doc.generation
      or doc.renders[event.object] ~= event.render_revision
    then
      return
    end
    local key = View.key(event)
    if not doc.wanted[key] then
      return
    end
    doc.assets[key] = event.asset or false
    if event.asset then
      local shown = event.asset.clipped or event.asset
      if doc.showing[key] == shown.path then
        return
      end
    end
  else
    return
  end
  self:schedule()
end

-- Reopen the complete overlay set before any new demand. One automatic retry
-- per failure episode; a persistently broken executable must not spin.
function Session:start()
  local path = service.resolve(self.config.service)
  local issue = service.check(path)
  if issue then
    self.failed = true
    warn(issue)
    return
  end
  self.failed = false
  self.client = Client.start(service.argv(path), function(event)
    self:receive(event)
  end, function(message, permanent)
    self:disconnect()
    if permanent then
      self.failed = true
      warn(message)
    elseif self.retried then
      self.failed = true
      warn(message .. " (use :lua require('curtain').rerender() to retry)")
    elseif next(self.docs) then
      self.retried = true
      self:start()
    end
  end)
  for _, doc in pairs(self.docs) do
    self:open(doc)
  end
end

function Session:disconnect()
  if self.client then
    self.client:stop()
  end
  self.client, self.pending = nil, {}
  self.view:reset()
end

function Session:stop()
  self.stopped = true
  self:disconnect()
  self.docs, self.by_id = {}, {}
end

---@param reopen boolean
---@param manual? boolean Only explicit rerender should retry a failed installation.
function Session:refresh(reopen, manual)
  if not next(self.docs) or (self.failed and not manual) then
    return
  end
  if reopen then
    self:disconnect()
  end
  self.retried = false
  if not self.client then
    self:start()
  else
    self.client:send({ op = 'revalidate' })
  end
end

---@param buf integer
function Session:detach(buf)
  local doc = self.docs[buf]
  if not doc then
    return
  end
  self.docs[buf], self.by_id[doc.id] = nil, nil
  self:send(doc, { op = 'close' })
  for win, view in pairs(self.view.windows) do
    if view.buf == buf then
      self.view:release(win)
    end
  end
  if next(self.docs) then
    self:schedule()
  else
    self.view.graphics:reset()
  end
end

---@param buf integer
function Session:attach(buf)
  if self.docs[buf] or self.stopped then
    return
  end
  local name = api.nvim_buf_get_name(buf)
  local path
  if vim.bo[buf].buftype == '' and name ~= '' and not name:match('^%a[%w+.-]*://') then
    path = vim.fs.normalize(name, { expand_env = false })
  end
  local root = self.config.root and self.config.root(buf, path)
  if not root then
    root = path and (vim.fs.root(path, { 'typst.toml', '.git' }) or vim.fs.dirname(path)) or vim.fn.getcwd()
  end
  local recovery = self.config.recovery
  if type(recovery) == 'function' then
    recovery = recovery(buf, path)
    assert(recovery == 'strict' or recovery == 'best_effort', 'curtain: recovery must return strict or best_effort')
  end
  self.serial = self.serial + 1
  local doc = {
    buf = buf,
    id = self.serial,
    revision = 1,
    path = path,
    root = vim.fs.normalize(root, { expand_env = false }),
    recovery = recovery,
    assets = {},
    renders = {},
    wanted = {},
    showing = {},
  }
  if
    not api.nvim_buf_attach(buf, false, {
      -- Byte notifications can be batched or follow on_lines (e.g. undo).
      -- Only narrow invalidation for one matching, single-line splice.
      on_bytes = function(_, _, tick, row, col, _, old_rows, old_cols, _, new_rows, new_cols)
        if self.docs[buf] ~= doc then
          return true
        end
        if doc.splice == nil and old_rows == 0 and new_rows == 0 then
          doc.splice = { row = row, col = col, tick = tick, old_end = col + old_cols, new_end = col + new_cols }
        else
          doc.splice = false
        end
      end,
      on_lines = function(_, _, tick, first, last, new_last)
        if self.docs[buf] ~= doc then
          return true
        end
        local lines = api.nvim_buf_get_lines(buf, first, new_last, false)
        local splice = doc.splice
        if not splice or splice.tick + 1 ~= tick or splice.row ~= first or last ~= first + 1 or last ~= new_last then
          splice = nil
        end
        local edit = View.local_edit(doc, splice)
        self.view:changed(buf, first, last, new_last, splice)
        local base = doc.revision
        doc.revision = base + 1
        invalidate(doc, edit)
        self:send(doc, {
          op = 'edit',
          base = base,
          revision = doc.revision,
          first = first,
          last = last,
          lines = lines,
        })
      end,
      on_reload = function()
        vim.schedule(function()
          self:replace(doc)
        end)
      end,
      on_detach = function()
        vim.schedule(function()
          if self.docs[buf] == doc then
            self:detach(buf)
          end
        end)
      end,
    })
  then
    return
  end
  self.docs[buf], self.by_id[doc.id] = doc, doc
  if self.client then
    self:open(doc)
  elseif not self.failed then
    self:start()
  end
  self:schedule()
end

local function same_demand(left, right, assets)
  if not left then
    return not next(right)
  end
  for key in pairs(left) do
    if not right[key] then
      return false
    end
  end
  for key, item in pairs(right) do
    -- Skipped conditional items have no asset. Leaving the equation must
    -- request them again even if their geometry and priority didn't change.
    local prev = left[key]
    if
      not prev
      or (assets[key] == nil and (prev.priority ~= item.priority or prev.require_document ~= item.require_document))
    then
      return false
    end
  end
  return true
end

function Session:frame()
  self.view:update(self.docs)
  for _, doc in pairs(self.docs) do
    -- Wait until all splits have contributed. A missing placement in any
    -- window, or a preview using the same key, needs an unconditional job.
    if doc.edit then
      for key, item in pairs(doc.wanted) do
        if item.object ~= doc.edit.id and doc.edit.keys[key] and doc.showing[key] then
          item.require_document = true
        end
      end
    end
    if doc.objects and not same_demand(doc.requested, doc.wanted, doc.assets) then
      -- Rust owns the result cache. Don't accumulate metadata for every
      -- window width the user visited during a long editing session.
      for key in pairs(doc.assets) do
        if not doc.wanted[key] then
          doc.assets[key] = nil
        end
      end
      -- Switching the preview shouldn't replay every visible result over
      -- IPC. Resubmit pending items only; the new demand supersedes the old.
      local items = {}
      for key, item in pairs(doc.wanted) do
        if doc.assets[key] == nil then
          items[#items + 1] = item
        end
      end
      doc.requested = doc.wanted
      doc.demand =
        self:send(doc, { op = 'demand', revision = doc.revision, generation = doc.generation, items = items })
    end
  end
end

-- Cursor moves must reveal source before the next redraw. Consume any
-- already-scheduled frame here too, rather than reconciling it twice.
function Session:present()
  self.scheduled = false
  if self.stopped or not self.client or not next(self.docs) then
    return
  end
  local ok, err = xpcall(self.frame, debug.traceback, self)
  if not ok then
    self.failed = true
    self:disconnect()
    warn(err)
  end
end

-- Coalesce one turn of redraw callbacks and streaming service events, without
-- a timer. Never mutate highlights, options or persistent marks during redraw.
function Session:schedule()
  if self.scheduled or self.stopped or not self.client or not next(self.docs) then
    return
  end
  self.scheduled = true
  vim.schedule(function()
    if self.scheduled then
      self:present()
      -- An autocmd waiting for input can run scheduled work without
      -- returning to Neovim's normal redraw cycle.
      if vim.fn.state('x') ~= '' then
        api.nvim__redraw({ flush = true })
      end
    end
  end)
end

return Session
