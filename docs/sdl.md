# nanoui.sdl: native UI in an SDL 2 window

For Linux devices that have SDL 2 and OpenGL ES 3 but no GTK: set-top
boxes, TVs, kiosks, boards with a vendor's Wayland compositor. It shows
one view in one window. It is **not** an `App` host: no menus, dialogs,
trays, pages or windows of its own kind, and `host_contract` has no row
for it. The app owns `main` and the loop.

```zig
const nanoui = @import("nanoui");

pub fn main(init: std.process.Init) !void {
    var state: State = .{};
    _ = nanoui.sdl.registerBundledFonts();
    const surface = try nanoui.sdl.Surface.create(init.gpa, .init(&state, State.view), .{
        .fullscreen = true,
        .transparent = true,
        .dpad = true,
    });
    defer surface.destroy();
    surface.run();
}
```

`zig build sdl-osd` builds `examples/sdl-osd`, a media player's on-screen
display. SDL is loaded with `dlopen` when the surface is made
(`libSDL2-2.0.so.0`): nothing links at build time, so it cross-compiles
from any machine (`-Dtarget=arm-linux-gnueabi`, say).

## What it ran on

All of it with Mesa's software OpenGL ES, in containers and under qemu:
no GPU's driver, no vendor's compositor and no device yet.

- The tests: SDL 2.30 and 2.32 on the offscreen driver; SDL 2.0.14,
  2.0.16, 2.0.18 and 2.0.22 on X11 (Xvfb) and on Wayland (headless
  sway); as a 32-bit ARM binary under qemu, SDL 2.32, offscreen.
- A probe outside this tree, for what tests can't see, with SDL 2.0.14,
  2.0.16, 2.0.18, 2.0.22 and 2.32. No wakeup while idle: on Xvfb with
  each of the five, on headless weston with 2.0.14 and 2.32, on sway
  with 2.0.14 to 2.0.22. Keys from the window system: on Xvfb with each
  of the five. A held key repeating: on sway with 2.0.14 to 2.0.22. A
  transparent window over a coloured desktop: on sway with 2.0.14.

SDL 2.0.14 is the oldest it ran with.

## Options

| Option | |
|---|---|
| `fullscreen`, `width`, `height`, `title` | the window |
| `scale` | pixels per point; null: the drawable's pixels over the window's size |
| `theme` | null: what the view picks (`Context.theme_chosen`), or the dark theme |
| `transparent` | an alpha channel, cleared to nothing where the view draws nothing: the view over a video plane or another client. OpenGL ES only |
| `dpad` | a remote: arrows move the focus, which is ringed (below) |
| `cursor` | false hides the pointer's cursor |
| `gles` | false: the CPU renderer always |
| `vsync` | false: the swap never waits; the loop paces frames at 60 a second. The host drops it by itself when swaps return well inside the display's period, which a frame slow to draw hides |
| `on_key` | SDL keycodes before the view sees them (media keys) |
| `key_aliases` | keycodes read as others: a device's own Back key as Escape |

`nanoui.sdl.keycode` names the keycodes an app is likely to want
(`escape`, `back`, the arrows) and makes one from a scancode
(`ofScancode`); a character's keycode is the character.

## The loop

