-- Preview is one window-local virtual-line mark, never a concealment. Its
-- lifetime is shorter than the document's last successful full image.
local api = vim.api
local kitty = require('curtain.kitty')
local layout = require('curtain.layout')
local M = {}

---@class curtain.Preview
---@field mark integer
---@field row integer
---@field above boolean
---@field padding integer
---@field graphic integer
---@field asset curtain.Asset
---@field cols integer
---@field rows integer

---@param v curtain.Window
function M.clear(v)
  if v.preview then
    api.nvim_buf_del_extmark(v.buf, v.ns, v.preview.mark)
    v.preview = nil
  end
end

---@param v curtain.Window
---@param graphics curtain.Graphics
---@param extent curtain.Extent
---@param asset curtain.Asset
---@param info table getwininfo() in this window
---@param cw number
---@param ch number
function M.show(v, graphics, extent, asset, info, cw, ch)
  local width = math.max(1, info.width - info.textoff)
  local a, b = extent.start, extent['end']
  local first = vim.fn.screenpos(v.win, a.row + 1, a.col + 1)
  local last = vim.fn.screenpos(v.win, b.row + 1, math.max(1, b.col))
  local top = api.nvim_win_get_position(v.win)[1] + 1
  local before = first.row > 0 and first.row - top or 0
  local after = last.row > 0 and top + info.height - last.row - 1 or 0
  -- Keep the current side while it fits. Moving above the first visible
  -- buffer line would put the virtual lines outside the viewport.
  local prev = v.preview
  local cols, rows = layout.fit('isolated', asset, width, cw, ch, kitty.limit)
  local above = not prev or prev.above
  if a.row + 1 <= info.topline or (before < rows and after > before) then
    above = false
  elseif after < rows and before > after then
    above = true
  end
  local row = above and a.row or b.row
  local room = above and before or after
  if room <= 0 and a.row ~= b.row then
    -- A multiline source can fill the whole split, with neither delimiter
    -- visible. Keep the preview next to the editing line in that case.
    row = api.nvim_win_get_cursor(v.win)[1] - 1
    local pos = vim.fn.screenpos(v.win, row + 1, 1)
    local edge = vim.fn.screenpos(v.win, row + 1, math.max(1, #api.nvim_get_current_line()))
    before = pos.row > 0 and pos.row - top or 0
    after = edge.row > 0 and top + info.height - edge.row - 1 or 0
    above = before > after and row + 1 > info.topline
    room = above and before or after
  end
  if room <= 0 then
    return M.clear(v)
  end
  if rows > room then
    cols = math.max(1, math.floor(cols * room / rows + 0.5))
    rows = room
  end
  local padding = math.min(width - cols, math.max(0, first.col - info.wincol - info.textoff))
  local graphic = graphics:use(asset.path, cols, rows)
  if prev and prev.graphic == graphic.id and prev.row == row and prev.above == above and prev.padding == padding then
    return
  end
  local opts = layout.virtual(graphic, padding, above)
  opts.id = prev and prev.mark
  opts.right_gravity = false
  v.preview = {
    mark = api.nvim_buf_set_extmark(v.buf, v.ns, row, 0, opts),
    graphic = graphic.id,
    row = row,
    above = above,
    padding = padding,
    asset = asset,
    cols = cols,
    rows = rows,
  }
end

return M
