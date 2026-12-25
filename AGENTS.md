# AGENTS.md

nanoui is a desktop application framework in Zig 0.17, after
[mygo](https://github.com/egoist/mygo). Windows show either a web page in the
system webview (WKWebView, WebView2, WebKitGTK) with typed Zig ↔ TypeScript
IPC, or native UI drawn by nanoui. macOS and iOS (UIKit) use Metal and
CoreText. Linux loads GTK 4 or 3 with dlopen and uses Pango and Cairo for
text. Windows uses DirectWrite with TrueType fallback. The built-in
TrueType engine handles Linux SDL, Android and the web canvas. It also
takes over if GTK's Pango context cannot be initialized. Linux uses
OpenGL or the CPU renderer. Android
uses OpenGL ES 3 or the CPU and calls Java through JNI from NativeActivity.
The CPU renderer is tested against Metal and OpenGL against the CPU.
Every platform builds from any machine (`-Dtarget=...`). iOS needs Xcode's
SDK and Zig's lib fixed (`tools/ios/zig-lib.sh`), Android the Android SDK and NDK.

## Hard rules

- **Every file is at most 600 lines.** Source, scripts, shaders, docs: no
  exceptions. When a file would grow past 600 lines, split it by
  responsibility (a widget set, a backend concern, a layout pass) before
  adding to it. `zig build lines` checks it and must pass. The one
  exception: upstream license texts kept verbatim in `third_party/licenses/`,
  which must not be split or edited.
  Count physical lines after the applicable formatter has run, including
  comments and blank lines. Format Zig with `zig fmt` before checking the
  limit. Do not compress statements or remove useful comments and spacing
  to fit: split a coherent responsibility into another file instead.
- **Zig 0.17.0.** Use its APIs (`std.process.Init`, `std.Io`, `@Fn`,
  `std.lang.Type`'s `field_names`/`field_types`/`decl_names`), not older idioms.
- **No C shims.** Native code is called directly: the Objective-C runtime
  through `src/objc.zig` (`objc.msg` builds each `objc_msgSend` prototype at
  comptime), C frameworks (CoreText, CoreGraphics, Metal, ImageIO,
  libdispatch) and Win32 through `extern` declarations, GTK through
  `dlopen`/`dlsym` (`src/linux/gtk.zig`), Java through JNI's function
  table (`src/android/jni.zig`). No `@cImport`, no `.c`/`.m`, no `.java`.
- **Every platform keeps building.** After a change, build for Linux and
  Windows too (`zig build -Dtarget=aarch64-linux-gnu --prefix zig-out/linux`,
  `-Dtarget=x86_64-windows-gnu`), iOS
  (`zig build $(sh tools/ios/zig-lib.sh) -Dtarget=aarch64-ios-simulator`) and
  Android (`zig build -Dtarget=aarch64-linux-android`: zig-out/android/*.apk),
  and run the Linux tests in the container (`tools/linux.Dockerfile`, `zig build test-bin`).
- **Never show windows on the developer's screen** while working: no
  running examples or benchmark apps windowed, nothing that activates an
  app or takes focus (nanoterm may be shown when asked). Live apps are
  checked headlessly with `--nanoui-snapshot` and `--nanoui-wait`; on
  iOS in a simulator booted headless, on Android in an emulator without a
  window (`tools/android/emulator.sh`), which adb may drive and capture
  (`adb shell input`, `adb exec-out screencap`). Measure with the headless hill-climb app
  (`hillclimb/`), verify with `ui.Tester` and the `--nanoui-*` flags.
- **Never drive the real screen.** No synthetic mouse or keyboard events
  (CGEventPost, AppleScript clicks), no full-screen captures: the user's
  other windows are theirs. Test native UI with `ui.Tester` (in process,
  rendered offscreen), apps with `--nanoui-snapshot`/`--nanoui-script`, and
  pages with `--nanoui-eval`, all of which keep windows hidden. Tests never
  touch the user's state either: no system clipboard (the Tester has its
  own), no files outside temporary directories, no defaults.
- **Threading.** AppKit, WebKit and the UI run on the main thread. Work from
  other threads reaches it through `objc.dispatchMain`.
- **Nothing polls.** Frames are drawn on input, resize, or while an
  animation runs; an idle app uses no CPU.
- **Objective-C memory:** `alloc`/`new` objects are owned and must be
  released; wrap code that makes temporary objects in `objc.Pool`. Objects
  a callback may still reach after teardown (a scheduled flush or frame)
  free themselves when it runs (`dead` flags in `Page` and `Surface`). A
  `Surface`'s ticks and wakes carry its id, not the surface
  (`surface_wake.find`); those still queued when the app stops never run,
  and `App.destroy` frees what they would have (`surface_wake.sweep`).
- **Heavy builds:** never build with Zig's self-hosted backend
  (`-fno-llvm`/`-fno-lld`); one heavy build at a time.

## Layout

```
src/nanoui.zig        the public API
src/objc.zig          Objective-C runtime, runtime classes, blocks, libdispatch
src/app.zig           lifecycle, activation (regular, or accessory: a menu bar app), menu bar, trays, services, client generation
src/app_launch.zig    AppKit's launch, finished once: by App.run, or first by a dialog shown before it
src/rt.zig            the macOS runtime library's exports: an app has nanoui's code twice (docs/macos-runtime.md);
                      rt_state.zig: globals both copies share
src/dev.zig           --nanoui-* flags: generate, snapshot, script, eval, hidden
src/app_extras.zig    the About panel's options, recent documents, presentation options
src/screens.zig       the Mac's screens: ids, frames, scales, names (App.screens)
src/window.zig        NSWindow showing a page or native UI, window controls, level, placement
src/window_lights.zig the traffic lights kept where a taller top bar wants them
src/page.zig          the page's platform-free part: the outbox, held messages, the asset table
src/page_webkit.zig   WKWebView: the view, the scheme handler, the message handler
src/page_webkitgtk.zig  WebKitGTK: the view, the scheme handler, the message handler
src/page_webview2.zig WebView2: the view, the resource filter, the message handler
src/page_webview2_profile.zig  WebView2's profile folder
src/windows/webview2.zig  WebView2's COM interfaces, by vtable slot
src/tests_page.zig    the page's platform-free parts, tested
src/ipc.zig           bound services, calls, typed events, page messages
src/page_ipc.zig      who in a page may call the app's services (PageOptions.ipc_policy)
src/tsgen.zig         comptime TypeScript declarations and JS client
src/bridge.js         the page runtime (window.nanoui), and requestIdleCallback where the engine has none
src/menu.zig          menus from templates: roles, accelerators, checkboxes
src/tray.zig          status bar icons (Windows: windows/tray.zig, the notification area;
                      windows/tray_model.zig, its menu model, tested everywhere)
src/dialog.zig        open/save panels, message boxes; dialog_sheet.zig: a Mac window's sheets
                      (open, save, prompt, messageSheet)
src/desktop.zig       clipboard, shell (open, reveal, trash), paths, appearance
src/update.zig        updates from GitHub releases: check, verify, swap the bundle
src/ui/ui.zig         native UI's public API and View
src/ui/context.zig    per-frame box tree, ids, input, hit testing, animation
src/ui/input.zig      keys, shortcuts, text operations, one event's input
src/ui/layout.zig     flexbox: measure, arrange, grow, shrink, absolute, scroll
src/ui/paint.zig      tree → GPU instances, clipping, culling, scrollbars
src/ui/frame.zig      one frame, shared by windows and the Tester; frame stats
src/ui/widgets.zig    boxes, text, icons, buttons, toggles, sliders, …
src/ui/div.zig        GPUI-style elements: ui.div(c).row().gap(8)…
src/ui/list.zig       virtualized list (GPUI's uniform_list)
src/ui/textfield.zig  the text field: selection, composition, clipboard
src/ui/textinput.zig  NSTextInputClient: IME, key bindings → text ops
src/ui/undo_offer.zig the Edit menu's Undo and Redo for a view's own steps (offerUndo);
                      undo_menu_mac.zig: the Mac's items, validated as the menu opens
src/ui/text.zig       shared text API, layout references, caret and range queries, truncation
src/ui/text_mac.zig   CoreText on macOS and iOS
src/ui/text_layout.zig  line, layout and glyph data shared by all engines
src/ui/text_system.zig  shared caches and dispatch for TrueType, DirectWrite and Pango
src/ui/text_dwrite.zig  DirectWrite paragraphs, font faces and glyphs on Windows
src/ui/text_pango.zig   Pango layouts, visual ranges and Cairo glyphs in the existing atlases
src/ui/pango_fonts.zig  app fonts in a private Fontconfig map and Pango font metrics
src/ui/tests_pango.zig   offscreen layout, rasterization and font registration tests
src/ui/shaper.zig     the exact fast path for printable ASCII
src/ui/atlas.zig      the glyph and SF Symbol atlas, growing
src/ui/metal.zig      the renderer: one pipeline, ring of instance buffers
src/ui/shader.metal   rounded rects, borders, glyphs, Gaussian shadows
src/ui/glass.zig      Liquid Glass: the material, backdrop and optics (CPU too)
src/ui/glass.metal    the glass's backdrop kernels and fragment function
src/ui/metal_glass.zig  panes of glass in the Metal renderer
src/ui/surface.zig    the NSView: events, display link, occlusion, resize (surface_pointer: cursor, focus, help;
                      surface_geometry: size, scale, a drawable with fewer pixels than the display)
src/ui/motion/        ui.motion: springs, tweens, presence, keyframes, layout,
                      drag/snap, scroll-linked values, shared elements, text
src/ui/tester.zig     views without a window: input, time, PNG snapshots
src/ui/tests.zig      widget tests through the Tester
src/ui/text_tt.zig    TrueType on SDL, Android, web and as a GTK and Windows fallback
src/ui/tt/            TrueType: font files, the installed fonts, outlines to coverage;
                      web fonts back to sfnt (`sfnt.zig`, `woff2*.zig`, `brotli*.zig`)
src/ui/font_registry.zig  fonts an app brings, by family, weight, style and range
src/ui/text_stack_*.zig   a text's fonts when it names families (`TextStyle.family`)
src/ui/atlas_tt.zig   the glyph atlas in memory; icons.zig: line icons; icon_set.zig: the app's icons
src/ui/raster.zig     the CPU renderer (same pixels as shader.metal); raster_glyph.zig: its text quads
src/ui/canvas.zig     a CPU-drawn window's pixels: only what a frame changed is drawn
src/ui/opengl.zig     the OpenGL 3.3 renderer (Linux), and OpenGL ES 3's (Android); shader.glsl: both Metal shaders in GLSL
src/ui/d3d11.zig      the Direct3D 11 renderer (Windows), shader.hlsl; d3d11_texture: ui.texture's slots;
                      d3d11_device: the app's one device (ui.d3d11Device, video support, multithread);
                      d3d11_video: an app's ID3D11Texture2D (NV12/P010/BGRA) and the colour stage, texture_post.hlsl
src/ui/frame_pace.zig a display-paced clock's decisions: gathered input, when to stop (Windows' vblank clock)
src/ui/gl.zig         OpenGL's functions, loaded with dlopen
src/ui/images.zig     pictures (ui.image): decoded once, packed in a BGRA atlas;
                      images_decode: from their sources; images_room: shelves, room made in place
src/ui/png_decode.zig PNG to pixels where ImageIO isn't (Linux, Windows, portable)
src/ui/jpeg_decode.zig  JPEG likewise, baseline and progressive (jpeg_scan, jpeg_pixels); gif_decode.zig: a GIF's first frame
src/host_contract.zig compile-time App/Options parity (`zig build new-feature`)
src/platform.zig      what differs by OS below the UI (event loop, clipboard)
src/linux/pango.zig   PangoCairo ABI and dynamic symbol loading
src/linux/            GTK 3 and 4 backend, app, window, surface (GL area or CPU), dialogs, fd watches,
                      global shortcuts (X11 grabs; Wayland GlobalShortcuts portal;
                      global_shortcuts_model: tested everywhere), window_widget
                      (widget-style windows; widget_model: what each session is asked;
                      widget_place, place_model: where an overlay is, which GTK 4 leaves to nanoui;
                      load_order: whether gtk4-layer-shell came in time for GTK;
                      layer_probe: Wayland or XWayland for an overlay, before GTK starts),
                      drop_files (files dropped on native views);
                      webkit: WebKitGTK, loaded with dlopen;
                      page_scope: which of a page's loads has loadPageRequest's headers
                      (tested everywhere)
src/windows/          Win32 backend: app, window, surface (events, frames) +
                      surface_gpu (paint, D3D11 present), d3d (swap chain),
                      ime (IMM32), win32 (the extern layer), desktop, dialog,
                      automation (UI Automation: the tree, text ranges, attributes,
                      annotations), drop_files (WM_DROPFILES),
                      vblank (the display's beat: WaitForVBlank on a thread),
                      surface_pace (frames on it, gathered moves, the frame log),
                      surface_win_keys, surface_win_mouse (the left and
                      middle buttons, capture lost), chrome (app-drawn title bars:
                      NCCALCSIZE, NCHITTEST, snap layouts), window_place
                      (geometry, frame_autosave), cursor (makeCursor),
                      fdwatch, loop, tests_*
src/ios/              UIKit backend: app and scenes, windows as stacked screens
                      (app_stack.zig: present / dismiss),
                      surface (Metal view), touch (pointer, scrolling, flings),
                      pencil (Apple Pencil: force, tilt, samples, hover, double-tap, squeeze),
                      keys (hardware keys, software keyboard), desktop, dialogs
src/android/          NativeActivity backend: the activity and the app's thread (activity,
                      main, launch, calls), JNI, windows as stacked screens, surface
                      (EGL, or the CPU), touch, keys and the keyboard (ime), bars and
                      insets, desktop, dialogs (AlertDialog), fd watches, Zig std's
                      workarounds for bionic (sigaction, lookup)
src/sdl/              nanoui.sdl: one view in an SDL 2 window (dlopen), for Linux devices with
                      OpenGL ES 3 and no GTK; not an App host. surface (frames, OpenGL ES or the CPU),
                      window (the context, a transparent Wayland surface), loop (waits without
                      polling, wakes), events, keys and spatial (a remote's D-pad), edit (clipboard),
                      cursor; docs/sdl.md
src/menu_accel.zig    menus as accelerators (Linux, Windows, iOS, Android)
src/kit/              nanoui.kit: components after GPUI Kit (buttons, overlays, tabs, forms);
                      menu.zig: submenus; safe_triangle.zig: aim prediction (on by default)
tools/*.Dockerfile    Linux (GTK, Xvfb) and Windows (Wine) test images
tools/ios/            app bundles (bundle.zig, finish.sh, check-bundle.sh), the Simulator (sim.sh), Zig's lib fixed (zig-lib.sh)
tools/android/        APKs (apk.zig: the SDK, the manifest and theme.zig's theme, aapt2, pack.zig, apksigner), run.sh, emulator.sh
examples/             hello (webview), counter and gallery (native UI), menu (safe triangle), browser (local and remote pages)
hillclimb/            headless benchmarks against mygo (its own package)
apps/nanoterm/        the first app: a Warp-like terminal with ACP agents
apps/nanomon/         a small activity monitor (libproc, Mach, /proc)
apps/nanobrowser/     a web browser with its own engine, no webview (HTML, CSS, layout, JavaScript); its README says what it is not
apps/nanomail/        a JMAP mail client for macOS and iOS
apps/nanocua/         computer use for agents: MCP over a socket, the accessibility tree, input
                      and screenshots in one app in the background, a panel with a kill switch
                      (macOS). Vendored from codegraff, under its license, not MIT: change it
                      there (VENDORED.md), not here
site/                 the website (its own repo): Next.js on Cloudflare Workers, a gallery
tools/lines.zig       the 600-line check
tools/platform_matrix.zig  the platform matrix: each feature's cells and evidence (`zig build platform`;
                      docs/platform-matrix.md)
tools/version.sh      set or check the version (build.zig.zon) for a release
.agents/skills/nanoui-app/  how to build, test and ship a full app on nanoui (from Harness)
.github/workflows/    CI (tests on macOS and Linux) and releases from v* tags
```

## Commands

```sh
zig build                 # build every example into zig-out/bin
zig build test            # unit and widget tests (renders offscreen with Metal)
zig build test -Dportable=true   # the same with nanoui's own text and CPU renderer
zig build test-bin -Dtarget=aarch64-linux-gnu --prefix zig-out/linux   # Linux tests, run in the container
zig build lines           # enforce the 600-line limit
zig build platform        # feature matrix, App/Options parity, stub files, GetProcAddress @alignCast
zig build new-feature -- --name foo --kind app-fn   # scaffold a cross-host App feature (add --write)
sh tools/check-cross.sh   # compile test-bin for android (skips, saying so, without an SDK; fails in CI)
zig build run-hello       # webview + typed IPC
zig build run-counter     # native UI
zig build run-gallery     # native UI widgets
zig build run-menu        # submenu safe triangle
zig build sdl-osd         # the SDL host's example (Linux): zig-out/bin/sdl-osd
zig build gen             # write examples/hello/frontend/nanoui.{js,d.ts}
zig build $(sh tools/ios/zig-lib.sh) run-gallery -Dtarget=aarch64-ios-simulator   # the gallery in a simulator booted headless (xcrun simctl boot)
sh tools/android/emulator.sh   # an Android emulator without a window (stop: sh tools/android/emulator.sh stop)
zig build run-gallery -Dtarget=aarch64-linux-android   # the gallery on it (or a phone), its log here
zig build test-bin -Dtarget=aarch64-linux-android --prefix zig-out/android-tests   # the tests for a device:
adb push zig-out/android-tests/bin/nanoui-tests /data/local/tmp && adb shell /data/local/tmp/nanoui-tests
zig build test-tools      # the Android build tools' own tests (zip writing, the manifest, the theme)
sh tools/version.sh 0.2.1 # set the version; commit, push tag v0.2.1 to release
cd hillclimb && zig build run -- --label "change"   # climb: compare with mygo and history
cd apps/nanomon && zig build test --fork=../..     # an app (a submodule) against this nanoui, not its pinned one

# Headless checks of the real apps (no window is shown):
zig-out/bin/gallery --nanoui-snapshot=/tmp/g.png --nanoui-script="click:Tasks;type:Hi;key:enter"
zig-out/bin/hello --nanoui-eval='nanoui.call("Greeter.greet","Ada").then(v=>{nanoui.log(v);nanoui.window.close()})'
```

## Conventions

- A **hotfix update** is a focused patch release on the current major/minor
  version. Increment the final component of `major.minor.patch` by one
  (`0.14.1` → `0.14.2`, a `+0.0.1` bump).
  Set it with `sh tools/version.sh`, run the relevant tests and platform
  checks, merge only after CI is green, then push the matching `v<version>`
  tag from the merged commit. Wait for the Release workflow to publish and
  verify the GitHub release before calling the hotfix shipped.
- New widgets are made of boxes (`Context.open`/`leaf`) styled from the
  theme and animated with `Context.animate`; a widget whose interaction
  changes app state sets `c.changed` so the frame is built again.
- Interactions read the previous frame's layout; keep ids stable with
  `ui.key` for list items.
- Every widget behavior gets a test in `src/ui/tests.zig`; every new IPC
  type mapping gets one in `src/tsgen.zig`.
- Keep `examples/hello/frontend/nanoui.d.ts` current (`zig build gen`).
- Performance work is hill-climbed: run `hillclimb` before and after, keep
  changes that climb, label runs. Never trade correctness for speed: fast
  paths come with tests proving they match the slow path (`shaper.zig`).
