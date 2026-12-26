# tvOS

An Apple TV app is the iOS backend (`src/ios/`) built for
`-Dtarget=aarch64-tvos` or `aarch64-tvos-simulator`. It draws with the
same Metal, CoreText and view code. What differs is input: a TV has no
touch screen and no pointer, so the Siri Remote moves nanoui's own focus.

```sh
zig build $(sh tools/ios/zig-lib.sh) -Dtarget=aarch64-tvos-simulator   # zig-out/ios/Tv.app, Counter.app, Access.app
sh tools/ios/sim.sh zig-out/ios/Tv.app dev.nanoui.tv                   # in the booted Apple TV simulator
```

## Focus and the Siri Remote

nanoui draws every control into one Metal view, so the tvOS focus engine
sees a single focusable view and nothing inside it. The view takes the
remote itself (`src/ios/tv_remote.zig`) and moves `Context.focus` with
`ui.focus_move`:

| Remote | What happens |
| --- | --- |
| Up, down, left, right (clicks or swipes on the touch surface) | Offered to the app as an arrow shortcut first; if it is not taken, focus moves to the nearest focusable control that way, and every scroll box around it scrolls it into view |
| Select | Clicks the focused control (`Enter`). On a text field it opens the system text entry |
| Menu | Offered as `Escape`; if the app does not take it, tvOS gets it and goes Home |
| Play/Pause | The `play_pause` shortcut |

`ui.focus_move.move(c, .down)` is the same step on any platform, so a
desktop build can walk a TV layout with arrow keys (the `tv` example does,
in its `after_frame`). Call it between frames, never while a view builds:
the rectangles it chooses from are the last frame's.

Focus is always shown on a TV: the backend sets a focus ring in the theme's
accent if the app has none and focuses the first control at launch. A view
reads `c.focus == id` to lift or scale the focused card, as `examples/tv`
does.

Buttons, checkboxes, toggles, text fields and sliders take the focus on tvOS
(`.focusable = false` opts a button or slider out). A focused slider takes
Left and Right itself, a tenth of its range a click, so the remote moves off
it up or down. A custom control joins the focus order with
`c.interact(index, .{ .focusable = true })`.

## What tvOS leaves out

No pages (WKWebView does not exist there: a window with page content fails
with `error.PagesUnsupported`), no keyboard notifications, no edit menu or
multi-touch, no maps, location, haptics or directions from `basics`.

## Bundles

`ios.app` writes a tvOS Info.plist (`UIDeviceFamily` 3) for a tvOS target.
The asset catalog's brand assets (`brand_assets`, default `App Icon & Top
Shelf Image`) hold the layered app icon and the static Top Shelf images
(`Top Shelf Image`, `Top Shelf Image Wide`). A dynamic Top Shelf is an app
extension and is not built here.
