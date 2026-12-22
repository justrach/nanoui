//! Range geometry for accessibility text ranges (`access_range.zig`): one
//! rectangle per visual line, checked against the fields' own selection ends.
const std = @import("std");
const ui = @import("ui.zig");
const types = @import("types.zig");
const tf = @import("textfield.zig");
const ar = @import("access_range.zig");
const testing = std.testing;

// Three words, each too wide to share a line with the next at 120 points.
const three = "aaaaaaaaaa bbbbbbbbbb cccccccccc";

const Field = struct {
    buf: ui.TextBuffer = .{},
    last: tf.Result = .{},
    kind: enum { area, multiline, single } = .area,
    fn view(s: *@This(), c: *ui.Context) void {
        const d = ui.div(c).column().sizeFull().p(10);
        defer d.end();
        s.last = switch (s.kind) {
            .area => ui.textArea(c, &s.buf, .{ .width = .{ .px = 120 }, .max_lines = 8 }),
            .multiline => ui.textField(c, &s.buf, .{ .width = .{ .px = 120 }, .multiline = true, .max_lines = 8 }),
            .single => ui.textField(c, &s.buf, .{ .width = .{ .px = 200 } }),
        };
    }
};

fn near(want: f32, got: f32) !void {
    try testing.expectApproxEqAbs(want, got, 0.01);
}

/// Selects [lo, hi) so the field reports its ends, the geometry to match.
fn selectEnds(t: *ui.Tester, s: *Field, lo: usize, hi: usize) [2]types.Rect {
    s.buf.want_selection = .{ lo, hi };
    t.settle(0.1);
    return t.ctx.focused_text.?.ends.?;
}

test "rangeRects gives a wrapped text area and multiline field one rect per visual line" {
    for ([_]@TypeOf(@as(Field, .{}).kind){ .area, .multiline }) |kind| {
        var s: Field = .{ .kind = kind };
        defer s.buf.deinit();
        s.buf.set(three);
        s.buf.focus();
        var t: ui.Tester = undefined;
        try t.init(testing.allocator, .init(&s, Field.view), .{ .width = 240, .height = 200 });
        defer t.deinit();
        t.settle(0.1);
        try testing.expectEqual(@as(usize, 3), s.last.lines);

        const lo: usize = 3;
        const hi: usize = three.len - 3;
        const ends = selectEnds(&t, &s, lo, hi);
        const id = s.buf.last_id;
        const lh = ends[0].h;
        var out: [8]types.Rect = undefined;
        try testing.expectEqual(@as(usize, 3), ar.rangeRects(&t.ctx, id, .{ .start = lo, .end = hi }, &out));
        // The first line from the range's start, the last to its end.
        try near(ends[0].x, out[0].x);
        try near(ends[0].y, out[0].y);
        try near(ends[1].x, out[2].x + out[2].w);
        try near(ends[1].y, out[2].y);
        for (out[0..3], 0..) |r, k| {
            try near(lh, r.h);
            try near(ends[0].y + @as(f32, @floatFromInt(k)) * lh, r.y);
            try testing.expect(r.w > 0);
        }
        // Whole lines start at the text's left edge, left of the range's start.
        try near(out[1].x, out[2].x);
        try testing.expect(out[1].x < out[0].x);
    }
}

test "rangeRects gives a range inside one line one rect from its start to its end" {
    for ([_]@TypeOf(@as(Field, .{}).kind){ .single, .multiline, .area }) |kind| {
        var s: Field = .{ .kind = kind };
        defer s.buf.deinit();
        // Kerned pairs at both ends ("A|V", "V|A"): measuring a prefix
        // instead of the line moves the ends with nanoui's own text.
        s.buf.set("WAVE AVATAR");
        s.buf.focus();
        var t: ui.Tester = undefined;
        try t.init(testing.allocator, .init(&s, Field.view), .{ .width = 240, .height = 200 });
        defer t.deinit();
        t.settle(0.1);
        const ends = selectEnds(&t, &s, 2, 7);
        var out: [4]types.Rect = undefined;
        try testing.expectEqual(@as(usize, 1), ar.rangeRects(&t.ctx, s.buf.last_id, .{ .start = 2, .end = 7 }, &out));
        try near(ends[0].x, out[0].x);
        try near(ends[1].x, out[0].x + out[0].w);
        try near(ends[0].y, out[0].y);
        try near(ends[0].h, out[0].h);
    }
}

