# Use a provider with kit.picker

`kit.picker.draw` is the drawn overlay: the app holds a `Session` and a
provider whose `poll(revision, query)` returns an `Offer` (stable ids,
groups, match spans, enabled flags). The view owns the query field (with
IME), keyboard motion, empty / loading / error states, Escape and focus
return, and listbox / option roles. Ranking, search and running the
chosen action stay in `poll` and the `Event.activate` handler. A reply
whose revision is not the session's current request is dropped.

Call `draw` before overlays that also bind Escape (`kit.dialog`): the
card sits on a higher layer. Give each picker on screen its own
`Options.id` and layer. Widget tests live in `src/kit/picker_view_tests.zig`.

Use [Collection Picker](../examples/collection-picker/main.zig) for the
query field, focus return and result roles, and [Async Picker](../examples/picker-async/main.zig)
(`zig build run-picker-async`, `zig build test-picker-async`) for a runnable
example with loading, empty, error/retry, disabled rows, stale-revision
rejection, and IME composition guards. The [in-memory provider fixture](../src/kit/picker_tests.zig)
delivers independent replies in the order chosen by the test. It exercises
loading, empty and failed queries, Retry, disabled rows, and IME input.

## Own the query and its answers

When a committed query changes, give the request a new revision and copy
the query into storage the provider owns. Show Loading while it is
pending. A callback hands its revision and results to the view owner on
the UI thread. Accept the reply only if the picker is still open and the
revision matches the current request. On acceptance, take ownership of
its rows or copy any rows that the UI will keep. Release the previous
list when replacing it, and release a stale reply immediately. Never
retain a slice after returning its storage to the provider. After applying
an accepted reply, request a frame with the host window’s `redraw()` so an
idle view shows the new result.

A successful reply can show matches or No results. A failed reply can
show an error and offer Retry, which starts a new revision. Closing the
picker invalidates its outstanding revision and returns focus to the
trigger. Keep request lifetime and cancellation in the provider or
controller instead of storing callback state in the frame arena.

## Draw and activate results

- Give rows stable IDs. Use `reconcile` to keep the highlighted row when
  results are reordered, and `rowKey` to key a row with its ID and a
  stable list revision for that result set.
- Describe the result list as a listbox and describe each row as an
  option. Set the selected and enabled states from the current result.
  Activation requires a current reply and an enabled row.
- Use `Composition.begin` before drawing the query and
  `Composition.end` afterward. While input belongs to the text field,
  leave composition and editing keys with the field. Enter must not
  activate a stale row in the same frame that changes the query.
- Platform accessibility selection announcements (`AXSelectedRowsChanged`,
  iOS/Android announcements, UIA selection events) are deduplicated
  automatically in [accessibility.md](accessibility.md#picker-selection-announcements-and-semantics).
