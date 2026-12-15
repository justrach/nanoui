//! Soft-wrap caret affinity: End / Up / Down already set `wrap_end`; a
//! pointer click past a wrapped row's end currently does not (#512).
//! Named apart from `tests_caret_affinity.zig` so #513 can add that file
//! without an add/add conflict; drop this allowance when the click stays
//! on the row.
const std = @import("std");
const testing = std.testing;
const ui = @import("ui.zig");
const expect_issue = @import("expect_issue.zig");

test "text area click past a soft-wrapped row's end stays on that row" {
    const texts = [_][]const u8{
        "abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyz",
        "aaaa bbbb cccc dddd eeee ffff gggg",
    };
    for (texts) |body| {
        const Area = struct {
            buf: ui.TextBuffer = .{},
            fn view(s: *@This(), c: *ui.Context) void {
                c.focus = c.peekId(null);
                _ = ui.textArea(c, &s.buf, .{ .width = .{ .px = 52 }, .min_lines = 3, .max_lines = 6, .bare = false });
            }
        };
        var s: Area = .{};
        defer s.buf.deinit();
        s.buf.set(body);
        var t: ui.Tester = undefined;
        try t.init(testing.allocator, .init(&s, Area.view), .{ .width = 240, .height = 160 });
        defer t.deinit();
        t.settle(0.1);
        s.buf.want_caret = 0;
        t.settle(0.1);
        const ft = t.ctx.focused_text orelse return error.NoFocusedText;
        const area = ft.area orelse return error.NoArea;
        const lines = t.ctx.text.wrap(s.buf.text(), area.style, area.width);
        try testing.expect(lines.len >= 2);
        const boundary = lines[1].start;
        const first = ft.caret_rect;
        t.click(first.x + lines[0].width + 6, first.y + first.h * 0.35);
        const after = t.ctx.focused_text orelse return error.NoFocusedText;
        try testing.expectEqual(boundary, after.caret);
        const jumped = after.caret_rect.y > first.y + first.h * 0.5;
        try expect_issue.open(512, jumped, "click past a wrapped row's end put the caret on the next row");
    }
}
