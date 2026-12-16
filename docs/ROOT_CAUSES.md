# Why this batch of issues happened

> A snapshot of December 2026, when the guardrails were added (#533), kept as
> it was written. Many of the issues below have since been fixed, and lines and
> checks it names have changed: for what is open now, see
> [platform-matrix.md](platform-matrix.md) and `src/host_contract.zig`.

Open issues #489–#504, #512, #515, and #524–#527 look like a mixed bag
(parity, accessibility, a Windows arm64 compile break, missing APIs). They
are not independent accidents. They come from a few missing contracts in
how nanoui ships features.

This note is the diagnosis. The guardrails that follow from it live in
`tools/platform_matrix.zig`, `zig build platform`, `tools/check-cross.sh`,
and the headless tests imported from `src/ui/ui.zig`. None of those
guardrails *fix* the issues; they make the next one of the same class fail
CI, or fail until the issue number is attached.

## 1. Features land on the first host; other hosts are silent

macOS is the development host. A feature is wired there, then the other
`App` / `Surface` / page backends are either given a stub, a field that is
accepted and never called, or nothing. Nothing in CI asks “does every host
that claims this API actually implement it?”

| Issue | What shipped | Evidence |
| --- | --- | --- |
| #489 | `Context.time_driven` is set in `src/ui/paint.zig` for `Style.spin` / `Style.pulse`. Only macOS (`src/ui/surface_pacing.zig`) and the web loop (`src/web/web.zig`) read it. Linux (`src/linux/surface.zig`) and Windows (`src/windows/surface.zig`, `surface_pace.zig`) schedule frames from `animating` / `frame_in` only. iOS (`src/ios/surface.zig:314`) is the same. `shader.hlsl` and `raster.zig` apply the CPU angle and ignore `xf.y` / `pulse`; `shader.glsl` / Metal / WGSL apply both from `time`. | grep `time_driven`; HLSL comment at `shader.hlsl:139-141` |
| #490 | `Options.on_open_urls` and `ctx` exist on macOS, Windows, Linux, and iOS (`src/ios/app.zig`, delivered in `scenes.zig`). Android `Options` has neither, so a shared `App.create` literal still does not compile there. | field list in each `**/app.zig` |
| #491 | `ui.access.announce` is posted on macOS (`src/ui/a11y.zig`), iOS (`src/ios/access.zig`), Android (`src/android/access.zig`), and the web. `src/windows/` never raises `UiaRaiseNotificationEvent`. Linux has no AT-SPI path either. | no `announcement` under `src/windows/` |
| #499 | `glyph_fallback.Hooks` exist and the web host installs them (`src/web/web.zig`). Android’s TrueType path has no hooks, and `src/ui/tt/` does not read CBDT, so emoji are blank. | `glyph_fallback` only in `web/` + `text_tt.zig` |
| #501 | `Page.startFileDrag` is implemented for WKWebView (`src/page_webkit.zig`). WebView2 and WebKitGTK have no equivalent. | `startFileDrag` only in `page_webkit*.zig` / `window.zig` |
| #502 | macOS and Windows register global shortcuts. Linux, iOS, and Android call `src/global_shortcuts_stub.zig` and return `error.GlobalShortcutsUnsupported`. Linux is the host that should grow a portal / XGrabKey path. | `global_shortcuts_stub` imports |

The same pattern shows up as “accepted here and not called yet” comments on
Linux and Windows `Options` hooks: the type-checks, the behavior does not.

**Guardrail:** a per-host feature matrix (`tools/platform_matrix.zig`) whose
evidence is grep’d on every PR. A `stub` or `no` cell needs an issue
number (or an explicit “why”). A new `*_stub.zig` under `src/` that is not
listed fails the check. Implementing a gap without updating the matrix also
fails (the expected absence becomes a presence).

## 2. Widget and a11y contracts are not tested as contracts

There is a shared tree (`src/ui/access.zig`) and good tests for it
(`src/ui/tests_access.zig`, picker selection, Mac AXList). What is missing
is a table of *built-in widgets* vs focus, name, and Reduce Motion.

| Issue | What shipped | Evidence |
| --- | --- | --- |
| #497 | `ui.button` can set `.focusable` (`src/ui/widgets.zig:311`). `ui.toggle` and `ui.checkbox` go through `pressable`, which calls `c.interact(i, .{})` with the default `.focusable = false`. Tab skips them; Space/Return cannot flip them. Existing tests click them. | `pressable` at `widgets.zig:44`; tests in `src/ui/tests.zig` |
| #525 | `textField` registers `opts.placeholder` as its a11y name (`src/ui/textfield.zig:377`). There is no `label` option. A field beside “Email” is heard as “you@example.com” or as unnamed. | `TextFieldOptions` in `textfield.zig:98` |
| #496 | `motion.spring` and `kit.progress` (indeterminate) honor `c.reduce_motion`. `animateImpl` (`src/ui/context_hooks.zig:376`) always eases. `kit.spinner` (`src/kit/display.zig:150`) calls `c.animationFrame()` every time. | `tests_reduced_motion.zig` covers springs, not `animate` / spinner |
| #492 | Windows `ITextRangeProvider` methods exist as placeholders: `trGetAttributeValue` ignores the id, `trGetBoundingRectangles` returns one rect, `trScrollIntoView` only checks liveness (`src/windows/automation_text.zig`). | those functions |
| #493 | Custom editors can publish inline controls (#428) and geometry callbacks (#483). There is no `access.document` (paragraphs, spanning selection, traversal). | no `pub fn document` in `access.zig` |
| #524 | `text_services.SpellMatch` is declared (`src/ui/text_services.zig:100`) and never stored or read. Spelling is a one-shot macOS menu check. | only one `SpellMatch` hit in the tree |

#512 is the same class on a smaller scale: `EditState.wrap_end` is set by
End / Up / Down (`src/ui/textarea.zig`) and cleared by the pointer
(`resetNavigation` on press). Keyboard-path tests exist
(`text area vertical movement stays on the intended soft-wrapped row`);
the pointer path was untested, so the caret jumps to the next visual row.

**Guardrail:** headless Tester tests that every built-in interactive widget
has a role and a name, that toggle/checkbox join the Tab order, that
`textField` can be named apart from its placeholder, and that Reduce Motion
stops `animate` and `kit.spinner`. Known failures call
`expect_issue.open` with the issue number and fail CI if they start
passing (so the allowance is dropped when the issue lands).

## 3. The public API is whatever the implementation exported

Apps reach into `c.text.width`, `c.focus`, `c.last_focusable_ids`, and
`images_decode.load` because the size layout uses, the focused id, and the
decoder are not on `ui`. Cross-platform apps also cannot opt into a page
IPC origin policy (#500) or register icons by name on non-Apple hosts
(#504). `kit.picker` is keys-and-state only (#503), so every app draws a
near-copy.

| Issue | Missing public surface |
| --- | --- |
| #498 | `ui.decodeImage` (thread-safe, same decoder `ui.image` uses) |
| #504 | `ui.registerIcons` |
| #526 | `Context.focusedId` / `focusId` / `wasFocusable` |
| #527 | `ui.measureText` / `ui.measureIcon` (the size layout actually gives) |
| #500 | `PageOptions.ipc` (`origins`, `main_frame_only`) |
| #503 | a drawn `kit.picker` view |

**Guardrail:** `src/ui/tests_public_api.zig` asserts those decls with
expected-missing issue numbers. Adding the API without removing the
allowance fails (`ExpectedGapResolved`).

## 4. CI compiles apps for every target, not the test binary

`.github/workflows/ci.yml` (macOS job) already does
`zig build -Dtarget=aarch64-windows-gnu` for examples. It does not compile
`test-bin` for that triple. Function pointers on aarch64 are alignment 4;
`GetProcAddress` returns `*const anyopaque` (align 1). `d3d11_glue.zig` and
`webview2.zig` use `@ptrCast(@alignCast(...))`. `src/windows/task_dialog.zig:215`
does `@ptrCast(proc.?)` only. x86_64 function pointers are align 1, so the
Windows CI job never sees it. That is #515.

Android IME issues (#494, #495) are the same kind of hole at a finer grain:
`ime_sync_model.zig` and `lifecycle_model.zig` exist and are tested, but
they model less than the host does (caret-only writes; `showSoftInput`
before window focus). Pure models that do not encode the bug cannot catch
it.

**Guardrail:** `tools/check-cross.sh` compiles `test-bin` for
`aarch64-windows-gnu` on each PR. Today that compile is an expected failure
referencing #515; any *other* error fails the job, and a successful compile
fails until the wrapper is removed. `zig build platform` also lints
`GetProcAddress` results that are `@ptrCast` without `@alignCast`.

## What would not have helped

- More “don’t forget Linux” review comments. The stubs type-check.
- Pixel snapshot tests. Spinners that never schedule a frame still produce
  a still PNG.
- Running the Linux container more often. The Linux tests never read
  `time_driven` either.

## 5. Prevention, not only detection

Catching a gap in CI is too late if the default is still “implement
macOS, ship.” `src/host_contract.zig` is imported by every build: it
`@embedFile`s every `**/app.zig`, so a public method that exists on one
host and is not listed as `.unsupported` / `.na` / `private_fns` fails
*this* compile, not only the other OS’s. `zig build new-feature` writes
the row, the stubs, and a headless test together. CONTRIBUTING.md is
the human path; the contract is the one that cannot be skipped.

Awkwardness from a throwaway `parityProbe` dry-run (now removed):
iOS `app.zig` sat at 597 lines, so `--write` skipped it and the contract
failed the next compile (`ios App is missing parityProbe`). Window
stacking is now `src/ios/app_stack.zig`, so the scaffold can stub iOS
too. Stubs are `fn (self: *App) void` and sit at the top of `App`. See
CONTRIBUTING.md.

## What to do when you close one of these

1. Implement the behavior (that work is other PRs).
2. Change the matrix cell from `no`/`stub` to `yes`, or drop the
   `expect_issue.open` / `@hasDecl` allowance. CI will fail you if you
   forget: the expected absence, or the expected failure, is gone.
3. Add the positive test the issue’s acceptance section already names.
