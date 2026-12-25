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

const Mixed = struct {
    buf: ui.TextBuffer = .{},
    area: bool,
    multiline: bool = false,

    fn view(s: *@This(), c: *ui.Context) void {
        if (s.area) {
            _ = ui.textArea(c, &s.buf, .{ .width = .{ .px = 240 } });
        } else {
            _ = ui.textField(c, &s.buf, .{ .width = .{ .px = 240 }, .multiline = s.multiline });
        }
    }
};

test "RTL arrows cross hard and soft breaks without reversing or bouncing" {
    if (@import("build_options").portable) return error.SkipZigTest;
    const letters = "אבגדהוזחטיכלמנסעפצקרשת";
    for ([_]bool{ false, true }) |area| {
        var s: Mixed = .{ .area = area, .multiline = true };
        defer s.buf.deinit();
        s.buf.set("אבג\n" ++ letters ++ letters ++ letters ++ letters);
        s.buf.focus();
        var t: ui.Tester = undefined;
        try t.init(testing.allocator, .init(&s, Mixed.view), .{});
        defer t.deinit();
        t.settle(0.1);
        if (!@import("text_visual.zig").hasRtl(t.text.layout(letters, .{}).glyphs)) return error.NoRtlRun;
        const rows = t.ctx.focused_text.?.lines.?.lines;
        try testing.expect(rows.len >= 3);
        const wrap = rows[2].start;
        s.buf.want_caret = 0;
        t.settle(0.1);
        t.key(.right);
        try testing.expectEqual(0, caret(&t));
        for ([_]usize{ 2, 4, 6, 7, 9 }) |at| {
            t.key(.left);
            try testing.expectEqual(at, caret(&t));
        }
        t.textOps(&.{ .{ .command = .select_right }, .{ .command = .select_right } });
        try testing.expectEqual(9, t.ctx.focused_text.?.anchor);
        try testing.expectEqual(6, caret(&t));

        s.buf.want_caret = wrap - 2;
        t.settle(0.1);
        t.key(.left);
        try testing.expectEqual(wrap, caret(&t));
        try testing.expectEqual(1, t.ctx.focused_text.?.lines.?.caret_line);
        t.key(.left);
        try testing.expectEqual(wrap + 2, caret(&t));
        try testing.expectEqual(2, t.ctx.focused_text.?.lines.?.caret_line);
        t.key(.right);
        try testing.expectEqual(wrap, caret(&t));
        try testing.expectEqual(2, t.ctx.focused_text.?.lines.?.caret_line);
        t.key(.right);
        try testing.expectEqual(wrap - 2, caret(&t));
    }
}

test "visual bidi arrows preserve byte order, split selection and pointer affinity" {
    const Shared = @import("tester_shared.zig").Shared;
    var dw: Shared = undefined;
    const windows = @import("dwrite.zig").enabled;
    if (windows) dw = .{ .gpa = testing.allocator, .renderer = {}, .text = .init(testing.allocator, .directwrite) };
    defer if (windows) dw.deinit();
    for ([_]bool{ false, true }) |area| {
        var s: Mixed = .{ .area = area };
        defer s.buf.deinit();
        const sample = "abc אבג def";
        s.buf.set(sample);
        s.buf.focus();
        var t: ui.Tester = undefined;
        try t.init(testing.allocator, .init(&s, Mixed.view), .{ .shared = if (windows) &dw else null });
        defer t.deinit();
        t.settle(0.1);
        if (!@import("text_visual.zig").hasRtl(t.text.layout(sample, .{}).glyphs)) {
            if (windows or !@import("text.zig").portable) return error.NoRtlRun;
            return error.SkipZigTest;
        }
        s.buf.want_caret = 3;
        t.settle(0.1);
        var x = caretRect(&t).x;
        var left: f32 = 0;
        for ([_]usize{ 4, 8, 6, 4, 11 }) |at| {
            t.key(.right);
            try testing.expectEqual(at, caret(&t));
            try testing.expect(caretRect(&t).x > x);
            x = caretRect(&t).x;
            if (at == 4 and left == 0) left = x;
        }
        for ([_]usize{ 10, 6, 8, 10, 3 }) |at| {
            t.key(.left);
            try testing.expectEqual(at, caret(&t));
            try testing.expect(caretRect(&t).x < x);
            x = caretRect(&t).x;
        }
        t.click(left - 0.6, caretRect(&t).y + caretRect(&t).h / 2);
        t.settle(0.1);
        try testing.expectApproxEqAbs(left, caretRect(&t).x, 0.8);
        t.textOps(&.{ .{ .select = .{ .anchor = 3, .caret = 3 } }, .{ .command = .select_right }, .{ .command = .select_right } });
        const f = t.ctx.focused_text.?;
        try testing.expectEqual(@as(usize, 3), f.anchor);
        try testing.expectEqual(@as(usize, 8), f.caret);
        var rects: [8]ui.Rect = undefined;
        const access = @import("access_range.zig");
        const n = access.rangeRects(&t.ctx, f.id, .{ .start = f.anchor, .end = f.caret }, &rects);
        try testing.expect(n >= 2 and rects[0].x + rects[0].w < rects[1].x);
        t.textOps(&.{.{ .command = .copy }});
        try testing.expectEqualStrings(" אב", t.clipboard.items);
    }
}

test "bidi fallback separates selected clusters and preserves a font's ligature caret" {
    const visual = @import("text_visual.zig");
    const Glyph = @import("text_layout.zig").Glyph;
    // fiאב. The mark's drawing offset is unrelated to its zero advance.
    const glyphs = [_]Glyph{
        .{ .font = 0, .glyph = 1, .index = 0, .cluster_end = 2, .x = 0, .y = 0, .advance = 13 },
        .{ .font = 1, .glyph = 2, .index = 4, .cluster_end = 6, .x = 13, .y = 0, .advance = 7, .rtl = true },
        .{ .font = 1, .glyph = 3, .index = 4, .cluster_end = 6, .x = 12, .y = 3, .advance = 0, .rtl = true },
        .{ .font = 1, .glyph = 4, .index = 2, .cluster_end = 4, .x = 20, .y = 0, .advance = 9, .rtl = true },
    };
    const seam = visual.edges(&glyphs, 2);
    try testing.expectEqual(@as(f32, 13), seam.x(true).?);
    try testing.expectEqual(@as(f32, 29), seam.x(false).?);
    var segments = visual.Segments.init(&glyphs, 1, 4);
    segments.from = 7;
    try testing.expectEqual([2]f32{ 7, 13 }, segments.next().?);
    try testing.expectEqual([2]f32{ 20, 29 }, segments.next().?);
    try testing.expect(segments.next() == null);
}
