# Focus and accessibility in native overlays

For a modal overlay drawn within a view, keep the active layer and the
previous focus in the view's state. Save the opening control's stable ID
before changing layers. Use `Context.focusNext(false)` immediately before
building the first focusable control in the new layer. If a background press
clears focus, use the same call to restore keyboard focus to the first
control of the active layer.

There are three independent parts to making the background inactive:

- Build the background visually but omit `Context.interact` for inactive
  controls. An interaction that only sets `.focusable = false` can still
  handle pointer clicks and clear the active layer's keyboard focus.
- Guard background action handlers and shortcuts, including accessibility
  actions. A scrim can also consume pointer input above the background.
- Hide background branches from the semantic tree with
  `ui.access.hide(c, index)`. Hiding them does not suppress input.

Consume Escape in the active layer before building its controls. Restore
`Context.focus` to the saved ID and set `Context.changed` when closing. Use
stable keys across frames. When overlays nest, save a focus ID per layer
and dismiss only the top layer. The underlying layer becomes interactive
and accessible again when the top layer closes.

The offscreen overlay test checks background clicks, Tab containment, semantic visibility, and
focus restoration for two layers. The collection picker shows a focused query
and a keyboard shortcut to close. Use the overlay test for background
interaction isolation.
