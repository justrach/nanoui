//! Hardware-keyboard editing commands on Apple platforms (UIKit's `UIKey` in
//! `ios/keys.zig`): Command arrows and Delete/Backspace, Option word and
//! paragraph motions, Control Emacs/Cocoa keys, and Home/End document bounds.
//! Shared in `src/ui/` so mapping and `TextArea` effects are tested on every OS.
const std = @import("std");
const input = @import("input.zig");
const ui = @import("ui.zig");

const Key = input.Key;
const Command = input.Command;

/// Maps an Apple hardware-keyboard key press and modifiers to an editing `Command`.
pub fn textCommand(special: ?Key, base: u21, cmd: bool, ctrl: bool, alt: bool, shift: bool) ?Command {
    if (cmd and !ctrl and !alt) {
        const k = special orelse return null;
        return switch (k) {
            .left => if (shift) .select_line_start else .move_line_start,
            .right => if (shift) .select_line_end else .move_line_end,
            .up => if (shift) .select_doc_start else .move_doc_start,
            .down => if (shift) .select_doc_end else .move_doc_end,
            .backspace => .delete_to_line_start,
            .delete => .delete_to_line_end,
            else => null,
        };
    }
    if (alt and !cmd and !ctrl) {
        const k = special orelse return null;
        return switch (k) {
            .left => if (shift) .select_word_left else .move_word_left,
            .right => if (shift) .select_word_right else .move_word_right,
            .up => if (shift) .select_paragraph_backward else .move_paragraph_backward,
            .down => if (shift) .select_paragraph_forward else .move_paragraph_forward,
            .backspace => .delete_word_backward,
            .delete => .delete_word_forward,
            else => null,
        };
    }
    if (ctrl and !cmd and !alt) {
        if (special != null) return null;
        return switch (base) {
            'a' => if (shift) .select_paragraph_start else .move_paragraph_start,
            'e' => if (shift) .select_paragraph_end else .move_paragraph_end,
            'k' => if (!shift) .delete_to_paragraph_end else null,
            'd' => if (!shift) .delete_forward else null,
            'h' => if (!shift) .delete_backward else null,
            'b' => if (shift) .select_left else .move_left,
            'f' => if (shift) .select_right else .move_right,
            'p' => if (shift) .select_up else .move_up,
            'n' => if (shift) .select_down else .move_down,
            else => null,
        };
    }
    if (!cmd and !ctrl and !alt) {
        const k = special orelse return null;
        return switch (k) {
            .home => if (shift) .select_doc_start else .move_doc_start,
            .end => if (shift) .select_doc_end else .move_doc_end,
            else => null,
        };
    }
    return null;
}

test "apple hardware keyboard maps Command, Option, Control and Home/End chords" {
    const t = std.testing;
    try t.expectEqual(Command.move_line_start, textCommand(.left, 0, true, false, false, false).?);
    try t.expectEqual(Command.select_line_start, textCommand(.left, 0, true, false, false, true).?);
    try t.expectEqual(Command.move_line_end, textCommand(.right, 0, true, false, false, false).?);
    try t.expectEqual(Command.select_line_end, textCommand(.right, 0, true, false, false, true).?);
    try t.expectEqual(Command.move_doc_start, textCommand(.up, 0, true, false, false, false).?);
    try t.expectEqual(Command.select_doc_start, textCommand(.up, 0, true, false, false, true).?);
    try t.expectEqual(Command.move_doc_end, textCommand(.down, 0, true, false, false, false).?);
    try t.expectEqual(Command.select_doc_end, textCommand(.down, 0, true, false, false, true).?);
    try t.expectEqual(Command.delete_to_line_start, textCommand(.backspace, 0, true, false, false, false).?);
    try t.expectEqual(Command.delete_to_line_end, textCommand(.delete, 0, true, false, false, false).?);

    try t.expectEqual(Command.move_word_left, textCommand(.left, 0, false, false, true, false).?);
    try t.expectEqual(Command.select_word_right, textCommand(.right, 0, false, false, true, true).?);
    try t.expectEqual(Command.move_paragraph_backward, textCommand(.up, 0, false, false, true, false).?);
    try t.expectEqual(Command.select_paragraph_forward, textCommand(.down, 0, false, false, true, true).?);
    try t.expectEqual(Command.delete_word_backward, textCommand(.backspace, 0, false, false, true, false).?);
    try t.expectEqual(Command.delete_word_forward, textCommand(.delete, 0, false, false, true, false).?);

    try t.expectEqual(Command.move_paragraph_start, textCommand(null, 'a', false, true, false, false).?);
    try t.expectEqual(Command.select_paragraph_start, textCommand(null, 'a', false, true, false, true).?);
    try t.expectEqual(Command.move_paragraph_end, textCommand(null, 'e', false, true, false, false).?);
    try t.expectEqual(Command.select_paragraph_end, textCommand(null, 'e', false, true, false, true).?);
    try t.expectEqual(Command.delete_to_paragraph_end, textCommand(null, 'k', false, true, false, false).?);
    try t.expectEqual(@as(?Command, null), textCommand(null, 'k', false, true, false, true));
    try t.expectEqual(Command.delete_forward, textCommand(null, 'd', false, true, false, false).?);
    try t.expectEqual(Command.delete_backward, textCommand(null, 'h', false, true, false, false).?);
    try t.expectEqual(Command.move_left, textCommand(null, 'b', false, true, false, false).?);
    try t.expectEqual(Command.select_right, textCommand(null, 'f', false, true, false, true).?);

    try t.expectEqual(Command.move_doc_start, textCommand(.home, 0, false, false, false, false).?);
    try t.expectEqual(Command.select_doc_end, textCommand(.end, 0, false, false, false, true).?);

    // Unmodified arrows/backspace stay on standard key / UIKeyInput paths.
    try t.expectEqual(@as(?Command, null), textCommand(.left, 0, false, false, false, false));
    try t.expectEqual(@as(?Command, null), textCommand(.backspace, 0, false, false, false, false));
    // Mixed Command+Option combinations do not misfire text commands.
    try t.expectEqual(@as(?Command, null), textCommand(.left, 0, true, false, true, false));
}

