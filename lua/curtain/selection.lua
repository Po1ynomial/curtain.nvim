local fn = vim.fn
local M = {}

---@alias curtain.Selection fun(extent: curtain.Extent): boolean

---@param a curtain.Position
---@param b curtain.Position
---@return boolean
local function before(a, b)
  return a.row < b.row or a.row == b.row and a.col < b.col
end

---@return curtain.Selection
local function block()
  local win = vim.api.nvim_get_current_win()
  local cursor = fn.getcurpos()
  local top, bottom = fn.line('v') - 1, cursor[2] - 1
  local a, b = fn.virtcol('v', true), fn.virtcol('.', true)
  ---@cast a [integer, integer]
  ---@cast b [integer, integer]
  if top > bottom or top == bottom and a[1] > b[1] then
    top, bottom, a, b = bottom, top, b, a
  end

  -- Like getregionpos(), exclude the later corner only when it lies
  -- strictly to the right of the earlier one. A tab can span both.
  local left, right = math.min(a[1], b[1]), math.max(a[2], b[2])
  if cursor[5] == vim.v.maxcol then -- CTRL-V $ extends to each line's end.
    right = vim.v.maxcol
  elseif vim.o.selection == 'exclusive' and b[1] > a[2] then
    right = b[1] - 1
  end

  -- Objects arrive in source order. Convert cells to bytes only on queried
  -- rows and reuse the result for all inline objects on the same row.
  local cached, lo, hi
  return function(extent)
    local first, last = extent.start, extent['end']
    if not before(first, last) then
      return false
    end
    for row = math.max(top, first.row), math.min(bottom, last.row) do
      if row ~= cached then
        cached = row
        -- virtcol2col clamps past EOL to the last character. Reject short
        -- rows first, but count even a partial tab or wide glyph as a hit.
        local eol = fn.virtcol({ row + 1, '$' }, false, win)
        if left < eol then
          lo = fn.virtcol2col(win, row + 1, left) - 1
          hi = fn.virtcol2col(win, row + 1, right) - 1
        else
          lo = nil
        end
      end
      if lo and (row > first.row or first.col <= hi) and (row < last.row or lo < last.col) then
        return true
      end
    end
    return false
  end
end

---Capture the active window's live selection once per frame, before nvim_win_call.
---@return curtain.Selection?
function M.current()
  local mode = fn.mode()
  if mode == '\22' or mode == '\19' then -- CTRL-V, CTRL-S
    return block()
  elseif mode == 's' or mode == 'S' then
    mode = mode == 's' and 'v' or 'V'
  elseif mode ~= 'v' and mode ~= 'V' then
    return nil
  end

  -- Native bounds honor 'selection' and include the last byte of a UTF-8
  -- character. Its one-based index is already a zero-based exclusive end.
  local bounds = fn.getregionpos(fn.getpos('v'), fn.getpos('.'), { type = mode, bounds = true, eol = true })[1]
  local first = { row = bounds[1][2] - 1, col = bounds[1][3] - 1 }
  local last = { row = bounds[2][2] - 1, col = bounds[2][3] }
  return function(extent)
    local a, b = extent.start, extent['end']
    return before(a, b) and before(a, last) and before(first, b)
  end
end

return M
