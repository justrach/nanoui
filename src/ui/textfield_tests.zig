//! The text field's editing core, tested without a view: the buffer's
//! edits and boundaries, composition, selection and commands through
//! `apply`, a suggestion taken at the end, and `Options.filter`
//! (`textfield.zig`).
const std = @import("std");
const tf = @import("textfield.zig");
const textedit = @import("textedit.zig");
const EditState = @import("context.zig").EditState;
const TextBuffer = tf.TextBuffer;
const Result = tf.Result;
const Options = tf.Options;
const apply = tf.apply;
const prevBoundary = tf.prevBoundary;
const nextBoundary = tf.nextBoundary;
const prevWord = textedit.prevWord;
const nextWord = textedit.nextWord;

test "buffer edits" {
    var b: TextBuffer = .{};
    defer b.deinit();
    b.set("hllo");
    _ = b.insert(1, "e");
    try std.testing.expectEqualStrings("hello", b.text());
    b.remove(0, 1);
    try std.testing.expectEqualStrings("ello", b.text());
    _ = b.replace(1, 3, "XYZ");
    try std.testing.expectEqualStrings("eXYZo", b.text());
    b.set("añb");
    try std.testing.expectEqual(@as(usize, 1), prevBoundary(b.text(), 3));
    try std.testing.expectEqual(@as(usize, 3), nextBoundary(b.text(), 1));
    try std.testing.expectEqual(@as(usize, 0), prevWord("foo bar", 3));
    try std.testing.expectEqual(@as(usize, 7), nextWord("foo bar", 3));
}

fn noClip(_: ?*anyopaque, _: []const u8) void {}

test "composition, selection, commands" {
    var b: TextBuffer = .{};
    defer b.deinit();
    var e: EditState = .{};
    var r: Result = .{};
    apply(&b, &e, .{ .insert = "hello world" }, .{}, .{ .write = noClip }, &r);
    apply(&b, &e, .{ .command = .select_word_left }, .{}, .{ .write = noClip }, &r);
    try std.testing.expectEqual(@as(usize, 6), @min(e.caret, e.anchor));
    apply(&b, &e, .{ .insert = "Zig" }, .{}, .{ .write = noClip }, &r);
    try std.testing.expectEqualStrings("hello Zig", b.text());
    // An input method composes "日本", then commits it.
    apply(&b, &e, .{ .set_marked = .{ .text = "に", .sel_start = 3, .sel_len = 0 } }, .{}, .{ .write = noClip }, &r);
    try std.testing.expect(e.marked != null);
    apply(&b, &e, .{ .set_marked = .{ .text = "日本", .sel_start = 6, .sel_len = 0 } }, .{}, .{ .write = noClip }, &r);
    apply(&b, &e, .{ .insert = "日本" }, .{}, .{ .write = noClip }, &r);
    try std.testing.expectEqualStrings("hello Zig日本", b.text());
    try std.testing.expect(e.marked == null);
    apply(&b, &e, .{ .command = .delete_word_backward }, .{}, .{ .write = noClip }, &r);
    try std.testing.expectEqualStrings("hello ", b.text());
    apply(&b, &e, .{ .command = .select_all }, .{}, .{ .write = noClip }, &r);
    apply(&b, &e, .{ .command = .delete_backward }, .{}, .{ .write = noClip }, &r);
    try std.testing.expectEqualStrings("", b.text());
}

