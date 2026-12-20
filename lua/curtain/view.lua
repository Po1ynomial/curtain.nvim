-- A frame is the union of the current tab's windows. Only physical PNG
-- resources are shared: every window owns a separate set of buffer extmarks.
local api = vim.api
local kitty = require('curtain.kitty')
local layout = require('curtain.layout')
local preview = require('curtain.preview')
local selection = require('curtain.selection')

---@class curtain.Position
---@field row integer
---@field col integer

---@class curtain.Extent
---@field start curtain.Position
---@field end curtain.Position

---@class curtain.Object
---@field id integer
---@field extent curtain.Extent
---@field fragments curtain.Extent[]
---@field kind 'inline'|'block'
---@field render_revision integer

---@class curtain.Asset
---@field path string
---@field width integer
---@field height integer

---@class curtain.Rendering: curtain.Asset
---@field clipped? curtain.Asset One-row crop, only for overflowing inline math

---@class curtain.Placement
---@field marks integer[]
---@field graphic curtain.Grid
---@field key string
---@field asset curtain.Asset
---@field first integer
---@field last integer
---@field start_col integer
---@field end_col integer
---@field kind curtain.LayoutKind
---@field width integer
---@field cols integer
---@field rows integer

---@class curtain.Window
---@field win integer
---@field buf integer
---@field ns integer
---@field saved table<string,integer|string>
---@field placed table<integer,curtain.Placement>
---@field preview? curtain.Preview

---@class curtain.View
---@field windows table<integer,curtain.Window>
---@field graphics curtain.Graphics
---@field size integer
local View = {}
View.__index = View

local options = { conceallevel = 2, concealcursor = 'nivc' }

---@param size? integer
---@return curtain.View
function View.new(size)
  return setmetatable({ windows = {}, graphics = kitty.new(), size = size or 11 }, View)
end

---@param win integer
---@param buf integer
---@return curtain.Window
function View:acquire(win, buf)
  local ns = api.nvim_create_namespace('curtain.window.' .. win)
  api.nvim__ns_set(ns, { wins = { win } })
  local saved = {}
  local wo = vim.wo[win][0] -- :setlocal, never change defaults for the next buffer
  for name, value in pairs(options) do
    saved[name] = wo[name]
    -- A split inherits the already managed options of its parent.
    if saved[name] == value then
      for _, parent in pairs(self.windows) do
        if parent.buf == buf then
          saved[name] = parent.saved[name]
          break
        end
      end
    else
      wo[name] = value
    end
  end
  local window = { win = win, buf = buf, ns = ns, saved = saved, placed = {} }
  self.windows[win] = window
  return window
end

---@param win integer
function View:release(win)
  local view = self.windows[win]
  if not view then
    return
  end
  self.windows[win] = nil
  if api.nvim_buf_is_loaded(view.buf) then
    api.nvim_buf_clear_namespace(view.buf, view.ns, 0, -1)
  end
  if api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == view.buf then
    local wo = vim.wo[win][0]
    for name, value in pairs(options) do
      if wo[name] == value then
        wo[name] = view.saved[name]
      end
    end
  end
end

function View:reset()
  for win in pairs(self.windows) do
    self:release(win)
  end
  self.graphics:reset()
end

local function extent_of(p)
  return {
    start = { row = p.first, col = p.start_col },
    ['end'] = { row = p.last, col = p.end_col },
  }
end

local function clear_marks(view, p)
  for _, mark in ipairs(p.marks) do
    api.nvim_buf_del_extmark(view.buf, view.ns, mark)
  end
end

local function remove(view, id)
  clear_marks(view, view.placed[id])
  view.placed[id] = nil
end

