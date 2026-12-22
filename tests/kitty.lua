vim.opt.runtimepath:prepend(vim.fn.getcwd())
local api = vim.api
local kitty = require('curtain.kitty')
local images = {}
api.nvim_ui_send = function(batch)
  for command in batch:gmatch('\27_G(.-)\27\\') do
    local fields = {}
    for key, value in command:match('^[^;]+'):gmatch('(%w+)=(%w+)') do
      fields[key] = value
    end
    local id = assert(tonumber(fields.i))
    if fields.a == 't' then
      assert(fields.f == '100' and fields.t == 'f', 'expected a file-backed PNG')
      assert(not images[id], 'overwriting another live image')
      images[id] = { path = vim.base64.decode(command:match(';(.+)$')) }
    elseif fields.a == 'p' then
      assert(fields.U == '1' and fields.C == '1', 'expected virtual placement without cursor movement')
      images[id].cols, images[id].rows = tonumber(fields.c), tonumber(fields.r)
    elseif fields.a == 'd' then
      assert(fields.d == 'I' and images[id], 'expected release of a live image')
      images[id] = nil
    end
  end
end

local path = '/tmp/curtain a,β.png'
local function display(owner)
  owner:begin()
  local grid = owner:use(path, 2, 2)
  owner:finish()
  local id = api.nvim_get_hl(0, { name = grid.hl }).fg
  assert(images[id].path == path and images[id].cols == 2 and images[id].rows == 2)
  local p = '\u{10EEEE}'
  assert(grid.lines[1] == p .. '\u{0305}\u{0305}' .. p .. '\u{0305}\u{030D}')
  assert(grid.lines[2] == p .. '\u{030D}\u{0305}' .. p .. '\u{030D}\u{030D}')
  return id
end

local a, b = kitty.new(), kitty.new()
local first, second = display(a), display(b)
a:reset()
assert(not images[first] and images[second])
b:reset()
assert(not next(images))
