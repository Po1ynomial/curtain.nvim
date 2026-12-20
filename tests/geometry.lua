-- Geometry at an 11 pt baseline, Typst 0.15.1. Keep reference widths and
-- inline placement sizes. Displays use the full image, even for small overflows.
vim.opt.runtimepath:prepend(vim.fn.getcwd())
local layout = require('curtain.layout')
local view = require('curtain.view')
local client = require('curtain.client')
local root = vim.fn.tempname()
local cells = { { width = 7, height = 13 }, { width = 10, height = 20 }, { width = 14, height = 26 } }
-- Source, placement rows, PNG widths, placement columns, unclipped rows if different.
local cases = {
  { '$x$', 1, { 7, 11, 15 }, { 1, 1, 1 } },
  { '$i$', 1, { 4, 7, 9 }, { 1, 1, 1 } },
  { '$x+y$', 1, { 30, 46, 60 }, { 4, 5, 4 } },
  { '$x^2 + y^2$', 1, { 42, 64, 84 }, { 6, 6, 6 }, 2 },
  { '$a_i$', 1, { 11, 17, 23 }, { 2, 2, 2 } },
  { '$sqrt(2)$', 1, { 17, 26, 35 }, { 2, 3, 3 }, 2 },
  { '$frac(1,2)$', 1, { 8, 12, 16 }, { 1, 1, 1 }, 2 },
  { '$frac(1,sqrt(2))$', 1, { 15, 23, 31 }, { 2, 2, 2 }, 2 },
  { '$mat(a,b;c,d)$', 1, { 33, 51, 66 }, { 5, 5, 5 }, 2 },
  { '$sum_(i=1)^n i$', 1, { 37, 57, 74 }, { 5, 6, 5 }, 2 },
  { '$integral_0^1 x^2 dif x$', 1, { 47, 72, 94 }, { 7, 7, 7 }, 2 },
  { '$x + y + z$', 1, { 52, 80, 105 }, { 7, 8, 8 } },
  { '$ x $', 1, { 7, 11, 15 }, { 1, 1, 1 } },
  { '$ x+y $', 1, { 30, 46, 60 }, { 4, 5, 4 } },
  { '$ x^2 + y^2 $', 2, { 42, 64, 84 }, { 6, 6, 6 } },
  { '$ sqrt(2) $', 2, { 17, 26, 35 }, { 2, 3, 3 } },
  { '$ E = m c^2 $', 1, { 51, 78, 102 }, { 7, 8, 7 } },
  { '$ a^2 + b^2 = c^2 $', 1, { 69, 106, 139 }, { 10, 11, 10 } },
  { '$ sum_(k=1)^n k = frac(n (n + 1), 2) $', 3, { 96, 147, 192 }, { 14, 15, 14 } },
  { '$ integral_0^1 x^2 dif x = 1/3 $', 3, { 78, 119, 155 }, { 11, 12, 11 } },
  { '$\n integral_0^1 x^2 dif x = 1/3\n$', 3, { 84, 119, 168 }, { 12, 12, 12 } },
  { '$ frac(1,2) $', 3, { 9, 14, 18 }, { 1, 1, 1 } },
  { '$ mat(a,b;c,d) $', 3, { 40, 60, 79 }, { 6, 6, 6 } },
  { '$ x + y + z $', 1, { 52, 80, 105 }, { 7, 8, 8 } },
  { '$ x_1 = x_2 $', 1, { 44, 67, 88 }, { 6, 7, 6 } },
  { '$ x_1 + x_2 + x_3 + x_4 + x_5 + x_6 + x_7 + x_8 + x_9 + x_10 $', 1, { 281, 430, 563 }, { 40, 43, 40 } },
}

local events, failure = {}, nil
local service = client.start(
  { vim.env.CURTAIN_SERVICE or 'service/target/release/curtain-service', '--cache-dir', root },
  function(event)
    events[#events + 1] = event
  end,
  function(message)
    failure = message
  end
)

local function request(command)
  local id = service:send(command)
  local ok = vim.wait(15000, function()
    local last = events[#events]
    return failure or (last and last.id == id and (last.event == 'done' or last.event == 'error'))
  end)
  assert(ok and not failure, failure or 'timeout')
  local done = table.remove(events)
  assert(done.status == 'ok', vim.inspect(done))
  local results = events
  events = {}
  return results
end

local function run()
  local sources = {}
  for i, case in ipairs(cases) do
    sources[i] = case[1]
  end
  local opened = request({
    op = 'open',
    doc = 1,
    revision = 1,
    root = root,
    path = root .. '/math.typ',
    text = table.concat(sources, '\n\n'),
    settings = { offline = true },
  })
  local index = opened[#opened]
  assert(#index.objects == #cases)
  local items, expected = {}, {}
  for i, obj in ipairs(index.objects) do
    for j, cell in ipairs(cells) do
      -- Deliberately use the same width for all three densities, and a
      -- region too narrow for the last formula. No deduplication or cropping.
      local item = { object = obj.id, size_pt = 11, width_pt = 100, cell = cell }
      items[#items + 1] = item
      expected[view.key(item)] = { i, j }
    end
  end
  local results = request({ op = 'demand', doc = 1, revision = 1, generation = index.generation, items = items })
  assert(#results == #items)
  for _, ev in ipairs(results) do
    assert(ev.origin == 'document', vim.inspect(ev))
    local key = view.key(ev)
    local i, j = unpack(assert(expected[key]))
    expected[key] = nil
    local case = cases[i]
    local kind = index.objects[i].kind == 'inline' and 'inline' or 'isolated'
    local w, h = cells[j].width, cells[j].height
    local asset = ev.asset
    local shown = asset.clipped or asset
    local cols, rows = layout.fit(kind, shown, 108, w, h, 296)
    local got = { shown.width, shown.height, cols, rows, asset.width, asset.height }
    local want = { case[3][j], case[2] * h, case[4][j], case[2], case[3][j], (case[5] or case[2]) * h }
    assert(
      vim.deep_equal(want, got),
      ('%s (%dx%d) expected %s, got %s'):format(case[1], w, h, vim.inspect(want), vim.inspect(got))
    )
    assert((asset.clipped ~= nil) == (case[5] ~= nil), case[1])
  end

  -- Both placements request the same asset, regardless of priority.
  local replaced = request({ op = 'replace', doc = 1, revision = 2, text = '$mat(a,b;c,d;e,f)$' })[1]
  local item = { object = replaced.objects[1].id, width_pt = 1, size_pt = 11, cell = cells[1] }
  local both = request({
    op = 'demand',
    doc = 1,
    revision = 2,
    generation = replaced.generation,
    items = { item, vim.tbl_extend('force', item, { priority = 'preview' }) },
  })
  assert(#both == 1)
  local full = both[1].asset
  assert(not full.clipped and full.width == 41 and full.height == 39)
  local preview_cols, preview_rows = layout.fit('isolated', full, 108, 7, 13, 296)
  assert(preview_cols == 6 and preview_rows == 3)
  local cols, rows = layout.fit('inline', full, 108, 7, 13, 296)
  assert(cols == 2 and rows == 1)
end

local ok, err = xpcall(run, debug.traceback)
service:stop()
vim.fn.delete(root, 'rf')
assert(ok, err)
print('curtain: 78 placement and full-image geometry checks passed')
