//! GTK's own window controls, with no visible window. Run under both GTKs.
const std = @import("std");
const testing = std.testing;
const gtk = @import("gtk.zig");
const titlebar = @import("titlebar.zig");
const surface = @import("surface.zig");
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
    // GTK 4 drops the buttons before the window says it closed.
    const Closed = struct {
        fn run(ctx_: *anyopaque, closed: *@import("window.zig").Window) void {
            const let_go: *bool = @ptrCast(@alignCast(ctx_));
            let_go.* = closed.controls == null;
        }
    };
    var let_go = false;
    win.on_close = .{ .ctx = &let_go, .func = Closed.run };
    win.close();
    try testing.expect(let_go);
    layout(settings, "close:");
}

test "GTK 4 title bar centers once after a GL snapshot and cancels on close" {
    const app = try makeApp(testing.allocator);
    defer app.destroy();
    if (!gtk.v4) return error.SkipZigTest;
    const settings = gtk.api.gtk_settings_get_default().?;
    defer gtk.api.gtk_settings_reset_property(settings, "gtk-decoration-layout");
    layout(settings, ":close");
    var demo: Demo = .{};
    const win = try app.newWindow(.{ .visible = false, .title_bar = .hidden, .content = .{ .view = .init(&demo, Demo.view) } });
    const controls = &win.controls.?;
    const bar = controls.sides[1];
    const top = controls.room.top;
    const before = gtk.api.gtk_widget_get_margin_top(bar);
    controls.center(top + 40, true);
    const pending = controls.center_idle;
    try testing.expect(pending != 0);
    controls.center(top + 60, true);
    try testing.expectEqual(pending, controls.center_idle);
    try testing.expectEqual(before, gtk.api.gtk_widget_get_margin_top(bar));
    for (0..64) |_| {
        if (controls.center_idle == 0) break;
        _ = gtk.api.g_main_context_iteration(null, 0);
    }
    try testing.expectEqual(0, controls.center_idle);
    try testing.expectEqual(30, gtk.api.gtk_widget_get_margin_top(bar));
    controls.center(top + 20, true);
    const last = controls.center_idle;
    win.close();
    try testing.expect(gtk.api.g_main_context_find_source_by_id(null, last) == null);
}

const Handle = struct {
    doubles: u32 = 0,
    fn view(self: *Handle, c: *ui.Context) void {
        const i = c.open(.{ .width = .fill, .height = .{ .px = 40 }, .window_drag = true }, null);
        defer c.end();
        if (c.interact(i, .{}).double_clicked) self.doubles += 1;
    }
};

test "a borderless window's drag box keeps its double click and does not zoom" {
    const app = try makeApp(testing.allocator);
    defer app.destroy();
    var handle: Handle = .{};
    const win = try app.newWindow(.{ .visible = false, .decorations = false, .content = .{ .view = .init(&handle, Handle.view) } });
    const s = win.surface.?;
    const saved = Moves.intercept();
    defer saved.restore();
    s.size = .{ .w = 300, .h = 200 };
    s.frame();
    s.pointerAt(20, 15, 0);
    s.ctx.input.click_count = 1;
    try testing.expect(titlebar.press(s, false));
    surface.released(s);
    // GTK 3 sends the regular second press before GDK_2BUTTON_PRESS.
    if (!gtk.v4) try testing.expect(titlebar.press(s, false));
    s.ctx.input.click_count = 2;
    try testing.expect(!titlebar.press(s, true));
    // `onPressed` follows on GTK 4; on GTK 3 the press is already in.
    if (gtk.v4) s.ctx.pointerDown();
    try testing.expect(s.ctx.input.down);
    s.frame();
    surface.released(s);
    try testing.expectEqual(1, handle.doubles);
    try testing.expect(!win.isMaximized());
    try testing.expectEqual(0, Moves.count);
}

