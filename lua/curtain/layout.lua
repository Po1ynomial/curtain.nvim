local M = {}

---The concealment range may absorb whitespace outside the equation extent.
---@class curtain.Layout
---@field first integer
---@field last integer
---@field start_col integer
---@field end_col integer
---@field owns_last? boolean
---@field reserve_first? boolean
---@field reserve_last? boolean
---@field top? integer First fully owned row (blocks only)
---@field bottom? integer Exclusive end of fully owned rows (blocks only)

---@class curtain.LayoutMark
---@field row integer
---@field col integer
---@field opts vim.api.keyset.set_extmark

local CONCEAL_PRIORITY = 225
local IMAGE_PRIORITY = 230

---@param kind 'inline'|'block'
---@param extent curtain.Extent
---@param opening? string
---@param closing? string
---@param cursor? curtain.Position Active window only
---@return curtain.Layout?
function M.plan(kind, extent, opening, closing, cursor)
  local first, last = extent.start, extent['end']
  if kind == 'inline' then
    if first.row ~= last.row then
      return nil
    end
    return { first = first.row, last = last.row, start_col = first.col, end_col = last.col }
  end

  -- Preserve exterior text and the active cursor, including the insertion
  -- point just past the closing dollar. The equation extent never changes.
  assert(opening and closing)
  local prefix = opening:sub(1, first.col):find('%S') ~= nil
  local suffix = closing:find('%S', last.col + 1) ~= nil
  local reserve_first = prefix or (cursor ~= nil and cursor.row == first.row and cursor.col < first.col)
  local reserve_last = suffix or (cursor ~= nil and cursor.row == last.row and cursor.col >= last.col)
  local top = first.row + (reserve_first and 1 or 0)
  local bottom = last.row + (reserve_last and 0 or 1)
  -- An empty interval fits a virtual image. A negative one would require
  -- the same source row to appear both above and below the display.
  if top > bottom then
    return nil
  end
  local owns_first = top < bottom and not reserve_first
  local owns_last = top < bottom and not reserve_last
  return {
    first = first.row,
    last = last.row,
    reserve_first = reserve_first,
    reserve_last = reserve_last,
    top = top,
    bottom = bottom,
    start_col = owns_first and 0 or first.col,
    end_col = owns_last and #closing or last.col,
    owns_last = owns_last,
  }
end

---@param n number
---@return integer
local function cells(n)
  return math.max(1, math.floor(n + 0.5))
end

---@param kind 'inline'|'block'
---@param asset curtain.Asset
---@param width integer Available text columns
---@param cell_w number Cell width in pixels
---@param cell_h number Cell height in pixels
---@param limit integer Kitty's maximum grid dimension
---@return integer cols, integer rows
function M.fit(kind, asset, width, cell_w, cell_h, limit)
  local cols, rows = asset.width / cell_w, asset.height / cell_h
  if kind == 'inline' then
    -- A split must not change the inline type scale. Neovim handles the
    -- line's wrap/truncation; only the placeholder protocol limits columns.
    return math.min(limit, cells(cols / rows)), 1
  end

  -- Shrink both axes together before rounding to whole cells.
  local available = math.max(1, math.min(width, limit))
  local scale = math.min(1, available / cols, limit / rows)
  return cells(cols * scale), cells(rows * scale)
end

---Virtual image rows shared by boundary blocks, display overflow and previews.
---@param graphic curtain.Grid
---@param padding integer
---@param above boolean
---@param skip? integer
---@return vim.api.keyset.set_extmark
function M.virtual(graphic, padding, above, skip)
  local virtual = {}
  local indent = string.rep(' ', padding)
  for i = (skip or 0) + 1, #graphic.lines do
    local chunks = { { graphic.lines[i], graphic.hl } }
    if padding > 0 then
      table.insert(chunks, 1, { indent, '' })
    end
    virtual[#virtual + 1] = chunks
  end
  return {
    priority = IMAGE_PRIORITY,
    virt_lines = virtual,
    virt_lines_above = above,
    virt_lines_overflow = 'trunc',
  }
end

---@param plan curtain.Layout?
---@param width integer Available text columns
---@param graphic curtain.Grid
---@param cols integer Grid columns, not the byte length of a Kitty row
---@return curtain.LayoutMark[]
function M.marks(plan, width, graphic, cols)
  if not plan or #graphic.lines == 0 then
    return {}
  end

  ---@type curtain.LayoutMark[]
  local marks = {}
  ---@param row integer
  ---@param col integer
  ---@param priority integer
  ---@param opts vim.api.keyset.set_extmark
  local function add(row, col, priority, opts)
    opts.priority = priority
    opts.invalidate = true
    marks[#marks + 1] = { row = row, col = col, opts = opts }
  end

  add(plan.first, plan.start_col, CONCEAL_PRIORITY, {
    end_row = plan.last,
    end_col = plan.end_col,
    end_right_gravity = plan.owns_last,
    conceal = '',
  })

  local top, bottom = plan.top, plan.bottom
  if not top or not bottom then
    add(plan.first, plan.start_col, IMAGE_PRIORITY, {
      virt_text = { { graphic.lines[1], graphic.hl } },
      virt_text_pos = 'inline',
    })
    return marks
  end

  local padding = math.max(0, math.floor((width - cols) / 2))
  local carriers = math.min(bottom - top, #graphic.lines)
  for i = 1, carriers do
    add(top + i - 1, 0, IMAGE_PRIORITY, {
      virt_text = { { graphic.lines[i], graphic.hl } },
      virt_text_pos = 'overlay',
      virt_text_win_col = padding,
    })
  end
  if top + carriers < bottom then
    -- Unlike a byte range, conceal_lines includes its end row.
    add(top + carriers, 0, CONCEAL_PRIORITY, { end_row = bottom - 1, conceal_lines = '' })
  elseif carriers < #graphic.lines then
    -- Keep the continuation on the final carrier. A preview above the
    -- following row must not interrupt the image.
    local anchor = carriers > 0 and top + carriers - 1 or plan.last
    local above = carriers == 0 and plan.reserve_last == true
    add(anchor, 0, IMAGE_PRIORITY, M.virtual(graphic, padding, above, carriers))
  end
  return marks
end

return M