test "rangeRects gives an empty range the caret's place" {
    var s: Field = .{};
    defer s.buf.deinit();
    s.buf.set(three);
    s.buf.focus();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Field.view), .{ .width = 240, .height = 200 });
    defer t.deinit();
    s.buf.want_caret = 5;
    t.settle(0.1);
    const f = t.ctx.focused_text.?;
    var out: [2]types.Rect = undefined;
    try testing.expectEqual(@as(usize, 1), ar.rangeRects(&t.ctx, f.id, .{ .start = 5, .end = 5 }, &out));
    try testing.expectEqual(f.caret_rect, out[0]);
    // Elsewhere: a caret-wide box, line-tall, where the caret would be.
    const ends = selectEnds(&t, &s, 11, 21);
    try testing.expectEqual(@as(usize, 1), ar.rangeRects(&t.ctx, f.id, .{ .start = 11, .end = 11 }, &out));
    try near(ends[0].x, out[0].x);
    try near(ends[0].y, out[0].y);
    try near(ends[0].h, out[0].h);
    try near(f.caret_rect.w, out[0].w);
}

test "rangeRects gives a range of only a newline the end of its line" {
    var s: Field = .{};
    defer s.buf.deinit();
    s.buf.set("ab\ncd");
    s.buf.focus();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Field.view), .{ .width = 240, .height = 200 });
    defer t.deinit();
    const ends = selectEnds(&t, &s, 0, 2);
    var out: [2]types.Rect = undefined;
    try testing.expectEqual(@as(usize, 1), ar.rangeRects(&t.ctx, s.buf.last_id, .{ .start = 2, .end = 3 }, &out));
    try near(ends[1].x, out[0].x);
    try near(ends[1].y, out[0].y);
    try near(ends[1].h, out[0].h);
}

test "rangeRects counts the lines out cannot hold and knows only the focused text" {
    var s: Field = .{};
    defer s.buf.deinit();
    s.buf.set(three);
    s.buf.focus();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Field.view), .{ .width = 240, .height = 200 });
    defer t.deinit();
    t.settle(0.1);
    const whole: ar.ByteRange = .{ .start = 0, .end = three.len };
    var all: [3]types.Rect = undefined;
    try testing.expectEqual(@as(usize, 3), ar.rangeRects(&t.ctx, s.buf.last_id, whole, &all));
    var one: [1]types.Rect = undefined;
    try testing.expectEqual(@as(usize, 3), ar.rangeRects(&t.ctx, s.buf.last_id, whole, &one));
    try testing.expectEqual(all[0], one[0]);
    try testing.expectEqual(@as(usize, 0), ar.rangeRects(&t.ctx, s.buf.last_id +% 1, whole, &all));
}

/// A custom editor: 10 points a byte, 5 bytes a line, 20 points a line.
const Editor = struct {
    text: []const u8 = "0123456789abcdefghij",
    answer: bool = true,

    fn rectForRange(ctx: ?*anyopaque, r: ar.ByteRange) ?ui.text_services.RangeRect {
        const ed: *Editor = @ptrCast(@alignCast(ctx.?));
        if (!ed.answer) return null;
        const row = r.start / 5;
        const end = @min(r.end, row * 5 + 5);
        const x0: f32 = @floatFromInt(r.start % 5 * 10);
        const w: f32 = @floatFromInt((end - r.start) * 10);
        return .{ .rect = .{ .x = 100 + x0, .y = 50 + @as(f32, @floatFromInt(row)) * 20, .w = w, .h = 20 }, .actual = .{ .start = r.start, .end = end } };
    }

    fn view(ed: *Editor, c: *ui.Context) void {
        const box = ui.div(c).w(100).h(80);
        defer box.end();
        const it = c.interact(box.index, .{ .focusable = true, .text = true });
        if (c.focus == 0) c.focus = it.id;
        if (c.focus != it.id) return;
        c.focused_text = .{
            .id = it.id,
            .text = ed.text,
            .caret = 0,
            .anchor = 0,
            .marked = null,
            .caret_rect = .{ .x = 100, .y = 50, .w = 2, .h = 20 },
            .services = .{ .ctx = ed, .rect_for_range = rectForRange },
        };
    }
};

