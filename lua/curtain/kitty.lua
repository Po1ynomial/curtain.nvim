local api = vim.api
local codes = require('curtain.codes')
local marks = codes.diacritics

local M = { limit = #marks }

---@class curtain.Grid
---@field id integer
---@field lines string[]
---@field hl string

---@class curtain.KittyFrame
---@field used table<string, boolean>
---@field commands string[]

---@class curtain.Graphics
---@field private grids table<string, curtain.Grid>
---@field private frame? curtain.KittyFrame
local Graphics = {}
Graphics.__index = Graphics

---@return curtain.Graphics
function M.new()
  return setmetatable({ grids = {} }, Graphics)
end

-- TIOCGWINSZ includes pixels, unlike libuv's tty_get_winsize. Load FFI only
-- for an attached UI and re-read the size after resizes/font changes.
local winsize

---@return number?, number?
local function cell_pixels()
  local ffi = require('ffi')
  local request = ({ Linux = 0x5413, OSX = 0x40087468, BSD = 0x40087468 })[ffi.os]
  if not request then
    return
  end
  if not winsize then
    ffi.cdef('int ioctl(int fd, unsigned long request, ...);')
    winsize = ffi.typeof('struct { unsigned short rows, cols, width, height; }[1]')
  end
  local size = winsize()
  local s = size[0]
  for _, fd in ipairs({ 1, 2, 0 }) do
    if ffi.C.ioctl(fd, request, size) == 0 and s.cols > 0 and s.rows > 0 and s.width > 0 and s.height > 0 then
      return s.width / s.cols, s.height / s.rows
    end
  end
end

---Return the current terminal cell dimensions in pixels.
---@return number width
---@return number height
function Graphics:cell()
  if #api.nvim_list_uis() > 0 then
    local ok, width, height = pcall(cell_pixels)
    if ok and width and height then
      return width, height
    end
  end
  return 10, 20
end

-- Placeholder foregrounds carry 24-bit image IDs. Start in a process-specific
-- range and never wrap onto a live ID, even across graphics objects.
local last_id
---@type table<integer, boolean>
local live = {}

---@return integer
local function allocate_id()
  last_id = last_id or (vim.uv.os_getpid() % 255 + 1) * 0x10000
  for _ = 1, 0xffffff do
    last_id = last_id % 0xffffff + 1
    if not live[last_id] then
      live[last_id] = true
      return last_id
    end
  end
  error('curtain: exhausted Kitty image IDs')
end

-- Clearing a highlight does not unregister its name in Neovim. Reuse names
-- so editing many different equations only costs the peak live grid count.
---@type string[]
local free_groups = {}
local group_count = 0

---@param id integer
---@return string
local function highlight(id)
  local name = table.remove(free_groups)
  if not name then
    group_count = group_count + 1
    name = 'CurtainKitty' .. group_count
  end
  api.nvim_set_hl(0, name, { fg = id, nocombine = true })
  return name
end

---@param cols integer
---@param rows integer
---@return string[]
local function placeholders(cols, rows)
  local lines, cells = {}, {}
  for row = 1, rows do
    local prefix = codes.placeholder .. marks[row]
    for col = 1, cols do
      cells[col] = prefix .. marks[col]
    end
    lines[row] = table.concat(cells)
  end
  return lines
end

---Begin one synchronous frame spanning all windows.
function Graphics:begin()
  assert(not self.frame, 'curtain: frame already open')
  self.frame = { used = {}, commands = {} }
end

---One virtual placement per image makes the foreground sufficient to select
---the grid. All windows using this immutable PNG at this size share it.
---@param path string Absolute local PNG path.
---@param cols integer
---@param rows integer
---@return curtain.Grid
function Graphics:use(path, cols, rows)
  local frame = assert(self.frame, 'curtain: use outside frame')
  assert(type(path) == 'string' and path ~= '', 'curtain: invalid PNG path')
  assert(cols >= 1 and cols <= M.limit and cols % 1 == 0, 'curtain: invalid column count')
  assert(rows >= 1 and rows <= M.limit and rows % 1 == 0, 'curtain: invalid row count')
  local key = ('%dx%d:%s'):format(cols, rows, path)
  frame.used[key] = true
  local grid = self.grids[key]
  if not grid then
    local id = allocate_id()
    grid = { id = id, lines = placeholders(cols, rows), hl = highlight(id) }
    self.grids[key] = grid
    local commands = frame.commands
    commands[#commands + 1] = ('\x1b_Gq=2,a=t,f=100,t=f,i=%d;%s\x1b\\'):format(id, vim.base64.encode(path))
    commands[#commands + 1] = ('\x1b_Gq=2,a=p,U=1,C=1,i=%d,c=%d,r=%d\x1b\\'):format(id, cols, rows)
  end
  return grid
end

---Retire unused grids and send this frame's changes in one UI write.
function Graphics:finish()
  local frame = assert(self.frame, 'curtain: finish outside frame')
  local commands = frame.commands
  for key, grid in pairs(self.grids) do
    if not frame.used[key] then
      commands[#commands + 1] = ('\x1b_Gq=2,a=d,d=I,i=%d\x1b\\'):format(grid.id)
      api.nvim_set_hl(0, grid.hl, {})
      free_groups[#free_groups + 1] = grid.hl
      live[grid.id] = nil
      self.grids[key] = nil
    end
  end
  self.frame = nil
  if #commands > 0 then
    api.nvim_ui_send(table.concat(commands))
  end
end

---Drop even a partially built frame and release only this object's images.
function Graphics:reset()
  self.frame = nil
  self:begin()
  self:finish()
end

return M
