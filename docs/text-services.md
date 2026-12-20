# Native Text Services for Custom Text Views

Custom text editors (terminal buffers, rich documents, code views) that draw their
own text instead of using `ui.textField` or `ui.textArea` can opt into native
input methods, spell checking, autocorrection, the system context menu, Look Up,
AppKit Services, and Writing Tools through `ui.FocusedText` and
`ui.text_services`.

## 1. The Per-Frame Contract

Each frame while a custom editor holds keyboard focus (`it.focused`), publish a
snapshot on `c.focused_text`:

- `id`: focusable box id from `c.interact(..., .{ .focusable = true, .text = true })`.
- `text`: UTF-8 frame snapshot (`c.alloc().dupe(...)`).
- `anchor`, `caret`, `marked`: UTF-8 byte offsets within `text`.
- `caret_rect`: view-point caret rectangle (`h > 0`).
- `services`: `ui.text_services.Callbacks`:
  - `rect_for_range`: maps a requested UTF-8 `ByteRange` to a view-point `RangeRect`.
  - `index_for_point`: maps a view-point coordinate to a UTF-8 byte offset.
  - `revision`: monotonically incremented on every buffer mutation so late async
    edits against an older snapshot are rejected cleanly.
  - `capabilities`: `ui.text_services.Capabilities` (`editable`, `password`,
    `spelling`, `mark_spelling`, `autocorrect`, `lookup`, `services`, `writing_tools`).

Consume `c.input.opsFor(id)` every frame, including `TextOp.replace_range`. Use
`ui.text_services.applyToList` (or `validateReplacement`) to enforce revision,
range/UTF-8 boundary, and `expected_text` checks.

## 2. Slices

1. **Spelling, autocorrect & ranged replacements (`NSSpellChecker`, `TextOp.replace_range`)**:
   - `NSSpellChecker` identifies misspellings and offers guesses in the native
     context menu (`applySpellingSuggestion:`).
   - A `textField` or `textArea` with `.spelling = true` (off by default) has
     its misspelled words underlined while it has the keyboard. After a frame
     that changed the text, macOS checks it and fills `Context.spellings`;
     the field publishes those ranges on `FocusedText.misspellings` and draws
     squiggles from the same list, so sighted users and screen readers see
     the same words. Words an edit left alone keep theirs until the check.
   - At most 32 words are marked, and of a text over 16 KB, those near the
     caret when it last changed.
   - A custom editor calls `ui.text_spell.attach(c, &c.focused_text.?)` for the
     same (it sets `capabilities.mark_spelling`, without which its text isn't
     checked), or sets `FocusedText.misspellings` itself. A test hook, `Context.spell_check` (`ui.text_spell.wordList`), marks listed
     words without platform I/O.
   - `text_spell.presence` classifies a range as none/all/mixed for UI
     Automation's spelling annotation (wired once #519's access-range lands).
   - Accepted suggestions carry `.expected_revision` and `.expected_text` so
     stale actions do nothing.
2. **Context menu, Look Up & Services (`NSServicesMenuRequestor`)**:
   - `text_services.contextMenuSpec` resolves active selections or the clicked
     word (via `wordAt`) with stale-selection clamping.
   - macOS exposes `"Look Up \"<word>\""` (`showDefinitionForAttributedString:atPoint:`)
     and `validRequestorForSendType:returnType:`, `writeSelectionToPasteboard:types:`,
     and `readSelectionFromPasteboard:`.
3. **Writing Tools (`NSWritingToolsCoordinator`, macOS 15.2+)**:
   - Attaches dynamically via `objc.classOpt("NSWritingToolsCoordinator")` so
     older macOS versions keep running untouched.
   - `text_services.WritingToolsSession` tracks `context_id`, `scope_range`,
     `revision`, and focus identity, automatically calling `stopWritingTools`
     if focus leaves, the buffer changes externally, or focus moves to a
     password field.

## 3. Password Exclusions & Cross-Platform Behavior

- Setting `c.focused_password = true` or `capabilities.password = true` blocks
  `attributedSubstringForProposedRange:`, `characterIndexForPoint:`, spell
  checking, Look Up, Cut/Copy, `NSServicesMenuRequestor`, and sets
  `preferredBehavior = .none` (`-1`) on `NSWritingToolsCoordinator`.
  Password fields also publish no `FocusedText.misspellings` and draw no
  squiggles.
- All contract types, `Capabilities`, `ByteRange`, `validateReplacement`,
  `applyToList`, `contextMenuSpec`, and `WritingToolsSession` live in
  platform-free `src/ui/text_services.zig` and are tested on every target.
- See `examples/custom-editor/main.zig` (`zig build test-custom-editor`) for a
  runnable public custom editor fixture.