test "rangeRects asks a custom editor's rect_for_range once per line" {
    var ed: Editor = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&ed, Editor.view), .{ .width = 240, .height = 200 });
    defer t.deinit();
    t.settle(0.1);
    const id = t.ctx.focused_text.?.id;
    var out: [4]types.Rect = undefined;
    try testing.expectEqual(@as(usize, 3), ar.rangeRects(&t.ctx, id, .{ .start = 2, .end = 13 }, &out));
    try testing.expectEqual(types.Rect{ .x = 120, .y = 50, .w = 30, .h = 20 }, out[0]);
    try testing.expectEqual(types.Rect{ .x = 100, .y = 70, .w = 50, .h = 20 }, out[1]);
    try testing.expectEqual(types.Rect{ .x = 100, .y = 90, .w = 30, .h = 20 }, out[2]);
    // Without an answer: the caret, as the frame reported it.
    ed.answer = false;
    try testing.expectEqual(@as(usize, 1), ar.rangeRects(&t.ctx, id, .{ .start = 2, .end = 13 }, &out));
    try testing.expectEqual(types.Rect{ .x = 100, .y = 50, .w = 2, .h = 20 }, out[0]);
}

test "clip keeps the parts of rects inside the element and drops lines scrolled out" {
    var rects = [_]types.Rect{
        .{ .x = 0, .y = -20, .w = 50, .h = 20 },
        .{ .x = 5, .y = 0, .w = 200, .h = 20 },
        .{ .x = 30, .y = 20, .w = 0, .h = 20 },
        .{ .x = 0, .y = 40, .w = 50, .h = 20 },
    };
    const n = ar.clip(&rects, .{ .x = 10, .y = 0, .w = 100, .h = 40 });
    try testing.expectEqual(@as(usize, 2), n);
    try testing.expectEqual(types.Rect{ .x = 10, .y = 0, .w = 100, .h = 20 }, rects[0]);
    try testing.expectEqual(types.Rect{ .x = 30, .y = 20, .w = 0, .h = 20 }, rects[1]);
}

// Twenty short lines, one per row: "l00\nl01\n…".
const twenty = blk: {
    var s: [20 * 4 - 1]u8 = undefined;
    for (0..20) |k| {
        s[k * 4] = 'l';
        s[k * 4 + 1] = '0' + k / 10;
        s[k * 4 + 2] = '0' + k % 10;
        if (k < 19) s[k * 4 + 3] = '\n';
    }
    const out = s;
    break :blk &out;
};

/// Line `k` of `twenty`, without its newline.
fn lineRange(k: usize) ar.ByteRange {
    return .{ .start = k * 4, .end = k * 4 + 3 };
}

/// A long text area (or multiline field) four lines tall, scrolled to its top.
const Long = struct {
    buf: ui.TextBuffer = .{},
    id: u64 = 0,
    multiline: bool = false,
    fn view(s: *@This(), c: *ui.Context) void {
        const d = ui.div(c).column().sizeFull().p(10);
        defer d.end();
        if (s.multiline) {
            _ = ui.textField(c, &s.buf, .{ .width = .{ .px = 120 }, .multiline = true, .max_lines = 4 });
        } else _ = ui.textArea(c, &s.buf, .{ .width = .{ .px = 120 }, .max_lines = 4 });
        s.id = s.buf.last_id;
    }
};

/// The first rect of `range` in the focused field.
fn firstRect(t: *ui.Tester, range: ar.ByteRange) types.Rect {
    var out: [4]types.Rect = undefined;
    std.debug.assert(ar.rangeRects(&t.ctx, t.ctx.focused_text.?.id, range, &out) >= 1);
    return out[0];
}

