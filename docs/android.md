# Android

How nanoui builds for Android, what an app needs, and what isn't there yet.
The overview is in the [README](../README.md#android).

You need Android's SDK with its NDK, build tools and Android 16's platform
(API 36; Android Studio installs them, and `ANDROID_HOME`, `ANDROID_NDK_HOME`
say where if elsewhere) and Java, to sign. The build links the NDK's C
library, as Zig has none for Android. An app is a library NativeActivity
loads, in an APK signed with the debug key (or `.keystore`):

```zig
const android = @import("nanoui").android;
const lib = android.library(b, .{ .name = "notes", .root_module = mod, .nanoui = nanoui_module });
const apk = android.apk(b, lib, .{ .name = "Notes", .id = "com.example.notes" });
```

## Launcher icons

Set `icon` to a PNG for a bitmap launcher icon. To use the launcher's
adaptive mask, provide full-size foreground and background PNG layers:

```zig
const apk = android.apk(b, lib, .{
    .name = "Notes",
    .id = "com.example.notes",
    .icon = b.path("icon.png"),
    .adaptive_icon = .{
        .foreground = b.path("icon-foreground.png"),
        .background = b.path("icon-background.png"),
        .monochrome = b.path("icon-monochrome.png"),
    },
});
```

Android selects the adaptive layers from API 26. The optional monochrome
PNG supplies the alpha mask for themed launchers from API 33. Supply the
bitmap fallback when the minimum SDK is below 26. Center artwork within
Android's [adaptive icon safe area](https://developer.android.com/develop/ui/compose/system/icon_design_adaptive).

Apps run on Android 10 (API 29) and later; `-Dtarget=x86_64-linux-android`
builds for x86 emulators and Chromebooks. A release build of the gallery
(`-Doptimize=ReleaseSmall`) is about 730 KB. Arguments reach a debuggable
build (a debug APK) as the intent's extras (`run-*` passes them, and
`NANOUI_*` variables); a release build ignores them, as any app could send
them, and says so in the log. What it prints goes to `adb logcat -s nanoui`,
and `--nanoui-snapshot` works on a device too, into a path of the app's
(`adb shell run-as` reads it). Zig 0.17.0's std lays out `struct sigaction`
as glibc does and looks host names up in /etc/resolv.conf, neither of which
fits Android: nanoui translates the one and asks Android's resolver instead.

Not yet: pages, TalkBack accessibility, more than three buttons in a message, and predictive Back's animation. See the [Android roadmap](roadmap.md#android) and [benchmarks](benchmarks.md#android).

## Launch background

From Android 12, a cold launch shows a splash screen: the launcher icon on
the window's background, then that background until the app's first frame.
Without one of the app's, the color is the system theme's (near black in
dark mode, near white in light). An app gives its own, light and dark, as
`ui.Color.hex` takes them:

```zig
const apk = android.apk(b, lib, .{
    .name = "Notes",
    .id = "com.example.notes",
    .launch_background = .{ .light = 0xf5f5f7, .dark = 0x1c1c1e },
});
```

Those are nanoui's own theme's backgrounds. The window keeps the color the
app launched with when dark mode changes while it runs (the app handles
`uiMode` itself); nanoui's surface covers it. The splash screen shows the
adaptive icon in the launcher's mask; a bitmap `icon` alone is shrunk
inside a plain shape of Android's.

## App activity

Set `App.Options.on_activity = .{ .ctx = &state, .func = activityChanged }`
to receive `nanoui.MobileActivity` on the app thread during `App.run`. The
first call gives the current Activity state. Android's start and stop
callbacks drive the transitions, so a change of window focus leaves the state
alone. Keep the callback context alive through `run`.

Build `mobile-activity` for Android and send the example Home, then reopen it.
Its activity history and `adb logcat -s nanoui` show the transitions.

## Interaction feedback

`nanoui.haptics.selection`, `impact`, and `notify` request interaction
feedback from the Activity's view. Android honors the system touch-feedback
setting and needs no vibration permission for these calls. The platform
provides the effect and may play nothing on devices without haptics.

