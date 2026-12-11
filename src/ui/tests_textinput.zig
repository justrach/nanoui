//! Native macOS NSTextInputClient preview and offscreen NSTextView parity tests.
const std = @import("std");
const objc = @import("../objc.zig");
const cf = @import("cf.zig");
const ctx_mod = @import("context.zig");
const ui = @import("ui.zig");
const textinput = @import("textinput.zig");
const apple = @import("apple_key_commands.zig");

const Queue = textinput.Queue;
const NSRange = textinput.NSRange;

test "the input method's questions see what it set in the same event" {
    const t = std.testing;
    var q: Queue = .init(t.allocator);
    defer q.deinit(t.allocator);
    const base: ctx_mod.FocusedText = .{ .id = 1, .text = "emacs ", .caret = 6, .anchor = 6, .marked = null, .caret_rect = .{} };
    var ts: @import("text.zig").TextSystem = undefined;
    var c: ctx_mod.Context = .init(t.allocator, &ts);
    defer c.deinit();
    c.focused_text = base;
    // ふくすう becomes 複数, committed; ぎょう is composed, all selected.
    q.preview(&c, .{ .set_marked = .{ .text = "ふくすう", .sel_start = 12, .sel_len = 0 } });
    q.preview(&c, .{ .insert = "複数" });
    q.preview(&c, .{ .set_marked = .{ .text = "ぎょう", .sel_start = 0, .sel_len = 9 } });
    const f = q.focused(base).?;
    try t.expectEqualStrings("emacs 複数ぎょう", f.text);
    try t.expectEqual(@as(?[2]usize, .{ 12, 21 }), f.marked);
    try t.expectEqual(@as(usize, 12), f.anchor);
    try t.expectEqual(@as(usize, 21), f.caret);
    // The frame ran them: the field's own state answers again.
    q.pending = null;
    try t.expectEqualStrings("emacs ", q.focused(base).?.text);
}

test "AppKit input preview uses the same visual line as the text area" {
    const t = std.testing;
    const Field = struct {
        buf: ui.TextBuffer = .{},
        fn view(s: *@This(), c: *ui.Context) void {
            _ = ui.textArea(c, &s.buf, .{ .width = .{ .px = 28 } });
        }
    };
    var s: Field = .{};
    defer s.buf.deinit();
    s.buf.set("0123456789");
    s.buf.focus();
    s.buf.want_caret = 0;
    var tester: ui.Tester = undefined;
    try tester.init(t.allocator, .init(&s, Field.view), .{});
    defer tester.deinit();
    tester.settle(0.1);

    var q: Queue = .init(t.allocator);
    defer q.deinit(t.allocator);
    const ops: []const ctx_mod.TextOp = &.{
        .{ .command = .move_line_end },
        .{ .command = .delete_to_line_end },
    };
    for (ops) |op| q.preview(&tester.ctx, op);
    tester.textOps(ops);
    const rendered = tester.ctx.focused_text.?;
    const pending = q.pending.?;
    try t.expectEqualStrings("0123456789", pending.text);
    try t.expect(pending.caret > 0 and pending.caret < pending.text.len);
    try t.expectEqualStrings(rendered.text, pending.text);
    try t.expectEqual(rendered.caret, pending.caret);
    try t.expectEqual(rendered.anchor, pending.anchor);
}

fn checkSelectorSequence(native: objc.Object, tester: *ui.Tester, buf: *ui.TextBuffer, doc: []const u8, lo0: usize, hi0: usize, sels: []const [:0]const u8, cmd: ui.Command) !void {
    const t = std.testing;
    const utf16_lo: usize = @intCast(cf.utf16Offset(doc, lo0));
    const utf16_hi: usize = @intCast(cf.utf16Offset(doc, hi0));
    objc.msg(void, native, "setString:", .{objc.nsString(doc)});
    objc.msg(void, native, "setSelectedRange:", .{NSRange{ .location = utf16_lo, .length = utf16_hi - utf16_lo }});
    for (sels) |sel| objc.msg(void, native, "doCommandBySelector:", .{objc.sel(sel)});
    const expected = objc.msg(NSRange, native, "selectedRange", .{});
    const expected_str = objc.fromNSString(objc.msg(objc.Object, native, "string", .{}));
    const exp_lo = cf.byteOffset(expected_str, @intCast(expected.location));
    const exp_hi = cf.byteOffset(expected_str, @intCast(expected.location + expected.length));

    buf.set(doc);
    if (lo0 == hi0) buf.want_caret = lo0 else buf.want_selection = .{ lo0, hi0 };
    tester.frame();
    tester.textOps(&.{.{ .command = cmd }});
    const field = tester.ctx.focused_text.?;
    errdefer std.debug.print("selector mismatch: {s} at [{d},{d}]\n", .{ sels[0], lo0, hi0 });
    try t.expectEqualStrings(expected_str, buf.text());
    try t.expectEqual(exp_lo, @min(field.anchor, field.caret));
    try t.expectEqual(exp_hi, @max(field.anchor, field.caret));
}

