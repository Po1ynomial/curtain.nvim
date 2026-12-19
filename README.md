# Curtain · native Typst equation probe

Milestone 0 tests whether Curtain can render an individual equation in its actual document context without reconstructing a Typst prelude. **Yes, for equations that reach the native paged equation renderer.** This branch contains the Rust experiment only. There is no Neovim client or persistent service yet.

## Reproduce

Use Rust 1.92 or newer. The dependency lockfile pins Typst 0.15.1. Once Cargo has fetched its dependencies, no network access, Typst CLI, external fonts, or editor is required.

```sh
cd service
cargo test --release --locked
cargo run --release --locked --example render
cargo run --release --locked --example latency
```

The renderer compiles [probe.typ](service/fixtures/probe.typ) with [notation.typ](service/fixtures/notation.typ) mounted as `/lib/notation.typ` in an in-memory project. Inspect `service/target/probe/document.png` and the individual transparent `eq-{index}-{width}.png` files. The two widths are 140 and 280 pt, at 2 pixels per point, with a 1 pt raster margin. The original uses 18 pt text; the extracted equations use 11 pt. Look for the imported velocity symbol, blue math, local radius 7 vs outer radius 4, and numbers `(1)`, `Eq. 11`, `(12)`. The last display has numbering turned off and stays at its natural width.

## What worked

1. [Discover](service/src/discover.rs) outer markup equations from `typst::syntax::Source`. The AST supplies display classification, exact half-open UTF-8 byte ranges and spans. A span joins syntax and layout **within a snapshot**; it is not a persistent editor object ID.
2. [Wrap the native equation rule](service/src/capture.rs) in a cloned library. Delegate to the unmodified rule and save its returned layout callback, the effective style chain, span and original location in private frame tags. The tags are neither introspectable nor exported as semantic tags. No source injection, synthetic labels, counter reconstruction or compiler fork.
3. Read the tags recursively from **final** page frames. Provisional passes and cached layouts make recording callback side effects unreliable. Keeping the annotations in the returned frames lets them travel with cached output. Reject multiple occurrences of the same span rather than selecting one arbitrarily.
4. [Lay out on demand](service/src/lib.rs) with the original document introspector, `LocatorLink::measure` at the equation's location and editor geometry overrides. A synthetic locator alone gave `P1:2` instead of `P2:2` for a contextual numbering function on page 2. Typst's measurement mode fixes that case; matching nested locations is best-effort. Rasterize the new frame, not a crop of the page.
5. Only if compilation fails, [trace the requested expression](service/src/trace.rs) during evaluation of the original source. This can recover bindings before a later error. It cannot recover an expression never reached, nor the final document's style chain, numbering or location. `Origin::Trace` distinguishes this lower-fidelity result. An absent result means leave the source visible.

[Regression tests](service/tests/native.rs) compare instrumented and uninstrumented page pixels, equation spans and locations on the fixtures. They cover repeated compilation, source and import edits, counter updates, generated equations that count but are not editor targets, lexical shadowing, custom numbering, and error recovery.

## Limits and implications

- A show rule that changes inherited text styling works. A show rule that wraps math in a red box leaves the box **outside** the captured native equation. Replacing math entirely produces no capture. Both behaviors are tested. A successful document with a missing or ambiguous capture never falls back to tracing.
- One full document compilation per revision can serve many equation requests. The prototype walks the whole syntax tree and final frames; only isolated relayout and rasterization are demand-driven. Trace recovery evaluates one requested span at a time. Avoid tracing every object after a failure.
- A source hash alone cannot identify a reusable image. The same source can change color, counter value or imported binding. A future cache must validate these dependencies or conservatively skip reuse.
- This tests public but version-sensitive compiler internals. Recheck document parity, capture retention and contextual results when upgrading Typst. It does not implement package downloads, filesystem discovery, IPC, file caching or presentation.

## Warm latency

Example release run on Apple Silicon, Rust 1.94.0. Each case performs 10 warm-ups and 100 distinct fixed-length source edits. The clock runs from `Source::edit` through whole-document compilation, indexing, one requested relayout, rasterization and in-memory PNG encoding. It excludes startup, cache maintenance, disk writes, IPC and display. These are not keystroke-to-screen measurements.

| Case | p50 (ms) | p95 (ms) |
| --- | ---: | ---: |
| Inline | 0.20 | 0.24 |
| Display sum and fraction | 0.36 | 0.45 |
| Trace before a later error | 0.08 | 0.09 |
| Numbered, 33 equations | 0.90 | 0.96 |
| Numbered, 129 equations | 3.16 | 3.32 |
| Numbered, 513 equations | 13.59 | 14.60 |

The largest case spent about 14.4 ms p95 compiling and indexing alone. Treat 16 ms as a target, not a guarantee. Keep compilation off the editor thread, coalesce superseded revisions, and benchmark real projects before choosing a scheduling policy.
