# Webview File Drops (`PageOptions.file_drop`)

`PageOptions.file_drop` lets a Zig host intercept OS file drops aimed at a `nanoui` webview page (both whole-window `.page` windows and docked `Window.dockPage` views on macOS and Windows) without relying on internal Objective-C class names or private WebView patches.

For other ways to select, read, and export files, see the
[file transfer support matrix](file-transfer.md).

## Routing & Opt-In Semantics

- **Default (`file_drop == null`):** Existing webview drag/drop behavior is preserved verbatim (HTML `dragover`/`drop` events, `DataTransfer.files`, file inputs, and default navigation).
- **Opt-in (`file_drop != null`):** On drag enter/update, `on_offer` returns a `PageDropDecision`:
  - `.host`: nanoui accepts the drag for the host and calls `on_drop` once when released, suppressing webview default navigation/upload handling for that drop.
  - `.webview`: nanoui forwards the drag/drop directly to the underlying webview.
  - `.reject`: nanoui declines the drag and does not deliver it to the webview or `on_drop`.
- If `on_offer == null`, nanoui defaults to `.host` when at least one `file://` URL is present and `.webview` otherwise.
- When `on_offer` returns `.host` (or `.reject`), that routing choice applies immediately at drop time for desktop synchronous pasteboards.

## Coordinates, Data & Ownership

- **Coordinates (`x`, `y`):** Top-left, page-view-local logical points, independent of backing DPI scale. Docked pages receive coordinates relative to the docked page view, not the outer native window. Note that browser page zoom, CSS transforms, scroll offsets, or nested iframes inside the web document are not reflected in view-local logical points.
- **Data (`urls`):** Borrowed slice of normalized `file://` URL strings (UTF-8 / percent-encoded; NOT decoded filesystem paths). Multiple files and directories are included as multiple entries. Non-file drops produce an empty slice (`urls.len == 0`) or are ignored when filtering `text/uri-list`.
- **Ownership:** `urls` and each URL string are valid **only until the callback returns**. Applications must duplicate any strings they retain past callback return and run heavy file importing off the UI thread. Copying a URL does not extend sandbox/security-scoped temporary access lifetimes.

## Lifecycle & Host Security Boundary

- **UI-thread execution:** All `on_offer`, `on_drop`, and `on_cancel` callbacks run on nanoui's UI thread.
- **Cancellation & Navigation:** Drag exit (`draggingExited` / `drag-leave`), page close, or navigating the page cancels any active offer (`on_cancel`) and bumps the internal drag epoch so stale drops or delayed asynchronous payload completions never deliver to a different document. Reentrant `window.close()` inside any drop callback is safe.
- **Host security boundary:** Host-consumed drops are delivered solely to Zig (`on_drop`). nanoui never injects dropped paths into page JavaScript; applications decide what sanitized metadata (for example filenames, counts, or workspace IDs) to expose over typed IPC.

## Platform Support Matrix

| Platform | Whole-window `.page` | Docked page (`dockPage`) | Notes |
|---|---|---|---|
| **macOS** (`WKWebView`) | Supported (`NSDraggingDestination`) | Supported | Uses `NSPasteboardURLReadingFileURLsOnlyKey` (`file://` URLs). |
| **Linux** (`WebKitGTK`, GTK 3 & GTK 4) | Supported (`GtkDropTarget` / `drag-motion`+`drag-data-received`) | — (native surface docking not yet on Linux) | Normalizes `GdkFileList` (GTK 4) & `text/uri-list` (GTK 3). |
| **Windows** (`WebView2`) | Supported (`ICoreWebView2CompositionController3` + OLE `IDropTarget`) | Supported | Uses a DirectComposition child host HWND for `.host` / `.webview` / `.reject` routing (`CF_HDROP` -> `file://` URLs). |
| **iOS** (`WKWebView` / UIKit) | Follow-up | Follow-up | UIKit uses asynchronous `UIDropInteraction` / `NSItemProvider` file promises & access scopes. |
| **Android** | Unsupported (`.PagesUnsupported`) | Unsupported | Android has no webview page backend yet. |

## Outbound prepared files on desktop

Set `PageOptions.file_drag = true`. In the trusted app handler for a press,
capture `Window.pageFileDragGesture()` before deferring any work. Pass that
gesture to `Window.startPageFileDrag(offer)` on the UI thread while the
press is live. Capture the gesture on the UI thread as well.
Docked pages (macOS, Windows) use `Page.fileDragGesture` and `Page.startFileDrag`.
The offer includes a caller token, 1 to 64 absolute paths to prepared
regular files, and a terminal callback. The array may be released when the call
returns. Hold the file contents in application storage so a receiver can
read them after accepting, after the callback, or after the app exits.

The call returns an error if the gesture has ended or changed, the offer is invalid,
or a session cannot start. A live page receives one terminal result for a
started drag. Closing the page detaches the callback while the host may
continue its native session (AppKit items, a `DoDragDrop` data object, or a
GTK 3 source owned by the session). With GTK 4 the drag belongs to the page's
window, and a Wayland compositor cancels it when that window closes.
If a drag never reports its end, the next press in the page ends it, so a
later drag does not stay `FileDragBusy`. A copy result means the
receiver accepted the offer. Keep a keyboard-accessible Save action for the
same prepared files.

