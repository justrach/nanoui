# Review of open contributor PRs (plus cursor/*)

Review-only. No merges, approvals, GitHub comments, or pushes to other branches.
Base: `origin/main` `cb2e7e9`. Extra `cursor/*` PRs found: **#532, #533, #534** only.

Checked out each head. Locally: `sh tools/check-security.sh`, `zig build lines`, `zig fmt --check src examples build.zig build.zig.zon tools` — **all pass** on every listed PR. Linux `zig build test-bin` + `xvfb-run` on **#533** (860 pass / 67 skip / 0 fail), **#532** (853/67/0), **#534** (851/67/0). Other heads: GitHub linux/macos/windows green except **#534** web (real) and linux apt 403 (infra). Then each clean-merge PR was merged onto **#533** `10c547b` and `zig build platform` plus the `expect_issue` tests were re-run.

No C/ObjC/Java shims or `@cImport` on any of these PRs.

## Verdicts

| PR | Issue | Verdict | One line |
| --- | --- | --- | --- |
| **#533** | guardrails | **needs changes** | Markers work, but several real fixes never trip them. |
| **#534** | #489 | **needs changes** | Spin/pulse is real; WebGPU/CPU `motion` parity fails in CI. |
| **#532** | #503 | **needs changes** | Drawn picker is good; “keyboard-only open” is a click. |
| **#531** | (none open) | **needs changes** | Custom title bars work; WebView2 close is unsafe; files at 600. |
| **#530** | #527 | **ready** | `measureText`/`measureIcon` are layout’s measure. |
| **#529** | #526 | **ready** | `focusedId` / `focusId` / `wasFocusable` tested. |
| **#528** | #525 | **ready** | `TextFieldOptions.label` is the a11y name. |
| **#523** | #492 caret | **ready** | ITextProvider2 caret range; spelling still missing. |
| **#522** | #492 attrs | **ready** | One style; mixed runs deferred. |
| **#521** | #492 scroll | **ready** | ScrollIntoView for text areas / multiline. |
| **#520** | #502 | **needs changes** | X11 grabs only; must not close #502. |
| **#519** | #492 rects | **ready** | One rect per visual line (focused text). |
| **#518** | #504 | **ready** | `ui.registerIcons` off Context, like fonts. |
| **#517** | #500 | **needs changes** | Policy exists; GTK/WebView2 cannot refuse iframes. |
| **#516** | #515 | **ready** | Exact `@alignCast` plus CI `test-bin` for arm64. |
| **#514** | #499 | **needs changes** | JNI path looks right; no emulator / fake drawer. |
| **#513** | #512 | **ready** (draft) | Pointer sets `wrap_end`; Tester covers both wrap kinds. |
| **#511** | #491 | **needs changes** | Wine test is good; `items.read` fail leaves a stale announce. |
| **#510** | #495 | **needs changes** | Model waits for focus; emulator not run; tap cannot recover. |
| **#509** | #494 | **needs changes** | UTF-16 mapping is correct; Gboard/API 37 not run. |
| **#508** | #498 | **ready** | `ui.decodeImage` is the atlas decoder, thread tests match. |
| **#507** | #497 | **ready** | Tab/Space/Return; click-focus is the issue’s acceptance. |
| **#506** | #496 | **ready** (draft) | `animate` snaps; spinner holds still under both flags. |
| **#505** | #490 | **needs changes** | iOS hooks exist; Simulator fixture never ran. |

## Must-fix lists (needs changes only)

### #533 platform guardrails (`10c547b`)
1. Rename #503 markers from `picker.View` / `kit.pickerView` to `picker.Session` + `picker.draw` (or `kit.picker.draw`). **#532 currently does not trip them.**
2. Point #499 evidence at `src/android/surface.zig` / `glyphs.zig` (`glyph_fallback.Hooks`), not `android/app.zig`.
3. Point #495 evidence at `ime_sync_model` / `window_focused`, not `lifecycle_model.zig` `window_focus`.
4. Point #500 evidence at `ipc_policy` / `PageIpcPolicy`, not `main_frame_only` alone.
5. Add Android `time_driven` evidence (`android/surface.zig`).
6. Replace `host_contract` test `iOS Options still lacks on_open_urls` with `expect_issue` (hard `expect(!hasField)` is the right tripwire shape, but document it as a marker).
7. `.unsupported` cells do **not** `@compileError` when the ident appears; only `option_gaps` grep does. Make unsupported-but-present fail.
8. Guard pulse as well as `xf.y * time` for #489.

`zig build platform` and `check-cross.sh windows-arm64` pass on this tip (`#515` expected failure). Headless expect_issue tests pass while the bugs exist.

