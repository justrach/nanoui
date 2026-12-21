//! The GTK IM context's password mode, against a hidden window. They need a
//! display (CI runs them under Xvfb) and skip without one.

const std = @import("std");
const testing = std.testing;
const gtk = @import("gtk.zig");
const fixture = @import("tests_window.zig");
const Editor = @import("../ui/tests_clipboard.zig").Editor;

fn contextId(im: *anyopaque) []const u8 {
    const get: *const fn (*anyopaque) callconv(.c) ?[*:0]const u8 =
        @ptrCast(@alignCast(std.c.dlsym(null, "gtk_im_multicontext_get_context_id").?));
    return std.mem.span(get(im) orelse "");
}

test "GTK password fields type through the simple IM context and restore the default" {
    const app = try fixture.makeApp(testing.allocator);
    defer app.destroy();
    var editor: Editor = .{};
    defer editor.buf.deinit();
    const win = try app.newWindow(.{ .visible = false, .content = .{ .view = .init(&editor, Editor.view) } });
    const s = win.surface.?;
    s.size = .{ .w = 300, .h = 150 };
    editor.buf.focus();
    s.frame();
    var original_buf: [64]u8 = undefined;
    const original = original_buf[0..contextId(s.im).len];
    @memcpy(original, contextId(s.im));

    editor.password = true;
    s.frame();
    try testing.expect(s.ctx.focused_password);
    try testing.expectEqualStrings("gtk-im-context-simple", contextId(s.im));
    // The simple context's commits (plain keys, dead keys, Compose) still type.
    fixture.emit(s.im, "commit", .{@as([*:0]const u8, "é")});
    try testing.expectEqualStrings("é", editor.buf.text());

    editor.password = false;
    s.frame();
    try testing.expectEqualStrings(original, contextId(s.im));
    fixture.emit(s.im, "commit", .{@as([*:0]const u8, "你")});
    try testing.expectEqualStrings("é你", editor.buf.text());
}
