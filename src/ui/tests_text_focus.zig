//! One event's typing belongs to one text field, also when the focus moves
//! while the view is being built: tested through `Tester`.
const std = @import("std");
const ui = @import("ui.zig");
const testing = std.testing;

/// `a` hands the keyboard to `b`, built after it in the same pass, once
/// typed into: through `TextBuffer.focus`, or `focusNext`.
const Handoff = struct {
    a: ui.TextBuffer = .{},
    b: ui.TextBuffer = .{},
    area: bool,
    by_id: bool,
    sent: u32 = 0,
    fn field(s: *Handoff, c: *ui.Context, buf: *ui.TextBuffer) @import("textfield.zig").Result {
        return if (s.area) ui.textArea(c, buf, .{}) else ui.textField(c, buf, .{});
    }
    fn view(s: *Handoff, c: *ui.Context) void {
        ui.column(c, .{ .padding = .all(12), .gap = 8, .width = .fill });
        defer ui.end(c);
        const from = s.field(c, &s.a);
        if (from.changed or from.submitted) if (s.by_id) c.focusNext(false) else s.b.focus();
        if (s.field(c, &s.b).submitted) s.sent += 1;
    }
};

/// One event into `a` must read `want_a` there and leave `b` as it was,
/// focused; the event after it is `b`'s alone.
fn expectHandoff(event: union(enum) { chars: []const u8, op: ui.TextOp, key: @import("input.zig").Key }, want_a: []const u8) !void {
    for ([_]bool{ false, true }) |area| for ([_]bool{ false, true }) |by_id| {
        var s: Handoff = .{ .area = area, .by_id = by_id };
        defer s.a.deinit();
        defer s.b.deinit();
        s.a.set("one");
        s.b.set("two");
        s.a.focus();
        var t: ui.Tester = undefined;
        try t.init(testing.allocator, .init(&s, Handoff.view), .{});
        defer t.deinit();
        t.frame();
        switch (event) {
            .chars => |chars| t.typeText(chars),
            .op => |op| t.textOps(&.{op}),
            .key => |key| t.key(key),
        }
        try testing.expectEqualStrings(want_a, s.a.text());
        try testing.expectEqualStrings("two", s.b.text());
        try testing.expectEqual(@as(u32, 0), s.sent);
        try testing.expectEqual(s.b.last_id, t.ctx.focus);
        t.typeText("3");
        t.textOps(&.{.{ .insert = "4" }});
        t.key(.backspace);
        try testing.expectEqualStrings(want_a, s.a.text());
        try testing.expectEqualStrings("two3", s.b.text());
    };
}

test "typed text goes to one field when it moves the focus" {
    try expectHandoff(.{ .chars = "2" }, "one2");
}

test "text operations go to one field when they move the focus" {
    try expectHandoff(.{ .op = .{ .insert = "2" } }, "one2");
    try expectHandoff(.{ .op = .{ .command = .delete_backward } }, "on");
    try expectHandoff(.{ .op = .{ .command = .insert_newline } }, "one");
}

test "a key goes to one field when it moves the focus" {
    try expectHandoff(.{ .key = .backspace }, "on");
    try expectHandoff(.{ .key = .enter }, "one");
}

test "a field focused before any other took the keys gets the same frame's text" {
    var s: Handoff = .{ .area = false, .by_id = false };
    defer s.a.deinit();
    defer s.b.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Handoff.view), .{});
    defer t.deinit();
    s.b.focus();
    t.typeText("x");
    try testing.expectEqualStrings("x", s.b.text());
    try testing.expectEqualStrings("", s.a.text());
}