### #534 Style.spin/pulse (#489)
1. Fix WebGPU/CPU parity: CI `tools/web/parity.mjs` **FAIL motion** (mean ~0.30, worst 39). Raster now applies spin/pulse from time; the web `motion` fixture no longer matches.
2. On #533: drop `expect_issue` #489 in `tests_shader_sync.zig`; flip matrix `time_driven` linux/windows/ios and HLSL/raster spin cells to `yes`.
3. Linux GitHub job died on `packages.microsoft.com` 403 before tests; local xvfb tests passed. Re-run linux CI after the parity fix.

### #532 kit.picker (#503)
1. Add a test that **opens** the picker with Tab/Enter (or a shortcut calling `Session.show`), not `clickText("Choose collection")` (`picker_view_tests.zig` “keyboard only”).
2. On #533: drop/rename the #503 `missingDecl` rows (they will **not** fail today).

### #531 custom title bars (no open issue)
1. WebView2 overlay close: do not `SendMessageW(WM_SYSCOMMAND, SC_CLOSE)` from the caption HWND WndProc; use `requestClose` like the native path (`windows/caption.zig`).
2. Split files at the 600 cap: `README.md`, `src/ui/context.zig`, `src/windows/window.zig` are 600; `page_webview2.zig` 598.
3. Clear `c.title_bar_insets` in `Context.begin`; assert GTK CSS inset height `> 0`.
4. Do not claim a closed issue (#35 is opacity/skip_taskbar, not this).

### #520 X11 global shortcuts (#502)
1. Do **not** close #502. Wayland portal, D-Bus fixture, and GNOME manual check are still missing.
2. On #533: linux `app.zig` no longer mentions `global_shortcuts_stub` — flip that matrix cell (and keep the stub file for iOS/Android, or update `stub_files`).
3. Avoid process-wide `XSetErrorHandler` swallowing GDK errors (scope to this `Display*`).

### #517 PageIpcPolicy (#500)
1. Do **not** close #500 until a real iframe is refused on WKWebView, WebView2, and WebKitGTK.
2. WebKitGTK always passes `is_main_frame=true` and attributes iframe messages to the host URI.
3. WebView2 always passes `true` (untested).
4. On #533: add `ipc_policy` / `main_frame_only` evidence so the marker fires.

### #514 Android emoji (#499)
1. Fake-drawer unit test for `glyphs.zig` (RGBA vs BGRA of `copyPixelsToBuffer`).
2. Gallery on API 37 emulator (issue acceptance).
3. On #533: retarget the `glyph_fallback` needle or this PR never fails `zig build platform`.

### #511 Windows announce (#491)
1. Call `takeAnnouncement` even when `items.read` fails (`automation_dispatch.zig`), or a later frame speaks a stale message.
2. Rebase after the UIA stack: **content conflict** in `src/windows/tests_automation.zig` with #519–#523; keep the file ≤ 600.
3. On #533: flip windows announce cell (`UiaRaiseNotificationEvent` now present).

### #510 Android keyboard after focus (#495)
1. API 37 cold-launch check (issue acceptance).
2. Test “field change while waiting drops the pending open”.
3. Do not leave `have_mirror` false such that a tap cannot show the keyboard if focus never arrives.
4. On #533: retarget evidence; `lifecycle_model.window_focus` is unchanged so platform stays green.

### #509 Android IME selection (#494)
1. API 37 + Gboard: mid-paragraph, suggestion, Return, select word (issue acceptance). Mark draft until then (body already says so; GitHub draft bit is off).
2. On #533: `getSelectionStart` is present — flip the #494 cell.

### #505 iOS on_open_urls (#490)
1. Run `run-ios-open-urls -- --self-test` in a **headless** simulator, plus one cold `simctl openurl`.
2. On #533: drop #490 `option_gaps`, matrix `ios = .no`, `host_contract` `.unsupported`, and the “still lacks on_open_urls” test; set iOS `on_open_urls`/`ctx` to `.yes`.
3. `src/ios/app.zig` is 600 lines; split before any further edit.
4. Rebase vs #531: **conflict in `build.zig`** (examples list).

## Onto #533: guardrail results

Legend: **drop** = CI fails until the marker/matrix row is removed or flipped. **silent** = the fix does not trip the marker (false negative). **pass** = still expected-broken, as designed. **conflict** = cannot merge-tree.

| PR | `zig build platform` | expect_issue / host_contract tests | `check-cross.sh` |
| --- | --- | --- | --- |
| #533 alone | pass (#515 expected) | pass (bugs still present) | pass (#515 expected fail) |
| #534 | **drop** #489 time_driven + HLSL/raster | **drop** #489 spin-from-time | pass (#515 still) |
| #532 | pass | **silent** (#503 names wrong) | pass |
| #531 | pass | pass | pass |
| #530 | pass | **drop** #527 `measureText`/`measureIcon` | pass |
| #529 | pass | **drop** #526 `focusedId`/`focusId`/`wasFocusable` | pass |
| #528 | pass | **drop** #525 `label` field | pass |
| #523/#522/#521/#519 | **drop** #492 `rangeRects` | pass (no caret/attr markers) | pass |
| #520 | **drop** #502 linux stub needle | pass | pass |
| #518 | pass | **drop** #504 `registerIcons` | pass |
| #517 | **silent** (#500 needle `main_frame_only`) | pass | pass |
| #516 | **drop** unused #515 allowlist | n/a | **drop** wrapper (arm64 `test-bin` compiles) |
| #514 | **silent** (needle is `android/app.zig`) | pass | pass |
| #513 | **conflict** `tests_caret_affinity.zig` add/add | would **drop** #512 if both tests kept | pass |
| #511 | **drop** #491 `UiaRaiseNotificationEvent` | pass | pass |
| #510 | **silent** (needle is `lifecycle_model`) | pass | pass |
| #509 | **drop** #494 `getSelectionStart` | pass | pass |
| #508 | pass | **drop** #498 `decodeImage` | pass |
| #507 | pass | **drop** #497 Tab order | pass |
| #506 | pass | **drop** #496 animate + spinner | pass |
| #505 | **drop** #490 ios `on_open_urls`/`ctx` | **drop** hard iOS-lacks test | pass |

Every feature PR that lands **after** #533 must include the matrix/`expect_issue`/`check-cross` edits in the **same** commit, or CI goes red. That is the intended contract.

## Conflicts (git merge-tree)

All 23 PRs merge cleanly to `main`.

**Vs #533 `10c547b`:** #516 `ci.yml`; #513 `src/ui/tests_caret_affinity.zig` (add/add).

**Vs each other (not stacked):**

| Pair | File |
| --- | --- |
| #531 × #505 | `build.zig` |
| #530 × #529, #530 × #528, #529 × #528 | `src/ui/ui.zig` (adjacent exports; trivial) |
| #530 × #518 | `src/ui/layout.zig` |
| #519/#521/#522/#523 × #511 | `src/windows/tests_automation.zig` |
| #534 × #531 | `src/nanoui.zig` (adjacent `test { _ = @import }` ) |

Stacked **#519 ⊂ #521 ⊂ #522 ⊂ #523** (linear). Merge bottom-up or land **#523** alone and close the rest as contained. The stack does **not** fully close #492: spelling-error annotations are still missing (`RangeFromAnnotation` → `E_INVALIDARG`).

#509 × #510 auto-merges (`ime_sync_model.zig`, `keys.zig`). #513 × #519 auto-merges `textarea.zig`. #518 × #507 no shared hunks.

## Safe merge order

Assume #533 lands first (after its false-negative fixes, or with the table above as a checklist). Then:

1. **#516** — resolve `ci.yml` (keep `check-cross.sh` **without** the #515 wrapper, plus the extra `test-bin` line). Drop `aligncast_allow`.
2. **#508, #507, #506** (undraft #506) — independent; each drops its `expect_issue` row.
3. **#530** then **#529** then **#528** — `ui.zig` three-way; trivial. Drop #527/#526/#525 markers.
4. **#518** after #530 — `layout.zig`. Drop #504 marker.
5. **#534** after web motion parity is fixed. Drop #489 matrix + shader_sync markers.
6. **#513** (undraft) — resolve add/add by keeping 513’s passing tests and **deleting** 533’s `expect_issue.open(512, …)`.
7. **#519 → #521 → #522 → #523** — one matrix flip for `rangeRects` on the first of these. Then **#511** (resolve `tests_automation.zig`, split if > 600, drop #491 cell).
8. **#532** after keyboard-open test + #503 marker rename/drop.
9. **#505** after Simulator proof; drop #490 cells; rebase `build.zig` if #531 is in.
10. **Hold** until must-fix is done: #531, #520 (don’t close #502), #517 (don’t close #500), #514, #510, #509.

Do not squash #523 before #519 if you want the smaller PRs’ review history; if you squash #523 onto main, close #519/#521/#522 as superseded.

## Notes on “ready” PRs

- **#519–#523** fix four of five #492 bullets. Leave #492 open for spelling annotations and mixed attributes.
- **#518** moved `registerIcons` off `Context`; that matches `registerFont` and is fine.
- **#507** click-then-Space flips the control; that is what #497 asked.
- **#506** does not touch `Style.spin`/`pulse` (#489 / #534).
- **#531** GitHub CI is green; the WebView2 close path is still a use-after-destroy under the caption WndProc.
- Files at exactly 600 (legal, no headroom): #519/#52x `textfield.zig`; #529 `context.zig`; #505 `ios/app.zig`; #531 `README.md` / `context.zig` / `windows/window.zig`.