test "line commands use the caret's paragraph only in multiline fields" {
    var b: TextBuffer = .{};
    defer b.deinit();
    for ([_]bool{ false, true }) |multi| {
        const opts: Options = .{ .multiline = multi };
        var e: EditState = .{ .caret = 5, .anchor = 5 };
        var r: Result = .{};
        b.set("a\n界b\nc");
        const start: usize = if (multi) 2 else 0;
        const end: usize = if (multi) 6 else b.text().len;
        apply(&b, &e, .{ .command = .select_line_start }, opts, .{ .write = noClip }, &r);
        try std.testing.expectEqual(start, e.caret);
        try std.testing.expectEqual(5, e.anchor);
        apply(&b, &e, .{ .command = .move_line_end }, opts, .{ .write = noClip }, &r);
        try std.testing.expectEqual(end, e.caret);
        try std.testing.expectEqual(end, e.anchor);
        apply(&b, &e, .{ .command = .move_line_start }, opts, .{ .write = noClip }, &r);
        try std.testing.expectEqual(start, e.anchor);
        apply(&b, &e, .{ .command = .select_line_end }, opts, .{ .write = noClip }, &r);
        try std.testing.expectEqual(end, e.caret);
        try std.testing.expectEqual(start, e.anchor);
        apply(&b, &e, .{ .command = .delete_to_line_end }, opts, .{ .write = noClip }, &r);
        try std.testing.expectEqualStrings(if (multi) "a\n\nc" else "", b.text());
        if (multi) {
            // At a boundary the adjacent newline itself goes away.
            apply(&b, &e, .{ .command = .delete_to_line_start }, opts, .{ .write = noClip }, &r);
            apply(&b, &e, .{ .command = .delete_to_line_end }, opts, .{ .write = noClip }, &r);
            try std.testing.expectEqualStrings("ac", b.text());
            try std.testing.expectEqual(1, e.caret);
        }
    }
}

test "a suggestion is taken with → at the end" {
    var b: TextBuffer = .{};
    defer b.deinit();
    var e: EditState = .{};
    var r: Result = .{};
    const opts: Options = .{ .suggestion = "status" };
    apply(&b, &e, .{ .insert = "git " }, opts, .{ .write = noClip }, &r);
    apply(&b, &e, .{ .command = .move_left }, opts, .{ .write = noClip }, &r);
    // Not at the end: → only moves.
    apply(&b, &e, .{ .command = .move_right }, opts, .{ .write = noClip }, &r);
    try std.testing.expect(!r.accepted);
    try std.testing.expectEqualStrings("git ", b.text());
    apply(&b, &e, .{ .command = .move_right }, opts, .{ .write = noClip }, &r);
    try std.testing.expect(r.accepted);
    try std.testing.expectEqualStrings("git status", b.text());
    try std.testing.expectEqual(@as(usize, 10), e.caret);
}
/// A timecode field's filter: digits kept, full-width digits made ASCII.
fn digits(cp: u21) ?u21 {
    if (cp >= '0' and cp <= '9') return cp;
    if (cp >= 0xFF10 and cp <= 0xFF19) return cp - 0xFF10 + '0';
    return null;
}

test "a filter maps or drops typed, pasted and committed text" {
    var b: TextBuffer = .{};
    defer b.deinit();
    var e: EditState = .{};
    var r: Result = .{};
    const opts: Options = .{ .filter = digits };
    apply(&b, &e, .{ .insert = "12:3４" }, opts, .{ .write = noClip }, &r);
    try std.testing.expectEqualStrings("1234", b.text());
    // A key it drops entirely leaves the text and the selection alone.
    apply(&b, &e, .{ .command = .select_all }, opts, .{ .write = noClip }, &r);
    apply(&b, &e, .{ .insert = "x" }, opts, .{ .write = noClip }, &r);
    try std.testing.expectEqualStrings("1234", b.text());
    try std.testing.expectEqual(@as(usize, 4), @max(e.caret, e.anchor) - @min(e.caret, e.anchor));
    // A composition committed as full-width digits lands as ASCII.
    apply(&b, &e, .{ .command = .move_right }, opts, .{ .write = noClip }, &r);
    apply(&b, &e, .{ .set_marked = .{ .text = "５", .sel_start = 3, .sel_len = 0 } }, opts, .{ .write = noClip }, &r);
    apply(&b, &e, .{ .insert = "５６" }, opts, .{ .write = noClip }, &r);
    try std.testing.expectEqualStrings("123456", b.text());
    try std.testing.expect(e.marked == null);
}

