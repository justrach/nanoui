<p align="center">
  <img src="docs/images/nano-transparent.png" alt="Nano, nanoui's field mouse craftsperson, wearing a blue workshop jacket and holding a miniature app window" width="280">
</p>

<h1 align="center">nanoui</h1>

<p align="center">Desktop and mobile apps in Zig, with native UI drawn on the GPU or a web frontend.</p>

<p align="center"><sub>Meet Nano. <a href="docs/images/nano-transparent.png">Transparent PNG</a> · <a href="docs/images/nano-paper.png">Original paper illustration</a></sub></p>

<p align="center">Want to see it in use? <a href="https://github.com/justrach/nanoterm"><strong>nanoterm</strong></a> is a terminal with a coding agent, <a href="https://github.com/justrach/nanomon"><strong>nanomon</strong></a> an activity monitor, <a href="https://github.com/justrach/nanostudio"><strong>nanostudio</strong></a> a screen recorder, <a href="https://github.com/justrach/nanofly"><strong>nanofly</strong></a> a live flight tracker, <a href="https://github.com/gstohl/nanomail"><strong>nanomail</strong></a> a JMAP mail client, <a href="https://github.com/justrach/nanolight"><strong>nanolight</strong></a> a cross-platform launcher, <a href="https://github.com/justrach/nanodocs"><strong>nanodocs</strong></a> a Markdown &amp; HTML studio and agent shelf, <a href="apps/nanobrowser"><strong>nanobrowser</strong></a> a browser engine in Zig, and <a href="apps/nanocua"><strong>nanocua</strong></a> a computer-use MCP app.</p>

<p align="center">
  <img alt="macOS · iOS · Android · Linux · Windows" src="https://img.shields.io/badge/macOS%20·%20iOS%20·%20Android%20·%20Linux%20·%20Windows-555">
  <img alt="Apps of about 0.7 MB" src="https://img.shields.io/badge/apps-~0.7%20MB-44cc11">
  <img alt="One dependency, the author's own http-zig, on Linux and Windows only" src="https://img.shields.io/badge/dependencies-1%20(own)-44cc11">
  <img alt="Built in Zig 0.17" src="https://img.shields.io/badge/built%20in-Zig%200.17-f7a41d?logo=zig&logoColor=white">
  <img alt="MIT" src="https://img.shields.io/badge/license-MIT-blue">
  <a href="https://discord.gg/EmTpv7rmTA"><img alt="Discord" src="https://img.shields.io/badge/Discord-nanoui-5865F2?logo=discord&logoColor=white"></a>
</p>

<p align="center">
  <a href="#get-started">Get started</a> ·
  <a href="#native-ui">Native UI</a> ·
  <a href="#web-pages">Web pages</a> ·
  <a href="#testing-without-a-window">Testing</a> ·
  <a href="#platforms">Platforms</a> ·
  <a href="#apps">Apps</a> ·
  <a href="#performance">Performance</a> ·
  <a href="#credits">Credits</a> ·
  <a href="https://discord.gg/EmTpv7rmTA">Discord</a>
</p>

<p align="center">
  <img src="docs/images/nanomon-window.png" alt="nanomon, built on nanoui: the overview in Codegraff Light, with cell graphs of CPU, memory, GPU, disk and network" width="760">
</p>

Each window shows one of two kinds of interface:

- **Native UI**, written in Zig alone and drawn by nanoui: no HTML, no
  JavaScript, no webview. It has flexbox layout, text in a glyph atlas,
  animations, and views you can test without a window. On macOS and iOS it
  draws with Metal and CoreText, in one instanced draw call per frame; on
  Linux and Android with OpenGL (or its CPU renderer); on Windows with
  Direct3D 11.
- **A web page** in the system webview (WKWebView on macOS and iOS, WebView2
  on Windows, WebKitGTK on Linux). The
  frontend calls Zig through a JavaScript client generated from your Zig
  types, with TypeScript declarations.

Apps are single binaries. Nothing polls, so an idle app uses no CPU.

## Get started

```sh
git clone --recursive https://github.com/justrach/nanoui
cd nanoui
zig build run-gallery    # the native UI tour
zig build run-frameless  # choose a title bar and window buttons in the running example
zig build run-backdrop   # compare system materials and tint in native UI and a transparent webview
zig build run-hello      # the webview example
zig build test           # unit and widget tests
```

You need Zig 0.17.0 and, on a Mac, the macOS SDK (Xcode or its Command Line Tools).
Linux desktop apps load GTK 3 or 4 at run time, with Pango 1.38+, Cairo and Fontconfig for text and WebKitGTK for web pages.

`--recursive` also fetches the apps, which live in their own repositories as
submodules under `apps/`. To fetch them after a plain clone, run
`git submodule update --init`.

### A new app: `nui`

