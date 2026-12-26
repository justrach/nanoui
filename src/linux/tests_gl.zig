//! What OpenGL drew a window with goes with the window. It needs a display
//! with OpenGL (CI has llvmpipe under Xvfb) and skips without one.

const std = @import("std");
const testing = std.testing;
const gl = @import("../ui/gl.zig");
const gtk = @import("gtk.zig");
const ui = @import("../ui/ui.zig");
const makeApp = @import("tests_window.zig").makeApp;

const Page = struct {
    fn view(_: *Page, c: *ui.Context) void {
        ui.text(c, "window", .{});
    }
};

/// Hears `texture` deleted while a context is current.
const Deletion = struct {
    var texture: u32 = 0;
    var heard = false;
    var real: @TypeOf(gl.api.glDeleteTextures) = undefined;

    fn delete(n: i32, names: *const u32) callconv(.c) void {
        if (names.* == texture and gl.api.glGetString(gl.VERSION) != null) heard = true;
        real(n, names);
    }
};

test "a closed GTK 4 window deletes its OpenGL textures" {
    const app = try makeApp(testing.allocator);
    defer app.destroy();
    if (!gtk.v4) return error.SkipZigTest;
    // Since GTK 4.4. Asked first, as an area that can't have a context logs an error.
    const prepare: *const fn (?*anyopaque, ?*anyopaque) callconv(.c) c_int = @ptrCast(@alignCast(std.c.dlsym(null, "gdk_display_prepare_gl") orelse return error.SkipZigTest));
    if (prepare(gtk.api.gdk_display_get_default(), null) == 0) return error.SkipZigTest;
    app.cpu_only = false;
    var page: Page = .{};
    const win = try app.newWindow(.{ .width = 200, .height = 120, .visible = false, .content = .{ .view = .init(&page, Page.view) } });
    const realize: *const fn (*anyopaque) callconv(.c) void = @ptrCast(@alignCast(std.c.dlsym(null, "gtk_widget_realize").?));
    realize(win.surface.?.area);
    Deletion.texture = win.surface.?.renderer.?.images;
    Deletion.real = gl.api.glDeleteTextures;
    defer gl.api.glDeleteTextures = Deletion.real;
    gl.api.glDeleteTextures = Deletion.delete;
    win.close();
    // The tests after this one start with nothing of the window waiting.
    for (0..64) |_| if (gtk.api.g_main_context_iteration(null, 0) == 0) break;
    try testing.expect(Deletion.heard);
}
