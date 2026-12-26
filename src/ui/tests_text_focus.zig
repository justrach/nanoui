//! One event's typing belongs to one text field, also when the focus moves
//! while the view is being built, and a field that is given the focus starts
//! clean: tested through `Tester`.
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

/// A field that comes and goes, as in a tab, and has the focus when it comes.
const Tab = struct {
    buf: ui.TextBuffer = .{},
    area: bool,
    shown: bool = true,
    fn view(s: *Tab, c: *ui.Context) void {
        ui.column(c, .{ .padding = .all(12), .width = .fill });
        defer ui.end(c);
        if (!s.shown) return;
        _ = if (s.area) ui.textArea(c, &s.buf, .{ .max_lines = 2 }) else ui.textField(c, &s.buf, .{});
    }
    fn leaveAndReturn(s: *Tab, t: *ui.Tester) void {
        s.shown = false;
        t.frame();
        s.shown = true;
        s.buf.focus();
    }
};

test "a field shown again with the focus has no draft from before" {
    for ([_]bool{ false, true }) |area| {
        var s: Tab = .{ .area = area };
        defer s.buf.deinit();
        var t: ui.Tester = undefined;
        try t.init(testing.allocator, .init(&s, Tab.view), .{});
        defer t.deinit();
        s.buf.focus();
        t.textOps(&.{.{ .set_marked = .{ .text = "AB", .sel_start = 2, .sel_len = 0 } }});
        try testing.expect(t.ctx.focused_text.?.marked != null);
        s.leaveAndReturn(&t);
        t.textOps(&.{.{ .insert = "x" }});
        try testing.expectEqualStrings("ABx", s.buf.text());
        try testing.expect(t.ctx.focused_text.?.marked == null);
    }
}

test "a textArea shown again with the focus scrolls to its caret" {
    var s: Tab = .{ .area = true };
    defer s.buf.deinit();
    s.buf.set("1\n2\n3\n4\n5\n6\n7\n8");
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Tab.view), .{});
    defer t.deinit();
    s.buf.focus();
    t.settle(0.1);
    const e = t.ctx.edits.getPtr(s.buf.last_id).?;
    const at_caret = e.scroll_y;
    try testing.expect(at_caret > 0);
    const r = t.ctx.rects.get(s.buf.last_id).?;
    for (0..20) |_| t.scroll(r.x + 20, r.y + r.h / 2, 40);
    for (0..20) |_| if (e.scroll_y >= at_caret) t.scroll(r.x + 20, r.y + r.h / 2, -40);
    try testing.expect(e.scroll_y < at_caret);
    s.leaveAndReturn(&t);
    t.settle(0.1);
    try testing.expectEqual(at_caret, t.ctx.edits.getPtr(s.buf.last_id).?.scroll_y);
}

test "the key of a shortcut or a button does not reach the field it focuses" {
    const Shortcut = @import("input.zig").Shortcut;
    const Composer = struct {
        buf: ui.TextBuffer = .{},
        area: bool,
        button: bool,
        sent: u32 = 0,
        fn view(s: *@This(), c: *ui.Context) void {
            ui.column(c, .{ .padding = .all(12), .gap = 8, .width = .fill });
            defer ui.end(c);
            const go = if (s.button)
                ui.button(c, "Write", .{ .focusable = true }).clicked
            else
                c.shortcut(.{ .key = Shortcut.enter }) or c.shortcut(.{ .key = Shortcut.escape });
            if (go) s.buf.focus();
            const r = if (s.area) ui.textArea(c, &s.buf, .{}) else ui.textField(c, &s.buf, .{});
            if (r.submitted) s.sent += 1;
        }
    };
    for ([_]bool{ false, true }) |area| for ([_]bool{ false, true }) |button| for ([_]bool{ false, true }) |escape| {
        if (button and escape) continue;
        var s: Composer = .{ .area = area, .button = button };
        defer s.buf.deinit();
        s.buf.set("half a draft");
        var t: ui.Tester = undefined;
        try t.init(testing.allocator, .init(&s, Composer.view), .{});
        defer t.deinit();
        t.frame();
        if (button) t.key(.tab);
        try testing.expect(t.ctx.focused_text == null);
        // The web sends a key as a shortcut and as a key, in one frame.
        t.ctx.input.shortcut = .{ .key = if (escape) Shortcut.escape else Shortcut.enter };
        t.key(if (escape) .escape else .enter);
        try testing.expectEqual(@as(u32, 0), s.sent);
        try testing.expectEqualStrings("half a draft", s.buf.text());
        try testing.expectEqual(s.buf.last_id, t.ctx.focus);
        // The next one is the field's.
        t.key(.enter);
        try testing.expectEqual(@as(u32, 1), s.sent);
    };
}
