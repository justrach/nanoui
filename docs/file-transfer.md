# File selection and transfer across hosts

Choose the entry point based on where the interaction happens. Native
widgets, embedded pages, and the standalone browser host have different
access to the system picker, filesystem and drag session.

| Capability | macOS | Windows | Linux | iOS | Android | Standalone browser |
| --- | --- | --- | --- | --- | --- | --- |
| Native `dialog.open` | Files and folders | Files and folders | Files and folders | Files copied into the sandbox, folders opened in place | One file copied into app cache with NanoUIActivity | Use the DOM picker |
| `dialog.save` | System panel returns a path | System panel returns a path | GTK chooser returns a path | App-local destination | App-local destination | Use a browser-managed download |
| `file_picker` bounded single-file read | `open` | `open` | `open` | Follow-up | Follow-up | `bind` on a semantic button |
| Inbound file drop on a native view | `Context.acceptDrop` / `dropAt` | `Context.acceptDrop` / `dropAt` | `Context.acceptDrop` / `dropAt` | Follow-up | Follow-up | DOM events in the embedding page |
| Host interception over an embedded page | WKWebView | WebView2 | WebKitGTK | UIKit provider support needed | No embedded page backend | See DOM events above |
| Prepared-file drag from an embedded page | WKWebView, copy only | WebView2 `CF_HDROP`, copy only | WebKitGTK `text/uri-list`, copy only | Follow-up (`UIDragInteraction`) | No embedded page backend | Browser-managed download |
| `PageOptions.download` | WKWebView | WebView2 | WebKitGTK | WKWebView | No embedded page backend | Browser-managed download |

The table describes NanoUI entry points. File input and download behavior
handled directly by a web engine is separate from NanoUI host interception.
See the [page drop guide](page-file-drop.md) and [browser host guide](../tools/web/README.md#app-integration).

## Choosing a transfer path

- For a native desktop view, call `c.acceptDrop(index)` on the receiving
  box and read `c.dropAt(index)` in the same view. Copy any file URLs you
  need beyond that frame, as in [the drop example](../examples/drop/main.zig).
  Linux accepts copies of file URLs via GTK 3 URI lists or GTK 4 file
  objects. GTK 4 versions before 4.6 support only a single file.
- For small imports use the bounded picker where available. Always
  validate content after selection. On desktop, a native path also lets
  the app open a file through Zig's streaming reader. Copying a path or
  file URL string does not extend an access grant.
- In a browser JavaScript integration, [#307][browser-stream] adds a
  size-checked `File` result for incremental reads with `File.stream()`.
  The caller owns stream cancellation after selection.
- Stream large provider documents under a scoped read. The current mobile
  file pickers copy the selected files. On both iOS (`NSFileCoordinator` /
  security-scoped URLs) and Android (`NanoUIActivity` detached provider
  descriptors with poll-based cancellation), `dialog.readDocumentForWindow`
  streams chunks under the original grant without making another full temporary
  copy, with iOS allocation cleanup in [#308][ios-cleanup] on the path-based picker.
- Keep a keyboard-accessible import or Save action available when adding
  drag and drop. A successful outbound copy reports acceptance of the
  offer. Keep the prepared file available for a receiver that opens it
  later. [#275][prepared-drag] tracks this contract and Finder acceptance.
- Use `PageOptions.download` for intercepted WKWebView, WebKitGTK, and WebView2
  downloads. The engine writes into a staging directory beside the
  chosen destination, and an existing file is replaced only when the
  transfer finishes, so it survives failure and cancellation
  ([#293][replacement]). Returning `false` from `should_download` cancels
  before destination selection and does not invoke `on_complete`.
  WKWebView and WebKitGTK keep pending or active downloads across subsequent
  page navigation; WebView2 cancels pending and in-flight downloads when
  navigating. WebKitGTK differences are in the
  [Linux pages guide](linux-pages.md#downloads). WebView2's download event does
  not identify the initiating frame, so its request reports
  `is_main_frame = false` for all downloads. If the runtime cannot register
  the download hook for an opt-in page, the page reports a load error.

## Parity work

- **Provider reads and file input.** Prove the existing picker can hand
  off a large selection under its original grant. Test cancellation,
  bounded reads, and exactly-once grant release. Check Android read
  descriptors that are streams and iOS coordinated access separately.
  Keep the existing copied-path API for consumers that need a local path.
- **Inbound drops.** Verify that a single drop is consumed by the host,
  forwarded to the engine, or rejected. WebView2 host interception, navigation,
  and owner-close cancellation are qualified under `NANOUI_TEST_WEBVIEW2_DROP=1`.
  Test asynchronous mobile provider handoff against the same ownership contract.
- **Outbound drags.** Prepared-file copy drags use the same public API on
  macOS, Windows, and Linux ([#501][outbound-drag]). Verify the receiving
  application can open files after acceptance, and test Escape and close.
  Promised files (written after the drop) remain a follow-up.
- **Downloads and export.** Qualify replacement on WKWebView with
  [#303][download-fix]. WebKitGTK and WebView2 have separate adapters that
  share the same staging contract. Mobile provider export and browser-managed
  downloads need their own destination contracts.

[scoped-reads]: https://github.com/justrach/nanoui/issues/278
[prepared-drag]: https://github.com/justrach/nanoui/issues/275
[replacement]: https://github.com/justrach/nanoui/issues/293
[finder]: https://github.com/justrach/nanoui/pull/304
[outbound-drag]: https://github.com/justrach/nanoui/issues/501
[download-fix]: https://github.com/justrach/nanoui/pull/303

[browser-stream]: https://github.com/justrach/nanoui/pull/307
[ios-cleanup]: https://github.com/justrach/nanoui/pull/308