test "a reveal request scrolls a long text area so the range is at its top or bottom" {
    for ([_]bool{ false, true }) |multiline| {
        var s: Long = .{ .multiline = multiline };
        defer s.buf.deinit();
        s.buf.set(twenty);
        s.buf.focus();
        s.buf.want_caret = 0;
        var t: ui.Tester = undefined;
        try t.init(testing.allocator, .init(&s, Long.view), .{ .width = 240, .height = 300 });
        defer t.deinit();
        t.settle(0.1);
        // Scrolled to the top: line 0 on the first row, line 15 far below.
        const top = firstRect(&t, lineRange(0));
        const lh = top.h;
        try testing.expect(firstRect(&t, lineRange(15)).y >= top.y + 4 * lh);

        // As UI Automation's ScrollIntoView(TRUE): line 15 on the first row.
        t.ctx.a11yRevealText(s.id, lineRange(15), .top);
        t.frame();
        try near(top.y, firstRect(&t, lineRange(15)).y);
        // Its scroll stays when nothing asks again.
        t.frame();
        try near(top.y, firstRect(&t, lineRange(15)).y);

        // ScrollIntoView(FALSE): line 8 on the last row.
        t.ctx.a11yRevealText(s.id, lineRange(8), .bottom);
        t.frame();
        try near(top.y + 3 * lh, firstRect(&t, lineRange(8)).y);
        // A range more lines than the view keeps its first line in view.
        t.ctx.a11yRevealText(s.id, .{ .start = lineRange(10).start, .end = lineRange(17).end }, .bottom);
        t.frame();
        try near(top.y, firstRect(&t, lineRange(10)).y);
    }
}

test "a reveal request for a range already in view does not scroll" {
    var s: Long = .{};
    defer s.buf.deinit();
    s.buf.set(twenty);
    s.buf.focus();
    s.buf.want_caret = 0;
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Long.view), .{ .width = 240, .height = 300 });
    defer t.deinit();
    t.settle(0.1);
    const before = firstRect(&t, lineRange(2));
    for ([_]@TypeOf(@as(ui.TextReveal, undefined).edge){ .top, .bottom }) |edge| {
        t.ctx.a11yRevealText(s.id, lineRange(2), edge);
        t.frame();
        try testing.expectEqual(before, firstRect(&t, lineRange(2)));
    }
    // Another element's request is not this one's.
    t.ctx.a11yRevealText(s.id +% 1, lineRange(15), .top);
    t.frame();
    try testing.expectEqual(before, firstRect(&t, lineRange(2)));
}

test "a reveal request scrolls a text area that is not focused" {
    var s: Long = .{};
    defer s.buf.deinit();
    s.buf.set(twenty);
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Long.view), .{ .width = 240, .height = 300 });
    defer t.deinit();
    t.settle(0.1);
    try testing.expect(t.ctx.focused_text == null);
    try testing.expectEqual(@as(f32, 0), t.ctx.scroll.get(s.id) orelse 0);
    t.ctx.a11yRevealText(s.id, lineRange(15), .top);
    t.frame();
    const at15 = t.ctx.scroll.get(s.id) orelse 0;
    try testing.expect(at15 > 0);
    // The last line can only come to the fourth row: sixteen lines past.
    t.ctx.a11yRevealText(s.id, lineRange(19), .top);
    t.frame();
    const at19 = t.ctx.scroll.get(s.id) orelse 0;
    try near(at15 / 15, at19 / 16);
    try testing.expect(t.ctx.focused_text == null);
}

test "revealOffset leaves a shown range and puts a hidden one at the asked edge" {
    // A view 40 tall at 100: [100, 140) shown.
    try testing.expectEqual(@as(f32, 100), ar.revealOffset(100, 40, 110, 130, .top));
    try testing.expectEqual(@as(f32, 100), ar.revealOffset(100, 40, 100, 140, .bottom));
    try testing.expectEqual(@as(f32, 200), ar.revealOffset(100, 40, 200, 210, .top));
    try testing.expectEqual(@as(f32, 170), ar.revealOffset(100, 40, 200, 210, .bottom));
    try testing.expectEqual(@as(f32, 30), ar.revealOffset(100, 40, 60, 70, .bottom));
    // Taller than the view: its start stays in view.
    try testing.expectEqual(@as(f32, 200), ar.revealOffset(100, 40, 200, 300, .bottom));
    // Partly shown: as hidden.
    try testing.expectEqual(@as(f32, 130), ar.revealOffset(100, 40, 130, 150, .top));
}
