//! A selection set from outside a field (`TextOp.select`): iOS's text
//! input sets it, then replaces it, for autocorrect and dictation.
const std = @import("std");
const testing = std.testing;
const ui = @import("ui.zig");

const Field = struct {
    buf: ui.TextBuffer = .{},
    fn view(s: *Field, c: *ui.Context) void {
        ui.column(c, .{ .padding = .all(20) });
        defer ui.end(c);
        _ = ui.textField(c, &s.buf, .{ .placeholder = "Type", .width = .{ .px = 200 } });
    }
};

test "a selection set from outside is replaced by what is typed next" {
    var s: Field = .{};
    defer s.buf.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Field.view), .{});
    defer t.deinit();
    try t.clickText("Type");
    t.textOps(&.{.{ .insert = "teh cat" }});
    // Autocorrect: select "teh", then type its correction over it.
    t.textOps(&.{ .{ .select = .{ .anchor = 0, .caret = 3 } }, .{ .insert = "the" } });
    try testing.expectEqualStrings("the cat", s.buf.text());
    const f = t.ctx.focused_text.?;
    try testing.expectEqual(@as(usize, 3), f.caret);
    try testing.expectEqual(f.caret, f.anchor);
    // Past the end, it stops at the end.
    t.textOps(&.{.{ .select = .{ .anchor = 99, .caret = 99 } }});
    try testing.expectEqual(@as(usize, 7), t.ctx.focused_text.?.caret);
}

test "pinyin composes in marked text, then commits its characters" {
    var s: Field = .{};
    defer s.buf.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Field.view), .{});
    defer t.deinit();
    try t.clickText("Type");
    t.textOps(&.{.{ .insert = "说" }});
    // What iOS's pinyin keyboard sends for n, i, h, a, o, then 你好.
    for ([_][]const u8{ "n", "ni", "ni h", "ni ha", "ni hao" }) |m|
        t.textOps(&.{.{ .set_marked = .{ .text = m, .sel_start = m.len, .sel_len = 0 } }});
    const f = t.ctx.focused_text.?;
    try testing.expectEqualStrings("说ni hao", f.text);
    try testing.expectEqual([2]usize{ 3, 9 }, f.marked.?);
    t.textOps(&.{.{ .insert = "你好" }});
    try testing.expectEqualStrings("说你好", s.buf.text());
    try testing.expect(t.ctx.focused_text.?.marked == null);
}

test "editable double-click selects the glyph under the pointer" {
    const Editor = struct {
        buf: ui.TextBuffer = .{},
        kind: enum { area, field, multiline } = .area,
        fn view(s: *@This(), c: *ui.Context) void {
            if (s.kind != .area) {
                _ = ui.textField(c, &s.buf, .{ .size = 13, .multiline = s.kind == .multiline });
            } else {
                _ = ui.textArea(c, &s.buf, .{ .size = 13 });
            }
        }
    };
    const text = "hello world.";
    for ([_]@FieldType(Editor, "kind"){ .area, .field, .multiline }) |kind| {
        var s: Editor = .{ .kind = kind };
        defer s.buf.deinit();
        const prefix = if (kind == .multiline) "earlier\n" else "";
        s.buf.set(if (kind == .multiline) "earlier\n" ++ text else text);
        var t: ui.Tester = undefined;
        try t.init(testing.allocator, .init(&s, Editor.view), .{});
        defer t.deinit();
        t.settle(0.1);
        const row = t.findText(text) orelse return error.TestUnexpectedResult;
        const style: ui.TextStyle = .{ .size = 13 };
        const points = [_]struct { at: usize, portion: f32, from: usize, to: usize }{
            .{ .at = 6, .portion = 0.25, .from = 6, .to = 11 },
            .{ .at = 10, .portion = 0.75, .from = 6, .to = 11 },
            .{ .at = 11, .portion = 0.50, .from = 11, .to = 12 },
        };
        for (points) |point| {
            const x0 = t.ctx.text.caretX(text, style, point.at);
            const x1 = t.ctx.text.caretX(text, style, point.at + 1);
            t.doubleClick(row.x + x0 + (x1 - x0) * point.portion, row.y + row.h / 2);
            const focus = t.ctx.focused_text.?;
            try testing.expectEqual(prefix.len + point.from, @min(focus.anchor, focus.caret));
            try testing.expectEqual(prefix.len + point.to, @max(focus.anchor, focus.caret));
        }

        // A double-click drag extends by words, including when initiated on
        // the second row in a multiline field.
        const y = row.y + row.h / 2;
        t.moveTo(row.x + t.ctx.text.caretX(text, style, 7), y);
        t.ctx.input.click_count = 2;
        t.ctx.pointerDown();
        t.frame();
        t.move(row.x + 1, y);
        const dragged = t.ctx.focused_text.?;
        try testing.expectEqual(prefix.len, dragged.caret);
        try testing.expectEqual(prefix.len + 11, dragged.anchor);
        t.up();

        if (kind == .multiline) {
            t.moveTo(row.x + 1, y);
            t.ctx.input.click_count = 3;
            t.ctx.pointerDown();
            t.frame();
            const paragraph = t.ctx.focused_text.?;
            try testing.expectEqual(prefix.len, paragraph.anchor);
            try testing.expectEqual(prefix.len + text.len, paragraph.caret);
            t.up();
        }
    }
}

const Tall = struct {
    buf: ui.TextBuffer = .{},
    /// What the keyboard covers: the page above it shrinks, as iOS's does.
    kb: f32 = 0,
    fn view(s: *Tall, c: *ui.Context) void {
        _ = c.open(.{ .direction = .column, .width = .fill, .height = .fill, .padding = .{ .bottom = s.kb } }, null);
        defer ui.end(c);
        _ = c.open(.{ .scroll = true, .direction = .column, .width = .fill, .height = .fill }, "page");
        defer ui.end(c);
        _ = c.open(.{ .height = .{ .px = 500 } }, null);
        ui.end(c);
        _ = ui.textField(c, &s.buf, .{ .placeholder = "Type", .width = .{ .px = 200 } });
    }
};

test "the keyboard coming up scrolls the field's caret above it" {
    var s: Tall = .{};
    defer s.buf.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Tall.view), .{ .width = 300, .height = 600 });
    defer t.deinit();
    try t.clickText("Type");
    // A keyboard over the bottom 300 points: the caret moves above y 300.
    s.kb = 300;
    t.frame();
    try testing.expect(@import("scroll.zig").revealCaret(&t.ctx, 300));
    // The caret's place comes from the frame before's layout.
    t.frame();
    t.frame();
    const r = t.ctx.focused_text.?.caret_rect;
    try testing.expect(r.y + r.h <= 300 and r.y > 0);
    // Already above it: nothing to do.
    try testing.expect(!@import("scroll.zig").revealCaret(&t.ctx, 300));
}
