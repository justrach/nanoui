//! The X server behind a GTK window, where GTK 4 no longer speaks for it:
//! the EWMH states it dropped (above, sticky, the skip hints) and the
//! desktop a window is on. libX11 is loaded with dlopen, as GTK is, and the
//! GDK calls that bridge to it (the window's XID, GDK's `Display`) are
//! looked up in the GTK that is loaded: a GTK built without X11, or a
//! Wayland session, simply has no handle here. Every request is made inside
//! GDK's error trap, so a window the server has already dropped is ignored
//! rather than fatal.
const std = @import("std");
const gtk = @import("gtk.zig");
const model = @import("widget_model.zig");
const place_model = @import("place_model.zig");

pub const Atom = c_ulong;
pub const Xid = c_ulong;

const Xlib = struct {
    XInternAtom: *const fn (dpy: *anyopaque, name: [*:0]const u8, only_if_exists: c_int) callconv(.c) Atom,
    XChangeProperty: *const fn (dpy: *anyopaque, w: Xid, property: Atom, kind: Atom, format: c_int, mode: c_int, data: [*]const u8, n: c_int) callconv(.c) c_int,
    XGetWindowProperty: *const fn (dpy: *anyopaque, w: Xid, property: Atom, offset: c_long, length: c_long, delete: c_int, kind: Atom, actual_kind: *Atom, actual_format: *c_int, n: *c_ulong, bytes_after: *c_ulong, data: *?[*]u8) callconv(.c) c_int,
    XSendEvent: *const fn (dpy: *anyopaque, w: Xid, propagate: c_int, mask: c_long, event: *const Event) callconv(.c) c_int,
    XDefaultRootWindow: *const fn (dpy: *anyopaque) callconv(.c) Xid,
    XMoveWindow: *const fn (dpy: *anyopaque, w: Xid, x: c_int, y: c_int) callconv(.c) c_int,
    XTranslateCoordinates: *const fn (dpy: *anyopaque, from: Xid, to: Xid, x: c_int, y: c_int, to_x: *c_int, to_y: *c_int, child: *Xid) callconv(.c) c_int,
    XQueryTree: *const fn (dpy: *anyopaque, w: Xid, top: *Xid, parent: *Xid, children: *?[*]Xid, n: *c_uint) callconv(.c) c_int,
    XGetGeometry: *const fn (dpy: *anyopaque, w: Xid, top: *Xid, x: *c_int, y: *c_int, width: *c_uint, height: *c_uint, border: *c_uint, depth: *c_uint) callconv(.c) c_int,
    XQueryPointer: *const fn (dpy: *anyopaque, w: Xid, top: *Xid, child: *Xid, root_x: *c_int, root_y: *c_int, x: *c_int, y: *c_int, mask: *c_uint) callconv(.c) c_int,
    XFlush: *const fn (dpy: *anyopaque) callconv(.c) c_int,
    XSetInputFocus: *const fn (dpy: *anyopaque, focus: Xid, revert_to: c_int, time: c_ulong) callconv(.c) c_int,
    XFree: *const fn (data: ?*anyopaque) callconv(.c) c_int,
};

/// GDK's X11 calls, in GTK 3 and 4 alike.
const Gdk = struct {
    gdk_x11_display_get_type: *const fn () callconv(.c) usize,
    gdk_x11_display_get_xdisplay: *const fn (display: *anyopaque) callconv(.c) ?*anyopaque,
    gdk_x11_display_error_trap_push: *const fn (display: *anyopaque) callconv(.c) void,
    gdk_x11_display_error_trap_pop_ignored: *const fn (display: *anyopaque) callconv(.c) void,
    g_type_check_instance_is_a: *const fn (instance: *anyopaque, kind: usize) callconv(.c) c_int,
};

/// A window's XID: GTK 3 from its GdkWindow, GTK 4 from its GdkSurface.
/// GTK 3 shows a filter every raw event (GTK 4: `GdkX11Display::xevent`).
const Xid3 = struct {
    gdk_x11_window_get_xid: *const fn (window: *anyopaque) callconv(.c) Xid,
    gdk_window_add_filter: *const fn (window: ?*anyopaque, func: FilterFn, data: ?*anyopaque) callconv(.c) void,
    gdk_window_remove_filter: *const fn (window: ?*anyopaque, func: FilterFn, data: ?*anyopaque) callconv(.c) void,
};