`Surface.run()` returns when the window closes or after `quitLoop()`. An
app with a loop of its own calls `pump()` (events, and a frame if one is
due; it waits for no event, though the frame's swap may wait for the
display's beat) and, if it waits for nothing else, `wait()`.

However many events one turn of the loop handles, the window is drawn
once at its end: keys held on a remote and a pointer's moves don't queue
behind swaps.

On X11 and Wayland nothing polls: a frame runs on input, on `wake()`, at
each refresh while something moves, or when a view's timer is due.
`wake()` and `quitLoop()` are safe from any thread;
`Context.requestFrameFromAnyThread` reaches `wake()` too.

SDL waits for events without polling from 2.0.16 on X11 and 2.0.18 on
Wayland. Before that its wait wakes every millisecond, so there the loop
waits in `poll` on the display's socket and an eventfd that `wake()`
writes; an SDL event another thread pushes ends the wait as well (the
surface is created on the thread that runs its loop).

Two waits there are not for an event alone, each because that SDL gives
no event to wait for. SDL tells of an event another thread pushes before
it queues it, so the loop looks for it every 20 ms for half a second.
And while a key is held on Wayland it looks in every 20 ms, for SDL to
repeat the key as it reads events.

A window with no display socket to wait on (KMS/DRM, offscreen) polls
every millisecond while idle, with any SDL 2: SDL's own wait does, and
the loop has nothing else to wait on there (logged, at the info
level).

A window that is hidden or minimized draws nothing and waits for the
event that shows it.

## A remote

With `dpad`, an arrow the view did not take as a shortcut moves the focus
to the Tab stop that lies that way on the screen (`spatial.zig`), or
failing that along the Tab order; the first arrow takes the first stop.
A stop scrolled out of sight is scrolled into view. What has the focus
is ringed in the theme's text color (`Context.focus_ring`; set your own
after `create`, or null, and it is kept). OK is Return, Back is Escape
(SDL's `AC_BACK` too). A key SDL's keymap gives no keycode comes as
`scancode | 1 << 30`: name it in `key_aliases` to have it act as Back,
or take it in `on_key`. In a text field of one line up and down leave it
and left and right move the caret; a field of many lines keeps all four.
Buttons need `.focusable = true`.

With no text field focused a character key is offered as a shortcut
(`ctx.shortcut(.{ .key = '5' })`, Space on the focused button) and then
as text (`Input.chars`): a remote's digits, a keypad's too. It is the
key's own character, not what the layout makes of it with Shift.

A virtualized list builds only the rows in view, so the focus walks no
further than those: keep the selection in the app's state and take the
arrows as shortcuts, as `examples/sdl-osd` does.

## Transparency

The frame is cleared to (0, 0, 0, 0) and the theme's background is not
drawn; pixels are premultiplied. SDL before 2.24 marks a Wayland window
opaque when it is configured and after each swap, so the surface clears the
opaque region again before each swap (seen to work on sway). The CPU
renderer draws into SDL's window surface, which has no alpha: there the
theme's background is drawn.

## The CPU renderer

Without OpenGL ES 3 (or with `gles = false`) the CPU draws and the frame
is copied into SDL's window surface. On Wayland SDL shows that surface
through a renderer of its own; before SDL 2.0.22 the host asks for an
OpenGL ES one (the hint `SDL_FRAMEBUFFER_ACCELERATION`, which stays set
for the process): desktop OpenGL on Mesa's software driver was seen to
crash there when the compositor resizes the window (2.0.14 to 2.0.18,
not 2.0.22). On a scaled display the frame is drawn at the surface's
size in pixels.

## Checks without a screen

`Surface.writeSnapshot(path)` writes the last frame as a PNG. The tests
(`src/sdl/tests_*.zig`) run on SDL's offscreen driver, which shows
nothing, and are skipped where SDL isn't installed or has no such
driver. `NANOUI_SDL_TEST_DRIVER=x11` or `wayland` runs them on that
driver instead, for an SDL built without offscreen: only under
`Xvfb -noreset` or a headless compositor, since on a session's display
their windows would show; a driver named this way that does not start
fails the tests. `NANOUI_SDL_TEST_GLES=1` fails those of OpenGL ES where
SDL gives no context, instead of skipping them.

## What stays set in SDL

For an app that opens SDL windows of its own: the surface sets SDL's
OpenGL attributes (OpenGL ES 3, eight bits a channel), the hints
`SDL_VIDEO_EGL_ALLOW_TRANSPARENCY` (a transparent surface) and
`SDL_FRAMEBUFFER_ACCELERATION` (above), stops SDL's text input until a
field has the focus, and with `cursor = false` hides the cursor. They
stay after `destroy`.

## Not there

Input-method composition, an app's own cursor shapes, more than one
window, and everything `App` does.
