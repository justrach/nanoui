# Declarative authoring experiment

This experiment compared the existing Zig builder with a small external
description of the same interactive counter. The description lowered
directly to `ui.column`, `ui.row`, `ui.textf`, `ui.key` and `ui.button`.
Typed methods on the existing Zig state handled all events. The converter
lived outside the toolkit build.

| | Zig builder | External description |
| --- | --- | --- |
| View definition | 8 statements in the view body | 6 declarations plus the Zig event methods |
| Control identity | From the builder call site or explicit Zig keys | Explicit keys copied into `ui.key` |
| Unsupported widget | Zig error at the builder call | Converter error at the source declaration |
| Missing event method | Zig error at the authored call | Zig error against generated code |

The two versions produced byte-identical offscreen snapshots after clicking
**Increment**. An unsupported declaration was reported at
`authoring.prototype:3`. A missing event method was still rejected by Zig,
but the diagnostic pointed to the generated call. The same small program
still needed event methods and style settings in Zig or in the converter.

The existing builder remains the entry point. An external frontend would
need source-mapped Zig diagnostics and evidence from a larger, repeated
view before its tooling cost could be assessed. The disposable converter and
counter are available in the [prototype commit](https://github.com/MarkusSagen/nanoui/commit/1f7716647d36faeffaadae776e3449f081ad1080).
