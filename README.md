# curtain.nvim

Curtain renders Typst equations as images inside Neovim. Move onto an equation to edit its source with a live preview above or below it. Other splits keep showing the image, with display math sized for each window.

![The same Typst sum shown as source with a live preview on the left and as a concealed image on the right](docs/split.png)

## Try it

Use Neovim 0.13+, Rust 1.92+ and a **local Kitty-compatible terminal** with true color, Unicode placeholders and file-backed PNG transfer. The lockfile pins Typst 0.15.1. The Typst CLI is not required. From the repository root:

```sh
cargo build --manifest-path service/Cargo.toml --release --locked
nvim --clean --cmd 'set rtp^=.' --cmd 'lua require("curtain").setup()' tests/fixtures/math.typ
```

For regular use, put this checkout on your runtime path and call `require('curtain').setup()` in your config. Build the service in the checkout first. The client starts it lazily when a Typst buffer attaches. Automatic attachment assumes a compatible terminal; there is no graphics protocol negotiation. Curtain skips buffers with true color disabled, in tmux, or with `SSH_TTY` set.

```lua
require('curtain').setup({
  auto_attach = true, -- ordinary buffers with filetype=typst
  offline = false,    -- set true to prevent package downloads
  inputs = {},        -- string-valued Typst sys.inputs
  -- service = '/absolute/path/to/curtain-service',
  size_pt = 11,       -- math baseline in points; raster density follows cell height
  -- root = function(buf, path) return '/absolute/project/root' end,
})
```

The default project root uses `vim.fs.root()` with `typst.toml`, then `.git`, then falls back to the entry file's directory. The current buffer is the entry point. Project imports follow file and directory symlinks, including links to a shared preamble outside the root. Relative imports inside a linked file resolve from its location in the project. Attached buffers opened through the link or its target take precedence over disk. `Normal` supplies the default foreground unless Typst specifies another fill.

| Command | Lua | Effect |
| --- | --- | --- |
| `:CurtainEnable` | `require('curtain').enable()` | Attach the current Typst buffer |
| `:CurtainDisable` | `require('curtain').disable()` | Restore source and window options for this buffer |
| `:CurtainToggle` | `require('curtain').toggle()` | Switch the current buffer on or off |
| `:CurtainRerender` | `require('curtain').rerender()` | Recheck dependencies for all attached buffers or retry a failed service |

## Editing

- Move onto either `$` or anywhere between the delimiters. Curtain reveals the source in the active window and requests a full image, even when inline concealment needed to clip it. The preview uses the same type scale as concealment, adds virtual lines for overflow and fits the available window space. Moving past the closing `$` restores the cached image.
- Typing updates the preview without a debounce timer. If Typst cannot render the edit, Curtain keeps the last successful preview for that equation, not a concealed image of the failed edit. Deleting the equation clears it. No image is available for a brand-new invalid equation.
- Visual and Select modes reveal intersecting equations, including blockwise selections, without showing a preview. Other windows keep their own rendering and fold state.

## Presentation and limits

- Inline concealment uses a one-row image grid. Small vertical overflows are clipped rather than shrinking the glyphs. Splits share the same inline size; normal Neovim line wrapping or truncation still applies.
- Standalone displays are centered and proportionally fitted to the window. Typst measures the complete equation, including the number and gutter, before any width constraint is applied. For single-line displays with text on one side, the image goes above a suffix or below a prefix. Labels remain text.
- Multiline inline equations, displays surrounded by text on both sides and multiline displays with mixed boundaries remain source. Folded equations are skipped. An unavailable render never conceals the source.
- The [Lua session](lua/curtain/session.lua) combines viewport demand across windows. Each [window](lua/curtain/view.lua) uses a scoped extmark namespace with local `conceallevel=2` and `concealcursor=nivc`. The [Kitty backend](lua/curtain/kitty.lua) shares identical image grids and deletes unused ones.
- Only Typst math is supported. Preview requires space for at least one virtual line. Curtain does not display compiler diagnostics or highlight subexpressions.

## Verify

```sh
cargo test --manifest-path service/Cargo.toml --release --locked
for test in tests/*.lua; do nvim --headless --clean -l "$test" || exit 1; done
```

The [geometry test](tests/geometry.lua) checks concealment and preview dimensions for 26 formulas at three terminal cell sizes. The [window](tests/plugin.lua) and [editing](tests/preview.lua) tests run the actual service and Neovim, intercepting only terminal graphics writes. Use the fixture above for a real Kitty check: `:vsplit`, `:vertical resize 45`, then `5G` to preview the sum in only the active window. See [acceptance checks](docs/acceptance.md) for UI latency, screen measurements and the large-document stress test.

To inspect the images from the original in-memory fixture, run `cargo run --manifest-path service/Cargo.toml --release --locked --example render`. See the [native capture experiment](docs/probe.md) for the fixture and its known limits.

## How the service works

- [Document](service/src/document.rs) applies `on_lines` edits to a persistent Typst source. It discovers equations and publishes byte ranges, per-row fragments and buffer-local object IDs without compiling anything.
- [Session](service/src/session.rs) accepts one aggregate demand per buffer, potentially at multiple widths. It prioritizes preview over visible and prefetched results, drops superseded work, and only accepts results from the current generation. Two workers service independent documents. A Typst call already in progress cannot be interrupted.
- [World](service/src/world.rs) compiles the actual buffer as the entry point. Open buffers override files, including imported modules. The service supports local files, system and embedded fonts, string-valued `sys.inputs`, a default foreground and Typst packages. Package downloads are enabled unless `settings.offline` is true.
- [Native capture](service/src/capture.rs) preserves evaluated equations and their styles and locations through Typst layout. The worker can lay one out again at editor geometry with the document introspector. No declaration replay or Tree-sitter. On compilation failure, evaluation tracing can sometimes recover the requested equation without its inherited styles or numbering.
- [Store](service/src/asset.rs) publishes immutable, content-addressed PNG files under a versioned cache directory. Different sessions and projects can share identical PNGs, not source-only cache keys. At an uncontended startup, the service prunes the oldest PNGs to soft limits of 128 MiB and 8,192 files. It never prunes during editing or while another service holds the cache.

See [JSON Lines v1](docs/protocol.md) for the client contract, recovery rules and an executable example.

## Warm edit latency

`CURTAIN_BENCH=1 nvim --headless --clean -l tests/service.lua` performs 10 warm-ups and 100 distinct edits per case. This measures a real buffer edit, the attached `on_lines` callback, full object index response, one preview demand, Typst compilation, PNG publication and the response in Neovim. It excludes startup, initial font scanning, terminal transfer and redraw.

Sample release run on Apple Silicon, Rust 1.94.0 and Neovim 0.14-dev:

| Numbered equations | p50 | p95 |
| ---: | ---: | ---: |
| 1 | 0.35 ms | 0.40 ms |
| 33 | 1.02 ms | 1.16 ms |
| 129 | 3.16 ms | 3.68 ms |
| 513 | 11.67 ms | 12.29 ms |

The benchmark edits the first equation in a synthetic document and requests only that image. A large project, many demanded images, or a cold package cache can cost substantially more. All equations are conservatively invalidated by a source edit, even if only one changed.
