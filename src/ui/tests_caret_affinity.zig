//! A caret at a soft wrap: its byte ends one row and begins the next, so
//! End, Home, ↑/↓ and a click past a row's end say which row it is on.
const std = @import("std");
const testing = std.testing;
const ui = @import("ui.zig");

const Area = struct {
    buf: ui.TextBuffer = .{},
    fn view(s: *@This(), c: *ui.Context) void {
        _ = ui.textArea(c, &s.buf, .{ .width = .{ .px = 52 } });
    }
};

fn caretRect(t: *ui.Tester) ui.Rect {
    return t.ctx.focused_text.?.caret_rect;
}

fn caret(t: *ui.Tester) usize {
    return t.ctx.focused_text.?.caret;
}

/// The byte where the first row wraps.
fn firstWrap(t: *ui.Tester, s: []const u8) usize {
    const rows = t.ctx.text.wrap(s, .{ .size = 13 }, 52);
    std.debug.assert(rows.len > 2);
    return rows[1].start;
}

test "text area End at a soft wrap keeps the caret on its row, and Home and Down follow it" {
    // One word, broken mid-word: no space before the wrap to stop at.
    const text = "abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyz";
    var s: Area = .{};
    defer s.buf.deinit();
    s.buf.set(text);
    s.buf.focus();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Area.view), .{});
    defer t.deinit();
    t.settle(0.1);
    s.buf.want_caret = 0;
    t.settle(0.1);
    const top = caretRect(&t);
    const wrap = firstWrap(&t, text);

    t.key(.end);
    try testing.expectEqual(wrap, caret(&t));
    try testing.expectApproxEqAbs(top.y, caretRect(&t).y, 0.01);
    try testing.expect(caretRect(&t).x > top.x + 20);

    t.key(.home);
    try testing.expectEqual(@as(usize, 0), caret(&t));
    try testing.expectApproxEqAbs(top.y, caretRect(&t).y, 0.01);

    t.key(.end);
    const end_x = caretRect(&t).x;
    t.key(.down);
    try testing.expect(caret(&t) > wrap);
    try testing.expectApproxEqAbs(top.y + top.h, caretRect(&t).y, 0.01);
    try testing.expectApproxEqAbs(end_x, caretRect(&t).x, 6);
    t.key(.up);
    try testing.expectApproxEqAbs(top.y, caretRect(&t).y, 0.01);
}

test "text area click past a soft-wrapped row's end puts the caret at that row's end" {
    for ([_][]const u8{
        "abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyz",
        "aaaa bbbb cccc dddd eeee ffff gggg",
    }) |text| {
        var s: Area = .{};
        defer s.buf.deinit();
        s.buf.set(text);
        s.buf.focus();
        var t: ui.Tester = undefined;
        try t.init(testing.allocator, .init(&s, Area.view), .{});
        defer t.deinit();
        t.settle(0.1);
        s.buf.want_caret = 0;
        t.settle(0.1);
        const top = caretRect(&t);
        const wrap = firstWrap(&t, text);
        // Past the first row's last glyph, inside the area.
        t.click(top.x + 51, top.y + top.h / 2);
        t.settle(0.1);
        try testing.expect(caret(&t) <= wrap);
        try testing.expect(caret(&t) > 0);
        try testing.expectApproxEqAbs(top.y, caretRect(&t).y, 0.01);
        // Down from there keeps the column on the next row.
        const x = caretRect(&t).x;
        t.key(.down);
        try testing.expectApproxEqAbs(top.y + top.h, caretRect(&t).y, 0.01);
        try testing.expectApproxEqAbs(x, caretRect(&t).x, 8);
        // A drag that ends past that row's end selects to it, and its caret stays there.
        t.drag(top.x + 1, top.y + top.h / 2, top.x + 51, top.y + top.h / 2);
        try testing.expectEqual(wrap, caret(&t));
        try testing.expectApproxEqAbs(top.y, caretRect(&t).y, 0.01);
    }
}
