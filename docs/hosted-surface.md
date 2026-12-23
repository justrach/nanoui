# A surface inside a view the host already shows

`Surface.create` takes over a window's content view: nanoui makes and owns
the window. An app that already has its own window — an editor, a plugin
host, a frame drawn by another toolkit — can put a surface in a view it owns
instead:

```zig
// The host owns NSApplication and its NSWindow; the surface lives in a
// subview of a view the host already shows.
var window: nanoui.Window = .{ .app = &app, .nswindow = nswindow, .delegate = undefined };
const surface = try ui.Surface.createWithHost(&window, .init(&state, State.view), null, .{
    .view = host_view,
    .x = 0,
    .y = 0,
    .w = 320,
    .h = 200,
});
defer surface.destroy();

surface.setHostRect(0, 0, 640, 400); // when the host's layout changes
```

`Host.view` is an `NSView` the host already shows, and `x y w h` is its rect
there (bottom-left origin, points). `window` is still the surface's window:
backing scale, visibility and display notifications come from it, and the
host view must be in that window. The host keeps the first responder;
`createWithHost` does not take the keys on its own.

`setHostRect` moves or resizes the surface's view in the host (a no-op for a
surface created with `create`), and `destroy` removes the view from its
superview.
