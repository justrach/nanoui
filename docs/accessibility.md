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

## Text range geometry (`access_range`)

`src/ui/access_range.zig` answers where a range of an element's text is
drawn, without platform code: `rangeRects(c, element_id, range, out)` gives
one rectangle per visual line the UTF-8 byte range covers, in view points.

- Built-in text fields, multiline fields and text areas publish the lines
  they laid out and their style (`FocusedText.lines`, `FocusedText.style`),
  so a range over three wrapped lines is three rectangles, each from where
  the range starts on that line to where it ends. Their carets and
  selection ends are measured the same way, so the two agree.
- A custom editor answers through `FocusedText.services.rect_for_range`,
  the callback it already publishes for text services: each answer's
  `actual` range ends at its line, and the next question starts there.
- An empty range is the caret's place at that offset (the caret's own
  rectangle when it is at the caret).
- The caller's `out` bounds the work. `rangeRects` writes the first
  `out.len` rectangles and returns how many there are, so a caller can ask
  again with room. It returns 0 for an element that is not the focused
  text: only the focused text keeps its layout between frames.

**Windows (UI Automation):** `ITextRangeProvider::GetBoundingRectangles`
returns these rectangles in screen pixels, cut to the element's visible box
(lines scrolled out of view are left out). For an element that is not
focused it returns the element's bounds. Password fields report the caret
or the whole selection, not their characters' places. Still to come on
Windows: text attributes (`GetAttributeValue`, `FindAttribute`), the caret
range and spelling-error annotations.

### Scrolling a range into view

`Context.a11yRevealText(id, range, edge)` asks the text area or multiline
text field with box id `id` to scroll its own lines on the next frame so
the byte range shows: its first line at the view's top (`.top`), or its
last line at the bottom (`.bottom`), keeping the first line in view when
the range is taller than the view. A range already wholly in view does not
scroll, and the request is spent with the frame (`Input.a11y_reveal`, an
edge like `a11y_step`). It works whether or not the text is focused. It
does not scroll the boxes around the text, nor a one-line field sideways.

**Windows (UI Automation):** `ITextRangeProvider::ScrollIntoView(alignToTop)`
posts the request to the window's thread, as `Select` does, with
`alignToTop` as `.top` and `FALSE` as `.bottom`.
