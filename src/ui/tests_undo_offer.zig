//! A view's own Undo and Redo (`Context.offerUndo`): opted into each frame,
//! read by the Edit menu from the last finished frame, chosen as the view's
//! ⌘Z and ⇧⌘Z, and second to a focused text field's history. A view that
//! doesn't offer keeps the items as they always were: enabled and plain.
const std = @import("std");
const ui = @import("ui.zig");
const testing = std.testing;

/// Panels moved one step at a time, with an undo history of the moves.
const Panels = struct {
    buf: ui.TextBuffer = .{},
    field: bool = false,
    offering: bool = true,
    /// Offer Undo without naming the step.
    plain: bool = false,
    /// A custom editor's focused text, without nanoui's edit history.
    custom: bool = false,
    /// Moves that can be undone, and undone moves that can be redone.
    done: u32 = 0,
    undone: u32 = 0,
    /// How often the view's own Undo and Redo ran.
    undos: u32 = 0,
    redos: u32 = 0,
    /// What `undoItem` said while this frame was being built.
    seen: [32]u8 = undefined,
    seen_len: usize = 0,

    fn view(s: *Panels, c: *ui.Context) void {
        const mid = c.undoItem(.undo).name;
        s.seen_len = @min(mid.len, s.seen.len);
        @memcpy(s.seen[0..s.seen_len], mid[0..s.seen_len]);
        ui.column(c, .{ .padding = .all(12) });
        defer ui.end(c);
        // Fields first: a focused one takes ⌘Z before the view does.
        if (s.field) _ = ui.textField(c, &s.buf, .{ .placeholder = "Name" });
        if (s.custom) c.focused_text = .{ .id = 0xC0FFEE, .text = "", .caret = 0, .anchor = 0, .marked = null, .caret_rect = .{ .x = 0, .y = 0, .w = 1, .h = 16 } };
        if (s.offering) c.offerUndo(.{
            .undo = if (s.done == 0) null else if (s.plain) "" else c.print("Move Panel {d}", .{s.done}),
            .redo = if (s.undone > 0) "Move Panel" else null,
        });
        if (c.shortcut(ui.undoShortcut(.undo))) {
            s.undos += 1;
            if (s.done > 0) {
                s.done -= 1;
                s.undone += 1;
            }
        }
        if (c.shortcut(ui.undoShortcut(.redo))) {
            s.redos += 1;
            if (s.undone > 0) {
                s.undone -= 1;
                s.done += 1;
            }
        }
    }
};

fn expectItem(t: *ui.Tester, step: ui.UndoStep, enabled: bool, name: []const u8) !void {
    const it = t.ctx.undoItem(step);
    try testing.expectEqual(enabled, it.enabled);
    try testing.expectEqualStrings(name, it.name);
}

test "a view that offers no Undo keeps both items enabled and plain, and gets ⌘Z" {
    var s: Panels = .{ .offering = false, .done = 1 };
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Panels.view), .{});
    defer t.deinit();
    try expectItem(&t, .undo, true, "");
    try expectItem(&t, .redo, true, "");
    try testing.expect(t.chooseUndo(.undo));
    try testing.expectEqual(@as(u32, 1), s.undos);
    try testing.expect(t.chooseUndo(.redo));
    try testing.expectEqual(@as(u32, 1), s.redos);
}

test "a view's Undo offer enables and names the Edit menu's Undo, and Redo alike" {
    var s: Panels = .{ .done = 2 };
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Panels.view), .{});
    defer t.deinit();
    try expectItem(&t, .undo, true, "Move Panel 2");
    try expectItem(&t, .redo, false, "");

    // Choosing Undo reaches the view as ⌘Z (Ctrl+Z without ⌘); the next
    // frame's offer is what the menu shows.
    try testing.expect(t.chooseUndo(.undo));
    try testing.expectEqual(@as(u32, 1), s.undos);
    try expectItem(&t, .undo, true, "Move Panel 1");
    try expectItem(&t, .redo, true, "Move Panel");

    // Redo is the same, as ⇧⌘Z.
    try testing.expect(t.chooseUndo(.redo));
    try testing.expectEqual(@as(u32, 1), s.redos);
    try testing.expectEqual(@as(u32, 2), s.done);
    try expectItem(&t, .redo, false, "");

    // An empty name offers the plain item.
    s.plain = true;
    t.frame();
    try expectItem(&t, .undo, true, "");
}

