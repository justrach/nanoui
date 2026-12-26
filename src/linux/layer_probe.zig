//! Whether the Wayland compositor offers layer surfaces, asked before GTK
//! starts. An overlay (`widget_model.wantsLayer`) is above other windows on
//! Wayland only as one; where there are none (GNOME's compositor has no
//! layer-shell, or gtk4-layer-shell isn't installed) nanoui starts GTK on
//! XWayland instead, whose window manager takes an X11 window's requests.
//! GTK picks its backend once, as it starts, so the answer has to come
//! first: libwayland-client is loaded with dlopen, as GTK is, and its
//! registry read over a connection of its own that is closed again.
const std = @import("std");
const gtk = @import("gtk.zig");
const model = @import("widget_model.zig");

const Global = *const fn (data: ?*anyopaque, registry: *anyopaque, name: u32, interface: [*:0]const u8, version: u32) callconv(.c) void;
const GlobalRemove = *const fn (data: ?*anyopaque, registry: *anyopaque, name: u32) callconv(.c) void;
/// wl_registry_listener.
const Listener = extern struct { global: Global, global_remove: GlobalRemove };

const Api = struct {
    wl_display_connect: *const fn (name: ?[*:0]const u8) callconv(.c) ?*anyopaque,
    wl_display_disconnect: *const fn (display: *anyopaque) callconv(.c) void,
    wl_display_roundtrip: *const fn (display: *anyopaque) callconv(.c) c_int,
    wl_proxy_marshal_constructor: *const fn (proxy: *anyopaque, opcode: u32, interface: *const anyopaque, ...) callconv(.c) ?*anyopaque,
    wl_proxy_add_listener: *const fn (proxy: *anyopaque, listener: *const Listener, data: ?*anyopaque) callconv(.c) c_int,
    wl_proxy_destroy: *const fn (proxy: *anyopaque) callconv(.c) void,
    /// Data, not a function: the registry's description.
    wl_registry_interface: *const anyopaque,
};

/// `wl_display.get_registry`'s opcode.
const get_registry: u32 = 1;

/// The compositor lists `zwlr_layer_shell_v1`. False where there is no
/// compositor to ask.
pub fn offered() bool {
    const lib = std.c.dlopen("libwayland-client.so.0", .{ .LAZY = true }) orelse return false;
    var api: Api = undefined;
    inline for (@typeInfo(Api).@"struct".field_names) |name| {
        @field(api, name) = @ptrCast(@alignCast(std.c.dlsym(lib, name) orelse return false));
    }
    const display = api.wl_display_connect(null) orelse return false;
    defer api.wl_display_disconnect(display);
    // The new object's id is the call's one argument, filled in by libwayland.
    const registry = api.wl_proxy_marshal_constructor(display, get_registry, api.wl_registry_interface, @as(?*anyopaque, null)) orelse return false;
    defer api.wl_proxy_destroy(registry);
    var found = false;
    if (api.wl_proxy_add_listener(registry, &.{ .global = onGlobal, .global_remove = onRemove }, &found) != 0) return false;
    // The registry lists every global before it answers the round trip.
    if (api.wl_display_roundtrip(display) < 0) return false;
    return found;
}

fn onGlobal(data: ?*anyopaque, _: *anyopaque, _: u32, interface: [*:0]const u8, _: u32) callconv(.c) void {
    const found: *bool = @ptrCast(@alignCast(data.?));
    if (std.mem.eql(u8, std.mem.span(interface), "zwlr_layer_shell_v1")) found.* = true;
}

fn onRemove(_: ?*anyopaque, _: *anyopaque, _: u32) callconv(.c) void {}

/// The window about to be made is an overlay (`widget_model.wantsLayer`):
/// said by `Window.create` before it starts GTK.
pub var overlay = false;

/// With GTK loaded and not yet started: an overlay that can't be a layer
/// surface here starts GTK on XWayland, where it can be above others. Once
/// GTK runs its backend is set, and this does nothing.
pub fn chooseBackend() void {
    if (!overlay or gtk.started()) return;
    const env: model.Env = .{
        .wayland = set("WAYLAND_DISPLAY"),
        .x11 = set("DISPLAY"),
        .backend_chosen = set("GDK_BACKEND"),
        .handed_over = set("WAYLAND_SOCKET"),
    };
    // Only where the answer matters: connecting costs a round trip.
    if (!model.prefersX11(env, false)) return;
    const layers = gtk.v4 and gtk.layer_shell_ahead and gtk.loadLayerShell() and offered();
    if (!model.prefersX11(env, layers)) return;
    gtk.api.gdk_set_allowed_backends("x11,*");
    std.log.info("nanoui: this overlay can't be a layer surface here, so the app starts on XWayland, where it can stay above other windows (GDK_BACKEND=wayland keeps it on Wayland)", .{});
}

fn set(name: [*:0]const u8) bool {
    const v = std.c.getenv(name) orelse return false;
    return v[0] != 0;
}
