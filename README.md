# curtain.nvim

Graphical Typst math for Neovim, under development. **Milestone 1 is the persistent Rust document service.** It can produce transparent equation PNGs for unsaved buffers. It does not yet display them in Neovim. The Lua code in `tests/` is a headless protocol test, not a plugin entry point.

## Build and verify

Use Rust 1.92+ and Neovim 0.13+. The lockfile pins Typst 0.15.1. The Typst CLI is not required. From the repository root:

```sh
cargo build --manifest-path service/Cargo.toml --release --locked
cargo test --manifest-path service/Cargo.toml --release --locked
nvim --headless --clean -l tests/service.lua
```

To inspect the images from the original in-memory fixture, run `cargo run --manifest-path service/Cargo.toml --release --locked --example render`. See the [native capture experiment](docs/probe.md) for the fixture and its known limits.

## How the service works

- [Document](service/src/document.rs) applies `on_lines` edits to a persistent Typst source. It discovers equations and publishes byte ranges, per-row fragments and buffer-local object IDs without compiling anything.
- [Session](service/src/session.rs) accepts one aggregate demand per buffer, potentially at multiple widths. It prioritizes preview over visible and prefetched results, drops superseded work, and only accepts results from the current generation. Two workers service independent documents. A Typst call already in progress cannot be interrupted.
- [World](service/src/world.rs) compiles the actual buffer as the entry point. Open buffers override files, including imported modules. The service supports local files, system and embedded fonts, string-valued `sys.inputs`, a default foreground and Typst packages. Package downloads are enabled unless `settings.offline` is true.
- [Native capture](service/src/capture.rs) preserves evaluated equations and their styles and locations through Typst layout. The worker can lay one out again at editor geometry with the document introspector. No declaration replay or Tree-sitter. On compilation failure, evaluation tracing can sometimes recover the requested equation without its inherited styles or numbering.
- [Store](service/src/asset.rs) publishes immutable, content-addressed PNG files under a versioned cache directory. Different sessions and projects can share identical PNGs, not source-only cache keys. The current implementation has no on-disk eviction policy.

See [JSON Lines v1](docs/protocol.md) for the client contract, recovery rules and an executable example.

## Warm edit latency

`CURTAIN_BENCH=1 nvim --headless --clean -l tests/service.lua` performs 10 warm-ups and 100 distinct edits per case. This measures a real buffer edit, the attached `on_lines` callback, full object index response, one preview demand, Typst compilation, PNG publication and the response in Neovim. It excludes startup, initial font scanning, terminal transfer and redraw.

Sample release run on Apple Silicon, Rust 1.94.0 and Neovim 0.14-dev:

| Numbered equations | p50 | p95 |
| ---: | ---: | ---: |
| 1 | 0.35 ms | 0.51 ms |
| 33 | 1.03 ms | 1.17 ms |
| 129 | 3.15 ms | 3.59 ms |
| 513 | 12.44 ms | 12.94 ms |

The benchmark edits the first equation in a synthetic document and requests only that image. A large project, many demanded images, or a cold package cache can cost substantially more. All equations are conservatively invalidated by a source edit, even if only one changed.
