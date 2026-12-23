# WebGPU target

The browser renderer and minimal canvas host build for single-threaded
`wasm32-wasi` with Zig 0.17. They began as a port of the earlier 0.11
WebGPU experiment to the current renderer.

The renderer consumes the current **192-byte** `gpu.Instance`, including
subtree matrices, and respects `Texture.encoding` (`auto`, `display_sdr`,
`surface_linear`). It supports every current kind, pictures and glyphs,
rounded clipping, gradient stops, layers, holes, motion, glass (including
progressive sidebar blur), BGRA/half-float/external textures and LUTs.

## Build and verify

```sh
npm ci --prefix tools/web
PLAYWRIGHT_SKIP_BROWSER_GC=1 tools/web/node_modules/.bin/playwright install --only-shell chromium
zig build web-check -j1
node tools/web/check.mjs
zig build web-parity -j1
node tools/web/parity.mjs
zig build web-demo -j1
node tools/web/browser.mjs
node tools/web/picker_browser.mjs
node tools/web/capabilities_browser.mjs
node tools/web/serve.mjs
```

Open the printed loopback URL with `/counter.html` or `/gallery.html`.
The default shell uses WebGL2 (in a build with [it](#webgl2)) or Canvas 2D when
it cannot acquire a WebGPU device.
The GPU parity checks still require WebGPU and fail on shader diagnostics or
validation errors. Linux CI uses pinned Playwright 1.63.0 with SwiftShader.

`NANOUI_GPU=hardware node tools/web/parity.mjs` selects ANGLE Metal on this
Mac and adds H.264/HEVC decode tests. `NANOUI_ENGINE=webkit` selects WebKit.
The tests compare against CPU pixels at scales 1/2 and in BGRA/RGBA. They
cover subtree matrices, explicit color encodings, same-frame compute,
readback across memory growth, stale devices and incremental atlas uploads.

## App integration

`nanoui.web.mount(view, options)` creates one canvas surface;
`nanoui.web.run()` unwinds main to the JavaScript event loop. Register fonts
first. The app's state must outlive the surface. JavaScript drives only
requested frames; an idle surface registers no animation callback.
The canvas keeps a GPU backing texture for ordinary axis-aligned scenes.
It repaints changed tiles and leaves the previous image on screen when an
update produces identical pixels. Backdrop effects, transformed layers,
and application-owned passes use a full redraw.

The build helper `@import("nanoui").web.install(b, exe, dependency.path("."))`
installs a wasm32-wasi command, browser modules, and a default
`web/<executable>.html` entry point. Serve that page over localhost or HTTPS.
The standard shell needs no app-authored HTML or JavaScript. Its module
must be single-threaded and link libc. In JavaScript:

```js
import {start} from './nanoui.js';
const runtime = await start({canvas, url: './my-app.wasm', device});
```

On a page-hosted canvas, `nanoui.web.mount` follows the browser's
`prefers-color-scheme` with every renderer. `Options.theme` sets a
fixed theme. When it is unset, the view's `Context.theme_chosen` wins over
system appearance. The default shell also uses the drawn background and
color scheme for the surrounding page. Custom shells can pass a `themeRoot`
element to `start`. The host updates `color-scheme` and `--nanoui-background`
on that element and restores its own inline changes on teardown. A theme root
has one active host at a time. In a Worker,
supply an explicit `Options.theme` for a theme other than light. The Worker does
not receive page color-scheme changes.

Text that no registered font can draw (CJK with the bundled DejaVu fonts,
emoji, other scripts) falls back to the browser's own fonts: the host
measures and draws each grapheme cluster on an `OffscreenCanvas`, and the
surface packs it into the picture atlas. Emoji keep their colours; other
text is tinted with its span's colour. Set `browser_glyphs = false` in
`web.Options` to keep only registered fonts. Where `OffscreenCanvas` is
missing the host declines, and those characters stay missing-glyph boxes.

Omit `device` to have nanoui acquire and recover one. Injecting a device
leaves its ownership/recovery to the app; call `await runtime.setDevice(next)`
after replacement. `runtime.destroy()` frees renderer resources and only
an owned device. To run the command in a Worker, see [Workers](#workers).

`ui.webgpuDevice()` and `ui.webgpuDeviceGeneration()` identify the shared
GPUDevice. `runtime.gpu.objects.put/get/drop` bridges app objects as handles.
Pass `true` as the second argument to `put` for textures that will keep the
same contents for their entire lifetime. Decoded `VideoFrame` objects are
already treated as immutable.
`Texture.web_texture` borrows a GPUTexture; `web_external` borrows a VideoFrame
or video element. Keep them alive until the frame is submitted. Ordinary
`VideoFrame` sources import directly. Padded frames are cropped, and video
elements use the normalized copy path to bridge decoder backends. Native two-plane formats are not web sources.

`Surface.before_encode` receives the GPUCommandEncoder's handle as a
pointer-sized integer; app JS resolves it through the object table.
`Surface.after_frame` retains its native meaning. `nanoui.web.Renderer` and
`Target` support offscreen rendering and asynchronous premultiplied BGRA
readback; keep output memory and callback context alive until completion.

`Surface.recordFrames` enables CPU/GPU timing; `gpu.stats` exposes recent
samples. The timestamp readback pool is bounded and never blocks a frame.

The host handles pointer and wheel input, pinch gestures, resize/DPR and
device recovery. The canvas delivers pinch scale and midpoint through
`Context.input.zoom` and `mouse`, and two-finger translation through `pan`.
A pinch cancels any active touch pointer drag rather than releasing it.
On a focusable DOM canvas, pass a `keyboard(event)` predicate to `start` to
forward selected key events. The Gallery demo uses this for its Zig command
palette. The predicate leaves browser-owned shortcuts and Tab available.
The default shell also enables `semantics: true`. That option projects labels,
headings, text fields, buttons and choices from Zig's accessibility tree into
the DOM. A browser text field hosts IME composition at the Zig caret; commit
inserts one UTF-8 operation into the focused Zig field. Copy, cut and paste
use browser clipboard events in that field, with password selections omitted.
A commit or paste is limited to 64 KiB. Browser preedit is displayed by the DOM
field and is not sent to Zig until commit. Password fields use an `<input type=password>`.
A pointer press or touch release over a text field focuses its DOM editor in
the same event, which iOS requires before it shows the on-screen keyboard. A
field that gets focus from Zig without a tap, such as a search field opened
by a button, gets the keyboard on iOS only after the user taps it.
Disabled controls stay focusable with `aria-disabled`. Headings carry the
access model's level (`aria-level`). A `.listbox` is a `listbox` whose
`.option`s carry `aria-selected`, `aria-posinset` and `aria-setsize`; a field
tied to it with `access.controls` gets `aria-controls` and the highlighted
option as `aria-activedescendant`. A `.list` holding tabs is a `tablist`; any
other `.list` is a labelled `group` whose rows stay buttons. Native dialogs,
filesystem access beyond one picked file, multi-window, a complete App/Window
platform and screen-reader acceptance remain separate work. Opaque desktop
handle types let shared app state compile without creating desktop windows in
the browser.

Use `nanoui.file_picker.bind(c, node, options, context, callback)` during
the build of a labeled Zig button. The standard shell opens the browser file
input directly from that button's pointer or keyboard activation. The callback
receives `.picked`, `.cancelled`, or `.failed` on the browser event loop.
Picked names and bytes are borrowed until the callback returns. Keep callback
context alive until completion or until the frame removing the bound button
has completed. Removing the button abandons the request and any late result; disabling it
keeps the request and ignores further activation.
The browser accepts one request at a time and caps configured limits at 64 MiB.
This binding requires the standard semantic DOM host.

Native Zig callers can use `nanoui.file_picker.open(allocator, io, options)`
on the UI thread outside view building. It uses the native dialog and returns
the same file name and bytes in an owned result. Free it with `Owned.deinit`.
`file_picker.native` is false where `open` has no dialog that answers yet:
Android, iOS and the browser. The iOS dialog's provider and staging
lifetime needs validation for this helper. `open` reports
`error.Unsupported` there. On macOS, open the dialog from `App.soon`: a
dialog runs a nested run loop, and inside an `onMain` block it would hold
every other main-queue task until it closes.
Options default to a 16 MiB limit. An extension filter is a chooser hint.
Callers still validate content.

JavaScript integrations can also use
`runtime.host.pickFile({ accept, maxBytes, signal })` in a browser user gesture.
It returns `{ name, type, bytes }` or null on cancellation.

For large files in a JavaScript integration, call
`runtime.host.pickFileBlob({ accept, maxBytes, signal })` from the same
trusted gesture. It checks the selected size and returns the browser's
`File` or null on cancellation without reading it into memory. Use
`file.stream()` for incremental reads or `file.slice()` for ranges. Once
the chooser returns the file, the caller owns the read, including
cancellation. For example, pass a signal to `file.stream().pipeTo(writer,
{ signal })`. The Zig semantic binding still uses bounded bytes.

`start({ ..., cpuFallback: true })` uses the Zig CPU rasterizer if adapter or
device acquisition fails. If a host-owned WebGPU device is lost, the host
tries to recover WebGPU first. If recovery fails, an attached DOM canvas is
replaced in place and the mounted Zig view keeps its state and focus.
`runtime.host.renderer` names what draws: `WebGPU`, `WebGL2` or `Canvas 2D`. Use
`runtime.canvas` to find the current element. Event listeners installed
directly by an embedder need to be attached to the replacement.
Externally owned devices use the app's device recovery path.
`cpu: true` forces Canvas 2D on startup.
The Canvas 2D path renders at most at `cpuMaxScale` (2 by default), so a
DPR 3 phone rasterizes 2.25 times fewer pixels and the browser scales the
canvas up. It also caps the buffer at 4096 × 4096 pixels by reducing backing
scale. Zig writes RGBA, and the host presents it through an `ImageData` view
of WASM memory. GPU textures, custom GPU encoding and GPU timing
require WebGPU.

## WebGL2

Where a browser has no WebGPU, WebGL2 still draws on the GPU. It is
`ui/opengl.zig`, the renderer Linux and Android use, over the imports in
`webgl.js`. It adds about 270 KB to the WASM, so a build has it only when
asked:

```zig
const nanoui = b.dependency("nanoui", .{ .target = target, .optimize = optimize, .webgl = true });
```

`zig build web-demo` builds `counter-webgl.html` and `gallery-webgl.html` this
way. The page asks for it too, as the default shell does: `start({ ...,
webglFallback: true, cpuFallback: true })` tries WebGPU, then WebGL2, then
Canvas 2D, at startup and after a host-owned device is lost. A WebGL2 renderer
that cannot start is passed over too. Either option works without the other. In
a build without WebGL2, `webglFallback` does nothing.

WebGL2 draws at the full backing scale: `cpuMaxScale` is Canvas 2D's. When the
browser takes the context away, the view waits and keeps its state, and its
renderer is made again once the context is restored. If that takes more than
five seconds, the view goes on with Canvas 2D in a fresh canvas, and stays
there. Without `cpuFallback`, `onError` is called and the view keeps waiting.
`onDeviceLost` reports this loss too, but the app has nothing to replace:
`setDevice` is WebGPU's. The limits are the native OpenGL renderer's: a
gradient of many stops draws as a plain fill, and GPU textures, custom GPU
encoding and GPU timing require WebGPU.

## Workers

`worker.js` runs a WASM command on an OffscreenCanvas in a dedicated module
Worker. On the page, `startWorker` from `worker_page.js` transfers the canvas,
forwards pointer, wheel, pinch, key and size events through the same DOM
input code as the page host, and returns `{ worker, canvas, ready, destroy }`:

```js
import {startWorker} from './worker_page.js';
const worker = new Worker('./worker.js', {type: 'module'});
const view = startWorker({canvas, worker, url: './my-app.wasm', cpuFallback: true, keyboard: e => e.key !== 'Tab'});
await view.ready;
```

With `webglFallback` or `cpuFallback`, a Worker that cannot recover WebGPU after
device loss asks the page for a fresh canvas, because a canvas keeps its first
context type. `startWorker` clones the element, transfers the clone, replaces
the visible element, moves focus and input to it, and the Worker keeps the
mounted view and applies the most recent size. Pass
`canReplaceCanvas: () => false` (or a promise for it) to decline; the Worker
then reports the failure through `onError` and stops drawing. `destroy()`
during recovery ends it without a replacement. `view.canvas` is the current
element. `view.ready` rejects if the Worker fails to load or start, or is
destroyed first. A custom Worker must not call `runtime.setDevice` while
it waits for a replacement canvas; the page has already swapped its element.

Pages that drive `worker.js` directly answer `{ replaceCanvas: true }` with
`{ fallbackCanvas: offscreen }`, transferring it, or `{ fallbackCanvas: null }`
to decline. A Worker has no DOM, so semantic controls, IME composition,
clipboard and file selection need the page-hosted runtime.

## Collection picker

`examples/collection-picker` is one view for a native window and the browser.
`zig build test` runs its Tester check: composition, the accessible result,
Enter, Escape and focus return. In the browser:

```sh
zig build web-demo -j1
node tools/web/picker_browser.mjs
NANOUI_PICKER_ENGINE=firefox node tools/web/picker_browser.mjs
```

The Chromium check uses the composition protocol and runs on WebGPU and
forced Canvas 2D. Firefox and WebKit run on Canvas 2D with injected
composition events. Clipboard checks use disposable clipboard events, not
the system clipboard. The picker's file button uses the native dialog on the
desktop and the bound browser file input on the web. The browser check covers
delivered bytes, size rejection, cancellation and removing the bound button
while a request is pending, with file fixtures only. Playwright 1.63.0's WebKit crashed at startup on
macOS 26.0.1; WebKit 26.4 from Playwright 1.60.0 passed. To use another
installation without changing the lock, set `NANOUI_PICKER_ENGINE=webkit`
and `NANOUI_PLAYWRIGHT_MODULE` to its absolute `playwright/index.mjs` path.
The bundled DejaVu fonts have no CJK glyphs, so the Japanese entry draws
as missing glyphs unless the app registers a font that covers it.

See [MEASUREMENTS.md](MEASUREMENTS.md) for verification scope.