test "filtered insert keeps every accepted byte past 1024" {
    var b: TextBuffer = .{};
    defer b.deinit();
    var e: EditState = .{};
    var r: Result = .{};
    const prefix: [1024]u8 = @splat('7');
    const input = prefix ++ "x８".*;
    apply(&b, &e, .{ .insert = &input }, .{ .filter = digits }, .{ .write = noClip }, &r);
    try std.testing.expectEqual(@as(usize, 1025), b.text().len);
    try std.testing.expectEqualStrings(&(prefix ++ "8".*), b.text());
    try std.testing.expectEqual(b.text().len, e.caret);
    try std.testing.expectEqual(e.caret, e.anchor);
}

test "filtered range replacement keeps expanding UTF-8 across the scratch boundary" {
    const expand = struct {
        fn map(cp: u21) ?u21 {
            return if (cp == 'x') '界' else cp;
        }
    }.map;
    var b: TextBuffer = .{};
    defer b.deinit();
    b.set("[old]");
    var e: EditState = .{};
    var r: Result = .{};
    apply(&b, &e, .{ .replace_range = .{
        .start = 1,
        .end = 4,
        .text = &@as([512]u8, @splat('x')),
        .expected_text = "old",
    } }, .{ .filter = expand }, .{ .write = noClip }, &r);
    const copies: [512][3]u8 = @splat("界".*);
    const expected = "[".* ++ std.mem.asBytes(&copies).* ++ "]".*;
    try std.testing.expectEqual(expected.len, b.text().len);
    try std.testing.expectEqualStrings(&expected, b.text());
    try std.testing.expectEqual(expected.len - 1, e.caret);
    try std.testing.expectEqual(e.caret, e.anchor);
    try std.testing.expect(r.changed);
}

test "a long filtered edit undoes and redoes in one step" {
    const ui = @import("ui.zig");
    const Field = struct {
        buf: TextBuffer = .{},
        fn view(s: *@This(), c: *ui.Context) void {
            _ = ui.textField(c, &s.buf, .{ .filter = digits });
        }
    };
    var field: Field = .{};
    defer field.buf.deinit();
    field.buf.set("42");
    field.buf.focus();
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(&field, Field.view), .{});
    defer t.deinit();
    t.settle(0.1);

    const many: [4096]u8 = @splat('9');
    t.textOps(&.{ .{ .command = .select_all }, .{ .insert = &many } });
    try std.testing.expectEqualStrings(&many, field.buf.text());
    try std.testing.expect(t.shortcut(.{ .key = 'z', .cmd = true }));
    try std.testing.expectEqualStrings("42", field.buf.text());
    try std.testing.expect(t.shortcut(.{ .key = 'z', .cmd = true, .shift = true }));
    try std.testing.expectEqualStrings(&many, field.buf.text());
}

test "grapheme editing moves and deletes whole clusters" {
    // Backspace keeps all but the last scalar unless the cluster is an emoji
    // sequence or flag; arrows and forward Delete take the whole cluster.
    const Case = struct { cluster: []const u8, after_backspace: []const u8 };
    const cases = [_]Case{
        .{ .cluster = "e\u{301}", .after_backspace = "aez" },
        .{ .cluster = "👩🏽‍💻", .after_backspace = "az" },
        .{ .cluster = "🇸🇪", .after_backspace = "az" },
        .{ .cluster = "1\u{fe0f}\u{20e3}", .after_backspace = "az" },
        .{ .cluster = "क्ष", .after_backspace = "aक्z" },
    };
    var b: TextBuffer = .{};
    defer b.deinit();
    for (cases) |case| {
        b.set("a");
        _ = b.insert(1, case.cluster);
        _ = b.insert(b.text().len, "z");
        const end = b.text().len - 1;
        var e: EditState = .{ .caret = 1, .anchor = 1 };
        var r: Result = .{};
        apply(&b, &e, .{ .command = .select_right }, .{}, .{ .write = noClip }, &r);
        try std.testing.expectEqual(end, e.caret);
        try std.testing.expectEqual(@as(usize, 1), e.anchor);
        e = .{ .caret = end, .anchor = end };
        apply(&b, &e, .{ .command = .delete_backward }, .{}, .{ .write = noClip }, &r);
        try std.testing.expectEqualStrings(case.after_backspace, b.text());
        b.set("a");
        _ = b.insert(1, case.cluster);
        _ = b.insert(b.text().len, "z");
        e = .{ .caret = 1, .anchor = 1 };
        apply(&b, &e, .{ .command = .delete_forward }, .{}, .{ .write = noClip }, &r);
        try std.testing.expectEqualStrings("az", b.text());
        try std.testing.expectEqual(@as(usize, 1), e.caret);
    }
}

