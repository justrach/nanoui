# macOS runtime startup

The precompiled macOS runtime supplies the default NanoUI panic and debug
signal handling. An app that owns its own crash capture can pass
`.runtime_segfault_handler = false` to `App.create`. This preserves existing
signal handlers during creation. Zig's process startup options still
control any handler installed before `main`.

`nanoui.Init` is Zig's minimal process input on macOS. `App.create` makes
what else an app needs of a `std.process.Init`: `app.gpa` (in debug and
safe builds the runtime library's, which reports leaks) and `app.io`, a
`std.Io.Threaded` compiled with the app. That one logs, so an app that sets
`std_options_debug_threaded_io` to null needs its own `std.Options.logFn`;
`nanoui.std_options_debug_threaded_io` is never null.

## What the app and the runtime share

A macOS app holds nanoui's code twice: compiled with the app, and in the
runtime library, which makes the windows. A global variable in nanoui is
two variables there. What one copy writes and the other reads goes through
`Shared` (`src/rt_state.zig`): the open surfaces, which
`window.redrawFromAnyThread` looks in, `window.after`'s timers, which end
with their window, the fonts from `ui.registerFont` and
`ui.registerFontFace`, a page's downloads that wait for a destination, and
the dot `--nanoui-play` draws.

Errors don't pass between the two either. Zig numbers a program's errors
as it compiles it, so `error.FileNotFound` in the app is some other error, or
none, in the runtime library, and `@errorName` and `switch` go astray there.
What one copy calls in the other says how it went with a flag, or by the
error's name (`Service.dispatch` in `src/ipc.zig`). An `std.Io` returns
errors too, so the code that uses one has to be compiled with it: `app.io`
is the app's, and the runtime library's own file work takes `rt.ownIo`.

nanoui's unit tests hold the code once, so they pass with either mistake.
`zig build test-runtime-state`, part of `zig build test` on a Mac, checks a
program linked as an app is.

## Find frame requests

Set `NANOUI_DEBUG_WAKES=1` before creating a macOS window to trace
`Context.frameIn` and `Context.animationFrame`. The trace prints a
request kind, a return address, and the requested delay to stderr.
It prints each distinct return address at most once per UI context and
stops at 64 entries. In optimized builds, a tail call may attribute a
request to an outer caller. Resolve an address in the running process with a debugger,
for example `image lookup --address` in LLDB.

This diagnostic samples calls made while a view is running. It never
requests a frame of its own.

## Render scale

A native UI window draws every pixel of its display by default. A window
whose view is expensive to fill (a game, a 3D scene, video with effects)
can ask for fewer: `.render_scale = 0.5` in the window's options, or
`window.setRenderScale(0.5)` while it runs, makes the Metal drawable half
the backing size each way, and the system scales it up when it shows the
window. The view's size in points, its layout and its input are unchanged;
text and images are rasterized for the smaller drawable. The scale is kept
between 0.25 and 1.

The layer stays opaque, so a window that is full screen (`setFullScreen`)
can still be shown direct to display, where the display does the scaling.
Other systems ignore the option and draw every pixel.

## Embedded AppKit controls

NanoUI surfaces support native AppKit controls (`NSTextField`, `NSSecureTextField`,
embedded subviews) in two supported arrangements:

- **Nested subviews (`surface.nsview.addSubview(control)`):** The NanoUI
  surface publishes its rendered `NanoUIA11yElement` children first, followed
  by `NSAccessibilityUnignoredChildren` for native subviews. When focus moves
  to a native descendant, `accessibilityFocusedUIElement` delegates to that
  responder/field editor rather than a NanoUI box.
- **Sibling views (`parent.addSubview(surface.nsview)` and `parent.addSubview(control)`):**
  The shared AppKit container exposes both branches cleanly to Accessibility.

In either layout, when `NanoUIView` yields `firstResponder` to an AppKit
control, its prior focused NanoUI control is remembered (`prior_focus`) and
restored automatically if `firstResponder` returns to `NanoUIView` without an
explicit focus change. AppKit owns the native control's internal responder and
editing behavior.

## Frame logs

Set `NANOUI_FRAMES=path.jsonl` to write the macOS frame log. It appends
new records on each flush. Set `NANOUI_FRAMES_HELD=1` as well to include
visible views that built a frame without a drawable. These records have
`held: true` and do not enter presentation summaries.

For a built frame, `wall_t` is the frame-start time on the host's monotonic
clock. `target_t` is the display target in seconds, or zero when no target
was supplied. Submitted records report the scheduled presentation target
and use `presented_t` for Metal's observed presentation time. The
`presented_t` and `gpu_ms` fields can still be zero when their callbacks
arrive after the flush. Use a nonzero `presented_t` for display-latency
analysis. `passes` counts the passes in the final build. A retained redraw shares the
`build_id` of the preceding build in the same window. Use a single window for
a file-based trace. The log holds its original file open until teardown,
even if that path is renamed or replaced.
