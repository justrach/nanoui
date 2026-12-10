# macOS runtime startup

The precompiled macOS runtime supplies the default NanoUI panic and debug
signal handling. An app that owns its own crash capture can pass
`.runtime_segfault_handler = false` to `App.create`. This preserves existing
signal handlers during creation. Zig's process startup options still
control any handler installed before `main`.

`nanoui.Init` is Zig's minimal process input on macOS. Apps that forward
`nanoui.std_options_debug_threaded_io` get no standard debug I/O on that
host. Use an app-owned `std.Options.logFn` or debug I/O if the app needs
standard-library logging.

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

A NanoUI surface publishes both its rendered accessibility elements and
AppKit's accessible descendants when a native control is added as a
subview. The rendered elements appear first, followed by AppKit's children.
With sibling views, the common AppKit parent exposes each branch. AppKit
owns the native control's responder and accessibility behavior in either
arrangement.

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