test "deleting with the caret inside a cluster keeps the other side" {
    var b: TextBuffer = .{};
    defer b.deinit();
    var r: Result = .{};
    // Caret between the woman and the skin-tone modifier.
    const woman = "\u{1f469}";
    b.set("a" ++ woman ++ "\u{1f3fd}z");
    var e: EditState = .{ .caret = 1 + woman.len, .anchor = 1 + woman.len };
    apply(&b, &e, .{ .command = .delete_backward }, .{}, .{ .write = noClip }, &r);
    try std.testing.expectEqualStrings("a\u{1f3fd}z", b.text());
    try std.testing.expectEqual(@as(usize, 1), e.caret);
    // Forward Delete from inside a cluster removes only what follows.
    b.set("ae\u{301}\u{302}z");
    e = .{ .caret = 4, .anchor = 4 };
    apply(&b, &e, .{ .command = .delete_forward }, .{}, .{ .write = noClip }, &r);
    try std.testing.expectEqualStrings("ae\u{301}z", b.text());
    try std.testing.expectEqual(@as(usize, 4), e.caret);
}

test {
    _ = @import("apple_key_commands.zig");
}

test "unmark filters only the draft and remaps its selection" {
    var b: TextBuffer = .{};
    defer b.deinit();
    b.set("[old]");
    var e: EditState = .{ .anchor = 1, .caret = 4 };
    const opts: Options = .{ .filter = digits };
    var r: Result = .{};
    apply(&b, &e, .{ .set_marked = .{ .text = "x５6", .sel_start = 1, .sel_len = 3 } }, opts, .{ .write = noClip }, &r);
    try std.testing.expectEqualStrings("[x５6]", b.text());
    r = .{};
    apply(&b, &e, .unmark, opts, .{ .write = noClip }, &r);
    try std.testing.expectEqualStrings("[56]", b.text());
    try std.testing.expectEqual(@as(usize, 1), e.anchor);
    try std.testing.expectEqual(@as(usize, 2), e.caret);
    try std.testing.expect(e.marked == null and r.changed);
}

test "unmark removes a fully rejected composition but leaves surrounding text" {
    var b: TextBuffer = .{};
    defer b.deinit();
    b.set("12");
    var e: EditState = .{ .anchor = 1, .caret = 1 };
    const opts: Options = .{ .filter = digits };
    var r: Result = .{};
    apply(&b, &e, .{ .set_marked = .{ .text = "ab", .sel_start = 2, .sel_len = 0 } }, opts, .{ .write = noClip }, &r);
    r = .{};
    apply(&b, &e, .unmark, opts, .{ .write = noClip }, &r);
    try std.testing.expectEqualStrings("12", b.text());
    try std.testing.expectEqual(@as(usize, 1), e.caret);
    try std.testing.expectEqual(e.caret, e.anchor);
    try std.testing.expect(e.marked == null and r.changed);
}

