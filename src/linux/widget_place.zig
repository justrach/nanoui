//! Where an overlay is on the screen under GTK 4, which has no call for it:
//! on X11 nanoui moves the window itself (`XMoveWindow`) and reads back
//! where it is, as GTK 3 does. Only an undecorated window that asked for
//! something of `window_widget.zig`'s: others are the window manager's to
//! place, and Wayland tells no window where it is. When it moves is
//! decided in `place_model.Place`; this carries it out.
const std = @import("std");
const clock = @import("../ui/clock.zig");
const gtk = @import("gtk.zig");
const x11 = @import("x11.zig");
const place_model = @import("place_model.zig");
const Window = @import("window.zig").Window;

/// GTK 4's monitors.
const Api = struct {
    gdk_display_get_monitors: *const fn (display: *anyopaque) callconv(.c) ?*anyopaque,
    gdk_monitor_get_geometry: *const fn (monitor: *anyopaque, geometry: *gtk.Rectangle) callconv(.c) void,
    gtk_widget_get_mapped: *const fn (w: *gtk.Widget) callconv(.c) c_int,
};
var api: Api = undefined;
var loaded: ?bool = null;

fn load() bool {
    if (loaded) |l| return l;
    loaded = blk: {
        const lib = std.c.dlopen("libgtk-4.so.1", .{ .LAZY = true }) orelse break :blk false;
        inline for (@typeInfo(Api).@"struct".field_names) |name| {
            @field(api, name) = @ptrCast(@alignCast(std.c.dlsym(lib, name) orelse break :blk false));
        }
        break :blk true;
    };
    return loaded.?;
}

/// nanoui may come to place this window: what is asked is remembered, also
/// before `setAlwaysOnTop` makes an overlay of it.
fn ours(self: *const Window) bool {
    const w = &self.widget;
    return gtk.v4 and !w.layer and !w.want.decorations and x11.isX11() and load();
}

fn placeable(self: *const Window) bool {
    return self.widget.hooked and ours(self);
}

fn shown(win: *gtk.Widget) bool {
    return api.gtk_widget_get_mapped(win) != 0;
}

/// Where the window is, in pixels.
fn here(self: *Window, win: *gtk.Widget) ?[2]c_int {
    const h = x11.handle(win) orelse return null;
    const c = h.corners() orelse return null;
    return self.widget.place.seen(c);
}

/// `Window.setPosition` and `Window.center` under GTK 4: at once where the
/// window is shown, and otherwise as it is next shown.
pub fn ask(self: *Window, win: *gtk.Widget, spot: place_model.Spot) void {
    if (!ours(self)) return;
    const at = if (shown(win)) here(self, win) else null;
    self.widget.place.ask(spot, at);
    if (at != null and self.widget.hooked) moveTo(self, win, spot);
}

/// The window has just been hooked (`window_widget.hook`), and may be shown
/// and in a manager's hands already.
pub fn onHook(self: *Window, win: *gtk.Widget) void {
    if (!placeable(self) or !shown(win)) return;
    const h = x11.handle(win) orelse return;
    self.widget.place.held = h.hold() != .none;
    if (!self.widget.place.held) onMap(self, win);
}

/// GTK has just mapped the window. A manager places it as it takes it on:
/// it is moved again then.
pub fn onMap(self: *Window, win: *gtk.Widget) void {
    if (!placeable(self)) return;
    if (self.widget.place.spot) |spot| moveTo(self, win, spot);
}

/// A window manager has changed its hold on the shown window.
pub fn onHold(self: *Window, win: *gtk.Widget, hold: x11.Handle.Hold) void {
    if (!placeable(self)) return;
    switch (hold) {
        .shown => if (self.widget.place.taken(here(self, win))) |spot| moveTo(self, win, spot),
        // Out of view, and the manager's still.
        .away => {},
        .none => self.widget.place.released(),
    }
}

/// The window is somewhere else, or of another size.
pub fn onConfigured(self: *Window, win: *gtk.Widget) void {
    const place = &self.widget.place;
    // Only while something waits to be seen: a drag says so at every step.
    if (place.from == null and place.sent == null) return;
    if (placeable(self)) _ = here(self, win);
}

/// The window is about to be hidden or closed: shown again it is where it
/// is now, wherever the user has put it, and `on_close` can still ask. Before
/// GTK unmaps it, while a manager's frame is still around it.
pub fn keep(self: *Window) void {
    const win = self.gtkwindow orelse return;
    if (!placeable(self) or !shown(win)) return;
    self.widget.place.keep(here(self, win), clock.now());
}

