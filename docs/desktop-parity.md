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
  Portable text already breaks by glyph positions. Empty paragraphs, UTF-8
  boundaries, styled spans, and tracking remain supported.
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
