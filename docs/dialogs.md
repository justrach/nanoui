# Dialog Lifetimes, Filters, and Secure Prompts

nanoui provides synchronous modal system dialogs (`nanoui.dialog.open`, `save`, `message`, `prompt`), shared window-owned session state (`nanoui.dialog_session.Session`), and window-owned asynchronous macOS sheets (`openSheet`, `saveSheet`, `promptSheet`, `messageSheet`, `cancelForWindow`).

## Modal vs Window-Owned Async Lifetimes

- **Call outside view building:** Never block a frame callback in a modal event loop. Trigger dialogs from a button/menu handler or schedule them with `App.soon` (required on macOS/iOS when invoked from a view action).
- **Modal dialogs:** `dialog.open`, `dialog.save`, and `dialog.message` run a modal main-thread loop and return directly. On Linux, `openForWindow` and `saveForWindow` tie a `GtkFileChooserNative` modal dialog (`ChooserWait`) to a live `Window` so closing the window sends `GTK_RESPONSE_CANCEL`; GTK 4 choosers defer `gtk_native_dialog_destroy` by `chooser_release_ms` (`2000ms`) to avoid GTK path-bar disposal races. On Windows, `openForWindow` and `saveForWindow` make `window` the dialog's owner whether or not it is the active one; `open` and `save` are owned by the app's active window.
- **Window-owned async lifecycle (`dialog_session.Session`):**
  - **Single-flight per owner:** Starting a second dialog while one is active returns `error.DialogBusy`. Starting one after `ownerClosed()` returns `error.OwnerClosed`.
  - **Monotonic tokens:** Each `begin*` increments a `u64` generation token. OS completion blocks or async handlers holding stale tokens are ignored.
  - **Exactly-once cancellation:** `Session.cancel` and `Session.ownerClosed` transition `active = .none` *before* invoking the callback, so Escape, Cancel, sheet dismissal, or closing the owning window delivers `.cancelled` at most once.
- **macOS sheets (`dialog_sheet.zig`):** `openSheet`, `saveSheet`, `promptSheet`, and `messageSheet` (the `dialog.message` alert, answered with a `MessageSheetResult`) attach an AppKit sheet to `Window.nswindow`, duplicate `Filter` groups into a request-owned arena for the sheet's lifetime, and hook `Window.teardown()` via `ownerClosed(win)` so closing the window dismisses the sheet and detaches late OS callbacks safely.

## Compound-Extension Filter Matching

Single-extension OS APIs such as `NSOpenPanel` `allowedContentTypes` (`UTType` from `pathExtension`) inspect only the final dot segment (`gz` rather than `tsv.gz`). nanoui normalizes compound matching across backends:

- **Shared helper (`dialog_types.matchesExtension` / `matchesFilter`):** Matches full case-insensitive suffixes after `.` (`"sample.tsv.gz"` and `"DATA.TSV.GZ"` match `"tsv.gz"`; `"notes.txt.gz"`, `"sample-tsv.gz"`, and `"sample.tsv.gz.txt"` do not). Empty extension lists match all files.
- **macOS (`dialog_filters.zig`):** When any group includes a compound suffix (`std.mem.indexOfScalar(u8, ext, '.') != null`), the panel accessory installs an `NSOpenSavePanelDelegate` (`panel:shouldEnableURL:`) that keeps directories navigable and validates compound suffixes against `lastPathComponent` while still checking `UTType` conformance for single extensions.
- **Linux GTK (`linux/dialog.zig`):** Builds `GtkFileFilter` entries from `dialog_types.groups` using `dialog_types.gtkCaseInsensitivePattern` (e.g., `*.[tT][sS][vV].[gG][zZ]` and `"*"` for catch-all groups).
- **Windows (`windows/dialog.zig`):** Formats semicolon-delimited patterns (`*.tsv.gz;*.tar.gz`) via `dialog_types.windowsFilter` for `IFileOpenDialog` and `OPENFILENAMEW`.

## Secure Entry Prompts

`PromptOptions.secure = true` enforces defense-in-depth for secrets across both AppKit sheets/modals and native nanoui UI dialogs (`examples/gallery/dialogs.zig`):

1. **Masked rendering & accessibility redaction:** macOS uses `NSSecureTextField` (and native UI uses `ui.textField` with `.password = true`), which renders bullets, ignores pre-populated `initial` text, and excludes the raw secret from accessibility values (`accessibilityValue` / `ui.access.Element.value`).
2. **No secret logging or echo:** Status readouts record only redacted summaries (e.g. byte length) and never print or retain plaintext secrets.
3. **Explicit zeroing:** `dialog_session.wipe` (`std.crypto.secureZero`), `FinishPrompt`/`FinishPromptWiped`, `wipeField` on macOS, and `dialogs.State.wipePrompt` zero temporary and edit buffers immediately after delivery or cancellation.

## Gallery Recipes

Open the **Dialog** page in `examples/gallery` (`examples/gallery/dialogs.zig`) for runnable recipes covering open, save, multi-select, compound `.tsv.gz` filtering, cancellation, and the window-owned secure prompt.
