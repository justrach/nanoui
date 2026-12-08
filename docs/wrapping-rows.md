# Wrapping rows

Add `.wrapRows(row_gap)` to a NanoUI row to wrap its children at the
available width. The existing `.gap()` controls the space between items
on the same line.

```zig
const actions = ui.div(c).row().wFull().gap(8).wrapRows(6);
defer actions.end();
_ = ui.button(c, "Copy", .{ .focusable = true });
_ = ui.button(c, "Export", .{ .focusable = true });
_ = ui.button(c, "Share", .{ .focusable = true });
```

Items keep source order and tab order. Justification, cross-axis alignment
and growth apply per line. A fill-width child occupies its own line. A
fixed-width child wider than the row keeps its width on its own line.
Use clipping or a width constraint if the child needs to stay inside the
row. Horizontal scrolling uses the ordinary single-line layout.
