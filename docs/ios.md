# iOS

How an app builds for an iPhone or iPad, and what goes in its bundle.
The overview is in the [README](../README.md#ios).

## Devices

`-Dtarget=aarch64-ios` builds for devices: sign the app with your team
(Xcode, or `codesign` and a provisioning profile) and install it with
`xcrun devicectl`. Zig compiles a device's program and Apple's linker
(`xcrun clang`) links it: an iPhone refuses a program Zig 0.17.0 links,
before it runs and without a crash report.

## Testing a document from Files

Use a separate source app to check opening a document through the native Files picker. The helper copies the Simulator bundle you provide, enables its Documents folder in Files, and installs it under a fixture-specific bundle ID on the selected test Simulator.

```sh
zig build $(sh tools/ios/zig-lib.sh) -Dtarget=aarch64-ios-simulator
sh tools/ios/seed-files-provider.sh "$SIMULATOR_UDID" zig-out/ios/Counter.app
```

In the app under test, choose **Browse → On My iPhone → NanoUI Files Fixture → provider-fixture.txt**. On iPad the location is **On My iPad**. The file contains 16 MiB of ASCII `Z` bytes and its CRC32 is `c99c9cf8`.

Remove the source app and its fixture file when finished.

```sh
xcrun simctl uninstall "$SIMULATOR_UDID" dev.nanoui.fixture.files-source
```

## Bundles

An app bundles itself in its own build.zig:

```zig
const bundle = @import("nanoui").ios.app(b, exe, .{ .name = "Notes", .id = "com.example.notes" });
```

An app that makes its own bundle takes its program from
`ios.executable(b, exe)`.

What a shipping app has goes in the same options:

| Option | What it does |
| --- | --- |
| `.info` | More of Info.plist, as XML: URL schemes, background modes, usage descriptions |
| `.assets`, `.app_icon` | An asset catalog, compiled with actool: the icon and `Assets.car` |
| `.resources` | Files by their name in the bundle: fonts, sounds, a privacy manifest |
| `.extensions` | Folders for `PlugIns/`: widgets, share extensions |
| `.watch` | A Watch app's folder for `Watch/` |
| `.entitlements` | Signed in: push, keychain groups, app groups |
| `.sign` | An identity and a provisioning profile, for a device |

nanoui draws no widgets or Watch faces: SwiftUI does, so build those with
Xcode and pass the folders it makes. Nested bundles with a good signature keep
it, since Xcode gave them their own profiles and entitlements; the app is signed
last, around them. Without `.sign`, a bundle that needs a signature gets an ad
hoc one, which is all the Simulator asks for.

```sh
zig build $(sh tools/ios/zig-lib.sh) test-bundle -Dtarget=aarch64-ios-simulator
```

checks every option on the fixture in `tools/ios/fixture`.

## Choose a Simulator for native acceptance

When more than one Simulator is booted, set `NANOUI_SIMULATOR_DEVICE` to
the UDID of the device reserved for the test. The `run-*` steps use that
device for both installation and launch.

```sh
xcrun simctl list devices booted
fixture_udid="paste-the-fixture-device-UDID"
NANOUI_SIMULATOR_DEVICE="$fixture_udid" zig build $(sh tools/ios/zig-lib.sh) run-counter -Dtarget=aarch64-ios-simulator
```

With the variable unset, the wrapper resolves `booted` once and uses that
Simulator for the entire run.
An empty value is rejected before the wrapper installs anything.

## iOS versions

Zig 0.17 makes iOS 18 the lowest an app runs on unless the target names
one, and the app's Info.plist follows it. nanoui runs on iOS 15 and
later: `-Dtarget=aarch64-ios.15.0` (or `aarch64-ios.15.0-simulator`)
reaches those devices.

## App activity

Set `App.Options.on_activity = .{ .ctx = &state, .func = activityChanged }`
to receive `nanoui.MobileActivity` on the app thread during `App.run`. The
first call gives the initial scene state. The app enters the background when
its last foreground scene leaves. Keep the callback context alive through
`run` and use the states to drive app-owned work such as checkpointing.

Build `mobile-activity` for the Simulator and send the example Home, then
reopen it. Its activity history should add one background event and one
foreground event.

## iPad windows

With `.multiple_windows = true` in `ios.app`, a person can open several windows
of the app, and the app can open them too:

```zig
_ = try app.newWindow(.{ .title = "Notes", .own_scene = true, .content = .{ .view = view } });
app.onNewWindow(&state, makeWindow); // the system's New Window, or a window restored
```

The first scene shows the app's stack of windows, as a phone does. Every other
shows one window, made with `.own_scene`. On a phone, a window asking for its
own scene goes on the stack like any other, so the same code runs on both.

Closing the window in the system's UI closes it in the app, through `on_close`.
Dialogs present on the active scene and `⌘W` closes the focused scene's window (or the topmost stacked window on the first scene).

## Sharing text

Call `nanoui.shell.shareTextForWindow(window, text, ctx, done)` on the main
thread outside a view frame. The visible window presents a system share sheet
and UIKit owns a copy of the UTF-8 text. Only one sheet can be outstanding
per window. The call returns an error if it cannot start and calls `done`
once on the main thread after a successful start.

The result is `.completed` when UIKit reports the activity completed,
`.dismissed` when it reports no completion, `.failed` when it reports an
error, or `.owner_closed` when the presenting window closes or its scene disconnects. Keep
the callback context valid until that result, including across the window's
`on_close` callback.

Use the share acceptance fixture in a disposable Simulator:

```sh
zig build $(sh tools/ios/zig-lib.sh) run-ios-share-acceptance -Dtarget=aarch64-ios-simulator -- --owner-close
```

The automated run observes a native share sheet, closes its owner, and
expects one `.owner_closed` completion on the main thread. Run it without
`--owner-close` to dismiss the sheet and repeat with a share action. On
iPad, verify the sheet anchors to the presenting view.

## Opening URLs

`nanoui.shell.openUrl` hands a URL to the system and returns before iOS has
said whether any app took it: true means only that the URL was well formed.
`nanoui.shell.openUrlResult` waits for the answer:

```zig
nanoui.shell.openUrlResult("mailto:hi@example.com", &state, mailOpened);

fn mailOpened(ctx: ?*anyopaque, opened: bool) void {
    const state: *State = @ptrCast(@alignCast(ctx.?));
    if (!opened) state.copyAddressInstead(); // no mail app
}
```

`done` is called once, on the main thread: on iOS after the call returns, from
UIKit's completion handler (before it, for a malformed URL). On the other
platforms `done` gets what `openUrl` returns, before `openUrlResult` returns:
on Android false when no app takes the intent, on Linux whether `xdg-open`
started.
`ctx` is the caller's and must outlive the call to `done`.

## Links that open the app

Declare the app's schemes in Info.plist and take their links with
`on_open_urls`, as on the desktop:

```zig
const bundle = nanoui.ios.app(b, exe, .{
    .name = "Notes",
    .id = "com.example.notes",
    .info = "<key>CFBundleURLTypes</key><array><dict><key>CFBundleURLSchemes</key>" ++
        "<array><string>notes</string></array></dict></array>",
});

const app = try nanoui.App.create(init, .{ .ctx = &state, .on_open_urls = State.open });

fn open(ctx: ?*anyopaque, urls: []const []const u8) void {
    const state: *State = @ptrCast(@alignCast(ctx.?));
    for (urls) |url| state.route(url); // "notes://note/42"
}
```

A link that launches the app arrives after its window is attached. Later
links arrive while it runs, with or without a scene manifest. Each URL is
its `absoluteString`, not percent-decoded. The callback runs on the main
thread and borrows `urls` for the call. A widget's `widgetURL` arrives the
same way. Universal links (`NSUserActivity`) do not.

The `ios-open-urls` fixture opens a link in its own scheme and checks that it
comes back once:

```sh
zig build $(sh tools/ios/zig-lib.sh) run-ios-open-urls -Dtarget=aarch64-ios-simulator -- --self-test
```

Without `--self-test` it shows the last link it got. Quit it and run
`xcrun simctl openurl booted nanoui-open-urls-fixture://cold` to check a
cold launch.

## Release debug symbols

Use `ios.appWithSymbols` to get the bundle and its optional dSYM. Install the
bundle as usual and archive the dSYM alongside each distributed release.
For an executable assembled separately, `ios.program` returns the binary
and symbols. Debug builds return no separate dSYM.

Keep debug info enabled on the program module when requesting a dSYM. The
build collects symbols from the linked program before stripping it.
`test-ios-symbols` checks the dSYM has debug information and the same UUID
as the bundled executable. Use a release optimize mode for that check.

## Window-owned timers

On iOS and macOS, `try window.after(ms, context, callback)` schedules a
one-shot callback on the main queue. Retain the returned `Window.Timer`
to call `timer.cancel()` on the main thread. A successful cancellation
releases the borrowed context immediately. The window also cancels all
pending callbacks before calling its close handler. Hiding a window
leaves its timers scheduled. A callback that has already started runs
to completion. Use the existing app-level scheduler for work that
belongs to the app's lifetime.

## Accessible text editing

On iOS 18.1 and later, a focused non-secure NanoUI text field or text area
exposes its keyboard responder through UIKit's `accessibilityTextInputResponder`
(synchronized after `keys.syncFocus` so the `UITextInput` responder is already
`firstResponder` when `UIAccessibilityLayoutChangedNotification` is posted).
Each element publishes its `accessibilityLabel`, current `accessibilityValue`,
an enabled/secure default `accessibilityHint` (`"Text field. Double tap to edit."`
or `"Secure text field. Double tap to edit."`), and `accessibilityActivate`.
Secure fields (`password = true`) retain activation and omit `accessibilityValue`
and `accessibilityTextInputResponder`.

**Divergence from stock `UITextField` / `UITextView`:** UIKit does not expose a
public editable accessibility trait (`UIAccessibilityTraits`), so XCTest
reports custom-rendered `UIAccessibilityElement` controls as `.other` rather than
`.textField` / `.secureTextField`. Locate custom NanoUI fields by
`accessibilityLabel`, while stock UIKit controls report UIKit's own private
automation element types. See [accessibility.md](accessibility.md) for the full
cross-platform accessibility contract.


## Reading provider documents in place

Call `dialog.readDocumentForWindow` from `App.soon` with a visible owner,
a byte limit, and chunk and completion callbacks. The system picker
selects one document. The reader holds the security scope during the
coordinated read and releases it before calling the main-thread completion.
The existing path-based `dialog.open` still supports copied documents.

Chunks are borrowed during the worker-thread callback. Return false to
stop reading. Closing the owner requests cancellation, and completion
runs after any provider I/O already in progress has returned. The reader copies the extension list. Keep the callback context valid
until completion, including after owner close. The byte limit applies to the complete document. If an accepted request
cannot present the picker, completion reports `.failed`. Dismissing an
open picker or closing its owner reports `.cancelled`.

Use the provider acceptance fixture in a disposable Simulator:

```sh
zig build $(sh tools/ios/zig-lib.sh) run-ios-provider-acceptance -Dtarget=aarch64-ios-simulator -- --close-picker
```

This checks that the real picker appears and reports one cancellation when
its owner closes. Run without `--close-picker` to choose a provider file.
For a file larger than 1 KiB, use the 128 MiB option and compare the reported
byte count and CRC32 with the source. Pick the same file with the 1 KiB
option and expect `too_large` when its size is known before reading.