test "unmark commits a filtered composition as one undo step" {
    const ui = @import("ui.zig");
    const Field = struct {
        buf: TextBuffer = .{},
        fn view(s: *@This(), c: *ui.Context) void {
            _ = ui.textField(c, &s.buf, .{ .filter = digits });
        }
    };
    var field: Field = .{};
    defer field.buf.deinit();
    field.buf.set("42");
    field.buf.focus();
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(&field, Field.view), .{});
    defer t.deinit();
    t.settle(0.1);
    t.textOps(&.{.{ .command = .select_all }});
    t.textOps(&.{.{ .set_marked = .{ .text = "x", .sel_start = 1, .sel_len = 0 } }});
    t.textOps(&.{.{ .set_marked = .{ .text = "x５", .sel_start = 4, .sel_len = 0 } }});
    try std.testing.expectEqualStrings("x５", field.buf.text());
    t.textOps(&.{.unmark});
    try std.testing.expectEqualStrings("5", field.buf.text());
    try std.testing.expect(t.ctx.focused_text.?.marked == null);
    try std.testing.expectEqual(@as(usize, 1), t.ctx.focused_text.?.caret);
    try std.testing.expect(t.shortcut(.{ .key = 'z', .cmd = true }));
    try std.testing.expectEqualStrings("42", field.buf.text());
    try std.testing.expect(t.shortcut(.{ .key = 'z', .cmd = true, .shift = true }));
    try std.testing.expectEqualStrings("5", field.buf.text());
}

test "unmark expands UTF-8 once and ignores a later unmark" {
    const expand = struct {
        fn map(cp: u21) ?u21 {
            return if (cp == 'x') '界' else null;
        }
    }.map;
    var b: TextBuffer = .{};
    defer b.deinit();
    var e: EditState = .{};
    var r: Result = .{};
    const opts: Options = .{ .filter = expand };
    const input: [512]u8 = @splat('x');
    const expected: [512][3]u8 = @splat("界".*);
    apply(&b, &e, .{ .set_marked = .{ .text = &input, .sel_start = 341, .sel_len = 1 } }, opts, .{ .write = noClip }, &r);
    apply(&b, &e, .unmark, opts, .{ .write = noClip }, &r);
    try std.testing.expectEqualStrings(std.mem.asBytes(&expected), b.text());
    try std.testing.expectEqual(@as(usize, 1023), e.anchor);
    try std.testing.expectEqual(@as(usize, 1026), e.caret);
    r = .{};
    apply(&b, &e, .unmark, opts, .{ .write = noClip }, &r);
    try std.testing.expect(!r.changed);
    try std.testing.expectEqualStrings(std.mem.asBytes(&expected), b.text());
}

test "filtering on the stack and spilling preserve the same reversed selection" {
    const prefix: [1023]u8 = @splat('7');
    for ([_]usize{ 0, 1022, 1023 }) |n| {
        var input: [prefix.len + "x５6".len]u8 = undefined;
        @memcpy(input[0..n], prefix[0..n]);
        @memcpy(input[n..][0.."x５6".len], "x５6");
        var mapped: textedit.Filtered = .{};
        defer mapped.deinit();
        var sel = [2]usize{ n + "x５6".len, n + 1 };
        const text = try mapped.map(digits, input[0 .. n + "x５6".len], &sel);
        try std.testing.expectEqualStrings(prefix[0..n], text[0..n]);
        try std.testing.expectEqualStrings("56", text[n..]);
        try std.testing.expectEqual([2]usize{ n + 2, n }, sel);
        try std.testing.expectEqual(n + 2 > mapped.scratch.len, mapped.spill.capacity != 0);
    }
}

test "unmark after a final insert does not reapply the filter" {
    const increment = struct {
        fn map(cp: u21) ?u21 {
            return cp + 1;
        }
    }.map;
    var b: TextBuffer = .{};
    defer b.deinit();
    var e: EditState = .{};
    var r: Result = .{};
    const opts: Options = .{ .filter = increment };
    apply(&b, &e, .{ .set_marked = .{ .text = "a", .sel_start = 1, .sel_len = 0 } }, opts, .{ .write = noClip }, &r);
    apply(&b, &e, .{ .insert = "b" }, opts, .{ .write = noClip }, &r);
    r = .{};
    apply(&b, &e, .unmark, opts, .{ .write = noClip }, &r);
    try std.testing.expectEqualStrings("c", b.text());
    try std.testing.expect(!r.changed);
}