| Host | Session | Notes |
| --- | --- | --- |
| macOS WKWebView | AppKit `beginDraggingSessionWithItems` | Copy only. |
| Windows WebView2 | OLE `DoDragDrop` + `CF_HDROP` | Copy only. `startPageFileDrag` returns after the session is posted; `DoDragDrop` runs on the UI thread from a message-only window. Without `file_drop` the press is known from `WM_PARENTNOTIFY`, since WebView2's window is another process's. |
| Linux WebKitGTK | GTK 3 `gtk_drag_begin_with_coordinates` / GTK 4 `gdk_drag_begin` | Copy only, `text/uri-list`. GTK 4 drags from the page window's surface, which Wayland requires. |
| iOS | — | `FileDragUnsupported`. `UIDragInteraction` file promises are a follow-up, as inbound drops are. |
| Android | — | No embedded page backend (`PagesUnsupported`). |

**Not exercised on a real desktop yet:** every Windows setup (with and without
`file_drop`, swapped mouse buttons, a drag onto Explorer), and on Linux GTK 4
and GTK 3 under both Wayland and X11 with a real pointer and file manager. The
gesture, session and data formats have unit tests; the native handoff was
written from the toolkits' documentation and sources. Run the acceptance
below on those before relying on them.

An `ipc_policy` covers the calls that start drags. The gesture itself is the
page's, not a frame's: a press in an iframe counts, so let a service that
starts drags refuse callers it does not trust, and never take a path from one.

Promised files (written after the drop) are not part of this API. They need a
writer lifetime separate from the prepared paths (`NSFilePromiseProvider`,
`IDataObjectAsyncCapability`, async `GdkContentProvider`).

### Desktop acceptance (Finder, Explorer, Files)

Use the same `page-drag` fixture on macOS, Windows, and Linux. On Windows
drag onto Explorer; on Linux, onto Files/Nautilus or another `text/uri-list`
receiver.

### Finder acceptance on macOS

In a disposable desktop session, build the test source and give it two files
outside the receiving folder. The source leaves both files in place after exit.

```sh
zig build page-drag
fixture=$(mktemp -d)
mkdir "$fixture/received"
printf 'first export\n' > "$fixture/first export.txt"
printf 'second export\n' > "$fixture/第二 export.txt"
open "$fixture/received"
zig-out/bin/page-drag "$fixture/first export.txt" "$fixture/第二 export.txt" 2>&1 | tee "$fixture/session.log"
```

1. Drag **Drag both files to the desktop** onto the receiving folder. Expect one
   `copied` result. Compare both received files with the originals using
   `cmp`. Confirm the originals remain readable after the source exits in
   step 4. To prove a receiver defers its first read until source exit, use
   a receiver that explicitly waits for that exit.
2. Remove the two copies from the receiving folder. Repeat the drag and
   press Escape before letting go. Expect one `cancelled` result, an empty
   receiving folder, and both originals intact.
3. Use **Test released gesture**. Start the drag, then release the mouse
   promptly before the delayed handoff. Expect `NoFileDragGesture`, with no
   `started` or `ended` line for that attempt. A later fresh drag should
   succeed.
4. Close the source and verify both originals remain readable. Relaunch
   with `--keep-alive` after the two file paths and write this run to a
   separate log. Use **Drag and close source**. Expect the window to close
   after session start, with no terminal callback to the closed page.
   Complete or cancel the native drag, stop the fixture from its terminal
   with Ctrl+C, and check both originals again.

## WebView2 inbound acceptance

Run `zig build run-page-drop` in a Windows desktop session with the
WebView2 runtime. Use a disposable file and perform the same drag for
each route. The fixture shows separate host and browser counters. Use
**Refresh host counts** after a drag that ends outside the page.

| Trial | Expected with host interception |
| --- | --- |
| Host route, release on the page | Host offers and exactly one host drop. No browser drop. |
| Browser route, release on the page | Exactly one browser drop. No host drop. |
| Reject route, release on the page | Neither drop counter changes. |
| Host route, drag away or cancel | One host cancellation. No drop. |
| Host route, navigate or close while hovering | The old offer ends. A release must never reach the old document. |

When `PageOptions.file_drop != null` on Windows, NanoUI hosts the page through
`ICoreWebView2Environment3::CreateCoreWebView2CompositionController` on a
DirectComposition child HWND registered with `RegisterDragDrop`, intercepting
OLE `IDropTarget` offers for `.host` / `.webview` / `.reject` routing and
forwarding `.webview` drags via `ICoreWebView2CompositionController3`.
Pages with `file_drop == null` keep the standard windowed controller.
Automated Evergreen qualification runs under `NANOUI_TEST_WEBVIEW2_DROP=1`
(`src/windows/tests_webview2_drop.zig`).
