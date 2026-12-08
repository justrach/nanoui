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

## Embedded AppKit controls

A NanoUI surface publishes both its rendered accessibility elements and
AppKit's accessible descendants when a native control is added as a
subview. The rendered elements appear first, followed by AppKit's children.
With sibling views, the common AppKit parent exposes each branch. AppKit
owns the native control's responder and accessibility behavior in either
arrangement.