pub fn onUnmap(self: *Window) void {
    self.widget.place.hidden();
}

/// Where the window is, or will be once it is shown and a manager has put
/// it there, in points; null where nanoui doesn't place it.
pub fn where(self: *Window, win: *gtk.Widget) ?[2]f64 {
    const place = &self.widget.place;
    // Closing, it is followed no longer, but `keep` has said.
    if (!placeable(self) and !(self.widget.closing and place.spot != null and ours(self))) return null;
    if (!place.held) if (place.spot) |spot| {
        if (spot == .points) return spot.points;
        return inPoints(win, pixelsOf(win, spot) orelse return null);
    };
    return inPoints(win, here(self, win) orelse return null);
}

fn moveTo(self: *Window, win: *gtk.Widget, spot: place_model.Spot) void {
    const h = x11.handle(win) orelse return;
    const at = pixelsOf(win, spot) orelse return;
    if (h.corners()) |from| self.widget.place.sending(at, from, clock.now());
    h.move(at[0], at[1]);
}

fn pixelsOf(win: *gtk.Widget, spot: place_model.Spot) ?[2]c_int {
    const scale = scaleOf(win);
    switch (spot) {
        // The app's own choice, off the screen too.
        .points => |p| return .{ place_model.pixels(p[0], scale), place_model.pixels(p[1], scale) },
        .pixels => |p| {
            var buf: [16][4]c_int = undefined;
            return place_model.onScreen(monitors(scale, &buf), p, sizeOf(win, scale));
        },
        .centered => {
            var buf: [16][4]c_int = undefined;
            return place_model.middle(underPointer(monitors(scale, &buf)) orelse return null, sizeOf(win, scale));
        },
    }
}

fn inPoints(win: *gtk.Widget, at: [2]c_int) [2]f64 {
    const scale = scaleOf(win);
    return .{ @as(f64, @floatFromInt(at[0])) / scale, @as(f64, @floatFromInt(at[1])) / scale };
}

fn scaleOf(win: *gtk.Widget) f64 {
    return @floatFromInt(@max(1, gtk.api.gtk_widget_get_scale_factor(win)));
}

/// The window's size in pixels: the default one, which GTK 4 keeps at the
/// size the window has, and `setSize` has set before it is laid out again.
fn sizeOf(win: *gtk.Widget, scale: f64) [2]c_int {
    var w: c_int = 0;
    var h: c_int = 0;
    gtk.v4api.gtk_window_get_default_size(win, &w, &h);
    if (w <= 0) w = gtk.api.gtk_widget_get_allocated_width(win);
    if (h <= 0) h = gtk.api.gtk_widget_get_allocated_height(win);
    return .{ place_model.pixels(@floatFromInt(w), scale), place_model.pixels(@floatFromInt(h), scale) };
}

/// The monitors into `buf`: x, y, width and height in pixels.
fn monitors(scale: f64, buf: [][4]c_int) [][4]c_int {
    const display = gtk.api.gdk_display_get_default() orelse return buf[0..0];
    const list = api.gdk_display_get_monitors(display) orelse return buf[0..0];
    const n = @min(buf.len, gtk.v4api.g_list_model_get_n_items(list));
    var filled: usize = 0;
    for (0..n) |i| {
        const monitor = gtk.v4api.g_list_model_get_item(list, @intCast(i)) orelse continue;
        defer gtk.api.g_object_unref(monitor);
        var r: gtk.Rectangle = undefined;
        api.gdk_monitor_get_geometry(monitor, &r);
        for ([_]c_int{ r.x, r.y, r.width, r.height }, 0..) |v, k| buf[filled][k] = place_model.pixels(@floatFromInt(v), scale);
        filled += 1;
    }
    return buf[0..filled];
}

/// The monitor the pointer is on, where GTK 3 centers a window; else the first.
fn underPointer(all: []const [4]c_int) ?[4]c_int {
    if (all.len == 0) return null;
    const root = x11.root() orelse return all[0];
    const p = root.pointer() orelse return all[0];
    for (all) |m| if (p[0] >= m[0] and p[0] < m[0] + m[2] and p[1] >= m[1] and p[1] < m[1] + m[3]) return m;
    return all[0];
}