/// GTK 3's GdkFilterFunc: the raw XEvent, GDK's event, and 0 to go on
/// (GDK_FILTER_CONTINUE).
pub const FilterFn = *const fn (xevent: *const anyopaque, event: ?*anyopaque, data: ?*anyopaque) callconv(.c) c_int;

/// GTK 3: `func` sees every raw event of the display, until `unfilter`.
pub fn filter(func: FilterFn, data: ?*anyopaque) bool {
    if (gtk.v4 or !isX11()) return false;
    xid3.gdk_window_add_filter(null, func, data);
    return true;
}

pub fn unfilter(func: FilterFn, data: ?*anyopaque) void {
    xid3.gdk_window_remove_filter(null, func, data);
}
const Xid4 = struct { gdk_x11_surface_get_xid: *const fn (surface: *anyopaque) callconv(.c) Xid };

/// XClientMessageEvent, inside XEvent's 24 longs.
const ClientMessage = extern struct {
    kind: c_int = 33,
    serial: c_ulong = 0,
    send_event: c_int = 1,
    display: ?*anyopaque = null,
    window: Xid,
    message_type: Atom,
    format: c_int = 32,
    data: [5]c_long,
};
const Event = extern union { client: ClientMessage, pad: [24]c_long };

const xa_atom: Atom = 4;
pub const xa_cardinal: Atom = 6;
pub const xa_window: Atom = 33;
const prop_mode_replace = 0;
const prop_mode_append = 2;
/// SubstructureNotifyMask | SubstructureRedirectMask: what the EWMH sends to the root with.
const to_window_manager: c_long = (1 << 19) | (1 << 20);

var xlib: Xlib = undefined;
var gdk: Gdk = undefined;
var xid3: Xid3 = undefined;
var xid4: Xid4 = undefined;
var loaded: ?bool = null;

fn load() bool {
    if (loaded) |l| return l;
    loaded = blk: {
        const x = std.c.dlopen("libX11.so.6", .{ .LAZY = true }) orelse break :blk false;
        if (!table(Xlib, x, &xlib)) break :blk false;
        const g = std.c.dlopen(if (gtk.v4) "libgtk-4.so.1" else "libgtk-3.so.0", .{ .LAZY = true }) orelse break :blk false;
        if (!table(Gdk, g, &gdk)) break :blk false;
        break :blk if (gtk.v4) table(Xid4, g, &xid4) else table(Xid3, g, &xid3);
    };
    return loaded.?;
}

fn table(comptime T: type, lib: *anyopaque, out: *T) bool {
    inline for (@typeInfo(T).@"struct".field_names) |name| {
        const sym = std.c.dlsym(lib, name) orelse return false;
        @field(out.*, name) = @ptrCast(@alignCast(sym));
    }
    return true;
}

/// GTK shows its windows through an X server (X11, or XWayland where GTK
/// chose it), rather than a Wayland compositor.
pub fn isX11() bool {
    if (!load()) return false;
    const display = gtk.api.gdk_display_get_default() orelse return false;
    return gdk.g_type_check_instance_is_a(display, gdk.gdk_x11_display_get_type()) != 0;
}

/// XPropertyEvent's head: what GDK hands `GdkX11Display::xevent` (or GTK
/// 3's filter) for a property change.
const PropertyEvent = extern struct {
    kind: c_int,
    serial: c_ulong,
    send_event: c_int,
    display: ?*anyopaque,
    window: Xid,
    atom: Atom,
};
const property_notify = 28;

/// The window whose property `xevent` (an XEvent, from GDK) changes, if
/// it is a PropertyNotify: a cheap look at every event before any other.
pub fn propertyWindow(xevent: *const anyopaque) ?Xid {
    const ev: *const PropertyEvent = @ptrCast(@alignCast(xevent));
    return if (ev.kind == property_notify) ev.window else null;
}