To check feedback on a handset, build with `zig build -Dtarget=aarch64-linux-android`
and install `zig-out/android/Basics.apk`. Enable system touch feedback and
tap Select, Light, Medium, Heavy, Done, Warning and Error in Basics. The tap
counter should advance and the handset should provide its supported effects.
Disable system touch feedback and repeat. The counter should still advance
without a tactile response. Record the device, Android API level, and the
result for each setting. If an API 29 handset is available, repeat there to
exercise the platform fallback effects.

## Document picker

The stock NativeActivity cannot receive a document picker's result. An app can
supply `dev.nanoui.android.NanoUIActivity` or a subclass through
`android.apk`'s `activity` option. The app's source handles the provider and
implements the following class contract:

```java
public boolean nanouiOpenDocument(String[] extensions, long maxBytes);
public String nanouiTakeDocument();
private static native void nanouiDocumentAnswered();
```

`nanouiOpenDocument` queues one system document picker on Android's UI
thread and returns false if it cannot start. The activity copies the selected
file into private staging within the supplied byte limit and checks its type
against the extensions. An empty list permits every file type. It calls `nanouiDocumentAnswered` after publishing a
result. A picker already in progress refuses nested requests.
`nanouiTakeDocument` consumes one result: null while pending, an empty
string for cancel, an absolute staged path on success, or the status
`:too_large`, `:unsupported`, `:unavailable` or `:failed`.

Call `dialog.open` on the app thread, outside a view frame. It returns one
staged path. After reading the copy, remove it and its staging folder and
release the paths with `dialog.freePaths`. The activity owns unfinished
copies and cleanup on activity teardown. This entry point is for one file.

## Scoped document reads

For large files that should stream directly from the provider without a full
temporary copy in cache, call `dialog.readDocumentForWindow(owner, options)` on
the app thread while `owner` is shown. `options.on_chunk` runs on a worker
thread and returns `false` to stop early; `options.on_complete` runs once on
the app thread after the file descriptor grant is closed, including on window
close or `max_bytes` overflow. Supply `NanoUIActivity` hooks:

```java
public boolean nanouiOpenScopedDocument(String[] extensions, int serial);
public void nanouiCancelScopedDocument(int serial);
private static native void nanouiScopedDocumentAnswered(int serial, int fd);
```

Open `ACTION_OPEN_DOCUMENT`, obtain a read-only `ParcelFileDescriptor` via
`getContentResolver().openFileDescriptor(uri, "r")`, detach its integer FD with
`detachFd()`, and pass it to `nanouiScopedDocumentAnswered(serial, fd)` (or
`-1` when cancelled, `-2` on failure). NanoUI takes ownership of `fd`, polls for
cancellation alongside reads, and closes it once before invoking
`on_complete`.

## Sharing text

Call `nanoui.shell.shareTextForWindow(window, text, ctx, done)` from the app
thread when a window is shown. Keep the callback context alive until the
completion, including across `on_close`. Supply
`dev.nanoui.android.NanoUIActivity` or a subclass through `android.apk`’s `activity` option.
The Activity implements these hooks:

```java
public boolean nanouiShareText(String text, int serial);
public void nanouiCancelShare(int serial);
private static native void nanouiShareAnswered(int serial, int result);
```

The Activity queues the share on its UI thread and returns true if accepted.
Use an `ACTION_SEND` intent with MIME type `text/plain` and `EXTRA_TEXT`,
wrapped with `Intent.createChooser`. Keep the request code and its serial
until the chooser returns. Report 1 when Android confirms target selection,
0 when the chooser returns without a confirmed selection, and 2 when
presentation fails. Deliver one answer per serial. A choice callback alone
does not cover Back or dismissal. Report selection only when the platform
supplies that result.

`nanouiCancelShare` withdraws a queued request or finishes the chooser
activity for its matching request code. The Zig side reports owner closure
and ignores late results. Test with a visible owner, non-ASCII text, Back,
a selected target, and closing the owner while a chooser is pending.

## Accessibility for a custom Activity

