# Typst editing acceptance checks

Use the release service, not a debug build. Sample results below are from Apple Silicon, Neovim 0.14-dev, Kitty 0.51.1 and Typst 0.15.1. The headless suites also ran on Neovim 0.13.0.

```sh
cargo build --manifest-path service/Cargo.toml --release --locked
cargo test --manifest-path service/Cargo.toml --release --locked
for test in tests/*.lua; do nvim --headless --clean -l "$test" || exit 1; done
CURTAIN_STRESS=1 nvim --headless --clean -l tests/stress.lua
# In a fresh local Kitty terminal, from the checkout:
CURTAIN_BENCH_UI=1 nvim -n -i NONE --clean -c 'luafile tests/latency.lua'
```

## Interactive behavior

[Window tests](../tests/plugin.lua) check that cursor entry reveals source synchronously, including both delimiters, and that leaving restores cached concealment before a redraw or service response. They also cover scrolling, folds, edits, changing widths, worker death with unsaved text, and option restoration. [Preview tests](../tests/preview.lua) exercise invalid syntax, a failed evaluation, recovery, identity deletion, multirow previews, split-local visual selection, repeated cursor and width changes, and balancing every Kitty upload with a deletion. [Selection tests](../tests/selection.lua) include reversed, exclusive, multibyte and block selections.

For a visual check, open `tests/fixtures/math.typ` as in the README, `:set number`, `:vsplit`, then `:vertical resize 45`. Use `5G03l` to edit the sum. Only the active window should show source and a virtual-line preview. Its sum should match the size of the concealed sum in the other split. On line 3, enter the first formula and wait for its preview. Insert `^` immediately after `x`, producing `x^^2`. The last good preview stays visible while the invalid equation is not concealed in either window. Backspace restores the render. Select across the first formula in Visual mode: the preview disappears and the inactive split keeps its own image. These transitions were also checked in an actual Kitty window; see the [split screenshot](split.png).

In Kitty splits with 7×13, 11×20, 13×24, 14×26 and 16×30 pixel cells, the visible widths of `x^2 + y^2` (inline and display) and the display sum matched between preview and concealment in all 15 comparisons. At 14×26, both sums measured 188×68 pixels. The superscripts measured 81×28 in preview versus 81×26 in concealment: the preview preserved the clipped edges without reducing the type scale.

## Warm preview latency

[The UI benchmark](../tests/latency.lua) uses `nvim_input()` to replace one letter in a 33-equation buffer. It performs 10 warm-ups then 100 samples per case, cycling the letters a–z. Repeated PNGs may already exist; each edit still requires a new index and render. The moderate expression includes a sum, fraction, radical, integral and matrix. `service/target/latency.tsv` records each sample; `service/target/latency.tsv.summary` reports p50 and p95 after a successful run. Use a temporary `XDG_CACHE_HOME` to start with an empty cache.

| Measurement (ms) | Simple p50 | Simple p95 | Moderate p50 | Moderate p95 |
| --- | ---: | ---: | ---: | ---: |
| Lua `on_lines` callback | 0.07 | 0.18 | 0.05 | 0.12 |
| Input to new preview extmark | 3.94 | 5.43 | 4.05 | 6.59 |
| Input to Neovim redraw end | 4.71 | 6.22 | 4.84 | 7.67 |
| Input to Kitty response after redraw | 6.44 | 8.27 | 7.60 | 10.43 |
| Input to changed pixels in macOS window capture | 33.01 | 40.79 | 32.26 | 40.39 |

A second Kitty run using Neovim 0.13.0 measured 0.16 ms p95 for both callbacks and 9.85 ms simple / 14.12 ms moderate through the terminal response.

The callback target is under 1 ms p95. The preview targets are under 16 ms simple and under 33 ms moderate. They passed through terminal processing, **not** through visible presentation on this 60 Hz setup. The test checks a changed Kitty image ID, not a redraw of a retained preview. It sends a primary device attributes query after that redraw and waits for `TermResponse`. The response measures terminal processing and a return trip; it cannot establish when the compositor displays a frame.

The last row was a separate observation during the same run, not part of the portable Lua test. A macOS ScreenCaptureKit stream sampled only the controlled Kitty window, with a requested interval of 1/240 s. Changes in the preview rows below the first source line were timestamped using frame presentation times, aligned to the input clock. Matching the same letter's pixel hash on successive cycles confirmed all 200 changes. A control changing one plain-text character directly with `nvim_buf_set_text` in clean Neovim, without Curtain, measured 15.99 ms p50 and 21.22 ms p95 to captured pixels. Capture timing includes terminal and compositor scheduling, not keyboard hardware or physical panel scanout. A lower screen-latency guarantee would need a separate display/terminal setup and measurement.

## Resource stress

[The stress test](../tests/stress.lua) uses the real service and an isolated cache. It requires `ps`; `lsof` adds descriptor counts. The workload scrolls twice over 1,024 numbered equations, pipelines 2,000 edits in bursts of four, supersedes 500 viewport demands, then closes and reopens the document 100 times. It checks render revisions, paths, PNG headers, result retention and clean shutdown.

- All 11,648 expected results were verified. All 500 superseded requests were cancelled in this run, and all 256 recent results were recovered before cancellation of a larger request.
- Service RSS was 99.7 MiB after two sweeps, 174.9 MiB after 100 edit batches and 175.1 MiB after 100 reopen cycles. The original 30-generation memoization policy reached 844 MiB on the same workload. Evicting inactive compiler entries at age three retained the warm behavior without that growth. These are observations, not a hard memory cap.
- The service kept four descriptors including its cache lock. Neovim ended at 16.3 MiB RSS. The cache ended at 1,524 PNGs (3,057,041 bytes); revisits and reopens did not create duplicates. [Store tests](../service/src/asset.rs) check independent sessions, eviction, concurrent publication and repair of damaged files.