test "apple hardware keyboard commands act across wrapped URL, CJK and blank rows in TextArea" {
    const Area = struct {
        buf: ui.TextBuffer = .{},
        fn view(s: *@This(), c: *ui.Context) void {
            _ = ui.textArea(c, &s.buf, .{ .width = .{ .px = 90 } });
        }
    };
    const url = "https://example.test/one/two/three";
    const cjk = "日本語の長い文章テスト";
    const doc = url ++ "\n\n" ++ cjk;

    var s: Area = .{};
    defer s.buf.deinit();
    s.buf.set(doc);
    s.buf.want_caret = 20;
    s.buf.focus();
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&s, Area.view), .{ .width = 200, .height = 200 });
    defer tester.deinit();

    // Command+Left moves to start of wrapped visual line (<= 20, >= 0); Shift+Right selects toward visual end.
    tester.textOps(&.{.{ .command = textCommand(.left, 0, true, false, false, false).? }});
    const after_cmd_left = tester.ctx.focused_text.?;
    try std.testing.expectEqual(after_cmd_left.anchor, after_cmd_left.caret);
    try std.testing.expect(after_cmd_left.caret <= 20);

    tester.textOps(&.{.{ .command = textCommand(.right, 0, true, false, false, true).? }});
    const after_cmd_shift_right = tester.ctx.focused_text.?;
    try std.testing.expectEqual(after_cmd_left.caret, after_cmd_shift_right.anchor);
    try std.testing.expect(after_cmd_shift_right.caret > after_cmd_left.caret);
    try std.testing.expect(after_cmd_shift_right.caret <= url.len);

    // Ctrl+A / Ctrl+E / Option+Up / Option+Down move to paragraph bounds across soft wraps.
    s.buf.want_caret = 20;
    tester.frame();
    tester.textOps(&.{.{ .command = textCommand(null, 'a', false, true, false, false).? }});
    try std.testing.expectEqual(@as(usize, 0), tester.ctx.focused_text.?.caret);

    tester.textOps(&.{.{ .command = textCommand(.down, 0, false, false, true, true).? }});
    try std.testing.expectEqual(@as(usize, 0), tester.ctx.focused_text.?.anchor);
    try std.testing.expectEqual(url.len, tester.ctx.focused_text.?.caret);

    // Option+Down steps from end of URL through the blank row into CJK paragraph end.
    tester.textOps(&.{.{ .command = textCommand(.down, 0, false, false, true, false).? }});
    try std.testing.expectEqual(url.len, tester.ctx.focused_text.?.caret);
    tester.textOps(&.{.{ .command = textCommand(.down, 0, false, false, true, false).? }});
    try std.testing.expectEqual(url.len + 1, tester.ctx.focused_text.?.caret);
    tester.textOps(&.{.{ .command = textCommand(.down, 0, false, false, true, false).? }});
    try std.testing.expectEqual(doc.len, tester.ctx.focused_text.?.caret);

    // Option+Up steps back to CJK start, blank row, then URL start.
    tester.textOps(&.{.{ .command = textCommand(.up, 0, false, false, true, false).? }});
    try std.testing.expectEqual(url.len + 2, tester.ctx.focused_text.?.caret);
    tester.textOps(&.{.{ .command = textCommand(.up, 0, false, false, true, false).? }});
    try std.testing.expectEqual(url.len + 1, tester.ctx.focused_text.?.caret);
    tester.textOps(&.{.{ .command = textCommand(.up, 0, false, false, true, false).? }});
    try std.testing.expectEqual(@as(usize, 0), tester.ctx.focused_text.?.caret);

    // Blank row Ctrl+K deletes the newline so CJK paragraph joins upward cleanly.
    s.buf.want_caret = url.len + 1;
    tester.frame();
    tester.textOps(&.{.{ .command = textCommand(null, 'k', false, true, false, false).? }});
    try std.testing.expectEqualStrings(url ++ "\n" ++ cjk, s.buf.text());

    // Command+Down + Command+Backspace deletes to start of CJK visual row cleanly without splitting UTF-8.
    tester.textOps(&.{.{ .command = textCommand(.down, 0, true, false, false, false).? }});
    try std.testing.expectEqual(s.buf.text().len, tester.ctx.focused_text.?.caret);
    const len_before_bs = s.buf.text().len;
    tester.textOps(&.{.{ .command = textCommand(.backspace, 0, true, false, false, false).? }});
    try std.testing.expect(std.unicode.utf8ValidateSlice(s.buf.text()));
    try std.testing.expect(s.buf.text().len < len_before_bs);
    try std.testing.expect(s.buf.text().len >= url.len + 1);
}
