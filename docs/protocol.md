# Curtain service · JSON Lines v1

Start one `curtain-service --cache-dir ABSOLUTE_PATH` process per editor. Pass `vim.fn.stdpath('cache') .. '/curtain'` as a single argument. The service creates the `v1` subdirectory. Standard input and output carry one UTF-8 JSON object per line; stderr is not part of the protocol. Buffer partial lines across channel callbacks. All examples use small, nonnegative integer IDs; clients using Lua numbers should stay within the exact integer range.

## Try it

From the repository root after building the release binary:

```sh
service/target/release/curtain-service --cache-dir "$PWD/service/target/manual" <<'EOF'
{"v":1,"id":1,"op":"open","doc":7,"revision":1,"path":"/tmp/main.typ","root":"/tmp","text":"$x$","settings":{"offline":true,"foreground":[220,220,220]}}
{"v":1,"id":2,"op":"demand","doc":7,"revision":1,"generation":1,"items":[{"object":1,"width_pt":220,"size_pt":11,"cell":{"width":10,"height":20},"priority":"visible"}]}
EOF
```

In this fresh-process example the first generation and object ID are both 1. **Use the values returned by `objects`**, not calculated IDs, in a real client. EOF drains outstanding work. `shutdown` cancels it instead.

## Lifecycle

The service emits `{"v":1,"id":null,"event":"ready"}` once it accepts commands. Each request has `v:1`, a unique `id`, `op` and the fields below. Responses may interleave. Each request ends with **one** `done` (`status: "ok"` or `"cancelled"`) or `error` (`code` and `message`). `ready`, unsolicited `objects` notifications and malformed requests with no recoverable ID use `id:null`.

| Operation | Fields beyond `v`, `id`, `op` | Semantics |
| --- | --- | --- |
| `open` | `doc`, `revision`, `root`, `path`, `text`, optional `settings` | Attach a new document. Paths must be absolute, normalized and unique per open buffer. The entry file must be under `root` but need not exist yet. |
| `edit` | `doc`, `base`, `revision`, `first`, `last`, `lines` | Replace old rows `[first,last)` with an array of lines. `base` must equal the current revision, and `revision` must increase. |
| `replace` | `doc`, `revision`, `text` | Full resynchronization. Revision must increase, no base required. |
| `demand` | `doc`, `revision`, `generation`, `items` | Replace all outstanding demand for this document. Send `[]` to cancel. |
| `revalidate` | optional `doc` | Invalidate one or all documents, retaining buffer text and identity. Send on focus, writes or explicit rerender. Disk dependencies are read again on the next cache miss. |
| `close` | `doc` | Cancel pending demand and remove the document and its overlay. |
| `shutdown` | none | Cancel pending demand, acknowledge, exit. |

`settings` accepts `inputs` (string-to-string dictionary), `offline` (default `false`, disables package downloads but permits installed packages), and `foreground` (three 8-bit RGB channels, default black). The editor supplies the current `Normal` foreground. Reopen to change these settings or the project root. Use a trusted cache and project. Typst virtual paths stay within the project root, but project files and directories can be symlinks to external targets. Package files remain confined to their package directory. The service tracks the requested path and resolved disk target for invalidation. After retargeting a symlink on disk, send `revalidate`.

`text` is all buffer lines joined with LF, without an extra file-ending separator. `lines` must not contain LF within a line. In `on_lines`, send the callback's `firstline` and `lastline` as `first` and `last`, and read `[firstline,new_lastline)` from the new buffer. A client-managed increasing revision counter suffices. See [the headless test](../tests/service.lua).

## Object index

`open`, `edit`, `replace` and `revalidate` produce a full `objects` event for each affected target before completion. Importers invalidated by another buffer's overlay receive a separate `objects` event with `id:null`. The event for the example above is:

```json
{"v":1,"id":1,"event":"objects","doc":7,"revision":1,"generation":1,"objects":[{"id":1,"render_revision":1,"kind":"inline","extent":{"start":{"row":0,"col":0},"end":{"row":0,"col":3}},"fragments":[{"start":{"row":0,"col":0},"end":{"row":0,"col":3}}]}],"incomplete":[]}
```

- `revision` belongs to the client and changes with buffer text. `generation` belongs to the service and also changes on external invalidation, including unsaved imports. A generation is meaningful only in the current process.
- Object IDs are local to an open document. The service tracks opening delimiters through edits. In ambiguous bulk rewrites it pairs them in source order only when the same sequence of dollar signs still acts as openers. `render_revision` currently advances conservatively for all objects on invalidation.
- Each event replaces both lists. Only `objects` are render candidates. Their `extent` is half-open, including both delimiters and excluding any label. Rows and UTF-8 byte columns are zero-based. `fragments` contain the nonempty per-line ranges inside that extent. `kind` is `inline` or `block` per native Typst syntax; it does not decide whether a window can safely conceal the object.
- `incomplete` lists `{id,extent}` in source order for previously valid equations whose opening `$` survives but whose syntax is now broken. The extent covers the current parsed equation, even if the closing `$` is missing. Newly typed broken equations have no ID and are omitted.

