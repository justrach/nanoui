//! GTK's own window controls, with no visible window. Run under both GTKs.
const std = @import("std");
const testing = std.testing;
const gtk = @import("gtk.zig");
const ui = @import("../ui/ui.zig");
const makeApp = @import("tests_window.zig").makeApp;

const Demo = struct {
    height: f32 = 40,
    fn view(self: *Demo, c: *ui.Context) void {
        c.title_bar_height = @max(self.height, c.title_bar_insets.top);
        ui.text(c, "content", .{});
    }
};

fn layout(settings: *anyopaque, value: [*:0]const u8) void {
    gtk.api.g_object_set(settings, "gtk-decoration-layout", value, @as(?*anyopaque, null));
}

test "hidden title bar follows GTK button placement, fullscreen and teardown" {
    const app = try makeApp(testing.allocator);
    defer app.destroy();
    const settings = gtk.api.gtk_settings_get_default().?;
    defer gtk.api.gtk_settings_reset_property(settings, "gtk-decoration-layout");
    layout(settings, "menu:minimize,maximize,close");
    var demo: Demo = .{};
    const content = @import("window.zig").Content{ .view = .init(&demo, Demo.view) };
    const plain = try app.newWindow(.{ .visible = false, .hide_caption_buttons = true, .content = content });
    const bare = try app.newWindow(.{ .visible = false, .title_bar = .hidden, .decorations = false, .content = content });
    const win = try app.newWindow(.{ .visible = false, .title_bar = .hidden, .content = content });
    try testing.expect(plain.controls == null and !plain.title_band);
    try testing.expect(bare.controls == null and !bare.title_band);
    try testing.expect(gtk.api.gtk_window_get_decorated(win.gtkwindow.?) != 0);
    const ctx = &win.surface.?.ctx;
    const setDirection: *const fn (*gtk.Widget, c_int) callconv(.c) void =
        @ptrCast(@alignCast(std.c.dlsym(null, "gtk_widget_set_direction").?));
    for (win.controls.?.sides) |bar| setDirection(bar, 1); // GTK_TEXT_DIR_LTR
    try testing.expectEqual(0, ctx.title_bar_insets.left);
    try testing.expect(ctx.title_bar_insets.right > 0);
    try testing.expect(ctx.title_bar_insets.top > 0);
    const all = ctx.title_bar_insets.right;
    layout(settings, ":close");
    try testing.expect(ctx.title_bar_insets.right > 0 and ctx.title_bar_insets.right < all);
    layout(settings, "close:minimize,maximize");
    try testing.expect(ctx.title_bar_insets.left > 0);
    try testing.expect(ctx.title_bar_insets.right > 0);
    const top = ctx.title_bar_insets.top;
    win.surface.?.size = .{ .w = 560, .h = 320 };
    for ([_]f32{ 40, top + 20, top + 9, 40 }) |height| {
        demo.height = height;
        win.surface.?.frame();
        for (win.controls.?.sides, win.controls.?.heights) |bar, h| {
            const margin = gtk.api.gtk_widget_get_margin_top(bar);
            const band: c_int = @intFromFloat(ctx.title_bar_height);
            try testing.expect(h > 0 and @abs(band - (2 * margin + h)) <= 1);
        }
    }
    const both = ctx.title_bar_insets.right;
    win.setResizable(false);
    try testing.expect(ctx.title_bar_insets.right < both);
    win.setResizable(true);
    try testing.expectEqual(both, ctx.title_bar_insets.right);
    try testing.expectEqual(top, ctx.title_bar_insets.top);
    win.setFullScreen(true);
    try testing.expectEqual(0, ctx.title_bar_insets.top);
    win.setFullScreen(false);
    try testing.expect(ctx.title_bar_insets.top > 0);
    layout(settings, ":");
    try testing.expectEqual(0, ctx.title_bar_insets.top);
    layout(settings, "close:");
    try testing.expect(ctx.title_bar_insets.left > 0);
    try testing.expectEqual(0, ctx.title_bar_insets.right);
    for (win.controls.?.sides) |bar| setDirection(bar, 2); // GTK_TEXT_DIR_RTL
    try testing.expectEqual(0, ctx.title_bar_insets.left);
    try testing.expect(ctx.title_bar_insets.right > 0);
    layout(settings, ":close");
    try testing.expect(ctx.title_bar_insets.left > 0);
    try testing.expectEqual(0, ctx.title_bar_insets.right);
    win.close();
    layout(settings, "close:");
}