local function set_marks(view, p, obj, lines)
  p.marks = {}
  for _, mark in ipairs(layout.marks(p.kind, obj, lines, p.width, p.graphic, p.cols)) do
    p.marks[#p.marks + 1] = api.nvim_buf_set_extmark(view.buf, view.ns, mark.row, mark.col, mark.opts)
  end
end

-- Only the suffix can have changed. Reuse the grid if the display needs
-- new marks, or reveal source if the new layout would hide text.
local function update_block(view, id, p, line)
  local obj = { kind = 'block', extent = extent_of(p) }
  local lines = { [p.last] = line }
  local kind = layout.classify(obj, lines, p.kind == 'prefix')
  if not kind then
    remove(view, id)
  elseif kind ~= p.kind then
    clear_marks(view, p)
    p.kind = kind
    set_marks(view, p, obj, lines)
  end
end

-- The extmarks outside the splice follow the buffer themselves. Discard any
-- directly touched layout before redraw, without waiting for the service.
function View:changed(buf, first, last, new_last, col, line)
  for _, view in pairs(self.windows) do
    if view.buf == buf then
      -- The preview follows the splice. Recheck its anchor after the new
      -- index arrives, without blanking the last good image in between.
      if view.preview and first <= view.preview.row and (last ~= new_last or first < view.preview.row) then
        view.preview.row = -1
      end
      for id, p in pairs(view.placed) do
        if p.first >= last then
          p.first, p.last = p.first + new_last - last, p.last + new_last - last
        elseif p.last == first and col and col >= p.end_col then
          if p.kind ~= 'inline' then
            update_block(view, id, p, line)
          end
        elseif p.last >= first then
          remove(view, id)
        end
      end
    end
  end
end

local function contains(extent, row, col)
  local a, b = extent.start, extent['end']
  return (row > a.row or row == a.row and col >= a.col) and (row < b.row or row == b.row and col < b.col)
end

-- Objects are disjoint and ordered by source position.
local function first_visible(objects, row)
  local lo, hi = 1, #objects + 1
  while lo < hi do
    local mid = math.floor((lo + hi) / 2)
    if objects[mid].extent['end'].row < row then
      lo = mid + 1
    else
      hi = mid
    end
  end
  return lo
end

local function source(buf, first, last)
  local lines = {}
  for i, line in ipairs(api.nvim_buf_get_lines(buf, first, last + 1, true)) do
    lines[first + i - 1] = line
  end
  return lines
end

local function folded(first, last)
  if not vim.wo.foldenable then
    return false
  end
  for row = first, last do
    if vim.fn.foldclosed(row + 1) >= 0 then
      return true
    end
  end
  return false
end

---Share a result only when both the layout and raster density match.
---@param item table Demand item or rendered event
---@return string
function View.key(item)
  local cell = item.cell
  return table.concat({
    item.object,
    item.width_pt,
    item.size_pt,
    cell and cell.width or 0,
    cell and cell.height or 0,
  }, ':')
end

---@param doc curtain.Document
---@param obj curtain.Object
---@param width integer
---@param size integer
---@param cell {width:integer,height:integer}
---@param inside boolean
local function want(doc, obj, width, size, cell, inside)
  -- One key per geometry. Another split must not demote the active preview.
  local item = { object = obj.id, width_pt = obj.kind == 'inline' and 1 or width, size_pt = size, cell = cell }
  local key = View.key(item)
  if inside then
    item.priority = 'preview'
  end
  if inside or not doc.wanted[key] then
    doc.wanted[key] = item
  end
  return key
end

---@param v curtain.Window
---@param obj curtain.Object
---@param kind curtain.LayoutKind
---@param lines table<integer,string>
---@param key string
---@param asset curtain.Asset
function View:place(v, obj, kind, lines, key, asset, width, cw, ch)
  local cols, rows = layout.fit(kind, asset, width, cw, ch, kitty.limit)
  local graphic = self.graphics:use(asset.path, cols, rows)
  local a, b = obj.extent.start, obj.extent['end']
  local current = v.placed[obj.id]
  -- Extmarks already followed edits on other rows. Don't recreate all the
  -- neighboring images just because Rust returned a new object index.
  if
    current
    and current.graphic == graphic
    and current.key == key
    and current.width == width
    and current.kind == kind
    and current.first == a.row
    and current.last == b.row
    and current.start_col == a.col
    and current.end_col == b.col
  then
    return
  end
  if current then
    remove(v, obj.id)
  end
  local p = {
    graphic = graphic,
    key = key,
    asset = asset,
    kind = kind,
    first = a.row,
    last = b.row,
    start_col = a.col,
    end_col = b.col,
    width = width,
    cols = cols,
    rows = rows,
  }
  set_marks(v, p, obj, lines)
  v.placed[obj.id] = p
end

-- Called in the actual window so foldclosed() observes its local fold state.
---@param v curtain.Window
---@param doc curtain.Document
function View:draw(v, doc, active, cw, ch)
  local selected = active and selection.current()
  local cursor = api.nvim_win_get_cursor(v.win)
  if not doc.objects then
    if v.preview and active and not selected then
      local p = v.preview
      self.graphics:use(p.asset.path, p.cols, p.rows)
    else
      preview.clear(v)
    end
    for id, p in pairs(v.placed) do
      -- Untouched placements track line shifts even while the replacement
      -- index is in flight. Moving onto one must still reveal it immediately.
      local extent = extent_of(p)
      if active and (selected and selected(extent) or not selected and contains(extent, cursor[1] - 1, cursor[2])) then
        remove(v, id)
      else
        self.graphics:use(p.asset.path, p.cols, p.rows)
      end
    end
    return
  end
  local info = vim.fn.getwininfo(v.win)[1]
  local width = math.max(1, info.width - info.textoff)
  local cell = { width = cw, height = ch }
  local pt = math.min(4094, math.max(1, math.floor(width * self.size * cw / ch + 0.5)))
  local keep = {}
  local target, full
  if active and not selected and doc.incomplete and contains(doc.incomplete, cursor[1] - 1, cursor[2]) then
    if not folded(doc.incomplete.start.row, doc.incomplete['end'].row) then
      target, full = doc.incomplete, doc.last.asset
    end
  end
  for i = first_visible(doc.objects, info.topline - 1), #doc.objects do
    local obj = doc.objects[i]
    local a, b = obj.extent.start, obj.extent['end']
    if a.row >= info.botline then
      break
    end
    if not folded(a.row, b.row) then
      local inside = active and not selected and contains(obj.extent, cursor[1] - 1, cursor[2])
      local lines = obj.kind == 'inline' and {} or source(v.buf, a.row, b.row)
      local kind = layout.classify(obj, lines)
      -- Preview also works where the surrounding text precludes concealment.
      local key = (inside or kind) and want(doc, obj, pt, self.size, cell, inside)
      if inside then
        -- Even if an inactive split already shows the same one-row crop,
        -- a new full image must redraw the preview.
        doc.showing[key] = false
        target = obj.extent
        full = doc.assets[key]
        if full then
          if not doc.last or doc.last.asset ~= full then
            doc.last = { id = obj.id, asset = full }
          end
        elseif doc.last and doc.last.id == obj.id then
          full = doc.last.asset
        end
      elseif kind and not (selected and selected(obj.extent)) then
        local current = v.placed[obj.id]
        local asset = doc.assets[key]
        if asset then
          asset = asset.clipped or asset
        end
        -- Until the replacement arrives only keep an already-visible, indirect
        -- hit. An explicit unavailable result (false) always reveals source.
        if asset == nil and current and current.key == key then
          asset = current.asset
        end
        if asset then
          self:place(v, obj, kind, lines, key, asset, width, cw, ch)
          keep[obj.id] = true
        end
        -- A fresh generation often returns the same PNG for every
        -- neighbor. Only skip redraw if *all* interested splits have it.
        local path = asset and asset.path or false
        local previous = doc.showing[key]
        doc.showing[key] = (previous == nil or previous == path) and path or false
      end
    end
  end
  for id in pairs(v.placed) do
    if not keep[id] then
      remove(v, id)
    end
  end
  if full then
    preview.show(v, self.graphics, target, full, info, cw, ch)
  else
    preview.clear(v)
  end
end

---@param docs table<integer,curtain.Document>
function View:update(docs)
  for _, doc in pairs(docs) do
    doc.wanted, doc.showing = {}, {}
  end
  local visible = {}
  for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
    local buf = api.nvim_win_get_buf(win)
    if docs[buf] and not api.nvim_win_get_config(win).hide then
      visible[win] = buf
    end
  end
  for win, v in pairs(self.windows) do
    if visible[win] ~= v.buf then
      self:release(win)
    end
  end
  self.graphics:begin()
  local cw, ch = self.graphics:cell()
  cw, ch = math.max(1, math.floor(cw + 0.5)), math.max(1, math.floor(ch + 0.5))
  local active = api.nvim_get_current_win()
  -- Read the active selection before any temporary window switch.
  if visible[active] then
    local buf = visible[active]
    self:draw(self.windows[active] or self:acquire(active, buf), docs[buf], true, cw, ch)
    visible[active] = nil
  end
  for win, buf in pairs(visible) do
    local v = self.windows[win] or self:acquire(win, buf)
    api.nvim_win_call(win, function()
      self:draw(v, docs[buf], false, cw, ch)
    end)
  end
  self.graphics:finish()
end

return View
