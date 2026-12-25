# Opt-in desktop rendering controls

Applications that share a design with another renderer can select explicit
text and layout conventions without changing nanoui's defaults.

```zig
c.pixel_snap = true;
c.pixel_snap_text = false;
c.keyboard_hides_hover = true;
c.text.wrap_rule = .glyph_positions;
c.text.glyph_snap = .half_toward_zero;
c.text.baseline_rule = .glyph_box;
```

- `pixel_snap` rounds absolute box edges onto the device pixel grid before
  paint and hit rectangles are saved. Shared edges stay shared. Half ties
  round toward zero. `pixel_snap_text` separately controls text measurement;
  disabling it preserves explicitly requested fractional line heights.
- `keyboard_hides_hover` suppresses pointer hover after keyboard or text
  operations until pointer activity resumes. It preserves ancestor hover
  behavior and does not move keyboard focus.
- `wrap_rule = .glyph_positions` uses the shaped paragraph's glyph positions
  for CoreText wrapping. The default remains CoreText's native line breaker.
  TrueType always breaks by glyph positions. Pango uses its native word
  and character breaks for both settings. Empty paragraphs, UTF-8 boundaries,
  styled spans, and tracking remain supported.
- `baseline_rule = .glyph_box` centers ascent and descent in the requested
  line height; `.font_line` retains the normal font-leading convention.
- `glyph_snap = .half_toward_zero` selects matching device-space baseline and
  glyph phase quantization. `.nearest` retains nanoui's normal placement.

## Theme

Set `c.theme_chosen` to `ui.Theme.light`, `ui.Theme.dark_theme`, or `null`
(the system) in the view; a change resolves in the same frame. A window's
`theme` option takes precedence. The title bar follows on macOS and Windows;
on Linux it belongs to the desktop's decoration theme, which no app can set
per window.

## Text styles

`TextStyle.system_font` bypasses a proportional theme font for a system-style
label. Monospaced text keeps the configured mono family. Native and portable
font/layout caches distinguish the two requests.

On Linux with Pango, `TextStyle.serif` selects `ui-serif` ahead of the
theme's proportional family. An explicit family match or `mono` takes
precedence. For variable fonts with a `wdth` axis, Pango 1.42 and later
can apply the exact `TextStyle.stretch` percentage. Static fonts and
older Pango versions use the nearest stretch class.

The GTK host uses Pango 1.38 or later and falls back to TrueType if
initialization fails. Pango 1.44 adds fractional positioning controls
and line height metrics. From 1.46, nanoui can look up a font family
directly instead of enumerating families. With Pango 1.50 or later,
nanoui uses the per-glyph color flag to preserve color emoji when
both the font and Cairo support them. Earlier versions use a mask.

GTK windows follow the widget's font hinting, metrics, glyph rounding and
antialiasing. When GTK requests subpixel rendering, Cairo applies the
desktop's subpixel order. The CPU and desktop OpenGL renderers blend each
channel separately for pixel-aligned text on an opaque window. Transparent
windows, offscreen layers, transformed text and renderers without LCD
support use a separate grayscale mask. Disabling antialiasing in GTK gives
binary masks. Font settings and scale changes refresh the layout on the
next frame. The offscreen Pango Tester keeps grayscale masks and fractional
advances independent of desktop settings.

`TextStyle.span_box` gives highlighted spans a line-based background:

```zig
ui.richText(c, "Match", spans, .{
    .size = 13,
    .line_height = 20,
    .span_box = .{ .pad_x = 1, .inset_y = 1.5, .radius = 3 },
});
```

Without `span_box`, backgrounds retain the existing glyph-fitted shape.

`TextFieldOptions.weight` and `TextFieldOptions.mono` select the field's font
for text, placeholder, suggestion, wrapping, selection, and caret geometry.
Defaults remain regular proportional text.

## Windows text

Win32 windows and the offscreen Tester use DirectWrite for paragraph
layout, line breaking, font fallback and glyph rendering. Text fields use
the same layout for hit testing, selection and IME placement. DirectWrite
color layers are composited into the image atlas, with the same glyph's
monochrome outline as a fallback. On transparent targets D3D11 uses
grayscale coverage for monochrome text.