An app with its own Android accessibility provider can attach a host using
`nanoui.android.access.setHost(app, host)` on the app thread. The standard
NativeActivity leaves this host unset. A host supplies an opaque context,
an `enabled` callback that reports whether it needs the tree, and a
`publish` callback. Use
`nanoui.android.access.refresh()` when the service state changes.

The snapshot uses NanoUI's existing accessibility elements, in reading
order, and its layout coordinates in points. Multiply by the provided
scale for Android pixel coordinates, then translate from Activity content
to screen coordinates as needed. Copy any data retained beyond the
callback. The provider owns Android virtual nodes, focus and announcements.
Callbacks run on the NanoUI app thread. Queue actions asynchronously and
avoid synchronous calls that change the view or host. Remove
the host before destroying its context.

Forward an accessibility action with
`nanoui.android.access.request(snapshot.window, element.id, action)`.
This can run on Android's thread. A queued request is checked against the
current visible tree before delivery. A snapshot with window ID zero
clears previously published nodes and restarts with a fresh window ID if
re-enabled, dropping stale actions from older window IDs. In addition to
activation (`.activate` on buttons, toggles, rows, options, and `.text_field`)
and adjustable steps (`.increment`, `.decrement`), focused `.text_field`
elements expose `snapshot.selection` in UTF-16 offsets (omitted when
`element.password` is set) and support `.set_selection`, `.paste`, `.select_all`,
and—for non-password fields—`.copy` and `.cut`, cancelling active IME
composition cleanly so edits and selection are never overwritten.

A custom editor that draws a long document publishes it with
`ui.access.document`. `snapshot.documents` lists each published document
(paragraph ids, UTF-8 text, view-point rects, a selection that may span
paragraphs). Map paragraphs to virtual nodes and implement traversal in
the app's provider; nanoui ships no Java. `Action.set_selection` may set
`paragraph` to a published paragraph id (UTF-16 offsets inside that
paragraph). The action becomes `Input.a11y_select` on the next frame so
the editor applies it through its own text operations. `paragraph` 0 keeps
the existing focused-field buffer path. Password editors publish no
paragraph text. `snapshot.misspellings` is the focused field's UTF-8
misspelled ranges (`FocusedText.misspellings`), empty for passwords.

For picker
listboxes, `snapshot.announcement` and `snapshot.selected_option` publish at
most one deduplicated announcement when the active `.option` changes across
frames (without duplicating across filter revisions that preserve the same
active option).

## Edit menu

On a touch screen nanoui decides when the edit menu shows, as UIKit's text
views do (`src/ui/tap_menu.zig`): after a hold selects a word, after a
handle is let go, on a tap on the selection (a second tap hides it), on a
tap where the caret already is, and after Select All. The menu itself is
the app's: NativeActivity has no view to start an `ActionMode` from. An
app-supplied `dev.nanoui.android.NanoUIActivity` (see above) shows it by
implementing:

```java
public void nanouiShowEditMenu(int serial, int left, int top, int right, int bottom, int items);
public void nanouiHideEditMenu();
private static native void nanouiEditMenuAction(int serial, int item);
private static native void nanouiEditMenuGone(int serial);
```

nanoui calls `nanouiShowEditMenu` and `nanouiHideEditMenu` on the app
thread; the activity moves them to Android's UI thread. The rect is what
the menu points at, in window pixels: the selection, or the caret. `items`
is a bit set: 1 Cut, 2 Copy, 4 Paste, 8 Select All. A floating
`ActionMode` (`ActionMode.TYPE_FLOATING`, with `onGetContentRect` giving
the rect) sits beside the selection rather than over it. The activity may
leave Paste out when the clipboard is empty.

A chosen item calls `nanouiEditMenuAction` with the menu's serial and the
item: 1 Cut, 2 Copy, 3 Paste, 4 Select All. nanoui runs it as the text
command of that name. Each menu's end, chosen, dismissed or replaced, calls
`nanouiEditMenuGone` with its serial, so an older menu going leaves a newer
one up. Both may be called on any thread. nanoui binds them the first time
it shows a menu; an activity without these methods shows none, and touch
selection works as before.
