# Haptics

`nanoui.haptics` plays the physical click native apps give when something
lands: a window edge meeting a guide, a divider reaching a stop, a slider
stepping, a dragged item over a drop target. One call on every platform:

```zig
nanoui.haptics.perform(.alignment, .{});           // snapped to a guide or a drop target
nanoui.haptics.perform(.level_change, .{});        // a discrete step
nanoui.haptics.perform(.generic, .{ .timing = .now });
```

| Platform | What plays it |
| --- | --- |
| macOS | AppKit's `NSHapticFeedbackManager.defaultPerformer`, `performFeedbackPattern:performanceTime:` with the pattern as given. The Force Touch trackpad clicks; a mouse, or a trackpad without Force Touch, does nothing. |
| iOS | UIKit's feedback generators: `UIImpactFeedbackGenerator` (rigid) for `alignment`, `UISelectionFeedbackGenerator` for `level_change`, `UIImpactFeedbackGenerator` (light) for `generic`. |
| Android | The window's view feedback (`performHapticFeedback`): a click for `alignment`, a tick for `level_change`. |
| Windows, Linux | Nothing. The calls compile and return. |

Core Haptics (`CHHapticEngine`) is not used: on the Mac it plays game
controllers, not the trackpad, and the UIKit generators already cover the
taps nanoui asks for on iOS.

- **Timing** (`.default`, `.now`, `.draw_completed`) is AppKit's
  `NSHapticFeedbackPerformanceTime`: by default the trackpad waits for the
  next drawing pass, so the click and the snap on screen are felt together.
  Other platforms play at once.
- **Threads:** call from any thread; AppKit and UIKit are called on the
  main one. A call never blocks, and a class or method the OS lacks is
  skipped, not a crash.
- **The user's setting** comes first: the Mac's "Force Click and haptic
  feedback" (System Settings › Trackpad), iOS's System Haptics and
  Android's touch feedback silence the hardware with no work from the app.
- **The app's setting:** `nanoui.haptics.setEnabled(false)` silences every
  call (`perform`, `impact`, `selection`, `notify`), for a preference.
- **`prepare()`** when a drag begins wakes UIKit's engine, so the first tap
  isn't late. Elsewhere it does nothing.

`impact`, `selection` and `notify` remain UIKit's three generators by name
(iOS and Android; nothing on the desktop).

## Once per landing

A haptic per frame is a buzz. `Detents`, `Steps` and `Zones` say when a drag
has landed, so it plays once as it lands, not while it rests there, and not
again until the value has left by a margin (a pointer jittering on an edge
stays quiet). A frame that isn't a drag (a spring settling, a key, a value
the app set) never lands, and the first value after `reset` is where the drag
starts.

```zig
const stops = [_]f32{ 1.0 / 3.0, 0.5, 2.0 / 3.0 };
// Pressed on the divider:
landing.reset();
nanoui.haptics.prepare();
// Each frame of the drag:
if (landing.update(fraction, &stops, .{ .radius = 0.03, .hysteresis = 0.01 }, .drag)) |_|
    nanoui.haptics.perform(.alignment, .{});
```

- `Detents.update(value, targets, .{ .radius, .hysteresis }, input)`: a value
  within `radius` of a target is on it, and stays on it until it is
  `radius + hysteresis` away or clearly nearer a neighbour. An end stop is a
  target of radius 0 at the clamp.
- `Steps.update(value, edges, hysteresis, input)`: slots split at ascending
  `edges` (a tab reordered across its neighbours' midpoints). Show `at` as
  the slot, so the picture and the click change together.
- `Zones.update(point, rects, hysteresis, input)`: drop targets.

Each answers the index just landed on, or null. They are plain values with
no platform code, tested in `src/basics/tests_detents.zig`.

Restraint is part of the design: no haptic for a click (the trackpad already
clicked), a hover, scrolling, or a continuous drag with nothing to land on.
`examples/basics` has a slider whose stops click as the knob snaps to them.
