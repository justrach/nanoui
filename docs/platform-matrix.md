# Platform feature matrix

Machine-checked current support for public features. The table is
`tools/platform_matrix.zig`; `zig build platform` greps the evidence on
every PR.

Cells:

- **yes** — wired and used
- **stub** — compiles, returns `Unsupported` / no-ops
- **no** — missing; silent on this host
- **n/a** — not applicable

A `no` or `stub` cell needs an open issue's number or a why. Closing the gap
means flipping the cell in the same PR: if the evidence starts matching
`yes` while the cell still says `no`, CI fails.

See [ROOT_CAUSES.md](ROOT_CAUSES.md) for why this batch of issues clustered.
New App/Options idents go through `zig build new-feature` and
`src/host_contract.zig` (compile-time, every host) before this matrix
records whether the behavior actually works.

| Feature | macOS | iOS | Linux | Windows | Android | Web | Open gap |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `App.Options.on_open_urls` | yes | yes | yes | yes | no | n/a | #490 |
| `time_driven` pacing | yes | yes | yes | yes | yes | yes | |
| shader applies `spin` from time | yes | yes | yes | yes | yes | yes | |
| `ui.access.announce` reaches the OS | yes | yes | no | yes | yes | yes | no AT-SPI provider on Linux |
| UIA text range line rectangles | n/a | n/a | n/a | yes | n/a | n/a | |
| UIA spelling annotations on text ranges | n/a | n/a | n/a | yes | n/a | n/a | |
| `access.document` reaches the host | no | no | no | no | yes | no | only Android's `Snapshot` carries documents |
| Android IME selection range | n/a | n/a | n/a | n/a | yes | n/a | |
| Android keyboard after window focus | n/a | n/a | n/a | n/a | yes | n/a | |
| Android `glyph_fallback` hooks | n/a | n/a | n/a | n/a | yes | yes | |
| `PageOptions.ipc_policy` | yes | yes | yes | yes | n/a | n/a | |
| `Page.startFileDrag` | yes | stub | yes | yes | n/a | n/a | iOS has no prepared-file drag session |
| `App.registerGlobalShortcut` | yes | stub | yes | yes | stub | n/a | #502 (iOS, Android); they have no such API |
| the host's spell checker marks focused text | yes | no | no | no | no | no | only macOS's checker is wired |
| `Options.ignores_mouse` lets clicks through | yes | n/a | yes | no | n/a | n/a | Windows is not wired yet |
| `Options.always_on_top` keeps the window above | yes | n/a | yes | yes | n/a | n/a | Wayland: only as a layer surface |
| `Options.all_spaces` shows it on every workspace | yes | n/a | yes | no | n/a | n/a | Windows has no public call; Wayland: only as a layer surface |
| the Edit menu's Undo and Redo show `Context.offerUndo` | yes | no | no | no | no | n/a | nanoui builds no menu bar there; Ctrl+Z and Ctrl+Shift+Z reach the view either way |

What Linux asks of GTK, the X server or the compositor for the last three,
and what a window manager may still decide, is in
[desktop-parity.md](desktop-parity.md#widget-style-windows-on-linux).

Not in the table (host-independent, checked by tests):

- Reduce Motion in `Context.animate` and `kit.spinner`, toggle and checkbox
  Tab order, `textField`'s `label` — `src/ui/tests_widget_a11y.zig`
- `ui.decodeImage`, `registerIcons`, `measureText`, `measureIcon`,
  `Context.focusedId`, `focusId`, `wasFocusable`, and `kit.picker`'s
  `Session` and `draw` stay public — `src/ui/tests_public_api.zig`
- A click past a soft-wrapped row's end — `src/ui/tests_caret_affinity.zig`
- `@alignCast` on `GetProcAddress` results — `zig build platform`, and CI's
  Windows arm64 `test-bin`

Which `App` methods and `App.Options` fields each host has is
`src/host_contract.zig`'s alone, checked at compile time (and by
`zig build platform`, which compiles it). That is how #490 stays visible.
