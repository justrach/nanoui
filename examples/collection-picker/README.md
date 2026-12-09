# Collection picker accessibility fixture

Run `zig build run-collection-picker` and open **Choose collection**. Press
Down twice to highlight **Design references**, then type `i`. The filtered
list has three options. The query keeps focus and **Design references**
remains the selected option. Enter chooses it and restores focus to
**Choose collection**. Escape restores focus without making a choice.

With the platform screen reader running, verify the selected option,
its position and the number of results. Press Down once and listen for a
single announcement of the new option. Repeat on each backend with a native
provider. The offscreen test verifies selection, active-descendant metadata,
and focus restoration. It does not record screen-reader speech.
