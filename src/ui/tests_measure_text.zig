//! A text's and a symbol's size measured before layout (`ui.measureText`,
//! `ui.measureIcon`) is the size layout gives `ui.text` and `ui.icon`.
const std = @import("std");
const testing = std.testing;
const ui = @import("ui.zig");

const line = "Measured before it is laid out";
const para = "A paragraph long enough to wrap onto a few lines at this width, and then some more words";

const Page = struct {
    zoom: f32 = 1,
    snap: bool = false,
    one: ui.TextSize = undefined,
    wrapped: ui.TextSize = undefined,
    capped: ui.TextSize = undefined,
    star: ui.Size = undefined,
    missing: ui.Size = undefined,

    const plain: ui.TextStyle = .{ .size = 13 };
    const wrapping: ui.TextStyle = .{ .size = 13, .wrap = true };
    const two: ui.TextStyle = .{ .size = 13, .wrap = true, .max_lines = 2 };

    fn view(s: *Page, c: *ui.Context) void {
        c.setZoom(s.zoom);
        c.pixel_snap = s.snap;
        s.one = ui.measureText(c, line, plain, null);
        s.wrapped = ui.measureText(c, para, wrapping, 150);
        s.capped = ui.measureText(c, para, two, 150);
        s.star = ui.measureIcon(c, "star.fill", 16, .regular);
        s.missing = ui.measureIcon(c, "no.such.symbol", 16, .regular);
        const col = ui.div(c).column().itemsStart().gap(10).p(10);
        defer col.end();
        ui.text(c, line, plain);
        {
            const box = ui.div(c).column().itemsStart().w(150);
            defer box.end();
            ui.text(c, para, wrapping);
        }
        {
            const box = ui.div(c).column().itemsStart().w(150);
            defer box.end();
            ui.text(c, para ++ " ", two);
        }
        ui.icon(c, "star.fill", .{ .size = 16 });
        ui.icon(c, "no.such.symbol", .{ .size = 16 });
    }
};

/// The laid-out size of the `nth` box with this content tag.
fn laidOut(t: *ui.Tester, comptime tag: std.meta.Tag(@import("content.zig").Content), nth: usize) ui.Size {
    var n: usize = 0;
    for (t.ctx.nodes.items) |node| if (node.content == tag) {
        if (n == nth) {
            const r = t.ctx.rects.get(node.id).?;
            return .{ .w = r.w, .h = r.h };
        }
        n += 1;
    };
    unreachable;
}

test "a text and a symbol measure as layout sizes them: one line, wrapped, at most two lines, zoomed, snapped to pixels" {
    for ([_]f32{ 1, 1.5 }) |zoom| for ([_]bool{ false, true }) |snap| {
        var s: Page = .{ .zoom = zoom, .snap = snap };
        var t: ui.Tester = undefined;
        try t.init(testing.allocator, .init(&s, Page.view), .{ .width = 400, .height = 500 });
        defer t.deinit();
        t.frame();
        const one = laidOut(&t, .text, 0);
        try testing.expectEqual(one.w, s.one.w);
        try testing.expectEqual(one.h, s.one.h);
        try testing.expectEqual(@as(usize, 1), s.one.lines);
        const wrapped = laidOut(&t, .text, 1);
        try testing.expect(s.wrapped.lines > 2);
        // A wrapping box takes the room it is given; its widest line fits.
        try testing.expect(s.wrapped.w <= wrapped.w and s.wrapped.w > 100);
        try testing.expectEqual(wrapped.h, s.wrapped.h);
        try testing.expectEqual(@as(usize, 2), s.capped.lines);
        try testing.expectEqual(laidOut(&t, .text, 2).h, s.capped.h);
        try testing.expect(s.wrapped.line_height * 2 <= s.capped.h + 0.001);
        const star = laidOut(&t, .icon, 0);
        try testing.expectEqual(star.w, s.star.w);
        try testing.expectEqual(star.h, s.star.h);
        try testing.expectEqual(laidOut(&t, .icon, 1).w, s.missing.w);
        try testing.expectEqual(ui.Size{ .w = 16, .h = 16 }, s.missing);
    };
}

test "with no width, a wrapping text breaks only at its newlines" {
    const S = struct {
        m: ui.TextSize = undefined,
        fn view(s: *@This(), c: *ui.Context) void {
            s.m = ui.measureText(c, "one\ntwo\nthree", .{ .size = 13, .wrap = true }, null);
            ui.div(c).end();
        }
    };
    var s: S = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, S.view), .{});
    defer t.deinit();
    t.frame();
    try testing.expectEqual(@as(usize, 3), s.m.lines);
}
