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

An `App.Options` hook's `yes` needs a call: evidence that the host's code
reads the hook to call it (`options.on_x orelse`, `) |f|`, `.?(`), for that
host. A field that is declared and never called proves nothing, and the
check refuses it as evidence. A host that declares a hook it never calls is
`no` or `n/a`, and its evidence says it does not call it, so wiring it
later fails the check until the cell is flipped.

See [ROOT_CAUSES.md](ROOT_CAUSES.md) for why this batch of issues clustered.
New App/Options idents go through `zig build new-feature` and
`src/host_contract.zig` (compile-time, every host) before this matrix
records whether the behavior actually works.

| Feature | macOS | iOS | Linux | Windows | Android | Web | Open gap |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `App.Options.on_open_urls` | yes | yes | yes | yes | no | n/a | Android's `Options` has none yet; Linux and Windows: the URLs the launch carries, not a running app's |
| `App.Options.on_active` | yes | n/a | yes | yes | n/a | n/a | |
| `App.Options.on_reopen` | yes | n/a | n/a | n/a | n/a | n/a | the Dock's; no single instance elsewhere |
| `App.Options.on_continue_activity` | yes | n/a | n/a | n/a | n/a | n/a | Handoff is Apple's |
| `time_driven` pacing | yes | yes | yes | yes | yes | yes | |
| shader applies `spin` from time | yes | yes | yes | yes | yes | yes | |
| `ui.access.announce` reaches the OS | yes | yes | no | yes | yes | yes | no AT-SPI provider on Linux; Android only through a host the app supplies |
| UIA text range line rectangles | n/a | n/a | n/a | yes | n/a | n/a | |
| UIA spelling annotations on text ranges | n/a | n/a | n/a | yes | n/a | n/a | |
| `access.document` reaches the host | no | no | no | no | yes | no | only Android's `Snapshot` carries documents |
| Android IME selection range | n/a | n/a | n/a | n/a | yes | n/a | |
| Android keyboard after window focus | n/a | n/a | n/a | n/a | yes | n/a | |
| `glyph_fallback` hooks | n/a | n/a | yes | n/a | yes | yes | Windows draws emoji in outline |
| `PageOptions.transparent` | yes | stub | yes | yes | n/a | n/a | iOS ignores it; macOS uses WKWebView's private `drawsBackground` key |
| `PageOptions.ipc_policy` | yes | yes | yes | yes | n/a | n/a | |
| `Page.startFileDrag` | yes | stub | yes | yes | n/a | n/a | iOS has no prepared-file drag session |
| `App.registerGlobalShortcut` | yes | stub | yes | yes | stub | n/a | iOS and Android have no such API |
| the host's spell checker marks focused text | yes | no | no | no | no | no | only macOS's checker is wired |
| `Window.Options.backdrop` and live material selection | yes | stub | yes | yes | stub | n/a | desktop materials; Linux needs GTK 4.24 and a compositor with `ext-background-effect-v1` |
| `Options.ignores_mouse` lets clicks through | yes | n/a | yes | no | n/a | n/a | Windows is not wired yet |
| `Options.always_on_top` keeps the window above | yes | n/a | yes | yes | n/a | n/a | Wayland: only as a layer surface, or on XWayland |
| `Options.all_spaces` shows it on every workspace | yes | n/a | yes | no | n/a | n/a | Windows has no public call; Wayland: only as a layer surface, or on XWayland |
| the Edit menu's Undo and Redo show `Context.offerUndo` | yes | no | no | no | no | n/a | nanoui builds no menu bar there; Ctrl+Z and Ctrl+Shift+Z reach the view either way |

Linux and Windows hand `on_open_urls` the command line's arguments that
are URLs (`scheme://…`, valid UTF-8, no control bytes), once, as `run`
starts: a scheme handler's launch. nanoui keeps no single instance on
either, so a second launch is a second app, with URLs of its own; paths on
the command line stay the app's to read. `on_active` follows the app's
windows: GTK's `is-active` on Linux (asked once the focus has settled, so
moving between the app's own windows changes nothing), `WM_ACTIVATEAPP` on
Windows; the last window closing makes the app inactive. `on_reopen` (the
Dock) and `on_continue_activity` (Handoff) are never called there.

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
`zig build platform`, which compiles it). That is how Android's missing
`on_open_urls` stays visible.
