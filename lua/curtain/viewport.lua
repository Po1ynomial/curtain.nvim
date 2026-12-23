-- Screen rows occupied by buffer lines in one window. Buffer rows are
-- zero-based; [top, bottom) includes partially displayed lines.
local api = vim.api

---@class curtain.Viewport
---@field win integer
---@field width integer
---@field height integer
---@field textcol integer First text column on the screen (one-based)
---@field saved vim.fn.winsaveview.ret
---@field top integer
---@field bottom integer
local Viewport = {}
Viewport.__index = Viewport

---@param win integer Current window
---@return curtain.Viewport
function Viewport.capture(win)
  local info = vim.fn.getwininfo(win)[1]
  local saved = vim.fn.winsaveview()
  local top = saved.topline - 1
  -- botline only covers complete lines. Measure from the first visible
  -- wrap, charging only the part of the top filler still on screen.
  local visible = api.nvim_win_text_height(win, {
    start_row = top,
    start_vcol = saved.skipcol,
    max_height = math.max(1, info.height - saved.topfill),
  })
  return setmetatable({
    win = win,
    width = math.max(1, info.width - info.textoff),
    height = info.height,
    textcol = info.wincol + info.textoff,
    saved = saved,
    top = top,
    bottom = math.max(info.botline, visible.end_row + 1),
  }, Viewport)
end

-- Measure whole buffer lines, not the wraps containing the delimiters.
-- start_vcol excludes filler above the first row. A cursor-local preview
-- inside a multiline source is the only reservation we must subtract.
---@param first integer
---@param last integer
---@param prev? curtain.Preview
---@return integer
function Viewport:span(first, last, prev)
  local own = 0
  if prev then
    local gap = prev.row + (prev.above and 0 or 1)
    if first < gap and gap <= last then
      own = prev.rows
    end
  end
  local height = api.nvim_win_text_height(self.win, {
    start_row = first,
    start_vcol = 0,
    end_row = last,
    max_height = self.height + own,
  })
  return math.min(self.height, height.all - own)
end

-- Space on the chosen side of a line, including any existing reservation
-- there. Unlike screenpos(), this can measure up to a clipped anchor.
---@param row integer
---@param above boolean
---@return integer
function Viewport:room(row, above)
  if row < self.top then
    return 0
  elseif above and row == self.top then
    return self.saved.topfill
  end
  local occupied = api.nvim_win_text_height(self.win, {
    start_row = self.top,
    start_vcol = self.saved.skipcol,
    end_row = row,
    end_vcol = above and 0 or nil,
    max_height = self.height,
  }).all + self.saved.topfill
  return above and occupied or math.max(0, self.height - occupied)
end

return Viewport