`nui` scaffolds, cross-builds, and checks nanoui apps without opening a window,
for people and coding agents alike. Every command supports `--json`; see [docs/cli.md](docs/cli.md).

```sh
sh tools/install-nui.sh --from-source   # or `zig build nui` into zig-out/bin
nui start my-app                        # templates: `--template native | kit | page`
cd my-app
nui check --lines                       # zig fmt --check, <= 600 lines/file, build & tests
nui build --target linux --release      # also windows, ios-sim, android, web
nui snapshot --out shot.png --script "click:Increment"   # offscreen PNG, no window
nui run                                 # open the app's window
nui doctor                              # Zig 0.17, GTK 4/3, iOS/Android toolchains
```

`nui start` pins nanoui at the release `nui` came with (`--nanoui REF` for
another, `--local PATH` for a local checkout). To add nanoui manually instead:

```sh
zig fetch --save git+https://github.com/justrach/nanoui#v0.14.13
```

Releases are tagged `vMAJOR.MINOR.PATCH`, as mygo's are, and each is listed
under [Releases](https://github.com/justrach/nanoui/releases) with what
changed. While nanoui is 0.x, a minor release may change the API; a patch
release won't.

## Native UI

```zig
const Counter = struct {
    n: i64 = 0,

    fn view(s: *Counter, c: *ui.Context) void {
        const col = ui.div(c).column().sizeFull().center().gap(16);
        defer col.end();
        ui.textf(c, .{ .size = 56, .weight = .bold }, "{d}", .{s.n});
        if (ui.button(c, "Increment", .{ .variant = .primary }).clicked) s.n += 1;
    }
};

pub fn main(init: std.process.Init) !void {
    const app = try nanoui.App.create(init, .{ .name = "Counter" });
    defer app.destroy();
    var state: Counter = .{};
    _ = try app.newWindow(.{ .title = "Counter", .content = .{ .view = .init(&state, Counter.view) } });
    try app.run();
}
```

<p align="center">
  <img src="docs/images/gallery-dark.png" alt="The nanoui gallery: buttons, toggles, sliders and a text field, drawn by nanoui" width="640">
  <br><sub>The gallery example, <code>zig build run-gallery</code>.</sub>
</p>

Views are immediate mode: a function of your state, run on every event.
Widgets answer from the previous frame's layout. When an interaction changes
state, the frame is built again before it's drawn, so the screen never lags
the state.

<details>
<summary>What's in the toolkit</summary>

- **Layout:** rows, columns, cards and scroll views, with flexbox grow,
  shrink, absolute placement, and maximum sizes.
- **Elements:** GPUI-style method chains, such as
  `ui.div(c).row().gap(8).bg(...)`.
- **Lists:** a virtualized list (`ui.list`) that builds only the rows in view.
- **Text:** wrapping, monospace, weights, rich spans and selectable text.
  Long lines can ellipsize or fade (`.truncate`). Bundled fonts can be
  registered by family (`ui.registerFont`). Views can set fallback families
  with `View.withFontDefaults`. Themes and text styles can override them.
- **Controls:** buttons, checkboxes, toggles, sliders, progress bars,
  segmented controls, badges, and text fields (IME on macOS, iOS and Linux).
- **Images:** pictures decoded once and packed into an atlas.
- **SVG:** icons and marks from SVG files (`ui.svg`), drawn by nanoui at
  the screen's density on every platform and tinted to follow the theme:
  paths, shapes, fills, strokes, transforms and inherited styles.
- **Look:** light and dark themes that follow the system, eased animations,
  Gaussian shadows, and Liquid Glass.
- **Pointer:** hover that follows ancestry as CSS's `:hover` does, double
  clicks, and pointer tracking for graphs (`c.wants_moves`).

</details>

### Liquid Glass

`.glass(.{})` fills a box with Liquid Glass, the material of macOS 26 and
later, in place of a background. Whatever was painted under the box shows
through it: frosted, bent near its edges as through the rim of a lens, and
lit along a hairline rim. That includes content scrolling under a toolbar
placed over it with `absolute()`.

```zig
const bar = ui.div(c).absolute().offset(20, 20).w(420).h(56).row().itemsCenter().px(16).rounded(28).glass(.{});
defer bar.end();
ui.text(c, "On glass", .{ .weight = .semibold });
ui.spacer(c);
// A prominent button: glass tinted with the accent.
const tap = ui.div(c).px(16).py(8).rounded(16).glass(.{ .tint = th.accent }).control();
defer tap.end();
ui.text(c, "Tap", .{ .color = th.accent_text });
```

Regular glass frosts and lightens what shows through, or darkens it in dark
mode, so text on it reads over anything. `.style = .clear` barely frosts it,
for glass over photos and video. nanoui draws the glass itself, after mygo's
glass plugin and its measurements of AppKit's `NSGlassEffectView`. Each pane
averages and blurs what's under it, then shades it on the GPU, and the CPU
renderer computes the same pixels. It looks the same on Linux and Windows,
and a test checks the two renderers agree.

`.glass(.{ .style = .sidebar })` adds progressive blur at the top and bottom
and a subtle reflection of content on its right. Paint the content first,
extending beneath the sidebar, then overlay the pane and its controls.
`blur` sets the maximum blur (8 points), `edge_blur` its fade distance
(64 points; 0 for uniform blur), and `reflection` its strength (0–1,
default 0.16; 0 disables it). The Gallery's Glass page demonstrates it.

<p align="center">
  <img src="docs/images/gallery-glass.png" alt="A toolbar of Liquid Glass over colored cards, with a tinted button and a pane of clear glass" width="640">
  <br><sub>The gallery's Glass page.</sub>
</p>

### Motion

`ui.motion` animates boxes the way gpui-motion does: every frame, you say
where a box should be, and motion takes it there.

- **Transitions:** a spring, or a tween with an easing.
- **Interruptible:** a target that changes midway is taken from where the box
  is, and a spring keeps its speed.
- **Presence:** boxes enter from `initial`, and leave to `exit` before
  they're removed.
- **Gestures:** `hover` and `press` are targets too.
- **Lists:** items can be staggered.
- **Layout animation:** boxes the layout moves glide to their new place.
- **Shared elements:** boxes that share a key glide across parents (`share`).
- **Drag and snap:** a box follows the pointer, then springs to a point; [haptics](docs/haptics.md) click as it lands.
- **Scroll-linked values:** a scroller's progress drives another number.
- **Animated text:** letters or words enter, staggered.
- **Keyframes:** they loop, or play there and back.

Motion keeps its state in the frame's context, by box, so there are no
objects to hold. It draws frames only while something moves, and jumps
straight to the end when the system asks for reduced motion.

```zig
const f = ui.motion.frame(c, .{
    .target = .{ .width = if (open) 320 else 180, .background = if (open) th.accent else th.surface },
    .initial = .{ .y = 12, .opacity = 0 },
    .press = .{ .scale = 0.96 },
    .transition = .{ .spring = ui.motion.Spring.bouncy },
});
const card = ui.div(c).p(16).control().motion(f);
defer card.end();
if (card.clicked()) open = !open;

// A toast that comes and goes: drawn while it shows, and while it leaves.
if (ui.motion.present(c, "toast", saved, .{ .initial = .{ .y = 24, .opacity = 0 }, .exit = .{ .opacity = 0 } })) |t| {
    const toast = ui.div(c).px(16).py(12).rounded(12).bg(th.text).motion(t);
    defer toast.end();
    ui.text(c, "Saved", .{ .color = th.background });
}
```

<p align="center">
  <img src="docs/images/gallery-motion.png" alt="The gallery's Motion page: a card, a counter, a staggered list, easings, and a toast" width="640">
  <br><sub>The gallery's Motion page.</sub>
</p>

### Kit

`nanoui.kit` is a set of components after GPUI Kit, drawn by nanoui and
moved by `ui.motion`:

- **Buttons** in its variants (primary, danger, ghost, outline, link, …) and
  sizes, with icons, loading and tooltips.
- **Display:** tags, badges, avatars and stacks of them, alerts, skeletons,
  spinners, progress bars and rings, and [timeline rows](docs/kit-timeline.md)
  with a decorative rail beside ordinary native content.
- **Overlays:** tooltips, popovers, menus, dialogs, sheets and toasts. They
  open on layers over the page, go where they fit, and close on Escape or a
  click elsewhere.
- **Navigation:** tabs whose marker slides, breadcrumbs, pagination, and
  accordions that open to their content's height.
- **Forms:** radio groups, selects you can move through with the arrow keys,
  number inputs, and labelled fields with hints and errors.

```zig
const kit = nanoui.kit;

if (kit.button(c, "Delete", .{ .variant = .danger, .icon = "trash" }).clicked) confirm = true;
if (kit.dialog(c, "confirm", &confirm, .{ .title = "Delete project?", .ok = "Delete", .ok_variant = .danger })) |d| {
    ui.text(c, "Its files and history go too.", .{});
    if (d.end() == .ok) toaster.push(.{ .status = .danger, .title = "Deleted" });
}
_ = kit.tabs(c, &.{ "Overview", "Activity", "Settings" }, &tab, .{ .variant = .segmented });
toaster.view(c); // last: toasts over everything
```

Overlays are made of two new box properties: `layer` draws a box above the
page and unclipped, and `fixed` places it from the window's corner.
`Context.state` keeps a widget's small state between frames.

<p align="center">
  <img src="docs/images/gallery-kit.png" alt="The gallery's Kit page: buttons in every variant and size, tags, avatars, alerts, progress" width="640">
  <br><sub>The gallery's Kit page.</sub>
</p>

## Web pages

```zig
const Greeter = struct {
    pub const nanoui_params = .{ .greet = .{"name"} };

    pub fn greet(_: *Greeter, call: *nanoui.Call, name: []const u8) ![]const u8 {
        return std.fmt.allocPrint(call.arena, "Hello, {s}!", .{name});
    }
};

const Tick = nanoui.Event("tick", struct { uptime: u64 });

// in main:
try app.bind(&greeter);
try app.registerEvent(Tick);
_ = try app.newWindow(.{ .title = "Hello", .content = .{ .page = .{ .url = "/", .assets = &assets } } });
```

```js
import { Greeter, onTick } from "/nanoui.js"; // generated, served by the app

document.body.textContent = await Greeter.greet("Ada");
onTick(({ uptime }) => console.log(uptime));
```

`zig build gen` writes `nanoui.d.ts`:

```ts
export declare const Greeter: { greet(name: string): Promise<string> };
export declare function onTick(listener: (payload: TickPayload) => void): () => void;
```

Methods may return error unions; an error rejects the page's promise with
the error's name. Assets are served from the `nanoui://localhost/` scheme.
Elements styled `--app-region: drag` move frameless windows.

[macOS runtime startup options](docs/macos-runtime.md) · [One view on desktop and in the browser](docs/shared-view-hosts.md)

## Testing without a window

```zig
var t: ui.Tester = undefined;
try t.init(gpa, .init(&state, Counter.view), .{});
defer t.deinit();
try t.clickText("Increment");
try std.testing.expect(t.hasText("1"));
try t.screenshot("/tmp/counter.png"); // rendered offscreen by the Metal renderer
```

The real apps run headless too:

```sh
zig-out/bin/gallery --nanoui-snapshot=shot.png --nanoui-script="click:Tasks;type:Hi;key:enter"
zig-out/bin/hello --nanoui-eval='nanoui.call("Greeter.greet","Ada").then(v => { nanoui.log(v); nanoui.window.close() })'
```

Use `--nanoui-eval-visible=JS` when a desktop page fixture needs the window's
ordinary presentation. Explicit `--nanoui-hidden`, snapshot and generation
flags still hide it.

`--nanoui-wait=SECONDS` runs the event loop first, drawing the view as it
goes, so what an app loads as it draws (pictures, a map's tiles, replies)
is there in the snapshot.

## Platforms

nanoui loads what each platform has instead of linking it, so every platform
builds from any machine (iOS from a Mac with Xcode, for its SDK; Android with
Android's SDK and NDK). On a Mac, `zig build -Dtarget=x86_64-linux-gnu` or
`-Dtarget=x86_64-windows-gnu` makes a Linux or Windows binary.
To cross-compile for macOS with a local SDK, run
`zig build backdrop -Dtarget=aarch64-macos -Dmacos-sdk=/path/to/MacOSX.sdk`.
Omit `-Dmacos-sdk` to use the SDK selected by Xcode.

| | macOS | iOS | Android | Linux | Windows |
|---|---|---|---|---|---|
| windows, input, timers | AppKit | UIKit: screens over each other, touch, keyboards | NativeActivity: screens over each other, touch, keyboards, Back | GTK 4, else GTK 3 (loaded with `dlopen`); `layer_shell` windows are Wayland layer surfaces (gtk4-layer-shell) | Win32 |
| text | CoreText | CoreText | nanoui's TrueType reader, Android's fonts | Pango + Cairo on GTK, built-in TrueType on SDL and if Pango initialization fails | [DirectWrite](docs/desktop-parity.md#windows-text) with TrueType fallback |
| rendering | Metal | Metal | OpenGL ES 3; CPU without it | OpenGL in a GtkGLArea: desktop GL 3.3 or OpenGL ES 3, whichever GTK gives; CPU only with `NANOUI_RENDERER=cpu` | Direct3D 11 (`src/ui/d3d11.zig`) in a DXGI flip swap chain; the CPU for translucent windows and while the GPU starts, shown by GDI without Direct3D |
| icons | SF Symbols, and the app's (`ui.registerIcons`) | the same | line icons drawn by nanoui (`src/ui/icons.zig`), and the app's | the same | the same |
| SVG (`ui.svg`) | drawn by nanoui (`src/ui/svg.zig`) | the same | the same | the same | the same |
| pages (webview) | WKWebView | WKWebView (the Mac's `page_webkit.zig`) | not yet | WebKitGTK (loaded with `dlopen`; [docs](docs/linux-pages.md)) | WebView2 |
| menus | the menu bar | a keyboard's shortcuts | a keyboard's shortcuts | accelerators | accelerators |
| HTTP (`nanoui.http`) | NSURLSession | NSURLSession | http-zig, names looked up by Android | [http-zig](https://github.com/justrach/http-zig): HTTP/2 over TLS, a thread per request | the same |
| input methods that compose text | NSTextInputClient: marked text, the text around the caret, the edit menu | UITextInput: marked text (pinyin), autocorrect, ⌘C ⌘X ⌘V | a hidden EditText the input method composes into (CJK, emoji, voice), mirrored into the focused field and its selection | GTK's input method, its preedit | IMM32: the composition drawn in the field, the IME's candidate list at the caret ([docs](docs/windows-ime.md)) |
| accessibility | VoiceOver: the same tree as iOS (`ui.access`): controls, text, headings, boxes that take clicks, `nanoui.kit`; announcements, Increase Contrast | VoiceOver: controls, text, headings, boxes that take clicks (`ui.access`); Dynamic Type, Increase Contrast | not yet in the stock activity: an app's own provider can take the tree (`nanoui.android.access`, [docs](docs/android.md#accessibility-for-a-custom-activity)) | not yet | Narrator: controls, text and text fields, boxes that take clicks (`ui.access`); announcements; text ranges with their style runs and misspellings (UI Automation) |
| global shortcuts (`App.registerGlobalShortcut`) | Carbon's `RegisterEventHotKey` | none: `error.GlobalShortcutsUnsupported` | the same | X11: a grab on the root window; Wayland: the GlobalShortcuts portal | `RegisterHotKey` |
| files dropped on native UI (`Context.dropAt`) | files and text | not yet | not yet | files, through GTK's drag and drop | files (`WM_DROPFILES`) |

The CPU renderer matches the Metal one pixel for pixel, and a test compares
them; others compare the OpenGL renderer with the CPU one, with OpenGL 3.3
and with OpenGL ES 3, in a context without a window. On Linux, [OpenGL](docs/desktop-parity.md#linux-renderers) is
required for native UI: when GTK cannot create a context, the window closes
instead of falling back to the CPU. `NANOUI_RENDERER=cpu` asks for the CPU
renderer explicitly (a shaped window uses it too, to read its shape).
`zig build test -Dportable=true` tests the built-in TrueType engine and
CPU renderer on macOS and Linux. Linux is also tested in a container
(`tools/linux.Dockerfile`: GTK 3 and 4, WebKitGTK, fonts, a virtual display).

On Linux nanoui loads GTK 4 when it's installed and GTK 3 otherwise;
`NANOUI_GTK=3` asks for GTK 3. Both work the same: GTK 4's event
controllers, draw function, clipboard and dialogs stand in for GTK 3's
event signals and waiting calls (`src/linux/surface_gtk4.zig`). A window
made with `layer_shell` is not a window among windows but a Wayland layer
surface — a panel, a bar or a launcher, in a layer above (or below) them,
placed by its anchors — through gtk4-layer-shell, installed separately,
which nanoui loads ahead of GTK 4 so the library's libwayland shim is the
one the symbol lookups find (`Options.layer_shell`, `src/linux/gtk.zig`).
Overlays (`always_on_top`, `all_spaces`, `ignores_mouse`) work on X11 under
GTK 3 and 4. On Wayland they are layer surfaces where there are such, else the
app runs on XWayland if its first window is one: [desktop-parity.md](docs/desktop-parity.md#widget-style-windows-on-linux).
On Windows, frames reach the screen through a Direct3D 11 device (hardware, else WARP)
and a flip-sequential swap chain, so resizing stays smooth and content
stays anchored (`src/windows/d3d.zig`).

### iOS

<p align="center"><img src="docs/images/ios-gallery.gif" width="300" alt="The gallery example on an iPhone in the iOS Simulator: pages pushed from a list, buttons, toggles, a task list typed into, a 10 000-row list filtered, springs, and Liquid Glass"></p>

The gallery on an iPhone ([MP4](docs/images/ios-gallery.mp4)). It's the same
Zig view as on the Mac. When the window is narrow it shows its pages as a list
and pushes each one in. The app played this itself:

```sh
xcrun simctl launch booted dev.nanoui.gallery "--nanoui-play=tap:Tasks;tap:Something to do;type:Record a demo;tap:Add"
xcrun simctl io booted recordVideo demo.mov
```

`--nanoui-play` takes the same steps as `--nanoui-script` (tap, type, key,
scroll, wait) and plays them in the running app at a person's pace, with a
dot where each finger lands. It works on macOS too. The Simulator can record
its screen but can't tap, so this is how you make demo videos.

Native UI runs on iOS with the Mac's renderer and text, Metal and CoreText;
`src/ios/` puts them on UIKit. The first window fills the screen, and
windows shown after it cover it until they close or hide; a window over
another needs its own way to close (no swipe down). A finger is the
pointer: it presses and drags, and scrolls what it moves up or down over,
flinging as iOS's scroll views do. Two fingers pinch: their spread and
movement come to the view as `input.zoom` and `input.pan` (a trackpad's
pinch does on the Mac). Holding on text selects its word, with handles, the
loupe and the edit menu. A hardware keyboard's keys and shortcuts work as on
the Mac, held keys repeat, and a focused text field brings up the software
keyboard. Views are laid out inside the safe area, clear of the status bar,
the home indicator and the keyboard; a window made with `.full_bleed = true`
spans the screen and keeps its content clear itself with
`ui.div(c).safeArea()`.

```sh
zig build $(sh tools/ios/zig-lib.sh) -Dtarget=aarch64-ios-simulator               # zig-out/ios/Counter.app, Gallery.app
zig build $(sh tools/ios/zig-lib.sh) run-gallery -Dtarget=aarch64-ios-simulator   # in the booted Simulator
zig build $(sh tools/ios/zig-lib.sh) run-gallery -Dtarget=aarch64-ios-simulator --watch   # again on every save
```

With `--watch`, each save builds the app, installs it and launches it
again in the Simulator in a few seconds, its output in the same terminal.
A release build (`-Doptimize=ReleaseSmall`) is stripped of its local
symbols as it is bundled: the counter is about 300 KB, the gallery about
500 KB, the renderer, text and widgets in them.

You need Xcode for the iOS SDK. Zig 0.17.0's std can't build programs for
iOS as it ships: it takes iOS for a system that can replace its process
image (`std.process.can_replace`). `tools/ios/zig-lib.sh` makes Zig's lib
folder again out of links to it, with that one line fixed, and prints the
`--zig-lib` flag that uses it (nothing, once Zig is fixed), which goes
first after `zig build`.

Devices, signing, app icons, extensions and iOS versions are in
[docs/ios.md](docs/ios.md).

Windows show pages too, in WKWebView, with the same typed IPC as the Mac's.
WebKit loads with the first page, so an app without one doesn't pay for it.

On an iPad, an app built with `.multiple_windows` can have several windows
beside each other ([docs/ios.md](docs/ios.md#ipad-windows)).

### Android

<p align="center"><img src="docs/images/android-gallery.png" width="720" alt="The gallery example on an Android phone in the emulator: its pages as a list, the task list typed into with the software keyboard up, and the list in dark mode"></p>

Native UI runs on Android with nanoui's TrueType
reader on Android's fonts and OpenGL ES 3 (or the CPU), on the NDK's
NativeActivity (`src/android/`). There's no Java of nanoui's own: the app's
`main` runs on a thread of its own with a looper, and Java's classes are
called through JNI where Android has no C interface (the clipboard, links,
dialogs, the software keyboard, the insets). As on iOS, the first window
fills the screen and windows shown after it cover it; a finger presses,
scrolls and flings, two pinch, and views are laid out clear of the bars,
the cutout and the keyboard. Back is Escape for the top window's view
first (a menu, a sheet or a page closes), then closes the top window, and
on the last one sends the app to the background. A mouse hovers, clicks
and scrolls; dark mode, rotation and density follow the system.

```sh
zig build -Dtarget=aarch64-linux-android               # zig-out/android/Counter.apk, Gallery.apk
sh tools/android/emulator.sh                           # an emulator without a window
zig build run-gallery -Dtarget=aarch64-linux-android   # installed and run there (or on a phone), its log here
```

What you need, an app's build.zig, and what isn't there yet:
[docs/android.md](docs/android.md).

### SDL 2

For Linux devices that have SDL 2 and OpenGL ES 3 but no GTK (set-top
boxes, kiosks), `nanoui.sdl` shows one view in an SDL window: OpenGL ES 3
or the CPU, a transparent window, a remote's D-pad moving the focus, and
on X11 and Wayland a loop that sleeps until an event or a wake. Not an
`App` host: the app owns `main` (`zig build sdl-osd`, [docs/sdl.md](docs/sdl.md)).

## Apps

### [nanoterm](https://github.com/justrach/nanoterm) & [nanomon](https://github.com/justrach/nanomon)

<p align="center">
  <a href="https://github.com/justrach/nanoterm"><img src="docs/images/nanoterm-light.png" width="48%" alt="nanoterm: an agent's answer with a native visual"></a>
  <a href="https://github.com/justrach/nanomon"><img src="docs/images/nanomon-dark.png" width="48%" alt="nanomon: the overview with graff's suggestions"></a>
</p>

- **[nanoterm](https://github.com/justrach/nanoterm):** a terminal of blocks, in the manner of Warp, with a coding agent (graff or Claude Code) over ACP. It has native visuals, a ⌘P launcher, and SSH sessions where the agent works on the remote host.
- **[nanomon](https://github.com/justrach/nanomon):** an activity monitor in Codegraff colors, with cell graphs of CPU, memory, GPU, disk and network. You can quit several processes at once, and a graff bubble suggests what to quit.

### [nanostudio](https://github.com/justrach/nanostudio) & [nanofly](https://github.com/justrach/nanofly)

<p align="center">
  <a href="https://github.com/justrach/nanostudio"><img src="docs/images/nanostudio-dark.png" width="58%" alt="nanostudio: the editor with a zoom on the timeline"></a>
  <a href="https://github.com/justrach/nanofly"><img src="docs/images/nanofly.png" width="32%" alt="nanofly: Singapore to San Francisco over the Pacific, with the weather's radar, and the flight's card in a sheet of glass"></a>
</p>

- **[nanostudio](https://github.com/justrach/nanostudio):** a screen recorder and editor. It records a display or a window with its sound, then zooms where you clicked. You can trim, speed up and dress the take, and export it. Every frame, preview and export alike, is a nanoui view.
- **[nanofly](https://github.com/justrach/nanofly):** flights, live, on a map, for iPhone (and the Mac), after Flighty. It finds a flight's route, follows it from open ADS-B data, and says when it lands by each airport's clock, with the weather there. Its map, drawn by `ui.canvas`, has the night's side, the weather's radar and the planes around; you can pinch it, and its card is a sheet of Liquid Glass you drag between three heights.

### [nanomail](https://github.com/gstohl/nanomail) & [nanolight](https://github.com/justrach/nanolight)

<p align="center">
  <a href="https://github.com/gstohl/nanomail"><img src="docs/images/nanomail-dark.png" width="48%" alt="nanomail: a message with links and a picture, shared mailboxes in the sidebar"></a>
  <a href="https://github.com/justrach/nanolight"><img src="docs/images/nanolight.jpg" width="48%" alt="Nanolight: its panel has found Safari from 'saf'"></a>
</p>

- **[nanomail](https://github.com/gstohl/nanomail):** a JMAP mail client for macOS and iOS. It shows rich mail with links and pictures, loading pictures from the web only when you ask. New mail arrives by push, and mailboxes others share with you appear with what you may do in them. It signs in with a password, a token, or OAuth in the browser.
- **[nanolight](https://github.com/justrach/nanolight):** a launcher for the Mac, Windows and Linux. It finds apps as you type (initials and typos too), does math, and completes Google searches inline, showing the results in its own panel. It runs Raycast extensions and script commands, and asks Grok or searches X a row away.

### [nanodocs](https://github.com/justrach/nanodocs), [nanobrowser](apps/nanobrowser) & [nanocua](apps/nanocua)

<p align="center">
  <a href="https://github.com/justrach/nanodocs"><img src="docs/images/nanodocs-light.png" width="48%" alt="nanodocs in Paper mode: rendering nanoui's README natively on the GPU with Liquid Glass capsules"></a>
  <a href="https://github.com/justrach/nanodocs"><img src="docs/images/nanodocs-dark.png" width="48%" alt="nanodocs in Dark mode: rendering an agent HTML report from .nanoui/shelf/ with the Discord .env inspector open"></a>
</p>

- **[nanodocs](https://github.com/justrach/nanodocs):** a native GPU Markdown (`.md`) and HTML (`.html`) studio and agent artifact shelf (`.nanoui/shelf/`), with Liquid Glass capsules, warm paper and obsidian palettes, 120 Hz transaction-synced live resize, and a `.env` Discord server inspector.
- **[nanobrowser](apps/nanobrowser):** a web browser on nanoui with an engine of its own in Zig — no WebKit, no Blink, no Gecko, and no C (WHATWG HTML, CSS cascade, block/flex/grid/table layout, display list, and bytecode JS VM).
- **[nanocua](apps/nanocua):** lets coding agents see and use apps on your Mac in the background through the accessibility tree and an MCP server, with a native nanoui control panel and stop switch (**⌃⌥⌘.**).

Download them for macOS: [nanoterm](https://github.com/justrach/nanoterm/releases/latest/download/nanoterm-macos-arm64.dmg) · [nanomon](https://github.com/justrach/nanomon/releases/latest/download/nanomon-macos-arm64.dmg) · [nanostudio](https://github.com/justrach/nanostudio/releases/latest/download/nanostudio-macos-arm64.dmg) · [nanolight](https://github.com/justrach/nanolight/releases/latest/download/nanolight-macos-arm64.dmg). nanomail and nanodocs build from source (`zig build`). They live in `apps/` as submodules; use `--fork=../..` to build one against a local checkout.

## Performance

Performance is measured headless with [`hillclimb/`](hillclimb/README.md): the same scenes rendered through each framework's own frames and offscreen Metal renderer on an Apple M3 Ultra (medians per frame in ms; lower is better).

| scene | frame CPU nanoui | frame CPU mygo | GPU nanoui | GPU mygo |
|---|---:|---:|---:|---:|
| boxes (600 shadowed boxes) | 0.061 | 0.301 | 0.140 | 1.616 |
| text (300 changing labels) | 0.108 | 0.418 | 0.065 | 0.056 |
| scroll (1000-row column) | 0.315 | 2.076 | 0.055 | 0.122 |
| list (100 000-row virtual list) | 0.060 | 0.367 | 0.046 | 0.045 |
| dashboard (12 cards) | 0.015 | 0.087 | 0.098 | 0.295 |

These are October 2026 runs (`hillclimb/history.jsonl`), against mygo as it was before its 1.0 rewrite to retained views (first beta: 2026-12-07); nanoui has not been compared with mygo 1.0 yet.

Release binaries are about 0.7 MB for nanoui and 11.8 MB for mygo. IPC (5000 sequential calls from the page to native code) took 493 ms with nanoui and 528 ms with mygo.

Multi-platform `v0.14.7` measurements (macOS, iOS, iPadOS, CPU/Android, and Linux) and upcoming work are in [docs/benchmarks.md](docs/benchmarks.md) and [docs/roadmap.md](docs/roadmap.md).

### Build times

A counter app each, from empty build caches, on the same M3 Ultra (`sh tools/buildperf.sh` measures it again: mygo's `examples/counter-native` with Go 1.27.1, nanoui's from `nui start` with Zig 0.17.0; network fetches aren't timed):

| | mygo | nanoui |
|---|---:|---:|
| cold build | 4.4 s | 6.3 s (a second app, Zig's global cache warm: 4.8 s) |
| rebuild, nothing changed | 0.28 s | 0.12 s |
| rebuild after a one-line edit | 0.55 s | 0.56 s |
| build cache on disk | 182 MB | 97 MB |
| program | 14 MB | 4 MB Debug, 0.7 MB ReleaseFast (11 s), 0.4 MB ReleaseSmall (6.7 s) |

`build.zig` compiles nanoui's non-generic runtime (`src/rt.zig`: renderer, text shaping, layout, paint, platform backend) once into `libnanoui-rt.a`, so an edit in the app only recompiles the tiny app root and relinks in ~0.56 s.

## Development

Enable local formatting and line-limit checks with `sh tools/install-hooks.sh`.
The hooks check staged/pushed snapshots without restaging; see [Git hooks](docs/git-hooks.md).

```sh
zig build lines                                                       # the 600-line limit, enforced
zig build test-bin -Dtarget=aarch64-linux-gnu --prefix zig-out/linux  # Linux tests, for the container
cd lean-proofs && lake build && lake exe nanoui-spec-report           # Lean 4 formal proofs (lifecycle, resize, scroll, build split)
cd hillclimb && zig build run -- --label "change"                     # benchmarks against mygo and history
sh tools/version.sh 0.2.1                                             # set the version for a release
```

To release, set the version, commit, and push its tag (`git tag v0.2.1 && git push origin v0.2.1`). The release workflow checks that the tag matches `build.zig.zon`, runs the tests, and opens the GitHub release. Rules for working here, by hand or with an agent, are in [AGENTS.md](AGENTS.md).

nanoui is a subset of what full frameworks offer. Pages work on macOS, iOS, Windows and Linux so far (not Android), accessibility is on macOS, iOS and Windows (Linux has no AT-SPI path yet; on Android only through an app's own provider), there are no notifications, channels or plugins yet, and bundling is only for iOS and Android. Apps update themselves from GitHub releases on macOS, Linux and Windows (`nanoui.Updater`), and on macOS even restart into an update unseen. Bound methods run on the main thread.

## License

nanoui is licensed under the [MIT License](LICENSE). Material from mygo (MIT),
GPUI (Apache 2.0), gpui-motion (MIT) and GPUI Kit (Apache 2.0) keeps its own
notices; see [third-party notices](THIRD_PARTY_NOTICES.md). `apps/nanocua` keeps CodeGraff's license, not MIT.

## Credits

nanoui stands on [mygo](https://github.com/egoist/mygo), [GPUI](https://github.com/zed-industries/zed/tree/main/crates/gpui), [gpui-motion](https://github.com/1bye/gpui-motion) and [GPUI Kit](https://github.com/longbridge/gpui-component). Details are in [docs/credits.md](docs/credits.md).

<p align="center"><sub>Built in Zig 0.17 · <a href="https://discord.gg/EmTpv7rmTA">Discord</a> · <a href="AGENTS.md">AGENTS.md</a> · <a href="docs/benchmarks.md">benchmarks</a> · <a href="docs/roadmap.md">roadmap</a> · <a href="LICENSE">MIT</a> · <a href="THIRD_PARTY_NOTICES.md">third-party notices</a></sub></p>

The experimental [WebGPU canvas target](tools/web/README.md) builds for wasm32-wasi.
