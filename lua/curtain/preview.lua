-- The reservation belongs to the editing target, not to a particular PNG
-- or viewport position. Scrolling can clip it just like ordinary text.
local api = vim.api
local kitty = require('curtain.kitty')
local layout = require('curtain.layout')
local M = {}

---@class curtain.Reservation
---@field key string
---@field row integer
---@field above boolean
---@field rows integer

---@class curtain.Preview: curtain.Reservation
---@field mark integer
---@field padding integer
---@field graphic integer
---@field asset curtain.Asset
---@field cols integer

---@param v curtain.Window
function M.clear(v)
  if v.preview then
    api.nvim_buf_del_extmark(v.buf, v.ns, v.preview.mark)
    v.preview = nil
  end
end

-- Reserve outside both boundary lines. When the whole source fills the
-- window, only the editing line and preview need to fit together.
---@return curtain.Reservation
local function reserve(prev, viewport, id, extent, cols, rows)
  local first, last = extent.start.row, extent['end'].row
  local cursor = viewport.saved.lnum - 1
  local height = viewport:span(first, last, prev)
  if height >= viewport.height and first ~= last then
    first, last = cursor, cursor
    height = viewport:span(cursor, cursor)
  end
  local key = table.concat({ id, first, last, cursor, height, viewport.width, viewport.height, cols, rows }, ':')
  if prev and prev.key == key then
    return prev
  end

  local budget = math.min(rows, viewport.height - height)
  local before = viewport:room(first, true)
  local after = before < budget and viewport:room(last, false) or 0
  local above = before >= budget or before > after
  return {
    key = key,
    row = above and first or last,
    above = above,
    rows = math.min(budget, above and before or after),
  }
end

local function place(v, graphics, plan, base, cols, rows, padding, variant)
  local prev = v.preview
  local graphic = graphics:use((variant or base).path, cols, rows)
  if prev == plan and prev.graphic == graphic.id and prev.padding == padding then
    return
  end
  local opts = layout.virtual(graphic, padding, plan.above)
  opts.id = prev and prev.mark
  opts.right_gravity = false
  v.preview = {
    key = plan.key,
    mark = api.nvim_buf_set_extmark(v.buf, v.ns, plan.row, 0, opts),
    graphic = graphic.id,
    row = plan.row,
    above = plan.above,
    padding = padding,
    asset = base,
    cols = cols,
    rows = rows,
  }
end

-- The extmark follows edits, but the tint belongs to the old source.
function M.pending(v, graphics)
  local prev = v.preview
  place(v, graphics, prev, prev.asset, prev.cols, prev.rows, prev.padding)
end

---@param v curtain.Window
---@param graphics curtain.Graphics
---@param extent curtain.Extent
---@param image curtain.LastPreview
---@param viewport curtain.Viewport
---@param cw number
---@param ch number
---@param decorate? fun(): curtain.Asset|false|nil
function M.show(v, graphics, extent, image, viewport, cw, ch, decorate)
  local cols, rows = layout.fit('block', image.asset, viewport.width, cw, ch, kitty.limit)
  local prev = v.preview
  local plan = reserve(prev, viewport, image.id, extent, cols, rows)
  if plan.rows == 0 then
    -- Keep ownership even if a single wrapped line fills the window.
    return M.clear(v)
  end
  if plan.rows < rows then
    cols = math.max(1, math.floor(cols * plan.rows / rows + 0.5))
    rows = plan.rows
  end
  local first = vim.fn.screenpos(v.win, extent.start.row + 1, extent.start.col + 1)
  local padding = math.min(viewport.width - cols, math.max(0, first.col - viewport.textcol))
  place(v, graphics, plan, image.asset, cols, rows, padding, decorate and decorate())
end

return M
