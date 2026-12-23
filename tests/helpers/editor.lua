-- Real headless editor and renderer. Only the terminal is simulated.
local api = vim.api
local M = { root = vim.fn.tempname() }
vim.fn.mkdir(M.root, 'p')
vim.env.XDG_CACHE_HOME = M.root
vim.opt.runtimepath:prepend(vim.fn.getcwd())
vim.o.termguicolors, vim.o.swapfile = true, false
vim.o.columns, vim.o.lines = 160, 36
require('curtain.terminal').check = function()
  return 'supported', 'Test terminal'
end
local curtain = require('curtain')
local live, warnings = {}, {}
vim.notify = function(message)
  table.insert(warnings, message)
end
api.nvim_ui_send = function(batch)
  for command in batch:gmatch('\27_G(.-)\27\\') do
    local id = tonumber(command:match('i=(%d+)'))
    if command:find('a=t', 1, true) then
      local path = vim.base64.decode(command:match(';(.+)$'))
      local png = vim.fn.readblob(path)
      assert(png:sub(1, 8) == '\137PNG\r\n\26\n', path)
      live[id] = png
    elseif command:find('a=d', 1, true) then
      live[id] = nil
    end
  end
end

function M.setup(opts)
  curtain.setup(vim.tbl_extend('force', { offline = true, service = vim.env.CURTAIN_SERVICE }, opts or {}))
end

function M.move(row, col)
  api.nvim_win_set_cursor(0, { row, col or 0 })
  api.nvim_exec_autocmds('CursorMoved', {})
end

function M.document(lines, name, buftype)
  local buf = api.nvim_create_buf(true, false)
  vim.bo[buf].buftype = buftype or ''
  if name then
    api.nvim_buf_set_name(buf, name)
  end
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  api.nvim_set_current_buf(buf)
  vim.bo[buf].filetype = 'typst'
  return buf
end

-- Read the drawn cells, not extmarks. Each run of Kitty placeholders becomes
-- one [img]; its foreground identifies the PNG that the terminal would show.
function M.screen(win)
  win = win or 0
  vim.cmd.redraw()
  local pos = api.nvim_win_get_position(win)
  local rows, images = {}, {}
  local width = api.nvim_win_get_width(win)
  local height = math.min(api.nvim_win_get_height(win), api.nvim_win_text_height(win, {}).all)
  for row = 1, height do
    local cells, image = {}, nil
    for col = 1, width do
      local cell = api.nvim__inspect_cell(1, pos[1] + row - 1, pos[2] + col - 1)
      if vim.startswith(cell[1], '\u{10EEEE}') then
        local png = assert(live[cell[2].foreground], 'image missing from terminal')
        if not image or image.png ~= png then
          image = { png = png, row = row, col = col, width = 0 }
          table.insert(images, image)
          table.insert(cells, '[img]')
        end
        image.width = image.width + 1
      else
        image = nil
        table.insert(cells, cell[1])
      end
    end
    rows[row] = vim.trim(table.concat(cells))
  end
  return table.concat(rows, '|'), images
end

function M.wait(condition, why)
  local ok = vim.wait(5000, function()
    return #warnings > 0 or condition()
  end, 5)
  assert(#warnings == 0, table.concat(warnings, '\n'))
  if not ok then
    error('timeout: ' .. why .. '\ncurrent window: ' .. M.screen(), 2)
  end
end

function M.expect(expected, win)
  local actual, images
  M.wait(function()
    actual, images = M.screen(win)
    return actual == expected
  end, 'expected ' .. expected)
  return images
end

function M.run(test)
  local ok, err = xpcall(test, debug.traceback, curtain, warnings)
  api.nvim_exec_autocmds('VimLeavePre', {})
  vim.fn.delete(M.root, 'rf')
  assert(ok, err)
  assert(#warnings == 0, table.concat(warnings, '\n'))
  assert(not next(live), 'terminal images not released')
end

return M
