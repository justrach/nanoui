# Platform feature matrix

Machine-checked current support for public features. The table is
`tools/platform_matrix.zig`; `zig build platform` greps the evidence on
every PR.

Cells:

- **yes** — wired and used
- **stub** — compiles, returns `Unsupported` / no-ops
- **no** — missing; silent on this host
- **n/a** — not applicable

A `no` or `stub` cell needs an issue number (or an explicit why, for
intentional absences such as the AppKit About panel). Closing the issue
means flipping the cell in the same PR: if the evidence starts matching
`yes` while the cell still says `no`, CI fails.

See [ROOT_CAUSES.md](ROOT_CAUSES.md) for why this batch of issues clustered.
New App/Options idents go through `zig build new-feature` and
`src/host_contract.zig` (compile-time, every host) before this matrix
records whether the behavior actually works.

| Feature | macOS | iOS | Linux | Windows | Android | Web | Issue |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `App.Options.on_open_urls` | yes | yes | yes | yes | no | n/a | #490 |
| `time_driven` pacing | yes | no | no | no | no | yes | #489 |
| shader applies `spin` from time | yes | yes | yes | no | yes | yes | #489 |
| `ui.access.announce` reaches the OS | yes | yes | no | no | yes | yes | #491 |
| UIA text range line rectangles | n/a | n/a | n/a | no | n/a | n/a | #492 |
| `access.document` for custom editors | no | no | no | no | no | no | #493 |
| Android IME selection range | n/a | n/a | n/a | n/a | no | n/a | #494 |
| Android keyboard after window focus | n/a | n/a | n/a | n/a | no | n/a | #495 |
| Android `glyph_fallback` hooks | n/a | n/a | n/a | n/a | no | yes | #499 |
| `PageOptions.ipc` origin policy | no | no | no | no | n/a | n/a | #500 |
| `Page.startFileDrag` | yes | n/a | no | no | n/a | n/a | #501 |
| `App.registerGlobalShortcut` | yes | stub | stub | yes | stub | n/a | #502 |
| `text_services.SpellMatch` stored | no | no | no | no | no | no | #524 |

Not in the table (they are host-independent, checked by tests):

- #496 Reduce Motion vs `Context.animate` / `kit.spinner` — `src/ui/tests_widget_a11y.zig`
- #497 toggle/checkbox Tab order — same
- #498 `ui.decodeImage` — `src/ui/tests_public_api.zig`
- #503 drawn `kit.picker.Session` / `draw` — same
- #504 `ui.registerIcons` — same
- #512 wrap-end pointer affinity — `src/ui/tests_wrap_end_click.zig`
- #515 Windows arm64 `@alignCast` — `zig build platform` and `tools/check-cross.sh`
- #525 `textField` `label` — `src/ui/tests_widget_a11y.zig`
- #526 `focusedId` / `focusId` / `wasFocusable` — `src/ui/tests_public_api.zig`
- #527 `measureText` / `measureIcon` — same

`App.Options` field differences across hosts are a separate allowlist
(`option_gaps` in the Zig file). An unlisted field that exists on some
hosts and not others fails the check, which is how #490 stays visible.