/// `xevent` (an XEvent, from GDK) changes `h`'s `WM_STATE`, which a window
/// manager writes as it takes the window on (ICCCM) and clears as it lets
/// it go: its hold on the window now, or null for any other event. Shown,
/// it acts on client messages about the window; before, it drops them.
pub fn holdNow(xevent: *const anyopaque, h: Handle) ?Handle.Hold {
    const ev: *const PropertyEvent = @ptrCast(@alignCast(xevent));
    if (ev.kind != property_notify or ev.window != h.xid) return null;
    if (ev.atom != h.atom("WM_STATE")) return null;
    return h.hold();
}

const configure_notify = 22;

/// The window that `xevent` says is somewhere else, or of another size
/// (ConfigureNotify, the manager's own too). Its window is where a
/// PropertyNotify has it.
pub fn configuredWindow(xevent: *const anyopaque) ?Xid {
    const ev: *const PropertyEvent = @ptrCast(@alignCast(xevent));
    return if (ev.kind == configure_notify) ev.window else null;
}

/// GDK's display, for `GdkX11Display::xevent`; null off X11.
pub fn gdkDisplay() ?*anyopaque {
    if (!isX11()) return null;
    return gtk.api.gdk_display_get_default();
}

/// A realized window on an X server.
pub const Handle = struct {
    display: *anyopaque,
    dpy: *anyopaque,
    xid: Xid,

    pub fn atom(h: Handle, name: [*:0]const u8) Atom {
        return xlib.XInternAtom(h.dpy, name, 0);
    }

    /// `_NET_WM_STATE` gains `names` that it lacks (`model.missing`): for
    /// a window GTK has just mapped, what a window manager reads as it
    /// takes the window on.
    pub fn addStates(h: Handle, names: []const [*:0]const u8) void {
        if (names.len == 0) return;
        var wanted: [4]u64 = undefined;
        for (names, 0..) |n, i| wanted[i] = @intCast(h.atom(n));
        gdk.gdk_x11_display_error_trap_push(h.display);
        defer gdk.gdk_x11_display_error_trap_pop_ignored(h.display);
        var have_buf: [32]Atom = undefined;
        const have = h.readAtomsRaw(h.atom("_NET_WM_STATE"), &have_buf);
        var have64: [32]u64 = undefined;
        for (have, 0..) |a, i| have64[i] = @intCast(a);
        var add_buf: [4]u64 = undefined;
        const add = model.missing(have64[0..have.len], wanted[0..names.len], &add_buf);
        var longs: [4]c_long = undefined;
        for (add, 0..) |a, i| longs[i] = @bitCast(@as(c_ulong, @intCast(a)));
        if (add.len > 0) _ = xlib.XChangeProperty(h.dpy, h.xid, h.atom("_NET_WM_STATE"), xa_atom, 32, prop_mode_append, @ptrCast(&longs), @intCast(add.len));
        _ = xlib.XFlush(h.dpy);
    }

    /// Asks the window manager that holds the window for each of `names`
    /// (the EWMH's client message, two to a message): it owns
    /// `_NET_WM_STATE` once it has the window, and writes it.
    pub fn requestStates(h: Handle, on: bool, names: []const [*:0]const u8) void {
        gdk.gdk_x11_display_error_trap_push(h.display);
        defer gdk.gdk_x11_display_error_trap_pop_ignored(h.display);
        var i: usize = 0;
        while (i < names.len) : (i += 2) {
            const second: u64 = if (i + 1 < names.len) @intCast(h.atom(names[i + 1])) else 0;
            h.send(h.atom("_NET_WM_STATE"), model.stateMessage(if (on) .add else .remove, @intCast(h.atom(names[i])), second));
        }
        _ = xlib.XFlush(h.dpy);
    }

    /// On every desktop: `_NET_WM_DESKTOP` as GTK 3's `gtk_window_stick`
    /// sets it before a window is mapped.
    pub fn setAllDesktops(h: Handle) void {
        gdk.gdk_x11_display_error_trap_push(h.display);
        defer gdk.gdk_x11_display_error_trap_pop_ignored(h.display);
        const all: c_long = model.all_desktops;
        _ = xlib.XChangeProperty(h.dpy, h.xid, h.atom("_NET_WM_DESKTOP"), xa_cardinal, 32, prop_mode_replace, @ptrCast(&all), 1);
        _ = xlib.XFlush(h.dpy);
    }

    /// Moves the window, in the screen's pixels: a manager that holds it is
    /// asked to, and decides.
    pub fn move(h: Handle, x: c_int, y: c_int) void {
        gdk.gdk_x11_display_error_trap_push(h.display);
        defer gdk.gdk_x11_display_error_trap_pop_ignored(h.display);
        _ = xlib.XMoveWindow(h.dpy, h.xid, x, y);
        _ = xlib.XFlush(h.dpy);
    }

    /// The window's corner on the screen, in pixels, as `outer` its frame's,
    /// where a manager has put it in one, border and all, and as `inside` its
    /// own. Most managers take the place in `move` for the frame's (ICCCM's
    /// north-west gravity), which is what GTK 3 calls the position.
    pub fn corners(h: Handle) ?place_model.Place.Corners {
        gdk.gdk_x11_display_error_trap_push(h.display);
        defer gdk.gdk_x11_display_error_trap_pop_ignored(h.display);
        const frame = h.outermost() orelse return null;
        var top: Xid = 0;
        var outer: [2]c_int = undefined;
        var size: [2]c_uint = undefined;
        var border: c_uint = 0;
        var depth: c_uint = 0;
        if (xlib.XGetGeometry(h.dpy, frame, &top, &outer[0], &outer[1], &size[0], &size[1], &border, &depth) == 0) return null;
        if (frame == h.xid) return .{ .outer = outer, .inside = outer };
        // From the frame's corner, inside its border, and not the screen's:
        // a move between the two questions leaves that as it is, where the
        // answers would otherwise be of before and after it.
        var within: [2]c_int = undefined;
        var child: Xid = 0;
        if (xlib.XTranslateCoordinates(h.dpy, h.xid, frame, 0, 0, &within[0], &within[1], &child) == 0) return null;
        const line: c_int = @intCast(border);
        return .{ .outer = outer, .inside = .{ outer[0] + line + within[0], outer[1] + line + within[1] } };
    }

    /// The window that is the screen's own child: the manager's frame around
    /// this one, or this one. In an error trap.
    fn outermost(h: Handle) ?Xid {
        var outer = h.xid;
        // A manager puts a window in one frame, or in one inside another.
        for (0..8) |_| {
            var top: Xid = 0;
            var parent: Xid = 0;
            var children: ?[*]Xid = null;
            var n: c_uint = 0;
            if (xlib.XQueryTree(h.dpy, outer, &top, &parent, &children, &n) == 0) return null;
            if (children) |c| _ = xlib.XFree(@ptrCast(c));
            if (parent == top or parent == 0) break;
            outer = parent;
        }
        return outer;
    }

    /// A window manager's hold on the window.
    pub const Hold = enum {
        /// It holds the window, shown or iconic, and says so (`WM_STATE`).
        shown,
        /// It says it doesn't, and still has the window in its frame: i3
        /// does while the window is out of view.
        away,
        none,
    };

    pub fn hold(h: Handle) Hold {
        var buf: [2]u64 = undefined;
        // NormalState 1, IconicState 3 (ICCCM); WithdrawnState 0 is let go.
        if (h.readCardinals("WM_STATE", h.atom("WM_STATE"), &buf)) |got| {
            if (got.len >= 1 and (got[0] == 1 or got[0] == 3)) return .shown;
        }
        gdk.gdk_x11_display_error_trap_push(h.display);
        defer gdk.gdk_x11_display_error_trap_pop_ignored(h.display);
        const frame = h.outermost() orelse return .none;
        return if (frame == h.xid) .none else .away;
    }

    /// Where the pointer is, in the screen's pixels.
    pub fn pointer(h: Handle) ?[2]c_int {
        gdk.gdk_x11_display_error_trap_push(h.display);
        defer gdk.gdk_x11_display_error_trap_pop_ignored(h.display);
        var root_window: Xid = 0;
        var child: Xid = 0;
        var at: [2]c_int = undefined;
        var inside: [2]c_int = undefined;
        var mask: c_uint = 0;
        if (xlib.XQueryPointer(h.dpy, xlib.XDefaultRootWindow(h.dpy), &root_window, &child, &at[0], &at[1], &inside[0], &inside[1], &mask) == 0) return null;
        return at;
    }

    /// A utility window (`_NET_WM_WINDOW_TYPE`, the kind wanted most first),
    /// or an ordinary one again: before it is mapped. A dialog second, for
    /// bspwm: it reads the whole list, and floats a dialog but not a
    /// utility window. It centers a dialog too, so only where nanoui moves
    /// the window once it is held (GTK 4, `widget_place.zig`).
    pub fn setUtility(h: Handle, on: bool) void {
        gdk.gdk_x11_display_error_trap_push(h.display);
        defer gdk.gdk_x11_display_error_trap_pop_ignored(h.display);
        const all = [_]c_ulong{ h.atom("_NET_WM_WINDOW_TYPE_UTILITY"), h.atom("_NET_WM_WINDOW_TYPE_DIALOG"), h.atom("_NET_WM_WINDOW_TYPE_NORMAL") };
        const types: []const c_ulong = if (on) &all else all[2..];
        _ = xlib.XChangeProperty(h.dpy, h.xid, h.atom("_NET_WM_WINDOW_TYPE"), xa_atom, 32, prop_mode_replace, @ptrCast(types.ptr), @intCast(types.len));
        _ = xlib.XFlush(h.dpy);
    }

    /// Asks the window manager that holds the window to show it on every desktop.
    pub fn requestAllDesktops(h: Handle) void {
        gdk.gdk_x11_display_error_trap_push(h.display);
        defer gdk.gdk_x11_display_error_trap_pop_ignored(h.display);
        h.send(h.atom("_NET_WM_DESKTOP"), model.desktopMessage(model.all_desktops));
        _ = xlib.XFlush(h.dpy);
    }

    fn send(h: Handle, message_type: Atom, data: [5]u64) void {
        var ev: Event = .{ .pad = @splat(0) };
        ev.client = .{ .window = h.xid, .message_type = message_type, .data = undefined };
        for (data, 0..) |d, i| ev.client.data[i] = @bitCast(@as(c_ulong, @intCast(d)));
        _ = xlib.XSendEvent(h.dpy, xlib.XDefaultRootWindow(h.dpy), 0, to_window_manager, &ev);
    }

    /// The atoms of the window's `property` (a list of atoms), into `buf`.
    pub fn readAtoms(h: Handle, property: [*:0]const u8, buf: []Atom) []Atom {
        gdk.gdk_x11_display_error_trap_push(h.display);
        defer gdk.gdk_x11_display_error_trap_pop_ignored(h.display);
        return h.readAtomsRaw(h.atom(property), buf);
    }

    fn readAtomsRaw(h: Handle, property: Atom, buf: []Atom) []Atom {
        var n: usize = 0;
        const longs = h.read(property, xa_atom) orelse return buf[0..0];
        defer _ = xlib.XFree(@ptrCast(longs.ptr));
        for (longs) |a| {
            if (n == buf.len) break;
            buf[n] = a;
            n += 1;
        }
        return buf[0..n];
    }

    /// The window's `property` as 32-bit cardinals into `buf` (for
    /// `_NET_WM_DESKTOP`, or `_MOTIF_WM_HINTS`), or null where it has none.
    pub fn readCardinals(h: Handle, property: [*:0]const u8, kind: Atom, buf: []u64) ?[]u64 {
        gdk.gdk_x11_display_error_trap_push(h.display);
        defer gdk.gdk_x11_display_error_trap_pop_ignored(h.display);
        const longs = h.read(h.atom(property), kind) orelse return null;
        defer _ = xlib.XFree(@ptrCast(longs.ptr));
        const n = @min(longs.len, buf.len);
        for (longs[0..n], 0..) |v, i| buf[i] = v & 0xFFFFFFFF;
        return buf[0..n];
    }

    /// A format-32 property, as Xlib hands it over: in longs. Freed with XFree.
    fn read(h: Handle, property: Atom, kind: Atom) ?[]c_ulong {
        var actual: Atom = 0;
        var format: c_int = 0;
        var n: c_ulong = 0;
        var after: c_ulong = 0;
        var data: ?[*]u8 = null;
        if (xlib.XGetWindowProperty(h.dpy, h.xid, property, 0, 1024, 0, kind, &actual, &format, &n, &after, &data) != 0) return null;
        const bytes = data orelse return null;
        if (actual != kind or format != 32) {
            _ = xlib.XFree(bytes);
            return null;
        }
        const longs: [*]c_ulong = @ptrCast(@alignCast(bytes));
        return longs[0..@intCast(n)];
    }
};

