//! Spelling for accessibility text ranges (`access_range.spelling` and
//! `spellingRun`): which of a range is misspelled, mixed over a word that is
//! and one that is not, and the runs a search by attribute finds.
const std = @import("std");
const ui = @import("ui.zig");
const spell = @import("text_spell.zig");
const ar = @import("access_range.zig");
const testing = std.testing;

// "teh" is 0..3, "cat" 4..7, "speling" 8..15.
const text = "teh cat speling";

const Form = struct {
    buf: ui.TextBuffer = .{},
    other: ui.TextBuffer = .{},
    words: []const []const u8 = &.{ "teh", "speling" },
    password: bool = false,
    area: bool = false,
    fn view(s: *@This(), c: *ui.Context) void {
        c.spell_check = spell.wordList(&s.words);
        const d = ui.div(c).column().sizeFull().p(10);
        defer d.end();
        if (s.area) {
            _ = ui.textArea(c, &s.buf, .{ .width = .{ .px = 80 }, .max_lines = 6, .spelling = true });
        } else {
            _ = ui.textField(c, &s.buf, .{ .password = s.password, .spelling = true });
        }
        _ = ui.textField(c, &s.other, .{ .spelling = true });
    }
};

fn range(start: usize, end: usize) ar.ByteRange {
    return .{ .start = start, .end = end };
}

fn expectRun(want: ?ar.ByteRange, got: ?ar.ByteRange) !void {
    if (want) |r| {
        const g = got orelse return error.MissingRun;
        try testing.expectEqual(r.start, g.start);
        try testing.expectEqual(r.end, g.end);
    } else try testing.expect(got == null);
}

test "spelling is all over a misspelled word, none over a right one and mixed over both" {
    for ([_]bool{ false, true }) |area| {
        var s: Form = .{ .area = area };
        defer s.buf.deinit();
        defer s.other.deinit();
        s.buf.set(text);
        s.other.set("teh");
        s.buf.focus();
        var t: ui.Tester = undefined;
        try t.init(testing.allocator, .init(&s, Form.view), .{ .width = 280, .height = 160 });
        defer t.deinit();
        const id = t.ctx.focused_text.?.id;

        try testing.expectEqual(ar.Spelling.all, ar.spelling(&t.ctx, id, range(0, 3)).?);
        try testing.expectEqual(ar.Spelling.none, ar.spelling(&t.ctx, id, range(4, 7)).?);
        // A word that is and one that is not: UIA's mixed value.
        try testing.expectEqual(ar.Spelling.mixed, ar.spelling(&t.ctx, id, range(0, 7)).?);
        try testing.expectEqual(ar.Spelling.mixed, ar.spelling(&t.ctx, id, range(0, text.len)).?);
        // Two misspelled words and the space between: mixed too.
        try testing.expectEqual(ar.Spelling.all, ar.spelling(&t.ctx, id, range(8, 15)).?);
        try testing.expectEqual(ar.Spelling.mixed, ar.spelling(&t.ctx, id, range(2, 9)).?);
        // An empty range by the word it is in; past the end is clamped.
        try testing.expectEqual(ar.Spelling.all, ar.spelling(&t.ctx, id, range(1, 1)).?);
        try testing.expectEqual(ar.Spelling.none, ar.spelling(&t.ctx, id, range(5, 5)).?);
        try testing.expectEqual(ar.Spelling.all, ar.spelling(&t.ctx, id, range(8, 99)).?);
        // Only the focused text's misspellings are known.
        try testing.expect(ar.spelling(&t.ctx, id +% 1, range(0, 3)) == null);
    }
}

test "spellingRun finds the first or last misspelled run, and the runs spelled right" {
    var s: Form = .{};
    defer s.buf.deinit();
    defer s.other.deinit();
    s.buf.set(text);
    s.buf.focus();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Form.view), .{ .width = 280, .height = 120 });
    defer t.deinit();
    const id = t.ctx.focused_text.?.id;
    const all = range(0, text.len);

    try expectRun(range(0, 3), ar.spellingRun(&t.ctx, id, all, true, false));
    try expectRun(range(8, 15), ar.spellingRun(&t.ctx, id, all, true, true));
    try expectRun(range(3, 8), ar.spellingRun(&t.ctx, id, all, false, false));
    try expectRun(range(3, 8), ar.spellingRun(&t.ctx, id, all, false, true));
    // Cut to the range searched.
    try expectRun(range(10, 12), ar.spellingRun(&t.ctx, id, range(10, 12), true, false));
    try expectRun(range(2, 3), ar.spellingRun(&t.ctx, id, range(2, 6), true, true));
    try expectRun(range(3, 6), ar.spellingRun(&t.ctx, id, range(2, 6), false, false));
    try expectRun(null, ar.spellingRun(&t.ctx, id, range(4, 7), true, false));
    try expectRun(null, ar.spellingRun(&t.ctx, id, range(9, 14), false, false));
    // An empty range has no runs.
    try expectRun(null, ar.spellingRun(&t.ctx, id, range(1, 1), true, false));

    // A text that ends spelled right: its tail is the last run spelled right.
    s.buf.set("teh cat");
    t.frame();
    try expectRun(range(3, 7), ar.spellingRun(&t.ctx, id, range(0, 7), false, true));
    try expectRun(null, ar.spellingRun(&t.ctx, id +% 1, range(0, 7), false, true));
}

test "spelling of a password field is none" {
    var s: Form = .{ .password = true };
    defer s.buf.deinit();
    defer s.other.deinit();
    s.buf.set("teh");
    s.buf.focus();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Form.view), .{ .width = 280, .height = 120 });
    defer t.deinit();
    const id = t.ctx.focused_text.?.id;
    try testing.expectEqual(ar.Spelling.none, ar.spelling(&t.ctx, id, range(0, 3)).?);
    try expectRun(null, ar.spellingRun(&t.ctx, id, range(0, 3), true, false));
}
