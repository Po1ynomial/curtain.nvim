-- A frame is the union of the current tab's windows. Only physical PNG
-- resources are shared: every window owns a separate set of buffer extmarks.
local api = vim.api
local kitty = require('curtain.kitty')
local layout = require('curtain.layout')
local preview = require('curtain.preview')
local selection = require('curtain.selection')
local Viewport = require('curtain.viewport')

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
---@field extent curtain.Extent Private copy that follows splices before the next index
---@field kind 'inline'|'block'
---@field reserve_first? boolean
---@field reserve_last? boolean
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

local function cursor_in(win)
  local pos = api.nvim_win_get_cursor(win)
  return { row = pos[1] - 1, col = pos[2] }
end

local function plan_for(buf, kind, extent, cursor)
  if kind == 'inline' then
    return layout.plan(kind, extent)
  end
  local first, last = extent.start.row, extent['end'].row
  local opening = api.nvim_buf_get_lines(buf, first, first + 1, true)[1]
  local closing = first == last and opening or api.nvim_buf_get_lines(buf, last, last + 1, true)[1]
  return layout.plan(kind, extent, opening, closing, cursor)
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

-- Source edits and cursor motion can both change which rows are reserved.
-- Otherwise Neovim already moved the marks with the source.
local function reconcile(view, p, plan, force)
  if p.marks then
    if not force and p.reserve_first == plan.reserve_first and p.reserve_last == plan.reserve_last then
      return
    end
    clear_marks(view, p)
  end
  p.reserve_first, p.reserve_last = plan.reserve_first, plan.reserve_last
  p.marks = {}
  for _, mark in ipairs(layout.marks(plan, p.width, p.graphic, p.cols)) do
    p.marks[#p.marks + 1] = api.nvim_buf_set_extmark(view.buf, view.ns, mark.row, mark.col, mark.opts)
  end
end

-- While the index is in flight, use the tracked extent and current buffer.
local function refresh(view, id, p, cursor, splice)
  if p.kind == 'inline' then
    return true
  end
  local plan = plan_for(view.buf, p.kind, p.extent, cursor)
  if not plan then
    remove(view, id)
    return false
  end
  -- Right gravity tracks inserted lines above the block, but it also
  -- moves a column-zero anchor past newly inserted indentation.
  local moved_anchor = splice and splice.col == 0 and not p.reserve_first
  reconcile(view, p, plan, moved_anchor)
  return true
end

-- A single-line splice outside the delimiters preserves the equation.
-- Its end column moves with the opener only when they share a row.
local function track_splice(extent, splice)
  local a, b = extent.start, extent['end']
  if splice.row == a.row and splice.old_end <= a.col then
    local delta = splice.new_end - splice.old_end
    a.col = a.col + delta
    if a.row == b.row then
      b.col = b.col + delta
    end
    return true
  end
  return splice.row == b.row and splice.col >= b.col
end

-- The extmarks outside the splice follow the buffer themselves. Discard any
-- directly touched layout before redraw, without waiting for the service.
---@param splice? curtain.Splice
function View:changed(buf, first, last, new_last, splice)
  local active = api.nvim_get_current_win()
  for _, view in pairs(self.windows) do
    if view.buf == buf then
      local cursor = view.win == active and cursor_in(active) or nil
      -- The preview follows the splice. Recheck its anchor after the new
      -- index arrives, without blanking the last good image in between.
      local prev = view.preview
      if prev and first <= prev.row and (last ~= new_last or first < prev.row) then
        local row = api.nvim_buf_get_extmark_by_id(buf, view.ns, prev.mark, {})[1] or -1
        if row ~= prev.row then
          prev.row, prev.key = row, ''
        end
      end
      for id, p in pairs(view.placed) do
        local a, b = p.extent.start, p.extent['end']
        if a.row >= last then
          a.row, b.row = a.row + new_last - last, b.row + new_last - last
        elseif splice and track_splice(p.extent, splice) then
          refresh(view, id, p, cursor, splice)
        elseif b.row >= first then
          remove(view, id)
        end
      end
    end
  end
end

local function contains(extent, cursor)
  local row, col = cursor.row, cursor.col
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

-- Keep two default wheel steps of block layout on either side of the window.
-- A block can conceal all but one source row, so charge it only one row of
-- the margin. Inline images don't need offscreen placements.
local OVERSCAN = 6

local function candidates(objects, viewport)
  local top, bottom = viewport.top, viewport.bottom
  -- The previous row's virtual continuation can still be on screen.
  local block_top = top - (viewport.saved.topfill > 0 and 1 or 0)
  local i = first_visible(objects, block_top)
  local first, stop = block_top - OVERSCAN, bottom + OVERSCAN
  while i > 1 do
    local obj = objects[i - 1]
    local a, b = obj.extent.start.row, obj.extent['end'].row
    if b < first then
      break
    end
    if obj.kind == 'block' then
      first = first - (b - a)
    end
    i = i - 1
  end

  return function()
    while i <= #objects do
      local obj = objects[i]
      local a, b = obj.extent.start.row, obj.extent['end'].row
      if a >= stop then
        return
      end
      i = i + 1
      local block = obj.kind == 'block'
      if a < bottom and b >= (block and block_top or top) then
        return obj, 'visible'
      elseif block then
        if a >= bottom then
          stop = stop + (b - a)
        end
        return obj, 'prefetch'
      end
    end
  end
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

-- Editing ownership is independent of which lines the last redraw covered.
local function editing(objects, cursor)
  for i = first_visible(objects, cursor.row), #objects do
    local obj = objects[i]
    local extent = obj.extent
    if extent.start.row > cursor.row then
      break
    end
    if contains(extent, cursor) and not folded(extent.start.row, extent['end'].row) then
      return obj
    end
  end
end

---Share a result only when both the layout and raster density match.
---@param item table Demand item or rendered event
---@return string
function View.geometry(item)
  local cell = item.cell
  return table.concat({
    item.object,
    item.width_pt,
    item.size_pt,
    cell and cell.width or 0,
    cell and cell.height or 0,
  }, ':')
end

function View.key(item)
  local key, cursor = View.geometry(item), item.cursor
  if cursor then
    return table.concat({ key, cursor.row, cursor.col, cursor.insert and 1 or 0, unpack(cursor.color) }, ':')
  end
  return key
end

local priorities = { preview = 1, visible = 2, prefetch = 3 }

---@param doc curtain.Document
---@param obj curtain.Object
---@param width integer
---@param size integer
---@param cell {width:integer,height:integer}
---@param priority 'preview'|'visible'|'prefetch'
---@return string
local function want(doc, obj, width, size, cell, priority)
  -- Splits share one key per geometry. Keep the most urgent request.
  local item = { object = obj.id, width_pt = obj.kind == 'inline' and 1 or width, size_pt = size, cell = cell }
  local key = View.key(item)
  local previous = doc.wanted[key]
  if not previous or priorities[priority] < priorities[previous.priority] then
    item.priority = priority
    doc.wanted[key] = item
  end
  return key
end

-- Only request a tint once the ordinary image is usable. The cursor key
-- never replaces the ordinary key shared by other splits and recovery.
local function highlight(doc, key, extent, pos)
  local mode = api.nvim_get_mode().mode:sub(1, 1)
  local insert = mode == 'i' or mode == 'R'
  local a, b = extent.start, extent['end']
  if pos.row == a.row and pos.col == a.col or not insert and pos.row == b.row and pos.col == b.col - 1 then
    return
  end
  local fg = api.nvim_get_hl(0, { name = 'CurtainPreviewHighlight', link = false, create = false }).fg
  if not fg then
    return
  end
  local color = { math.floor(fg / 65536), math.floor(fg / 256) % 256, fg % 256 }
  local cursor = { row = pos.row, col = pos.col, insert = insert, color = color }
  local last = doc.selection
  if
    last
    and last.key == key
    and last.cursor.row == pos.row
    and last.cursor.insert == insert
    and last.columns[1] <= pos.col
    and pos.col < last.columns[2]
    and vim.deep_equal(color, last.cursor.color)
  then
    cursor = last.cursor
  end
  local item = vim.tbl_extend('force', doc.wanted[key], { cursor = cursor })
  local variant = View.key(item)
  doc.wanted[variant] = item
  return doc.assets[variant]
end

---@param v curtain.Window
---@param obj curtain.Object
---@param plan curtain.Layout
---@param key string
---@param asset curtain.Asset
function View:place(v, obj, plan, key, asset, width, cw, ch)
  local cols, rows = layout.fit(obj.kind, asset, width, cw, ch, kitty.limit)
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
    and current.kind == obj.kind
    and current.extent.start.row == a.row
    and current.extent['end'].row == b.row
    and current.extent.start.col == a.col
    and current.extent['end'].col == b.col
  then
    reconcile(v, current, plan)
    return
  end
  if current then
    remove(v, obj.id)
  end
  local p = {
    graphic = graphic,
    key = key,
    asset = asset,
    kind = obj.kind,
    extent = { start = { row = a.row, col = a.col }, ['end'] = { row = b.row, col = b.col } },
    width = width,
    cols = cols,
    rows = rows,
  }
  reconcile(v, p, plan)
  v.placed[obj.id] = p
end

---@param graphics curtain.Graphics
---@param v curtain.Window
---@param active boolean
---@param selected curtain.Selection?
---@param cursor curtain.Position?
local function draw_pending(graphics, v, active, selected, cursor)
  local prev = v.preview
  if prev and active and not selected then
    preview.pending(v, graphics)
  else
    preview.clear(v)
  end
  for id, p in pairs(v.placed) do
    -- Untouched placements track line shifts even while the replacement
    -- index is in flight. Moving onto one must still reveal it immediately.
    if cursor and (selected and selected(p.extent) or not selected and contains(p.extent, cursor)) then
      remove(v, id)
    elseif refresh(v, id, p, cursor) then
      graphics:use(p.asset.path, p.cols, p.rows)
    end
  end
end

---@param doc curtain.Document
---@param obj curtain.Object
---@param key string
---@return curtain.LastPreview?
local function preview_image(doc, obj, key)
  local full, last = doc.assets[key], doc.last
  if full then
    if not last or last.id ~= obj.id or last.asset ~= full then
      doc.last = { id = obj.id, asset = full }
    end
    return doc.last
  end
  if last and last.id == obj.id then
    return last
  end
end

---@param doc curtain.Document
---@param current curtain.Placement?
---@param key string
---@return curtain.Asset?
local function placement_asset(doc, current, key)
  local asset = doc.assets[key]
  if asset then
    return asset.clipped or asset
  end
  -- Only reuse an existing placement while pending. An explicit unavailable
  -- result (false) always reveals source.
  if asset == nil and current and current.key == key then
    return current.asset
  end
end

-- Called in the actual window so foldclosed() observes its local fold state.
---@param v curtain.Window
---@param doc curtain.Document
---@param active boolean
function View:draw(v, doc, active, cw, ch)
  local selected = active and selection.current() or nil
  local cursor = active and cursor_in(v.win) or nil
  if not doc.objects then
    return draw_pending(self.graphics, v, active, selected, cursor)
  end
  local viewport = Viewport.capture(v.win)
  local width = viewport.width
  local cell = { width = cw, height = ch }
  -- Limit the space Typst adds for numbering, not the space available
  -- to fit and center a naturally wider formula.
  local layout_width = math.min(width, 100)
  local pt = math.min(4094, math.max(1, math.floor(layout_width * self.size * cw / ch + 0.5)))
  local keep = {}
  local focus, target, image, decorate
  if cursor and not selected then
    focus = editing(doc.objects, cursor)
    if focus then
      local key = want(doc, focus, pt, self.size, cell, 'preview')
      -- A new full image must redraw even if a split shows the same crop.
      doc.showing[key] = false
      target, image = focus.extent, preview_image(doc, focus, key)
      if doc.preview_highlight and doc.assets[key] then
        decorate = function()
          return highlight(doc, key, target, cursor)
        end
      end
    elseif doc.last and doc.last.incomplete then
      local extent = doc.last.incomplete
      if contains(extent, cursor) and not folded(extent.start.row, extent['end'].row) then
        target, image = extent, doc.last
      end
    end
  end
  for obj, priority in candidates(doc.objects, viewport) do
    if obj ~= focus and not folded(obj.extent.start.row, obj.extent['end'].row) then
      local plan = plan_for(v.buf, obj.kind, obj.extent, cursor)
      if plan then
        local key = want(doc, obj, pt, self.size, cell, priority)
        if not (selected and selected(obj.extent)) then
          local asset = placement_asset(doc, v.placed[obj.id], key)
          if asset then
            self:place(v, obj, plan, key, asset, width, cw, ch)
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
  end
  for id in pairs(v.placed) do
    if not keep[id] then
      remove(v, id)
    end
  end
  if target and image then
    preview.show(v, self.graphics, target, image, viewport, cw, ch, decorate)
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
    -- neovim/neovim#43444: with a decoration provider, changing the height
    -- of any line can leave the cursor below the window. Ask Neovim to
    -- revalidate its own view without restoring a stale scroll position.
    if vim.fn.winline() > vim.fn.winheight(0) then
      vim.fn.winrestview(vim.empty_dict())
    end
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
