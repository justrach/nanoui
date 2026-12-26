//! Real GtkWindows, kept hidden. Exercise both GTK generations on X11 and
//! GTK 4.24+ on a Wayland compositor offering ext-background-effect-v1.
const std = @import("std");
const testing = std.testing;
const ui = @import("../ui/ui.zig");
const gtk = @import("gtk.zig");
const Backdrop = @import("../window_types.zig").Backdrop;
const makeApp = @import("tests_window.zig").makeApp;

const Content = struct {
    solid: bool = false,

    fn view(self: *Content, c: *ui.Context) void {
        if (self.solid) c.node(0).style.background = ui.Color.hex(0x112233);
    }
};

fn hasClass(win: *gtk.Widget, name: [*:0]const u8) bool {
    if (!gtk.v4) return false;
    const has: *const fn (*gtk.Widget, [*:0]const u8) callconv(.c) c_int =
        @ptrCast(@alignCast(std.c.dlsym(null, "gtk_widget_has_css_class").?));
    return has(win, name) != 0;
}

test "Backdrop: GTK resolves aliases, switches CSS and preserves the root background" {
    const app = try makeApp(testing.allocator);
    defer app.destroy();
    // CPU windows must not select GL for the rest of the process.
    const renderer = std.c.getenv("GSK_RENDERER");
    var content: Content = .{};
    const w = try app.newWindow(.{
        .visible = false,
        .backdrop = .auto,
        .content = .{ .view = .init(&content, Content.view) },
    });
    const win = w.gtkwindow.?;
    const s = w.surface.?;
    try testing.expectEqual(renderer, std.c.getenv("GSK_RENDERER"));
    s.size = .{ .w = 240, .h = 160 };
    const can = w.supportsBackdrop(.background_effect);
    if (!gtk.v4 or @import("x11.zig").isX11()) try testing.expect(!can);
    try testing.expect(w.supportsBackdrop(.none));
    try testing.expect(!w.supportsBackdrop(.mica));
    try testing.expect(!w.supportsBackdrop(.liquid_glass));
    const want: Backdrop = if (can) .background_effect else .none;
    try testing.expectEqual(want, w.effectiveBackdrop());
    for ([_]Backdrop{ .none, .auto, .blur, .background_effect, .mica, .blur, .none }) |b| {
        const on = can and b != .none and b != .mica;
        w.setBackdrop(b, .{ .opacity = 0.4 });
        s.frame();
        try testing.expectEqual(on, w.effectiveBackdrop().isMaterial());
        try testing.expectEqual(on, hasClass(win, "nanoui-blur"));
        // Switching materials keeps GTK decorations and edge resizing intact.
        try testing.expect(gtk.api.gtk_window_get_decorated(win) != 0);
        try testing.expect(gtk.api.gtk_window_get_resizable(win) != 0);
        try testing.expectEqual(on, s.ctx.transparent_root);
        try testing.expectEqual(@as(f32, if (on) 0 else 1), s.shown().clear.a);
        try testing.expectEqual(@as(f32, if (on) 0.4 else 1), s.ctx.node(0).style.background.?.a);
    }
    content.solid = true;
    w.setBackdrop(.auto, .{ .opacity = 0.3 });
    s.frame();
    try testing.expectEqual(ui.Color.hex(0x112233), s.ctx.node(0).style.background.?);
}

test {
    _ = @import("backdrop.zig");
    _ = @import("transparent.zig");
}

test "Backdrop: syncing the same material from a GTK view lets the window go idle" {
    const Sync = struct {
        window: ?*@import("window.zig").Window = null,
        mode: Backdrop = .none,

        fn view(self: *@This(), _: *ui.Context) void {
            if (self.window) |w| w.setBackdrop(self.mode, .{ .opacity = 0.4 });
        }
    };
    const app = try makeApp(testing.allocator);
    defer app.destroy();
    var sync: Sync = .{};
    const w = try app.newWindow(.{ .visible = false, .content = .{ .view = .init(&sync, Sync.view) } });
    sync.window = w;
    const s = w.surface.?;
    s.size = .{ .w = 240, .h = 160 };
    // A frame that asks for another on every build would never drain.
    for ([_]Backdrop{ .none, .auto, .blur, .mica }) |mode| {
        sync.mode = mode;
        s.frame();
        for (0..64) |_| {
            if (s.idle == 0) break;
            _ = gtk.api.g_main_context_iteration(null, 0);
        }
        try testing.expectEqual(0, s.idle);
        w.setBackdrop(mode, .{ .opacity = 0.7 });
        try testing.expectEqual(w.effectiveBackdrop().isMaterial(), s.idle != 0);
    }
}

test "Backdrop: removing blur preserves an undecorated window's own transparency" {
    const app = try makeApp(testing.allocator);
    defer app.destroy();
    var content: Content = .{};
    const w = try app.newWindow(.{
        .visible = false,
        .decorations = false,
        .transparent = true,
        .content = .{ .view = .init(&content, Content.view) },
    });
    const before = w.transparent;
    w.setBackdrop(.blur, .{ .opacity = 0.5 });
    w.setBackdrop(.none, .{});
    const s = w.surface.?;
    s.size = .{ .w = 240, .h = 160 };
    s.frame();
    try testing.expectEqual(before, w.transparent);
    try testing.expectEqual(before != .none, s.ctx.transparent_root);
    try testing.expectEqual(0, s.ctx.root_alpha);
    if (gtk.v4) try testing.expect(hasClass(w.gtkwindow.?, "nanoui-transparent"));
    try testing.expect(!hasClass(w.gtkwindow.?, "nanoui-blur"));
}

test "Backdrop: a view that skips its root's background in an ordinary window is over the theme's" {
    const app = try makeApp(testing.allocator);
    defer app.destroy();
    const Bare = struct {
        fn view(_: *@This(), c: *ui.Context) void {
            c.transparent_root = true;
        }
    };
    var bare: Bare = .{};
    const w = try app.newWindow(.{ .visible = false, .content = .{ .view = .init(&bare, Bare.view) } });
    const s = w.surface.?;
    s.size = .{ .w = 240, .h = 160 };
    for (0..2) |_| {
        s.frame();
        try testing.expectEqual(s.ctx.theme.background, s.shown().clear);
    }
}
