# Document input fixture

Use `zig build run-document-input` on a desktop or with the corresponding
mobile target. The document lays out two editable paragraphs and a
checkbox using the public view builder. The text areas use NanoUI's
native text input bridge, so the same fixture works with software
keyboards, hardware keyboards, and platform accessibility.

- Select the emoji in the first paragraph. Compose and commit a Japanese
  replacement. Check that the second paragraph retains its content.
- Start a second composition and leave the field. Check that marked text
  belongs only to the field where it was entered.
- Use Tab to move through the first paragraph, checkbox and second
  paragraph. With assistive technology, inspect their names in reading
  order and activate the checkbox once.
- Move the caret in each paragraph and select text around a wrap. Check
  that the native candidate window and selection handles follow the
  active paragraph.

An app that draws its own editor receives operations for its focused
element through `Context.input.opsFor`. It mirrors the text, selection,
marked range and caret rectangle through `Context.focused_text`. These
ranges are UTF-8 byte offsets within the reported text. Use
`selection_hit` when the visible hit target has a different ID. This
fixture uses stock text areas to exercise the shared bridge and leaves
editor-specific spelling, Look Up, Services and Writing Tools to
separate fixtures.
