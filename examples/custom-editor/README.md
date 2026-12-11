# Custom Editor & Native Text Services Fixture

Run `zig build run-custom-editor` or `zig build test-custom-editor` to exercise
a custom text view built only with public `nanoui` APIs alongside a password
field:

- Populates `Context.focused_text` with UTF-8 byte selection/caret geometry and
  `FocusedText.services` (`rect_for_range`, `index_for_point`, `revision`, and
  `Capabilities`).
- Consumes `TextOp.replace_range` with `.expected_revision` and `.expected_text`
  guards for Slice 1 (spelling/autocorrect), Slice 2 (context menu / Look Up /
  Services), and Slice 3 (Writing Tools).
- Places a stock `ui.textField(.password = true)` in the same window to verify
  password-field exclusions across spelling, Look Up, Services, and Writing
  Tools.