/// `win`'s X window, once GTK has realized it; null on Wayland, before
/// realizing, or where GTK or libX11 lacks what is needed.
pub fn handle(win: *gtk.Widget) ?Handle {
    if (!isX11()) return null;
    const display = gtk.api.gdk_display_get_default() orelse return null;
    const dpy = gdk.gdk_x11_display_get_xdisplay(display) orelse return null;
    const xid = if (gtk.v4) blk: {
        const surface = gtk.v4api.gtk_native_get_surface(win) orelse return null;
        break :blk xid4.gdk_x11_surface_get_xid(surface);
    } else blk: {
        const window = gtk.v3.gtk_widget_get_window(win) orelse return null;
        break :blk xid3.gdk_x11_window_get_xid(window);
    };
    if (xid == 0) return null;
    return .{ .display = display, .dpy = dpy, .xid = xid };
}

/// The X `Display` GDK talks through, for tests that read what the server
/// holds (the input shape); null off X11.
pub fn xdisplay() ?*anyopaque {
    if (!isX11()) return null;
    const display = gtk.api.gdk_display_get_default() orelse return null;
    return gdk.gdk_x11_display_get_xdisplay(display);
}

/// Gives the keyboard focus to no window, as another app's taking it would
/// leave this one's: for tests of what the app hears then. False off X11.
pub fn focusNowhere() bool {
    const dpy = xdisplay() orelse return false;
    _ = xlib.XSetInputFocus(dpy, 0, 0, 0); // None, RevertToNone, CurrentTime
    _ = xlib.XFlush(dpy);
    return true;
}

