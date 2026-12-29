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

## Custom documents (`access.document`)

An editor that draws a long document itself (a manuscript, a notes page)
publishes it with `ui.access.document(c, index, spec)`:

- **Paragraphs** carry a stable `id` (survives inserts and reorders), UTF-8
  `text`, and a view-point `rect`. Document order is the slice order.
  All of them are published, and their text is copied each build: of a very
  long document, give the part around the view and the caret.
- **Selection** is an anchor and a caret, each a `(paragraph id, UTF-8 offset)`,
  and may span paragraphs.
- **`services`** is the existing `text_services.Callbacks` (`rect_for_range`,
  `index_for_point`) so geometry queries reuse the editor's own mapping.

`Describe` stays the element's role and name. `FocusedText` stays the IME
contract (one UTF-8 buffer). The document is a third publication, consumed
by hosts:

- **Android:** `Snapshot.documents` lists them. Paragraphs map to virtual
  nodes in the app's provider (nanoui ships no Java; see `docs/android.md`).
  `Action.set_selection` may name a `paragraph` id; that becomes
  `Input.a11y_select` for the editor's next frame.
- **Windows TextPattern** over a published document is not wired yet; range
  geometry (`access_range`) is already used for focused text.

Traversal (`character`, `word`, `line`, `paragraph`) is platform-free in
`src/ui/access_document.zig`.

A password editor's document is published empty: no paragraphs, no selection,
no geometry. Say it is one with `services.capabilities.password` (the
document's or the focused text's), `describe(.password = true)` on the box or
one around it, or `c.focused_password`; before or after `document`, as it is
settled once the view is built. `c.focused_password` is only known of the box
with the keyboard: an editor that publishes while unfocused needs one of the
others.

A scroll that would only shift the last scene builds the view while a document
is published, so its rectangles follow.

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
or the whole selection, not their characters' places.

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

### Text attributes

`access_range.attributes(c, element_id, name_buf)` gives how the focused
text is drawn (`TextAttributes`): the font's name, its size in view
points, its weight on CSS's scale (kept within 100 to 900), whether it is
italic, its color, and whether it is read-only. A field draws all its text
in one style, so these hold for every range of it.

- The style is `FocusedText.style`, with the color the text is drawn in
  set (the theme's text when the field names none). A password field
  publishes it too, though not its lines. A custom editor may publish its
  one style there; without it, it has no attributes.
- The font's name is the family the text system resolved for the style
  (`TextSystem.familyName`), not the family list asked for: what a font
  menu would show, and what a screen reader says.
- Read-only is `services.capabilities.editable` turned around. Built-in
  fields have no read-only or disabled state, so they are always editable.
- It returns null for an element that is not the focused text.

A custom editor that draws its text in more than one style tells its runs
through `services.style_run`: given a byte, the run in one style that holds
it, and that style. `access_range.runs(c, element_id, range)` walks a range
in those runs, cut to it (a field's whole range is one run), and
`access_range.attributesAt(c, element_id, offset, name_buf)` gives the
attributes at one byte. An answer that does not hold the byte asked about
is left for `FocusedText.style`.

**Windows (UI Automation):** `ITextRangeProvider::GetAttributeValue`
answers `UIA_FontNameAttributeId` (a BSTR), `UIA_FontSizeAttributeId` (in
typographic points: view points are 1/96 inch on Windows, so 14 is 10.5),
`UIA_FontWeightAttributeId`, `UIA_IsItalicAttributeId`,
`UIA_ForegroundColorAttributeId` (a COLORREF, 0x00BBGGRR) and
`UIA_IsReadOnlyAttributeId` (also true where the Value pattern is
read-only). A font attribute that differs between the range's runs is
`UiaGetReservedMixedAttributeValue`'s object. Any other attribute, and any
but read-only for text that is not focused, is
`UiaGetReservedNotSupportedValue`'s object. `FindAttribute` returns the
first run (or searching backward the last) where the attribute has the
value, adjacent runs that share it together, and no range when none has
it (nor for an empty range).

### Spelling

`access_range.spelling(c, element_id, range)` says how much of a range of
the focused text is misspelled, by its misspellings
(`FocusedText.misspellings`, none of a password's): `all`, `none`, or
`mixed` when part of it is. An empty range is misspelled inside a
misspelled word. `access_range.spellingRun(c, element_id, range, misspelled,
backward)` finds the first run of the range that is misspelled (or spelled
right), cut to the range; with `backward`, the last. Both are null for an
element that is not the focused text.

**Windows (UI Automation):** `UIA_AnnotationTypesAttributeId` is a list of
`AnnotationType_SpellingError` over misspelled text, an empty list over
text spelled right, and `UiaGetReservedMixedAttributeValue`'s object over
both. `FindAttribute` for it, with `AnnotationType_SpellingError` (alone or
in a list) or an empty list, returns that run, searching backward when
asked. Misspellings are annotated by type alone: `RangeFromAnnotation` has
no annotation element to take. Windows has no host spell checker of its own
yet: a built-in field's misspellings there come from a checker the app
sets (`Context.spell_check`), and a custom editor publishes its own.

### The caret

`access_range.caret(c, element_id)` gives where an element's caret is, a
byte of its text: the focused text's, or the one a field keeps
(`Context.edits`) while another has the focus; null when it has none.
`access_range.caretPosition(c, element_id)` gives where the focused text's
caret is on its visual line: `beginning_of_line`, `end_of_line`, or
`unknown` (neither, or text without lines: a password, a custom editor
that publishes none). Two visual lines share the byte where a line wraps;
`TextLines.caret_line` says which one the caret is drawn on (a text area's
End leaves it at the first line's end). Before the spaces a wrapped line
ends with (not drawn) is its end too. An empty line is its beginning.

**Windows (UI Automation):** the text pattern is `ITextProvider2` too
(`UIA_TextPattern2Id`, `IsTextPattern2Available`). `GetCaretRange` returns
an empty range at the caret, in UTF-16 units, with `isActive` true when
the field has the keyboard focus (as `HasKeyboardFocus`); a password's is
at its start. `GetSelection` already returns one empty range at the caret
when nothing is selected in the focused field; an unfocused field returns
none. `RangeFromAnnotation` fails with `E_INVALIDARG`: no element is an
annotation of the text. `UIA_CaretPositionAttributeId` is `caretPosition`'s and
`UIA_CaretBidiModeAttributeId` is `CaretBidiMode_LTR`, as nanoui's own text
lays every line out left to right; both only for the focused text.

## Scroll boxes (`access_scroll`)

`Context.a11yScroll(id, dir)` moves scroll box `id` a page left, right,
up or down, as VoiceOver's three-finger swipe, TalkBack's scroll actions
and UI Automation's ScrollPattern ask. A page is the box's inner length
less a strip of up to 40 points that stays in view. It reads the last
frame's layout and changes the offset at once, unlike the requests above
that wait for the next frame's input: true when the box moved, and the
host draws a frame; false when the box does not scroll that way or is at
that end, which the screen reader announces. The next layout clamps the
offset and redraws, and a page up stops a `follow_end` box following.

`Context.reveal(id)` scrolls every box around `id`, across and down, until
it is in view: what a host does when the screen reader's focus moves to
an element scrolled out of sight. SDL's D-pad focus uses it.

No host calls `a11yScroll` yet, and scroll boxes are not items in the
tree, so a screen reader cannot name one (`tools/platform_matrix.zig`).