If DirectWrite cannot initialize, nanoui uses the built-in TrueType
typesetter. A layout error affects only that paragraph. Later paragraphs
can still use DirectWrite. A portable build uses the built-in typesetter
and rasterizer throughout.

## Layout and offscreen rendering

Multiline fields depend on the previous layout's width. They request a
follow-up frame when their laid-out size changes, so wrapping and anchored
controls settle without relying on an unrelated focus animation. Unchanged
sizes do not schedule frames.

`Tester.render` clears with the view's resolved live theme, including
transparent backgrounds, rather than its initial test options.

## Delayed help

`Div.tooltip(text, options)` and `Div.tooltipWith(state, draw, options)` attach
window-contained help to a control. Options include delay, padding, width,
text style, background, border, and shadows. A decorative child can own a
hint without taking its parent's click target. Pressing dismisses the hint;
keyboard modality can hide it until the pointer resumes.

Hints schedule a frame for the remaining delay rather than polling. Custom
content is laid out outside the owner's normal flow. `Tester.hoverText`,
`tooltipText`, and `tooltipRect` support offscreen interaction assertions.

## Global shortcuts

On macOS (Carbon `RegisterEventHotKey`), Windows (`RegisterHotKey`) and
Linux under X11 (`XGrabKey` on the root window), call
`app.registerGlobalShortcut` on the app/main thread with a qualified
`ui.Shortcut` and a callback. Use Command (macOS), Control, Alt, or Shift to
qualify the key. The callback runs on the app/main thread even while the
application's windows are unfocused, once per press. Hidden-mode apps
(`--nanoui-hidden`) reject registration with
`error.GlobalShortcutsUnavailable`; duplicate chords or system-reserved
chords return `error.ShortcutUnavailable`.

Keep the callback context alive until `app.unregisterGlobalShortcut` or
until the app is destroyed (which automatically unregisters remaining chords),
and retain an in-window route to the same action.

On Linux the session decides. With `WAYLAND_DISPLAY` set, keys are bound
through the XDG GlobalShortcuts portal (`CreateSession`, `BindShortcuts`,
`Activated`): the compositor may ask the person to confirm the chord, then
calls the callback once per press. Registration waits for that answer on a
nested run of GLib's loop (windows keep drawing and handling input), for two
minutes at most; a refusal, no answer, or a portal that binds something else
returns `error.ShortcutUnavailable`, and a second registration made while one
waits does too. Quitting the app (before `run` or during it) ends the wait at
once with the same error, and the app's loop still ends as asked. A portal without GlobalShortcuts returns
`error.GlobalShortcutsUnsupported`. A shortcut's portal id is its trigger
(`CTRL+ALT+k`), so a binding the person changed in an earlier launch stays
with the same chord. An Xwayland grab would see keys only while an Xwayland
window has focus, so it is never used. Otherwise `DISPLAY`
names the X server: nanoui opens a connection of its own with libX11
(loaded at run time, as GTK is), grabs the chord with and without CapsLock
and NumLock, and reads its events on GLib's main loop, before any window.
Xlib errors from that connection are handled on that `Display*` only, so
GDK's handler still sees its own. Without the portal, libX11, or a display,
registration returns `error.GlobalShortcutsUnsupported`. iOS and Android
have no system-wide hotkeys and return `error.GlobalShortcutsUnsupported`.

## Undo and Redo for a view's own steps

A view with an undo history of its own (moving a panel, deleting a card)
says each frame what the Edit menu's Undo and Redo would do, and takes the
step where it takes the keys:

```zig
c.offerUndo(.{
    .undo = if (history.canUndo()) history.undoName() else null, // "Move Panel"
    .redo = if (history.canRedo()) history.redoName() else null,
});
if (c.shortcut(ui.undoShortcut(.undo))) history.undo();
if (c.shortcut(ui.undoShortcut(.redo))) history.redo();
```

The offer is opt-in, frame by frame, and the menu reads the last finished
frame:

