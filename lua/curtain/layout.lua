local M = {}

---@alias curtain.LayoutKind 'inline'|'isolated'|'prefix'|'suffix'

---@class curtain.LayoutMark
---@field row integer
---@field col integer
---@field opts vim.api.keyset.set_extmark

local CONCEAL_PRIORITY = 225
local IMAGE_PRIORITY = 230

---Prefix and suffix name the text that stays on the source row.
---@param object curtain.Object
---@param lines table<integer, string> Full lines by zero-based buffer row
---@param prefix? boolean Known prefix status when only the closing row changed
---@return curtain.LayoutKind?
function M.classify(object, lines, prefix)
  local first, last = object.extent.start, object.extent['end']
  local single = first.row == last.row
  if object.kind == 'inline' then
    return single and 'inline' or nil
  end

  -- Protocol columns are byte offsets, and the end is exclusive.
  if prefix == nil then
    prefix = lines[first.row]:sub(1, first.col):find('%S') ~= nil
  end
  local suffix = lines[last.row]:find('%S', last.col + 1)
  if not prefix and not suffix then
    return 'isolated'
  end
  if not single or (prefix and suffix) then
    return nil
  end
  return prefix and 'prefix' or 'suffix'
end

---@param n number
---@return integer
local function cells(n)
  return math.max(1, math.floor(n + 0.5))
end

---@param kind curtain.LayoutKind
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

---@param kind curtain.LayoutKind?
---@param object curtain.Object
---@param lines table<integer, string> Full lines by zero-based buffer row
---@param width integer Available text columns
---@param graphic curtain.Grid
---@param cols integer Grid columns, not the byte length of a Kitty row
---@return curtain.LayoutMark[]
function M.marks(kind, object, lines, width, graphic, cols)
  if not kind or kind ~= M.classify(object, lines) or #graphic.lines == 0 then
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

  local first, last = object.extent.start, object.extent['end']
  local padding = math.max(0, math.floor((width - cols) / 2))
  local carriers = 0
  if kind == 'isolated' then
    -- With conceal-aware wrapping, each fully concealed row carries one
    -- image row. Include indentation to avoid wraps, and count empty rows
    -- even though the protocol omits them from fragments.
    carriers = math.min(last.row - first.row + 1, #graphic.lines)
    for i = 1, carriers do
      local row = first.row + i - 1
      if #lines[row] > 0 then
        add(row, 0, CONCEAL_PRIORITY, {
          end_row = row,
          end_col = #lines[row],
          -- Keep trailing whitespace concealed as the closing row grows.
          end_right_gravity = row == last.row,
          conceal = '',
        })
      end
      add(row, 0, IMAGE_PRIORITY, {
        virt_text = { { graphic.lines[i], graphic.hl } },
        virt_text_pos = 'overlay',
        virt_text_win_col = padding,
      })
    end
    if first.row + carriers <= last.row then
      -- Unlike a byte range, conceal_lines includes its end row.
      add(first.row + carriers, 0, CONCEAL_PRIORITY, { end_row = last.row, conceal_lines = '' })
    end
  else
    -- Inline and boundary objects own only the exact single-line extent.
    add(first.row, first.col, CONCEAL_PRIORITY, { end_row = last.row, end_col = last.col, conceal = '' })
    if kind == 'inline' then
      add(first.row, first.col, IMAGE_PRIORITY, {
        virt_text = { { graphic.lines[1], graphic.hl } },
        virt_text_pos = 'inline',
      })
      return marks
    end
  end

  -- Boundary images have no carriers: put the entire image before a
  -- suffix or after a prefix. Isolated images need only the overflow.
  if carriers < #graphic.lines then
    add(last.row, 0, IMAGE_PRIORITY, M.virtual(graphic, padding, kind == 'suffix', carriers))
  end
  return marks
end

return M
