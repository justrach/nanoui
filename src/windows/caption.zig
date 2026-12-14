//! Native views draw the Kit buttons in the same frame as their content.
const std = @import("std");
const ui = @import("../ui/ui.zig");
const kit = @import("../kit/caption.zig");
const Window = @import("window.zig").Window;

pub fn nativeView(win: *Window) ui.View {
    const view = win.view.?;
    if (!win.auto_caption) return view;
    var wrapped = ui.View.init(win, build);
    wrapped.font_defaults = view.font_defaults;
    if (view.after_frame != null) wrapped.after_frame = afterFrame;
    return wrapped;
}

fn afterFrame(ptr: *anyopaque, c: *ui.Context) void {
    const win: *Window = @ptrCast(@alignCast(ptr));
    const view = win.view.?;
    view.after_frame.?(view.ptr, c);
}

fn insets(win: *Window) ui.Edges {
    if (win.full_screen) return .{};
    const count: f32 = if (win.resizable) 3 else 2;
    return .{ .right = count * kit.width, .top = kit.height };
}

fn build(win: *Window, c: *ui.Context) void {
    const view = win.view.?;
    const room = insets(win);
    c.title_bar_insets = room;
    view.build(view.ptr, c);
    if (room.right == 0) return;

    const width = room.right;
    const height = std.math.clamp(c.title_bar_height, kit.height, @max(kit.height, c.size.h));
    ui.key(c, "nanoui-caption");
    const bar = ui.div(c).row().fixed().offset(c.size.w - width, 0).w(width).h(height).itemsStretch().layer(1);
    defer bar.end();
    kit.captionButtons(c, NativeButtons{ .win = win, .ctx = c }, .{ .height = height, .maximizable = win.resizable });
}

const NativeButtons = struct {
    win: *Window,
    ctx: *ui.Context,

    pub fn minimize(self: NativeButtons) void {
        self.win.minimize();
    }

    pub fn isMaximized(self: NativeButtons) bool {
        return self.win.isMaximized();
    }

    pub fn zoom(self: NativeButtons) void {
        self.win.zoom();
    }

    pub fn close(self: NativeButtons) void {
        // The surface closes after the frame. A snapshot has no HWND, so
        // Window.close would free the window while the Tester still draws it.
        self.ctx.requestClose();
    }
};