/// The root window of GDK's display, before any window of the app's; null off X11.
pub fn root() ?Handle {
    const display = gdkDisplay() orelse return null;
    const dpy = gdk.gdk_x11_display_get_xdisplay(display) orelse return null;
    return .{ .display = display, .dpy = dpy, .xid = xlib.XDefaultRootWindow(dpy) };
}

/// The root window of `h`'s screen, to read what a window manager put there.
pub fn rootOf(h: Handle) Handle {
    return .{ .display = h.display, .dpy = h.dpy, .xid = xlib.XDefaultRootWindow(h.dpy) };
}

/// The window manager is one that stacks windows (`model.stacks`), by the
/// name on the window the root names. Not where there is none, or off X11.
pub fn managerStacks() bool {
    const top = root() orelse return false;
    var check: [1]u64 = undefined;
    const got = top.readCardinals("_NET_SUPPORTING_WM_CHECK", xa_window, &check) orelse return false;
    // `wmname`, for Java's sake, writes another manager's name on the root
    // itself, over a tiler's: a manager's own window is never the root.
    if (got.len != 1 or got[0] == 0 or got[0] == top.xid) return false;
    const named: Handle = .{ .display = top.display, .dpy = top.dpy, .xid = @intCast(got[0]) };
    gdk.gdk_x11_display_error_trap_push(top.display);
    defer gdk.gdk_x11_display_error_trap_pop_ignored(top.display);
    var actual: Atom = 0;
    var format: c_int = 0;
    var n: c_ulong = 0;
    var after: c_ulong = 0;
    var data: ?[*]u8 = null;
    // AnyPropertyType: UTF8_STRING, or a STRING from an older manager.
    if (xlib.XGetWindowProperty(named.dpy, named.xid, named.atom("_NET_WM_NAME"), 0, 64, 0, 0, &actual, &format, &n, &after, &data) != 0) return false;
    const name = data orelse return false;
    defer _ = xlib.XFree(name);
    return format == 8 and model.stacks(name[0..@intCast(n)]);
}

/// The root window has a window manager that follows the EWMH
/// (`_NET_SUPPORTING_WM_CHECK`); Xvfb alone has none.
pub fn hasWindowManager(h: Handle) bool {
    const top = rootOf(h);
    var buf: [1]u64 = undefined;
    const got = top.readCardinals("_NET_SUPPORTING_WM_CHECK", xa_window, &buf) orelse return false;
    return got.len == 1 and got[0] != 0;
}