test "an Undo offer of nulls disables both items" {
    var s: Panels = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Panels.view), .{});
    defer t.deinit();
    try expectItem(&t, .undo, false, "");
    try expectItem(&t, .redo, false, "");
}

test "an Undo offer not made again returns the items to enabled and plain" {
    var s: Panels = .{ .done = 1 };
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Panels.view), .{});
    defer t.deinit();
    try expectItem(&t, .undo, true, "Move Panel 1");
    try expectItem(&t, .redo, false, "");
    s.offering = false;
    t.frame();
    try expectItem(&t, .undo, true, "");
    try expectItem(&t, .redo, true, "");
    s.offering = true;
    t.frame();
    try expectItem(&t, .undo, true, "Move Panel 1");
}

test "an Undo offer outlives the frame's memory, and a frame being built reads the last one" {
    var s: Panels = .{ .done = 3 };
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Panels.view), .{});
    defer t.deinit();
    // A window that goes out of sight lets the frame's memory go
    // (`Surface.occlusionChanged`); the menu may still ask.
    _ = t.ctx.arena.reset(.{ .retain_with_limit = 64 * 1024 });
    _ = t.ctx.arena.reset(.free_all);
    try expectItem(&t, .undo, true, "Move Panel 3");
    // Mid-build, the item is the last finished frame's, not this one's.
    s.done = 2;
    t.frame();
    try testing.expectEqualStrings("Move Panel 3", s.seen[0..s.seen_len]);
    try expectItem(&t, .undo, true, "Move Panel 2");
}

test "a focused text field keeps Undo and Redo for its own history" {
    var s: Panels = .{ .field = true, .done = 1, .undone = 1 };
    defer s.buf.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Panels.view), .{});
    defer t.deinit();
    try t.clickText("Name");
    try testing.expect(t.ctx.focused_text != null);
    // Nothing typed yet: the field has nothing to undo, whatever the view offers.
    try expectItem(&t, .undo, false, "");
    try expectItem(&t, .redo, false, "");
    try testing.expect(!t.chooseUndo(.undo));

    t.typeText("Hi");
    try expectItem(&t, .undo, true, "");
    try expectItem(&t, .redo, false, "");
    // Undo from the menu is the field's step, not the view's.
    try testing.expect(t.chooseUndo(.undo));
    try testing.expectEqualStrings("", s.buf.text());
    try testing.expectEqual(@as(u32, 0), s.undos);
    try expectItem(&t, .redo, true, "");
    try testing.expect(t.chooseUndo(.redo));
    try testing.expectEqualStrings("Hi", s.buf.text());
    try testing.expectEqual(@as(u32, 0), s.redos);
    // And so is ⌘Z, offered as a shortcut (Linux, Windows, Android).
    try testing.expect(t.shortcut(ui.undoShortcut(.undo)));
    try testing.expectEqualStrings("", s.buf.text());
    try testing.expectEqual(@as(u32, 0), s.undos);

    // The field gone, the view's offer is back.
    s.field = false;
    t.frame();
    t.frame();
    try testing.expect(t.ctx.focused_text == null);
    try expectItem(&t, .undo, true, "Move Panel 1");
    try testing.expect(t.chooseUndo(.undo));
    try testing.expectEqual(@as(u32, 1), s.undos);
}

test "a custom editor's focused text without nanoui's history never greys Undo" {
    var s: Panels = .{ .custom = true, .offering = false, .done = 1 };
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Panels.view), .{});
    defer t.deinit();
    t.frame();
    try testing.expect(t.ctx.focused_text != null);
    // No offer: enabled and plain, and Undo goes to the editor as before.
    try expectItem(&t, .undo, true, "");
    try expectItem(&t, .redo, true, "");
    try testing.expect(!t.chooseUndo(.undo));
    try testing.expectEqual(@as(u32, 0), s.undos);
    // An offer decides, and Undo reaches the view as ⌘Z.
    s.offering = true;
    t.frame();
    try expectItem(&t, .undo, true, "Move Panel 1");
    try expectItem(&t, .redo, false, "");
    try testing.expect(t.chooseUndo(.undo));
    try testing.expectEqual(@as(u32, 1), s.undos);
}
