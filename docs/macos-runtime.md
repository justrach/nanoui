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
