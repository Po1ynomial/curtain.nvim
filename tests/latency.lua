-- In Kitty: CURTAIN_BENCH_UI=1 nvim -n -i NONE --clean -c 'luafile tests/latency.lua'
-- Use real normal-mode input, the released service and the TUI. Measure until
-- Neovim finishes drawing the new preview, not just publication of its PNG.
if vim.env.CURTAIN_BENCH_UI ~= '1' then
  return
end
local api = vim.api
assert(#api.nvim_list_uis() > 0, 'run in a local Kitty UI')
vim.opt.runtimepath:prepend(vim.fn.getcwd())
vim.o.termguicolors = true
vim.cmd('set noruler noshowmode laststatus=0')
local log = vim.env.CURTAIN_TIMINGS or 'service/target/latency.tsv'
local now = vim.uv.hrtime
local report = { 'case\tstart_ns\tcallback_ms\tgrid_ms\tredraw_ms\tkitty_ms' }
local samples = {}
local original_attach = api.nvim_buf_attach
local original_mark = api.nvim_buf_set_extmark
local current, ready, previous
---@diagnostic disable-next-line: duplicate-set-field
api.nvim_buf_attach = function(buf, events, opts)
  local lines = opts.on_lines
  if not lines then
    return original_attach(buf, events, opts)
  end
  opts.on_lines = function(...)
    local start = now()
    local result = lines(...)
    if current then
      current.callback = now() - start
    end
    return result
  end
  return original_attach(buf, events, opts)
end
---@diagnostic disable-next-line: duplicate-set-field
api.nvim_buf_set_extmark = function(buf, ns, row, col, opts)
  local id = original_mark(buf, ns, row, col, opts)
  if opts.virt_lines and opts.right_gravity == false then
    local group = opts.virt_lines[1][#opts.virt_lines[1]][2]
    local color = api.nvim_get_hl(0, { name = group }).fg
    if current and previous ~= color then
      current.grid = now()
    end
    previous, ready = color, true
  end
  return id
end
api.nvim_set_decoration_provider(api.nvim_create_namespace('curtain.bench'), {
  on_end = function()
    if current and current.grid and not current.draw then
      current.draw = now()
      -- A DA1 request ordered after this redraw measures through terminal
      -- processing and the return trip, not the monitor's next scanout.
      vim.schedule(function()
        api.nvim_ui_send('\27[c')
      end)
    end
  end,
})
api.nvim_create_autocmd('TermResponse', {
  callback = function(ev)
    if current and current.draw and ev.data.sequence:match('^\27%[%?[%d;]+c$') then
      current.ack = now()
    end
  end,
})
local function finish()
  assert(vim.fn.writefile(report, log) == 0)
  local summary = { 'case\tmetric\tp50_ms\tp95_ms' }
  for _, name in ipairs({ 'simple', 'moderate' }) do
    for _, field in ipairs({ 'callback', 'grid', 'draw', 'ack' }) do
      local values = {}
      for _, s in ipairs(samples) do
        if s.case == name then
          values[#values + 1] = s[field] / 1e6
        end
      end
      table.sort(values)
      summary[#summary + 1] = ('%s\t%s\t%.3f\t%.3f'):format(name, field, values[50], values[95])
      assert(
        #values == 100 and values[95] < (field == 'callback' and 1 or name == 'simple' and 16 or 33),
        name .. ' ' .. field .. ' p95 ' .. values[95]
      )
    end
  end
  assert(vim.fn.writefile(summary, log .. '.summary') == 0)
  vim.cmd('qa!')
end
local cases = {
  { 'simple', '$x^2 + y^2$' },
  { 'moderate', '$ x + sum_(k=1)^n frac(k^2, sqrt(k+1)) + integral_0^1 t^2 dif t + mat(a,b;c,d) $' },
}
local case, index, tries = 1, 0, 0
local function start()
  ready = false
  local source = cases[case][2]
  local lines = { source, '' }
  for i = 1, 32 do
    lines[#lines + 1] = 'Term $x_' .. i .. '$.'
  end
  api.nvim_buf_set_lines(0, 0, -1, false, lines)
  api.nvim_win_set_cursor(0, { 1, source:find('x') - 1 })
end
local function step()
  if not ready or (current and not current.ack) then
    tries = tries + 1
    assert(tries < 250, 'no preview redraw')
    return vim.defer_fn(step, 10)
  end
  tries = 0
  if current and index > 10 then
    local s = current
    assert(s.start < s.grid and s.grid <= s.draw and s.draw <= s.ack)
    s.grid, s.draw, s.ack = s.grid - s.start, s.draw - s.start, s.ack - s.start
    samples[#samples + 1] = s
    report[#report + 1] = ('%s\t%.0f\t%.6f\t%.6f\t%.6f\t%.6f'):format(
      s.case,
      s.start,
      s.callback / 1e6,
      s.grid / 1e6,
      s.draw / 1e6,
      s.ack / 1e6
    )
  end
  current = nil
  if index == 110 then
    case, index = case + 1, 0
    if not cases[case] then
      return finish()
    end
    start()
    return vim.defer_fn(step, 250)
  end
  index = index + 1
  current = { case = cases[case][1], start = now() }
  api.nvim_input('r' .. string.char(97 + index % 26))
  vim.defer_fn(step, 55 + index % 11)
end
start()
vim.bo.filetype = 'typst'
require('curtain').setup({ offline = true })
vim.defer_fn(step, 600)
