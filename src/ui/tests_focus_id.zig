//! The keyboard given to a box by its id (`focusId`), read (`focusedId`),
//! and whether a box was a Tab stop (`wasFocusable`): what a box that
//! opens over the window and takes the keyboard needs to give it back.
const std = @import("std");
const testing = std.testing;
const ui = @import("ui.zig");

const Two = struct {
    a: ui.TextBuffer = .{},
    b: ui.TextBuffer = .{},
    show_a: bool = true,
    give: ?u64 = null,
    /// Given at the top of the view, before the fields are built, on a key.
    give_on_key: ?u64 = null,
    submitted: bool = false,

    fn view(s: *Two, c: *ui.Context) void {
        if (s.give_on_key) |id| if (c.input.key != null or c.input.chars.len > 0) {
            c.focusId(id);
            s.give_on_key = null;
        };
        ui.column(c, .{ .gap = 8, .padding = .all(8) });
        defer ui.end(c);
        // Keyed, so the second keeps its id when the first goes.
        if (s.show_a) {
            ui.key(c, "first");
            if (ui.textField(c, &s.a, .{ .placeholder = "First" }).submitted) s.submitted = true;
        }
        ui.key(c, "second");
        _ = ui.textField(c, &s.b, .{ .placeholder = "Second" });
        if (s.give) |id| {
            c.focusId(id);
            s.give = null;
        }
    }

    fn deinit(s: *Two) void {
        s.a.deinit();
        s.b.deinit();
    }
};

test "the keyboard is given back to the field that had it, which takes typing again" {
    var s: Two = .{};
    defer s.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Two.view), .{});
    defer t.deinit();
    t.frame();
    try t.clickText("First");
    const had = ui.focusedId(&t.ctx);
    try testing.expect(had != 0);
    try testing.expectEqual(s.a.last_id, had);
    try t.clickText("Second");
    try testing.expectEqual(s.b.last_id, t.ctx.focusedId());
    try testing.expect(t.ctx.wasFocusable(had));
    s.give = had;
    t.frame();
    try testing.expectEqual(had, t.ctx.focusedId());
    t.typeText("x");
    try testing.expectEqualStrings("x", s.a.text());
    try testing.expectEqualStrings("", s.b.text());
}

test "a field that has gone isn't a Tab stop, and the keyboard given to it goes to none" {
    var s: Two = .{};
    defer s.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Two.view), .{});
    defer t.deinit();
    t.frame();
    try t.clickText("First");
    const had = t.ctx.focusedId();
    try t.clickText("Second");
    s.show_a = false;
    t.frame();
    try testing.expect(!t.ctx.wasFocusable(had));
    try testing.expect(!t.ctx.wasFocusable(0));
    s.give = had;
    t.frame();
    try testing.expectEqual(@as(u64, 0), t.ctx.focusedId());
}

test "the keyboard given to none leaves a field that then takes no typing" {
    var s: Two = .{};
    defer s.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Two.view), .{});
    defer t.deinit();
    t.frame();
    try t.clickText("Second");
    s.give = 0;
    t.frame();
    try testing.expectEqual(@as(u64, 0), t.ctx.focusedId());
    t.typeText("y");
    try testing.expectEqualStrings("", s.b.text());
}

test "giving the keyboard by id leaves the focus ring as it was: shown after Tab, hidden after a click" {
    var s: Two = .{};
    defer s.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Two.view), .{});
    defer t.deinit();
    t.frame();
    t.key(.tab);
    try testing.expect(t.ctx.focus_indicated);
    s.give = s.b.last_id;
    t.frame();
    try testing.expectEqual(s.b.last_id, t.ctx.focusedId());
    try testing.expect(t.ctx.focus_indicated);
    try t.clickText("First");
    try testing.expect(!t.ctx.focus_indicated);
    s.give = s.b.last_id;
    t.frame();
    try testing.expectEqual(s.b.last_id, t.ctx.focusedId());
    try testing.expect(!t.ctx.focus_indicated);
}

test "the key that gives the keyboard to a field isn't the field's too" {
    var s: Two = .{};
    defer s.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Two.view), .{});
    defer t.deinit();
    t.frame();
    // Escape would make the field give the keyboard up, Return submit it.
    for ([_]@import("context.zig").Key{ .escape, .enter }) |k| {
        try t.clickText("Second");
        s.give_on_key = s.a.last_id;
        t.key(k);
        try testing.expectEqual(s.a.last_id, t.ctx.focusedId());
        try testing.expect(!s.submitted);
    }
    // A letter that goes to a field isn't typed in it.
    try t.clickText("Second");
    s.give_on_key = s.a.last_id;
    t.ctx.input.chars = "/";
    t.frame();
    try testing.expectEqual(s.a.last_id, t.ctx.focusedId());
    try testing.expectEqualStrings("", s.a.text());
    // The next key is its own.
    t.key(.enter);
    try testing.expect(s.submitted);
}