For example, editing `$x$` to `$x^$` gives:

```json
{"v":1,"id":3,"event":"objects","doc":7,"revision":2,"generation":2,"objects":[],"incomplete":[{"id":1,"extent":{"start":{"row":0,"col":0},"end":{"row":0,"col":4}}}]}
```

The client may retain the last successful preview for an `incomplete` ID, but must leave the source visible. Demanding that ID returns `invalid_demand`. Repairing the equation moves the same ID back to `objects`. Discard the preview if the ID disappears from both lists, for example when the opening `$` is deleted, escaped or no longer in discoverable markup.

## Demand and results

Combine requirements from all windows showing a buffer in **one** demand. Each item has `object`, integer `width_pt` (1–4094), integer `size_pt` (1–256), optional `cell`, optional `canvas` (`conceal` by default or `preview`), and optional `priority`: `preview`, `visible` (default) or `prefetch`. `priority` affects scheduling only. Identical `(object,width_pt,size_pt,cell,canvas)` tuples are deduplicated, using the highest priority. Order is not guaranteed. The last 256 results per document generation are retained in memory.

- For both terminal canvases, send `cell: {width, height}` in positive whole pixels. `size_pt` is the baseline, normally 11. Raster density is `max(72, floor(cell.height * 72 / size_pt))` PPI. Both use the same width, round heights to whole baselines and snap multiline widths to whole cells. Neither adds bleed.
- `canvas: "conceal"` uses normal paragraph metrics and centers single-line content up to 1.5 baselines tall in one baseline, allowing clipping. `canvas: "preview"` includes the full ascent and descent and rounds height up instead of clipping. Set `priority: "preview"` separately to request early delivery.
- Omitting `cell` bypasses terminal sizing entirely and returns a standalone image with 1 pt bleed at 144 PPI.
- Typst lays out at natural width first. For numbered displays `width_pt` is a preferred width, never smaller than the natural frame including the number. The client fits the completed image into a narrow split. Use `width_pt: 1` for inline math to share the result between windows.

A successful demand streams one `rendered` event per unique key, followed by `done`. Example shape, with an abbreviated path:

```json
{"v":1,"id":2,"event":"rendered","doc":7,"revision":1,"generation":1,"object":1,"width_pt":220,"size_pt":11,"cell":{"width":10,"height":20},"canvas":"conceal","render_revision":1,"status":"ready","asset":{"path":"/cache/curtain/v1/….png","width":11,"height":20},"origin":"document"}
```

- `ready`: an absolute local PNG path and actual pixel dimensions including bleed. Files are shared and must not be modified or deleted by the client. `origin` is `document` or lower-fidelity `trace`. Cross-session reuse verifies encoded content, not just source text; it saves writes rather than compilation.
- `unavailable`: no `asset` or `origin`. Leave the source visible. This includes missing or ambiguous captures, unreached expressions, Typst layout errors and images exceeding the raster limits (8192 pixels per side or 4,194,304 total). There is no diagnostic feed.
- A superseding demand or invalidation can terminate the old request early with `done` / `cancelled`. Already running calls may finish internally. Only present results matching the current process, outstanding request, document, revision, generation, object and geometry. Never interpret a terminal `done` as an image.

## Asset lifetime

Treat paths as opaque and valid only during the service session. The store takes a shared lock on `v1.lock` for its lifetime. When an exclusive lock is available before startup, it prunes ordinary hash-named PNGs, oldest modification time first, to 8,192 files and 128 MiB. These are soft limits: no eviction runs during active sessions. If the shared lock is unavailable due to a filesystem error, the store uses a private temporary directory instead of exposing unprotected shared assets.

## Recovery

`resync` means the edit base or line splice is invalid: send a newer `replace` snapshot. `stale_revision` and `stale_demand` reject old messages without mutation; use the latest acknowledged index. `invalid_demand` leaves any prior request active. Other errors include `version`, `invalid_request`, `not_open`, `already_open`, `invalid_path` and `worker`. Operational failures are distinct from an individual `unavailable` result.

On process failure, discard in-flight requests and process-local identifiers. Start a fresh service, reopen **all** attached buffers with full text and settings, then submit fresh demand against the returned indices. If external cleanup removed a cached file, `revalidate` and demand it again.
