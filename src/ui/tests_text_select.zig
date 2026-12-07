//! A selection set from outside a field (`TextOp.select`): iOS's text
//! input sets it, then replaces it, for autocorrect and dictation.
const std = @import("std");
const testing = std.testing;
const ui = @import("ui.zig");

test "system word commands handle contractions and Unicode punctuation" {
    var s: Field = .{};
    defer s.buf.deinit();
    s.buf.set("caf\u{e9}\u{2014}don\u{2019}t");
    s.buf.focus();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Field.view), .{});
    defer t.deinit();
    t.settle(0.1);
    t.textOps(&.{.{ .command = .delete_word_backward }});
    try testing.expectEqualStrings("caf\u{e9}\u{2014}", s.buf.text());
    s.buf.set("caf\u{e9}\u{2014}3.14");
    s.buf.want_caret = 0;
    t.settle(0.1);
    t.textOps(&.{.{ .command = .move_word_right }});
    try testing.expectEqual(@as(usize, "caf\u{e9}".len), t.ctx.focused_text.?.caret);
    t.textOps(&.{.{ .command = .move_word_right }});
    try testing.expectEqual(s.buf.text().len, t.ctx.focused_text.?.caret);
    s.buf.set("cafe\u{301}");
    s.buf.want_caret = 0;
    t.settle(0.1);
    t.textOps(&.{.{ .command = .delete_word_forward }});
    try testing.expectEqualStrings("", s.buf.text());
    // A native selection API can place the caret between a base and its mark.
    s.buf.set("cafe\u{301}");
    t.textOps(&.{
        .{ .select = .{ .anchor = 4, .caret = 4 } },
        .{ .command = .delete_word_backward },
    });
    try testing.expectEqualStrings("", s.buf.text());
    s.buf.set("cafe\u{301} next");
    t.textOps(&.{
        .{ .select = .{ .anchor = 4, .caret = 4 } },
        .{ .command = .delete_word_forward },
    });
    try testing.expectEqualStrings("caf next", s.buf.text());
    s.buf.set("\u{915}\u{94d}\u{200d}\u{937}");
    t.settle(0.1);
    t.textOps(&.{.{ .command = .delete_word_backward }});
    try testing.expectEqualStrings("", s.buf.text());
}

test "text area line commands stay on a visual row" {
    const Area = struct {
        buf: ui.TextBuffer = .{},
        fn view(s: *@This(), c: *ui.Context) void {
            _ = ui.textArea(c, &s.buf, .{ .width = .{ .px = 28 } });
        }
    };
    var s: Area = .{};
    defer s.buf.deinit();
    s.buf.set("01234567890123456789\nlast");
    s.buf.focus();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Area.view), .{});
    defer t.deinit();
    t.settle(0.1);
    s.buf.want_caret = 1;
    t.settle(0.1);
    const y = t.ctx.focused_text.?.caret_rect.y;
    t.textOps(&.{.{ .command = .select_line_end }});
    const end = t.ctx.focused_text.?;
    try testing.expect(end.caret > 1 and end.caret < 20);
    try testing.expectEqual(@as(usize, 1), end.anchor);
    try testing.expectEqual(y, end.caret_rect.y);
    t.key(.home);
    try testing.expectEqual(@as(usize, 0), t.ctx.focused_text.?.caret);
    try testing.expectEqual(y, t.ctx.focused_text.?.caret_rect.y);
    t.textOps(&.{.{ .command = .move_paragraph_end }});
    try testing.expectEqual(@as(usize, 20), t.ctx.focused_text.?.caret);
    t.textOps(&.{.{ .command = .select_doc_end }});
    try testing.expectEqual(@as(usize, 25), t.ctx.focused_text.?.caret);
    try testing.expectEqual(@as(usize, 20), t.ctx.focused_text.?.anchor);
    t.ctx.input.ctrl = true;
    t.key(.home);
    try testing.expectEqual(@as(usize, 0), t.ctx.focused_text.?.caret);
    t.ctx.input.shift = true;
    t.key(.end);
    try testing.expectEqual(@as(usize, 25), t.ctx.focused_text.?.caret);
    try testing.expectEqual(@as(usize, 0), t.ctx.focused_text.?.anchor);
    t.ctx.input.ctrl = false;
    t.ctx.input.shift = false;
    s.buf.want_caret = 1;
    t.settle(0.1);
    t.textOps(&.{.{ .command = .move_line_end }});
    t.textOps(&.{.{ .command = .delete_to_line_end }});
    try testing.expectEqualStrings("01234567890123456789\nlast", s.buf.text());
}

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

test "text area vertical movement remembers its column across short rows" {
    const Area = struct {
        buf: ui.TextBuffer = .{},
        fn view(s: *@This(), c: *ui.Context) void {
            _ = ui.textArea(c, &s.buf, .{});
        }
    };
    var s: Area = .{};
    defer s.buf.deinit();
    const text = "abcdefghijk\n\nx\nabcdefghijk";
    s.buf.set(text);
    s.buf.focus();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Area.view), .{});
    defer t.deinit();
    t.settle(0.1);
    t.textOps(&.{.{ .select = .{ .anchor = 8, .caret = 8 } }});
    t.key(.down);
    t.textOps(&.{.{ .command = .move_down }});
    t.key(.down);
    try testing.expectEqual(@as(usize, 23), t.ctx.focused_text.?.caret);
    t.key(.left);
    t.key(.up);
    t.key(.up);
    t.key(.up);
    try testing.expectEqual(@as(usize, 7), t.ctx.focused_text.?.caret);
}

test "text area vertical movement stays on the intended soft-wrapped row" {
    const Area = struct {
        buf: ui.TextBuffer = .{},
        fn view(s: *@This(), c: *ui.Context) void {
            _ = ui.textArea(c, &s.buf, .{ .width = .{ .px = 52 } });
        }
    };
    var s: Area = .{};
    defer s.buf.deinit();
    s.buf.set("000000\nx 000000 000000");
    s.buf.focus();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Area.view), .{});
    defer t.deinit();
    t.settle(0.1);
    s.buf.want_caret = 6;
    t.settle(0.1);
    const first = t.ctx.focused_text.?.caret_rect;
    t.key(.down);
    const second = t.ctx.focused_text.?.caret_rect;
    try testing.expectApproxEqAbs(first.y + first.h, second.y, 0.01);
    t.textOps(&.{.{ .command = .copy }});
    try testing.expectApproxEqAbs(second.y, t.ctx.focused_text.?.caret_rect.y, 0.01);
    t.key(.down);
    try testing.expectApproxEqAbs(first.y + 2 * first.h, t.ctx.focused_text.?.caret_rect.y, 0.01);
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