// Stand in for the window manager. The hidden window and an ordinary
// GObject stand in for the target surface and the press's device.
pub const Moves = union(enum) {
    three: gtk.Api3,
    four: gtk.Api4,

    pub var count: usize = 0;
    pub var device: *anyopaque = undefined;
    pub var time: u32 = 0;
    pub var x: f64 = 0;
    pub var y: f64 = 0;

    pub fn intercept() Moves {
        count = 0;
        if (gtk.v4) {
            const saved: Moves = .{ .four = gtk.v4api };
            gtk.v4api.gtk_native_get_surface = surfaceOf;
            gtk.v4api.gdk_toplevel_begin_move = move;
            return saved;
        }
        const saved: Moves = .{ .three = gtk.v3 };
        gtk.v3.gtk_widget_get_window = surfaceOf;
        gtk.v3.gdk_window_begin_move_drag_for_device = move3;
        return saved;
    }

    pub fn restore(self: Moves) void {
        switch (self) {
            .three => |api| gtk.v3 = api,
            .four => |api| gtk.v4api = api,
        }
    }

    fn surfaceOf(w: *gtk.Widget) callconv(.c) ?*anyopaque {
        return w;
    }

    fn move3(w: *anyopaque, d: *anyopaque, button: c_int, px: c_int, py: c_int, t: u32) callconv(.c) void {
        move(w, d, button, @floatFromInt(px), @floatFromInt(py), t);
    }

    fn move(_: *anyopaque, d: *anyopaque, button: c_int, px: f64, py: f64, t: u32) callconv(.c) void {
        std.debug.assert(button == 1);
        count += 1;
        device = d;
        time = t;
        x = px;
        y = py;
    }
};

test "a title bar double click zooms once without starting a compositor move" {
    try checkTitleBar(false);
    try checkTitleBar(true);
}

fn checkTitleBar(hide_buttons: bool) !void {
    const app = try makeApp(testing.allocator);
    defer app.destroy();
    var demo: Demo = .{};
    const win = try app.newWindow(.{
        .visible = false,
        .title_bar = .hidden,
        .hide_caption_buttons = hide_buttons,
        .content = .{ .view = .init(&demo, Demo.view) },
    });
    const s = win.surface.?;
    try testing.expect(gtk.api.gtk_window_get_decorated(win.gtkwindow.?) != 0);
    try testing.expect(gtk.api.gtk_window_get_resizable(win.gtkwindow.?) != 0);
    try testing.expectEqual(hide_buttons, win.controls == null);
    if (hide_buttons) try testing.expectEqual(ui.Edges{}, s.ctx.title_bar_insets);
    // Intercept the calls that would reach the window manager. GTK itself
    // still decides how far a press can move before it becomes a drag.
    const Probe = struct {
        var zooms: usize = 0;
        fn maximized(_: *gtk.Widget) callconv(.c) c_int {
            return @intCast(zooms % 2);
        }
        fn maximize(_: *gtk.Widget) callconv(.c) void {
            std.debug.assert(zooms == 0);
            zooms += 1;
        }
        fn restore(_: *gtk.Widget) callconv(.c) void {
            std.debug.assert(zooms == 1);
            zooms += 1;
        }
    };
    const saved = gtk.api;
    defer gtk.api = saved;
    Probe.zooms = 0;
    const saved_moves = Moves.intercept();
    defer saved_moves.restore();
    gtk.api.gtk_window_is_maximized = Probe.maximized;
    gtk.api.gtk_window_maximize = Probe.maximize;
    gtk.api.gtk_window_unmaximize = Probe.restore;
    for (1..3) |expected| {
        win.drag.down(s.area, 123, 100, 15);
        s.pointerAt(100, 15, 0);
        try testing.expect(titlebar.press(s, false));
        win.drag.motion(win, 101, 15);
        s.pointerAt(101, 15, gtk.button1_mask);
        surface.moved(s, gtk.button1_mask);
        win.drag.cancel();
        surface.released(s);
        win.drag.down(s.area, 456, 101, 15);
        // GTK 3 sends the regular second press before GDK_2BUTTON_PRESS.
        if (!gtk.v4) try testing.expect(titlebar.press(s, false));
        try testing.expect(titlebar.press(s, true));
        win.drag.motion(win, 200, 15);
        surface.released(s);
        try testing.expectEqual(expected, Probe.zooms);
        try testing.expectEqual(0, Moves.count);
    }
    win.drag.down(s.area, 789, 101, 15);
    try testing.expect(titlebar.press(s, false));
    win.drag.motion(win, 240, 16);
    win.drag.motion(win, 260, 16);
    try testing.expectEqual(1, Moves.count);
    surface.released(s);
    s.pointerAt(100, 90, 0);
    try testing.expect(!titlebar.press(s, false));
}
