//! The caret for accessibility text ranges (`access_range.caret`,
//! `caretPosition`): where it is in a field's text, and where on its
//! visual line, for UI Automation's caret range and caret attributes.
const std = @import("std");
const ui = @import("ui.zig");
const ar = @import("access_range.zig");
const testing = std.testing;

// Three words, each too wide to share a line with the next at 120 points.
const three = "aaaaaaaaaa bbbbbbbbbb cccccccccc";

const Field = struct {
    buf: ui.TextBuffer = .{},
    other: ui.TextBuffer = .{},
    kind: enum { area, multiline, single, password } = .area,
    fn view(s: *@This(), c: *ui.Context) void {
        const d = ui.div(c).column().sizeFull().p(10);
        defer d.end();
        _ = switch (s.kind) {
            .area => ui.textArea(c, &s.buf, .{ .width = .{ .px = 120 }, .max_lines = 8 }),
            .multiline => ui.textField(c, &s.buf, .{ .width = .{ .px = 120 }, .multiline = true, .max_lines = 8 }),
            .single => ui.textField(c, &s.buf, .{ .width = .{ .px = 200 } }),
            .password => ui.textField(c, &s.buf, .{ .width = .{ .px = 200 }, .password = true }),
        };
        _ = ui.textField(c, &s.other, .{});
    }
};

fn start(t: *ui.Tester, s: *Field, text: []const u8) !void {
    s.buf.set(text);
    s.other.set("other");
    s.buf.focus();
    try t.init(testing.allocator, .init(s, Field.view), .{ .width = 240, .height = 200 });
    t.settle(0.1);
}

fn placeAt(t: *ui.Tester, s: *Field, at: usize) ?ar.CaretPosition {
    s.buf.want_caret = at;
    t.settle(0.1);
    return ar.caretPosition(&t.ctx, s.buf.last_id);
}

test "caretPosition tells a wrapped line's start, end and middle in a text area and multiline field" {
    for ([_]@TypeOf(@as(Field, .{}).kind){ .area, .multiline }) |kind| {
        var s: Field = .{ .kind = kind };
        defer s.buf.deinit();
        defer s.other.deinit();
        var t: ui.Tester = undefined;
        try start(&t, &s, three);
        defer t.deinit();
        try testing.expectEqual(ar.CaretPosition.beginning_of_line, placeAt(&t, &s, 0).?);
        try testing.expectEqual(ar.CaretPosition.unknown, placeAt(&t, &s, 5).?);
        // Before the space a wrapped line ends with: its end, as drawn.
        try testing.expectEqual(ar.CaretPosition.end_of_line, placeAt(&t, &s, 10).?);
        // At a wrap the caret is drawn at the next line's start.
        try testing.expectEqual(ar.CaretPosition.beginning_of_line, placeAt(&t, &s, 11).?);
        try testing.expectEqual(ar.CaretPosition.end_of_line, placeAt(&t, &s, three.len).?);
    }
}

test "caretPosition is the end of a text area's line after End puts the caret at its wrap" {
    const Area = struct {
        buf: ui.TextBuffer = .{},
        fn view(a: *@This(), c: *ui.Context) void {
            _ = ui.textArea(c, &a.buf, .{ .width = .{ .px = 28 } });
        }
    };
    // One word, broken inside: two lines share each break's byte.
    var s: Area = .{};
    defer s.buf.deinit();
    s.buf.set("01234567890123456789");
    s.buf.focus();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Area.view), .{});
    defer t.deinit();
    s.buf.want_caret = 1;
    t.settle(0.1);
    const id = s.buf.last_id;
    t.textOps(&.{.{ .command = .move_line_end }});
    t.key(.right);
    t.settle(0.1);
    try testing.expectEqual(ar.CaretPosition.unknown, ar.caretPosition(&t.ctx, id).?);
    const second = t.ctx.focused_text.?.caret_rect.y;
    t.textOps(&.{.{ .command = .move_line_end }});
    t.settle(0.1);
    // The third line's first byte, drawn at the second's end.
    const f = t.ctx.focused_text.?;
    try testing.expectEqual(f.lines.?.lines[2].start, f.caret);
    try testing.expectEqual(second, f.caret_rect.y);
    try testing.expectEqual(ar.CaretPosition.end_of_line, ar.caretPosition(&t.ctx, id).?);
    t.key(.right);
    t.key(.left);
    t.settle(0.1);
    try testing.expectEqual(ar.CaretPosition.beginning_of_line, ar.caretPosition(&t.ctx, id).?);
}

test "caretPosition in a one-line field, an empty one, a password and text that is not focused" {
    var s: Field = .{ .kind = .single };
    defer s.buf.deinit();
    defer s.other.deinit();
    var t: ui.Tester = undefined;
    try start(&t, &s, "hello world");
    defer t.deinit();
    try testing.expectEqual(ar.CaretPosition.beginning_of_line, placeAt(&t, &s, 0).?);
    try testing.expectEqual(ar.CaretPosition.unknown, placeAt(&t, &s, 4).?);
    try testing.expectEqual(ar.CaretPosition.end_of_line, placeAt(&t, &s, 11).?);
    try testing.expect(ar.caretPosition(&t.ctx, s.other.last_id) == null);
    s.buf.set("");
    try testing.expectEqual(ar.CaretPosition.beginning_of_line, placeAt(&t, &s, 0).?);
    // A password tells nothing of where its characters are.
    s.kind = .password;
    s.buf.set("secret");
    try testing.expectEqual(ar.CaretPosition.unknown, placeAt(&t, &s, 0).?);
}

test "caret follows typing and moves in the focused field and keeps another field's" {
    var s: Field = .{ .kind = .single };
    defer s.buf.deinit();
    defer s.other.deinit();
    var t: ui.Tester = undefined;
    try start(&t, &s, "hello");
    defer t.deinit();
    const id = s.buf.last_id;
    try testing.expectEqual(@as(?usize, 5), ar.caret(&t.ctx, id));
    t.typeText("!!");
    t.settle(0.1);
    try testing.expectEqual(@as(?usize, 7), ar.caret(&t.ctx, id));
    t.key(.left);
    t.key(.left);
    t.key(.left);
    t.settle(0.1);
    try testing.expectEqual(@as(?usize, 4), ar.caret(&t.ctx, id));
    // Another field keeps the caret it was left with.
    s.other.focus();
    t.settle(0.1);
    try testing.expect(t.ctx.focused_text.?.id != id);
    try testing.expectEqual(@as(?usize, 4), ar.caret(&t.ctx, id));
    try testing.expectEqual(@as(?usize, null), ar.caret(&t.ctx, id +% 99));
}
