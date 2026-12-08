# Focus and accessibility in native overlays

For a modal overlay drawn within a view, keep the active layer and the
previous focus in the view's state. Save the opening control's stable ID
before changing layers. Use `Context.focusNext(false)` immediately before
building the first focusable control in the new layer.

There are three independent parts to making the background inactive:

- Leave its controls out of the Tab order with
  `Context.interact(index, .{ .focusable = false })`.
- Guard pointer and accessibility action handlers against inactivity. A
  non-focusable control can still receive a click. A scrim can also consume
  pointer input before it reaches the background.
- Hide background branches from the semantic tree with
  `ui.access.hide(c, index)`. Hiding them does not suppress input.

Consume Escape in the active layer before building its controls. Restore
`Context.focus` to the saved ID and set `Context.changed` when closing. Use
stable keys across frames. When overlays nest, save a focus ID per layer
and dismiss only the top layer. The underlying layer becomes interactive
and accessible again when the top layer closes.

The offscreen overlay test checks Tab containment, semantic visibility and
focus restoration for two layers. The collection picker shows the same
pattern in an example with a focused query and a keyboard shortcut to close.