- A focused text field with nanoui's edit history keeps both items for
  that history, titled "Undo" and "Redo", whatever the view offers.
- Otherwise, a view that called `offerUndo` decides: a name titles and
  enables the item ("Undo Move Panel"), `""` enables the plain item, and
  `null` disables it. A view with nothing to undo offers nulls.
- A view that didn't call it gets what it always had: both items enabled
  with their plain titles, choosing one sending the view ⌘Z or ⇧⌘Z. A
  focused custom editor (one that sets `c.focused_text` without nanoui's
  history) gets the view's offer if it made one, and otherwise this.

Names are copied into the Context (at most 120 bytes; longer ones are cut
short with "…"). Build text fields before taking ⌘Z so a focused one takes
it first.

On macOS, the Undo and Redo items a menu builds from roles (`.undo`,
`.redo`, `.edit_menu`) take their built titles back as the menu opens and
ask what would answer them: nanoui's view, as above, or another responder
(a web view, a panel's window) its own way. With the menu closed they are
enabled again, so ⌘Z and ⇧⌘Z reach the view whatever it offered; an item
disabled with `Item.setEnabled` stays disabled, one disabled through its
`ns` directly does not. Items an app builds itself aren't touched.
Linux, Windows, Android and iOS draw no menu bar of nanoui's: their Undo and
Redo accelerators (Ctrl+Z, Ctrl+Shift+Z) go to the view as the same
shortcuts. `c.undoItem(.undo)` reads what the items would show, for a host
or a menu of the app's own; `ui.Tester.chooseUndo` chooses one in a test.

## Windows UI Automation

Native NanoUI windows expose their accessible controls to Windows UI
Automation on the window's UI thread (`UseComThreading | ServerSideProvider`):

- **Controls & hierarchy:** Buttons and menu buttons (`Invoke`), text fields
  and text areas (`Value`, `Text`, and `TextRange` with UTF-16 ranges, caret/selection
  rectangles, and `IsPassword` value/text redaction), checkboxes and switches
  (`Toggle`), sliders (`RangeValue`), progress indicators (`Value` and
  determinate `RangeValue`), links (`Hyperlink`/`Invoke`), static text (`Text`),
  and listboxes/options (`List` / `ListItem` parent-child navigation with
  `Selection`, `SelectionItem`, `PositionInSet`, and `SizeOfSet`).
- **Focus, selection and announcements:** The provider raises
  `UIA_AutomationFocusChangedEventId` on focus transitions and
  `UIA_SelectionItem_ElementSelectedEventId` when a picker option changes.
  `ui.access.announce` (and a picker's moved highlight) raises
  `UiaRaiseNotificationEvent` so Narrator and NVDA speak it.
- **Lifetime:** Queued Invoke, Toggle, Select, SetValue, SetSelection, and
  Range step actions are checked against the latest tree and rejected with
  disabled or element-not-available statuses if the element is disabled,
  removed, or its window has closed.

## Linux renderers

Native views use OpenGL by default. Set `NANOUI_RENDERER=cpu` to draw
them on the CPU. GTK 4 also chooses a process-wide renderer for compositing.

When a native view starts GTK 4, nanoui defaults to `GSK_RENDERER=gl` and
`GDK_DISABLE=vulkan` for OpenGL, or `cairo` and `gl,vulkan` for CPU rendering.
From GTK 4.14 until 4.20, GTK's current OpenGL renderer is named `ngl`, so
nanoui asks for that; before 4.14 it leaves OpenGL to GTK.
Setting `GSK_RENDERER` before launch skips both process-wide defaults.
An existing `GDK_DISABLE` is always preserved. Neither default is passed on to
the programs that `shell.openUrl` and `shell.openPath` start.
When a WebView starts GTK, nanoui leaves the choice to GTK.

## Widget-style windows on Linux

An overlay (a voice assistant's bubble, a clean feed on a second display)
asks for `always_on_top`, `all_spaces`, `decorations = false` and
`ignores_mouse`; `skip_taskbar` keeps it out of the task list.
`Window.setAlwaysOnTop` and `Window.setIgnoresMouse` change the first and
last later, as on the Mac.

| | X11, GTK 3 | X11, GTK 4 | Wayland |
| --- | --- | --- | --- |
| `ignores_mouse` | empty input shape | empty input region | empty input region |
| `always_on_top` | `_NET_WM_STATE_ABOVE` (GTK) | `_NET_WM_STATE_ABOVE` (nanoui) | layer surface only |
| `all_spaces` | sticky, `_NET_WM_DESKTOP` all (GTK) | the same (nanoui) | layer surface only |
| `skip_taskbar` | skip-taskbar, skip-pager (GTK) | the same (nanoui) | not possible |
| `decorations = false` | Motif hints (GTK) | Motif hints (GTK) | no client-side frame |
| floats under a tiling manager | utility window, but where windows only stack (GTK) | the same (nanoui) | layer surface only |
| `x`, `y`, `setPosition`, `center`, `frame` | GTK | nanoui | `x` and `y`, for a layer surface only |

The whole recipe, which needs no rule in the user's configuration:

```zig
_ = try app.newWindow(.{
    .width = 240,
    .height = 100,
    .x = 40,
    .y = 40,
    .decorations = false,
    .always_on_top = true,
    .all_spaces = true, // On Wayland: what makes it a layer surface.
    .skip_taskbar = true, // On X11: what lets a tiling manager float it.
    .content = .{ .view = view },
});
```

Where the Wayland column says "layer surface only" and there is none, an
app whose first window is such an overlay runs on XWayland instead, and has
the X11 columns (below, with what "first" takes).

- **Click-through** is an empty input region, which X11 (the Shape
  extension) and Wayland both honor. It is set again after GTK's own
  region (GTK 4 sets one around a decorated window's shadow as it lays the
  window out), so it survives resizing and hiding and showing.
- **GTK 4 on X11** dropped keep-above, stick and the skip hints, and
  rewrites the window's `_NET_WM_STATE` every time it maps it. nanoui talks
  to the X server itself (libX11, loaded with `dlopen`): once GTK has
  mapped the window it adds the states to the property, which a window
  manager reads as it takes the window on.
- **GTK 3** has calls for all of it, but as it hides a window it keeps what
  the manager last reported; a manager that records a sticky window's
  desktop as a number (Awesome) makes it forget the window was sticky.
  nanoui asks again after each hide, so the next show has it.
- **Asked again once held.** A manager drops a client message about a
  window it doesn't hold yet, and one still letting go of a window that
  was hidden and shown at once (Openbox) can clear what was written for
  the new show. So when the manager writes the window's `WM_STATE` (it has
  taken the window on), nanoui asks once more by the EWMH client messages,
  under GTK 3 and 4. (At most three times while it is shown: JWM writes
  `WM_STATE` again at each request.) A change while the window is shown is
  a client message only; the manager owns the state then. One race is left: a
  window hidden while the manager is still taking it on from the last
  show, and shown again at once, could still come back without a state
  under Openbox in our runs (Awesome kept it); one hidden after it
  settled did not.
- **Tiling managers** place and frame every ordinary window. An
  undecorated `always_on_top`, `skip_taskbar` window says it is a utility
  window (`_NET_WM_WINDOW_TYPE`), which i3, Awesome and Sway (for an
  XWayland window) float; bspwm floats no utility window but does float a
  dialog, so under GTK 4 that is the second type listed. (GTK 3 lists only
  the first: bspwm floats its overlays unless they have a minimum size, and
  would center a dialog wherever it asked to be.) Managers keep utility windows
  out of the task list and Alt-Tab, so a window that didn't ask for
  `skip_taskbar` stays an ordinary one. A manager reads the type as it
  shows the window: one changed by `setAlwaysOnTop` while shown counts from
  the next show. A manager that only stacks windows, by its own name
  (`widget_model.stacks`: Mutter, GNOME Shell, KWin, Xfwm4, Openbox and
  others), has no need of it and the window stays an ordinary one there:
  Mutter and Openbox refuse a utility window the full screen, and Mutter
  won't maximize one. Tilers that float it do take it full screen. An
  extension that tiles under such a manager (Pop Shell or Forge in GNOME
  Shell, Krohnkite in KWin) may tile the overlay as any other window.
- **Where it is.** GTK 4 has no call to place a window or to say where it
  is, so for these windows nanoui does it on X11 (`src/linux/widget_place.zig`),
  as GTK 3 does: at `x`, `y`, or in the middle of the monitor the pointer
  is on. A manager places a window as it takes it on, so it is moved again
  then; after that it stays where the user puts it, and comes back there
  after `hide` and `show`, or onto the nearest monitor if that one is gone.
  (Hidden while it is full screen, it comes back in the screen's corner.)
  `frame` gives the place, also hidden and in `on_close`: the corner of the
  manager's frame, where there is one, or the window's own under a manager
  that takes `setPosition` for that (i3, seen where a rule gives overlays a
  border), so what `frame` said can be passed back.
  Only without decorations: GTK 4 draws a decorated window's shadow inside
  it, and its place is the manager's.
- **Window managers decide.** These are requests, and no manager is
  obliged to honor them. Under Awesome and Openbox (tested on Xvfb, GTK 3
  and 4), and under GTK 4 also Mutter, KWin, Xfwm4, Marco, Metacity,
  Fluxbox, IceWM and JWM, a window is kept above, on every desktop and out
  of the task list, shown and shown again. A tiling manager may still draw its own border
  around a window that asked for no decorations (Awesome's comes from its
  theme, whatever the Motif hints say), and may tile it: a fixed-size
  window (`resizable = false`) floats in Awesome by default, and a rule in
  the manager's configuration removes its border. nanoui does not make the
  window override-redirect, which would take it from the manager
  altogether: it could then never take the keyboard, could be stacked
  under a window the manager raises, and could not change back.
- **Wayland** gives a window no way to ask to stay above others, be on
  every workspace, or leave the task list: xdg-shell has no such request,
  and the compositor decides. A layer surface is above ordinary windows and
  on every workspace, so a window that asks for `always_on_top` and
  `all_spaces` with `decorations = false` becomes one (in the overlay
  layer, at `x`, `y` from the output's top left when both are given,
  centered otherwise, taking no keyboard when it ignores the mouse) where
  GTK 4, gtk4-layer-shell and the compositor's layer-shell protocol are
  there (`Options.layer_shell` for anything else). `skip_taskbar` alone
  changes nothing there.
- **Wayland without layer surfaces.** GNOME's compositor has no layer-shell
  protocol, GTK 3 can't use it, and gtk4-layer-shell isn't installed
  everywhere (Ubuntu 24.04 has no package of it; 26.04 has). When the app's
  first window is such an overlay, nanoui asks the compositor for the
  protocol before it starts GTK (`src/linux/layer_probe.zig`), and without
  it starts GTK on XWayland, where the overlay is above other windows, on
  every workspace and out of the task list. Sway floats an XWayland overlay
  but centers it, whatever its `x` and `y`, and keeps it on one workspace.
- **First means before GTK starts**, for GTK picks Wayland or X11 once, for
  the whole app. A window of any other kind starts it, and so do a dialog,
  the clipboard, `nanoui.isDark` and `App.run`; an app that lives in the
  tray and shows its overlay later makes it before `run` with
  `visible = false`. Every window of that app is then an XWayland one:
  under fractional scaling the compositor scales it. An overlay made too
  late is an ordinary window on Wayland, and a warning says what was left
  to the compositor. So it is where the environment has decided:
  `GDK_BACKEND`, set by the user or the app (`GDK_BACKEND=wayland` keeps
  the app on Wayland), or `WAYLAND_SOCKET`, a connection handed over.
- **A layer surface needs gtk4-layer-shell ahead of GTK**, which nanoui sees
  to as it makes the first window. Something else may have loaded GTK by
  then: a page's WebKitGTK, an `App.after` or an fd watch. Then the overlay
  runs on XWayland even where there are layer surfaces. `App.wantLayerShell`,
  called before a timer or a watch, keeps the order; a page's overlay needs
  the library preloaded (`LD_PRELOAD=libgtk4-layer-shell.so.0`).