test "wrapped text area paragraph commands and AppKit selectors agree with NSTextView" {
    const t = std.testing;
    const Area = struct {
        buf: ui.TextBuffer = .{},
        fn view(s: *@This(), c: *ui.Context) void {
            _ = ui.textArea(c, &s.buf, .{ .width = .{ .px = 90 } });
        }
    };
    const pool = objc.Pool.push();
    defer pool.pop();
    _ = objc.msg(objc.Object, objc.class("NSApplication"), "sharedApplication", .{});
    const native = objc.msg(objc.Object, objc.alloc("NSTextView"), "initWithFrame:", .{
        objc.CGRect{ .size = .{ .width = 90, .height = 200 } },
    });
    defer objc.release(native);

    const url = "https://example.test/one/two/three";
    const cjk = "日本語の長い文章テスト";
    const doc = url ++ "\n\n" ++ cjk;
    const mid_url: usize = 20;
    const early_url: usize = 4;
    const url_end = url.len;
    const blank = url.len + 1;
    const cjk_start = url.len + 2;
    const cjk_mid = cjk_start + 12;

    var s: Area = .{};
    defer s.buf.deinit();
    s.buf.set(doc);
    s.buf.focus();
    var tester: ui.Tester = undefined;
    try tester.init(t.allocator, .init(&s, Area.view), .{});
    defer tester.deinit();

    try t.expectEqual(ui.Command.insert_backtab, textinput.commandFor("insertBacktab:").?);
    try t.expectEqual(ui.Command.delete_to_paragraph_start, textinput.commandFor("deleteToBeginningOfParagraph:").?);
    try t.expectEqual(ui.Command.select_paragraph_backward, textinput.commandFor("moveParagraphBackwardAndModifySelection:").?);
    try t.expectEqual(ui.Command.select_paragraph_forward, textinput.commandFor("moveParagraphForwardAndModifySelection:").?);
    try t.expectEqual(ui.Command.select_left, textinput.commandFor("moveBackwardAndModifySelection:").?);
    try t.expectEqual(ui.Command.select_right, textinput.commandFor("moveForwardAndModifySelection:").?);

    const single = .{
        .{ "moveToBeginningOfParagraph:", mid_url, mid_url },
        .{ "moveToBeginningOfParagraph:", blank, blank },
        .{ "moveToBeginningOfParagraph:", cjk_start, cjk_start },
        .{ "moveToBeginningOfParagraph:", early_url, mid_url },
        .{ "moveToEndOfParagraph:", early_url, early_url },
        .{ "moveToEndOfParagraph:", url_end, url_end },
        .{ "moveToEndOfParagraph:", blank, blank },
        .{ "moveToEndOfParagraph:", early_url, mid_url },
        .{ "moveToBeginningOfParagraphAndModifySelection:", mid_url, mid_url },
        .{ "moveToBeginningOfParagraphAndModifySelection:", blank, blank },
        .{ "moveToBeginningOfParagraphAndModifySelection:", cjk_start, cjk_start },
        .{ "moveToBeginningOfParagraphAndModifySelection:", cjk_mid, cjk_mid },
        .{ "moveToEndOfParagraphAndModifySelection:", early_url, early_url },
        .{ "moveToEndOfParagraphAndModifySelection:", url_end, url_end },
        .{ "moveToEndOfParagraphAndModifySelection:", blank, blank },
        .{ "moveToEndOfParagraphAndModifySelection:", cjk_mid, cjk_mid },
        .{ "moveParagraphBackwardAndModifySelection:", mid_url, mid_url },
        .{ "moveParagraphBackwardAndModifySelection:", blank, blank },
        .{ "moveParagraphBackwardAndModifySelection:", cjk_start, cjk_start },
        .{ "moveParagraphBackwardAndModifySelection:", cjk_mid, cjk_mid },
        .{ "moveParagraphForwardAndModifySelection:", early_url, early_url },
        .{ "moveParagraphForwardAndModifySelection:", url_end, url_end },
        .{ "moveParagraphForwardAndModifySelection:", blank, blank },
        .{ "moveParagraphForwardAndModifySelection:", cjk_mid, cjk_mid },
        .{ "deleteToEndOfParagraph:", early_url, early_url },
        .{ "deleteToEndOfParagraph:", url_end, url_end },
        .{ "deleteToEndOfParagraph:", blank, blank },
        .{ "deleteToEndOfParagraph:", cjk_mid, cjk_mid },
        .{ "deleteToBeginningOfParagraph:", mid_url, mid_url },
        .{ "deleteToBeginningOfParagraph:", blank, blank },
        .{ "deleteToBeginningOfParagraph:", cjk_start, cjk_start },
        .{ "deleteToBeginningOfParagraph:", cjk_mid, cjk_mid },
        .{ "deleteToBeginningOfLine:", blank, blank },
        .{ "deleteToBeginningOfLine:", cjk_start, cjk_start },
        .{ "moveBackwardAndModifySelection:", mid_url, mid_url },
        .{ "moveBackwardAndModifySelection:", cjk_mid, cjk_mid },
        .{ "moveForwardAndModifySelection:", mid_url, mid_url },
        .{ "moveForwardAndModifySelection:", cjk_mid, cjk_mid },
    };
    inline for (single) |case| {
        const cmd = textinput.commandFor(case[0]).?;
        try checkSelectorSequence(native, &tester, &s.buf, doc, case[1], case[2], &.{case[0]}, cmd);
    }

    const opt_up = apple.textCommand(.up, 0, false, false, true, false).?;
    for ([_][2]usize{ .{ mid_url, mid_url }, .{ blank, blank }, .{ cjk_start, cjk_start }, .{ early_url, mid_url } }) |r| {
        try checkSelectorSequence(native, &tester, &s.buf, doc, r[0], r[1], &.{ "moveBackward:", "moveToBeginningOfParagraph:" }, opt_up);
    }
    const opt_down = apple.textCommand(.down, 0, false, false, true, false).?;
    for ([_][2]usize{ .{ early_url, early_url }, .{ url_end, url_end }, .{ blank, blank }, .{ early_url, mid_url } }) |r| {
        try checkSelectorSequence(native, &tester, &s.buf, doc, r[0], r[1], &.{ "moveForward:", "moveToEndOfParagraph:" }, opt_down);
    }
}
