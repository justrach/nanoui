# Accessibility semantics

NanoUI renders custom views directly on every platform and publishes an
explicit accessibility tree (`src/ui/access.zig`) for screen readers and
automation clients.

## Editable document ownership (`expose_controls`)

When a custom document editor renders inline controls (such as task
checkboxes, buttons, or nested lists) alongside editable text:

- Describe the editor box with `.role = .text_field`, `.label`, `.value`,
  and `.expose_controls = true`.
- The editor owns its plain text content (`text` / `value` / `FocusedText`).
  Plain non-interactive descendant `.text` nodes inside that subtree are
  omitted from the accessibility tree so assistive technologies do not
  announce body text twice.
- Explicitly described or interactive inline descendants (such as a task
  `checkbox`, `button`, or nested `listbox`) remain in reading order after
  the editor element and preserve single activation/toggle semantics.
- Setting `.password = true` overrides `.expose_controls`: the entire subtree
  remains sealed and the field's value and text responder are redacted.

## Picker selection announcements and semantics

Core picker state (`kit.picker`) stays platform-independent. Platform bridges
observe published `.listbox` and `.option` elements through
`src/ui/access_selection.zig`:

- Filtering revisions that rebuild `picker.rowKey` IDs while preserving the
  highlighted option emit zero duplicate announcements.
- Moving the active option (keyboard Up/Down or filtering fallback onto a
  different surviving row) produces one announcement (`"<label>, <pos> of <n>"`
  plus `", dimmed"` when disabled):
  - **macOS (`NSAccessibility`):** `AXList` exposes `AXRows`,
    `AXSelectedRows`, `AXSelectedChildren`, `AXIndex` on each `AXRow`,
    `AXLinkedUIElements` from the query field, `AXSelectedRowsChanged` /
    `AXSelectedChildrenChanged`, and a single VoiceOver announcement.
  - **iOS (`UIAccessibility`):** `UIAccessibilityContainerTypeList` holds
    options with selected traits and posts one
    `UIAccessibilityAnnouncementNotification` per selection transition.
  - **Android (`android.access`):** `Snapshot.announcement` and
    `Snapshot.selected_option` surface one deduplicated announcement per move
    to custom AccessibilityService hosts.
  - **Windows (UI Automation):** `List` (`ISelectionProvider`) and `ListItem`
    (`ISelectionItemProvider`, `PositionInSet`, `SizeOfSet`) raise
    `UIA_SelectionItem_ElementSelectedEventId` once per active move.
