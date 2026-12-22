//! Widget-style windows on Linux: kept above others (`always_on_top`), on
//! every workspace (`all_spaces`), out of the taskbar (`skip_taskbar`), and
//! letting clicks through to what is behind (`ignores_mouse`). What each
//! takes where is decided in `widget_model.zig`; this carries it out.
//!
//! Clicks go through an empty input region: GTK 3 keeps the input shape
//! the widget is given and puts it back when the window is realized again;
//! GTK 4 sets its own region (around a decorated window's shadow) as it
//! realizes and lays the window out, so nanoui empties it again after GTK,
//! each time. Both reach X11 (the Shape extension) and Wayland alike.
//!
//! On X11 the states are asked again every time the window is shown, and
//! by client message each time a window manager takes the shown window on
//! (it writes `WM_STATE`): a manager drops a message about a window it
//! doesn't hold yet, and one still letting go of a window that was hidden
//! and shown at once (Openbox) clears the state written for the new show,
//! and may take a message meant for the new show before it lets go.
//!
//! - GTK 3 takes what it last heard from the manager as it hides a
//!   window, and a manager that keeps a sticky window's desktop as a number
//!   (Awesome) makes it forget the window was sticky: nanoui asks again
//!   after it hides it.
//! - GTK 4 writes the window's state afresh as it maps it, without them:
//!   nanoui adds them to the property at once, for a manager that reads it
//!   as it takes the window on.
//!
//! An overlay out of the taskbar is a utility window (`model.utility`), so
//! tiling managers float it, but where windows only stack: GTK 3 has a hint for it, and GTK 4, which has
//! none, leaves the property to nanoui, written once the window has an XID
//! and before it is first mapped, when a manager reads it.
//!
//! A window that asks none of this connects nothing and calls nothing here.
const std = @import("std");
const gtk = @import("gtk.zig");
const x11 = @import("x11.zig");
const model = @import("widget_model.zig");
const place_model = @import("place_model.zig");
const widget_place = @import("widget_place.zig");
const Window = @import("window.zig").Window;

pub const Widget = struct {
    want: model.Want = .{},
    /// A layer surface (Wayland) stands in for the window: asked for, or
    /// made for an overlay (`model.wantsLayer`).
    layer: bool = false,
    /// The window is followed: GTK 4's realize, unrealize and map, GTK 3's
    /// unmap, and on X11 its `WM_STATE`.
    hooked: bool = false,
    /// GTK 4: the surface whose layouts are followed, while it is realized.
    surface: ?*anyopaque = null,
    layout_id: c_ulong = 0,
    /// GTK 4: nanoui emptied the input region, and gives it back to GTK
    /// when clicks should reach the window again.
    region_set: bool = false,
    /// GTK 4 on X11: the display's raw events are watched, for `WM_STATE`.
    display: ?*anyopaque = null,
    xevent_id: c_ulong = 0,
    /// GTK 3 on X11: the same, through GDK's event filter.
    filtered: bool = false,
    /// A manager has taken it on while GTK has it hidden (`holdNow`).
    held_late: bool = false,
    /// How often a manager has been asked again since it took the window on.
    asked_again: u8 = 0,
    /// It was followed until it closed (`detach`): `on_close` may still ask
    /// where it was.
    closing: bool = false,
    /// Above was asked for at some time: shown again, or taken on, the
    /// window is asked for what `want` says now, either way.
    above_asked: bool = false,
    /// The window says it is a utility window (`model.utility`).
    utility: bool = false,
    /// GTK 4 on X11: where the window goes next (`widget_place.zig`).
    place: place_model.Place = .{},
};

const Api3 = struct {
    gtk_window_stick: *const fn (w: *gtk.Widget) callconv(.c) void,
    gtk_widget_get_mapped: *const fn (w: *gtk.Widget) callconv(.c) c_int,
    gtk_widget_input_shape_combine_region: *const fn (w: *gtk.Widget, region: ?*anyopaque) callconv(.c) void,
    cairo_region_create: *const fn () callconv(.c) ?*anyopaque,
    cairo_region_destroy: *const fn (region: ?*anyopaque) callconv(.c) void,
};

const Api4 = struct {
    gdk_surface_set_input_region: *const fn (surface: *anyopaque, region: ?*anyopaque) callconv(.c) void,
    gtk_widget_queue_allocate: *const fn (w: *gtk.Widget) callconv(.c) void,
    gtk_widget_get_mapped: *const fn (w: *gtk.Widget) callconv(.c) c_int,
    gtk_widget_get_realized: *const fn (w: *gtk.Widget) callconv(.c) c_int,
    cairo_region_create: *const fn () callconv(.c) ?*anyopaque,
    cairo_region_destroy: *const fn (region: ?*anyopaque) callconv(.c) void,
};

var api3: Api3 = undefined;
var api4: Api4 = undefined;
var loaded: ?bool = null;
var warned = false;

fn load() bool {
    if (loaded) |l| return l;
    loaded = blk: {
        const lib = std.c.dlopen(if (gtk.v4) "libgtk-4.so.1" else "libgtk-3.so.0", .{ .LAZY = true }) orelse break :blk false;
        break :blk if (gtk.v4) table(Api4, lib, &api4) else table(Api3, lib, &api3);
    };
    if (!loaded.?) std.log.warn("nanoui: this GTK lacks the calls for widget-style windows; the window is ordinary", .{});
    return loaded.?;
}

fn table(comptime T: type, lib: *anyopaque, out: *T) bool {
    inline for (@typeInfo(T).@"struct".field_names) |name| {
        const sym = std.c.dlsym(lib, name) orelse return false;
        @field(out.*, name) = @ptrCast(@alignCast(sym));
    }
    return true;
}

/// From `Window.create`, before the window is realized or shown.
pub fn setup(self: *Window, win: *gtk.Widget, options: anytype) void {
    const w = &self.widget;
    w.want = model.Want.of(options);
    w.above_asked = w.want.always_on_top;
    if (model.wantsLayer(w.want)) w.layer = self.setupLayerShell(win, model.layerFor(w.want, options.x, options.y), true);
    if (w.want.ordinary() or !load()) return;
    warnGaps(w);
    if (!gtk.v4) {
        if (w.want.always_on_top) gtk.v3.gtk_window_set_keep_above(win, 1);
        if (w.want.all_spaces) api3.gtk_window_stick(win);
        if (w.want.skip_taskbar) {
            gtk.v3.gtk_window_set_skip_taskbar_hint(win, 1);
            gtk.v3.gtk_window_set_skip_pager_hint(win, 1);
        }
        if (w.want.ignores_mouse) shape3(win, true);
    }
    hook(self, win);
    setKind(w, win);
}

/// Hidden, the window says which kind it is, for the manager that takes it
/// on when it is next shown: a utility window, where the manager may tile
/// (`model.stacks`), or an ordinary one again.
/// GTK 4 has no window to say it of until it is realized (`onRealize`).
fn setKind(w: *Widget, win: *gtk.Widget) void {
    const on = model.utility(w.want) and !w.layer and !x11.managerStacks();
    if (on == w.utility) return;
    if (!gtk.v4) {
        gtk.v3.gtk_window_set_type_hint(win, if (on) gtk.type_hint_utility else gtk.type_hint_normal);
    } else (x11.handle(win) orelse return).setUtility(on);
    w.utility = on;
}

/// What this session won't do for the window, said once.
fn warnGaps(w: *const Widget) void {
    if (warned) return;
    const g = model.gaps(w.want, if (x11.isX11()) .x11 else .wayland, w.layer);
    if (!g.any()) return;
    warned = true;
    std.log.warn("nanoui: Wayland lets no window ask to stay above others, be on every workspace or leave the task list (xdg-shell has no such request): {s}{s}{s}left to the compositor. An undecorated always_on_top, all_spaces window is a layer surface instead where GTK 4, gtk4-layer-shell and the compositor's layer-shell protocol are all there, and otherwise starts the app on XWayland if it is made before anything else starts GTK.", .{
        if (g.above) "always_on_top, " else "",
        if (g.all_spaces) "all_spaces, " else "",
        if (g.skip_taskbar) "skip_taskbar, " else "",
    });
}

/// `Window.setAlwaysOnTop`: as the option, at once or the next time the
/// window is shown. A layer surface is above already, and stays so.
pub fn setAbove(self: *Window, on: bool) void {
    const w = &self.widget;
    w.want.always_on_top = on;
    w.above_asked = w.above_asked or on;
    const win = self.gtkwindow orelse return;
    if (w.layer or !load()) return;
    warnGaps(w);
    hook(self, win);
    if (!mapped(win)) setKind(w, win);
    if (!gtk.v4) return gtk.v3.gtk_window_set_keep_above(win, @intFromBool(on));
    // Hidden, the next map writes it; shown, the manager that holds the
    // window owns its state, and is asked now, and again whenever one
    // takes the window on (`reconcile`).
    if (api4.gtk_widget_get_mapped(win) == 0) return;
    if (x11.handle(win)) |h| h.requestStates(on, &.{"_NET_WM_STATE_ABOVE"});
}

/// `Window.setIgnoresMouse`: clicks and the pointer go through the window
/// to what is behind it, or reach it again.
pub fn setClickThrough(self: *Window, on: bool) void {
    self.widget.want.ignores_mouse = on;
    const win = self.gtkwindow orelse return;
    if (!load()) return;
    hook(self, win);
    if (!gtk.v4) return shape3(win, on);
    region4(self, win);
}

/// GTK 3 keeps the input shape it is given (and intersects it with its own
/// around a decorated window's shadow): empty lets every click through.
fn shape3(win: *gtk.Widget, empty: bool) void {
    if (!empty) return api3.gtk_widget_input_shape_combine_region(win, null);
    const region = api3.cairo_region_create();
    defer api3.cairo_region_destroy(region);
    api3.gtk_widget_input_shape_combine_region(win, region);
}

/// GTK 4: the surface's input region emptied, after GTK set its own; or,
/// once clicks should reach the window again, given back to GTK, which
/// sets its own at the next layout.
fn region4(self: *Window, win: *gtk.Widget) void {
    const w = &self.widget;
    const surface = w.surface orelse return;
    if (w.want.ignores_mouse) {
        const region = api4.cairo_region_create();
        defer api4.cairo_region_destroy(region);
        api4.gdk_surface_set_input_region(surface, region);
        w.region_set = true;
    } else if (w.region_set) {
        w.region_set = false;
        api4.gdk_surface_set_input_region(surface, null);
        api4.gtk_widget_queue_allocate(win);
    }
}

/// What happens to the window from now on is followed. Once.
fn hook(self: *Window, win: *gtk.Widget) void {
    const w = &self.widget;
    // `on_close` may still ask for something: the window is freed after it.
    if (w.hooked or self.closed) return;
    w.hooked = true;
    const after = 1; // G_CONNECT_AFTER: once GTK's own handler has run.
    if (!gtk.v4) {
        _ = gtk.api.g_signal_connect_data(win, "unmap", @ptrCast(&onUnmap3), self, null, after);
        w.filtered = x11.filter(&onFilter3, self);
        return;
    }
    if (x11.gdkDisplay()) |display| {
        w.display = display;
        w.xevent_id = gtk.api.g_signal_connect_data(display, "xevent", @ptrCast(&onXEvent), self, null, 0);
    }
    _ = gtk.api.g_signal_connect_data(win, "realize", @ptrCast(&onRealize), self, null, after);
    _ = gtk.api.g_signal_connect_data(win, "unrealize", @ptrCast(&onUnrealize), self, null, 0);
    _ = gtk.api.g_signal_connect_data(win, "map", @ptrCast(&onMap), self, null, after);
    _ = gtk.api.g_signal_connect_data(win, "unmap", @ptrCast(&onUnmap4), self, null, after);
    if (api4.gtk_widget_get_realized(win) != 0) onRealize(win, self);
    widget_place.onHook(self, win);
}

fn onRealize(win: *gtk.Widget, data: ?*anyopaque) callconv(.c) void {
    const self: *Window = @ptrCast(@alignCast(data));
    const w = &self.widget;
    const surface = gtk.v4api.gtk_native_get_surface(win) orelse return;
    if (w.surface == null) {
        w.surface = surface;
        // Connected after GTK's own (`gtk_native_realize`), so it runs after it.
        w.layout_id = gtk.api.g_signal_connect_data(surface, "layout", @ptrCast(&onLayout), self, null, 0);
    }
    region4(self, win);
    setKind(w, win);
}

fn onUnrealize(_: *gtk.Widget, data: ?*anyopaque) callconv(.c) void {
    const self: *Window = @ptrCast(@alignCast(data));
    unfollow(&self.widget);
    // The next X window starts ordinary.
    self.widget.utility = false;
}

fn unfollow(w: *Widget) void {
    const surface = w.surface orelse return;
    if (w.layout_id != 0) gtk.api.g_signal_handler_disconnect(surface, w.layout_id);
    w.surface = null;
    w.layout_id = 0;
    // A surface made again starts with no region of nanoui's.
    w.region_set = false;
}

fn onLayout(_: *anyopaque, _: c_int, _: c_int, data: ?*anyopaque) callconv(.c) void {
    const self: *Window = @ptrCast(@alignCast(data));
    if (!self.widget.want.ignores_mouse) return;
    if (self.gtkwindow) |win| region4(self, win);
}

/// GTK 3 has hidden the window, keeping as its state for the next show
/// what the window manager last said: what the app asked is asked again.
fn onUnmap3(win: *gtk.Widget, data: ?*anyopaque) callconv(.c) void {
    const self: *Window = @ptrCast(@alignCast(data));
    self.widget.asked_again = 0;
    ask3(&self.widget, win);
    setKind(&self.widget, win);
}

/// GTK 3 asks for what `want` says: while the window is hidden, for the
/// next show; while a manager holds it, by client message.
fn ask3(w: *const Widget, win: *gtk.Widget) void {
    if (w.want.all_spaces) api3.gtk_window_stick(win);
    if (w.above_asked) gtk.v3.gtk_window_set_keep_above(win, @intFromBool(w.want.always_on_top));
}

/// GTK 3 on X11: every raw event passes here on its way to GDK, and on.
fn onFilter3(xevent: *const anyopaque, _: ?*anyopaque, data: ?*anyopaque) callconv(.c) c_int {
    const self: *Window = @ptrCast(@alignCast(data));
    const win = self.gtkwindow orelse return 0;
    if (holdNow(&self.widget, win, xevent)) |hold| if (askAgain(&self.widget, hold)) ask3(&self.widget, win);
    return 0;
}

/// A window manager's hold on the shown window has just changed: `.shown`,
/// it has taken the window on and acts on what it is asked from now on. Null
/// for any other event. Each time: a manager slow to let go of the window
/// as it was before a hide may take it on twice. Or only once, and say so
/// when the window is hidden again: shown at once, that still holds (`onMap`).
fn holdNow(w: *Widget, win: *gtk.Widget, xevent: *const anyopaque) ?x11.Handle.Hold {
    const changed = x11.propertyWindow(xevent) orelse return null;
    const h = x11.handle(win) orelse return null;
    if (changed != h.xid) return null;
    const hold = x11.holdNow(xevent, h) orelse return null;
    if (mapped(win)) return hold;
    w.held_late = hold == .shown;
    return null;
}

/// Whether a manager that has just said how it holds the window is asked
/// again. A few times at most: some (JWM) say so anew at each request, and
/// the two would answer each other for as long as the window is shown.
fn askAgain(w: *Widget, hold: x11.Handle.Hold) bool {
    if (hold != .shown) w.asked_again = 0;
    if (hold != .shown or w.asked_again == 3) return false;
    w.asked_again += 1;
    return true;
}

fn mapped(win: *gtk.Widget) bool {
    return if (gtk.v4) api4.gtk_widget_get_mapped(win) != 0 else api3.gtk_widget_get_mapped(win) != 0;
}

/// GTK 4 has just mapped the window and written its `_NET_WM_STATE` afresh
/// (`set_initial_hints`), without the states it dropped: they are added
/// back now, every time it is shown, and asked again when a manager takes
/// the window on.
fn onMap(win: *gtk.Widget, data: ?*anyopaque) callconv(.c) void {
    const self: *Window = @ptrCast(@alignCast(data));
    const w = &self.widget;
    const h = x11.handle(win) orelse return;
    const states = model.ewmhStates(w.want, .gtk4, .x11, w.layer);
    var buf: [4][*:0]const u8 = undefined;
    h.addStates(states.names(&buf));
    if (model.ewmhAllDesktops(w.want, .gtk4, .x11, w.layer)) h.setAllDesktops();
    widget_place.onMap(self, win);
    if (w.held_late) onHold(self, win, .shown);
    w.held_late = false;
}

fn onUnmap4(win: *gtk.Widget, data: ?*anyopaque) callconv(.c) void {
    const self: *Window = @ptrCast(@alignCast(data));
    self.widget.asked_again = 0;
    self.widget.held_late = false;
    widget_place.onUnmap(self);
    setKind(&self.widget, win);
}

/// GTK 4 on X11: every raw event of the display passes here, and on to
/// GDK (false: not handled).
fn onXEvent(_: *anyopaque, xevent: *const anyopaque, data: ?*anyopaque) callconv(.c) c_int {
    const self: *Window = @ptrCast(@alignCast(data));
    const win = self.gtkwindow orelse return 0;
    if (holdNow(&self.widget, win, xevent)) |hold| {
        onHold(self, win, hold);
    } else if (x11.configuredWindow(xevent)) |moved| {
        if (mapped(win)) if (x11.handle(win)) |h| if (moved == h.xid) widget_place.onConfigured(self, win);
    }
    return 0;
}

fn onHold(self: *Window, win: *gtk.Widget, hold: x11.Handle.Hold) void {
    if (askAgain(&self.widget, hold)) if (x11.handle(win)) |h| reconcile(&self.widget, h);
    widget_place.onHold(self, win, hold);
}

/// GTK 4: the window manager that now holds the window is asked for what
/// `want` says: the states, every desktop, and above taken back if it was
/// asked for and no longer is (written as GTK mapped it, before a change).
fn reconcile(w: *const Widget, h: x11.Handle) void {
    const states = model.ewmhStates(w.want, .gtk4, .x11, w.layer);
    var buf: [4][*:0]const u8 = undefined;
    h.requestStates(true, states.names(&buf));
    if (w.above_asked and !w.want.always_on_top) h.requestStates(false, &.{"_NET_WM_STATE_ABOVE"});
    if (model.ewmhAllDesktops(w.want, .gtk4, .x11, w.layer)) h.requestAllDesktops();
}

/// The window is going: nothing of GTK's calls back into it any more.
pub fn detach(self: *Window) void {
    const w = &self.widget;
    unfollow(w);
    if (!w.hooked) return;
    w.hooked = false;
    w.closing = true;
    if (w.display) |display| gtk.api.g_signal_handler_disconnect(display, w.xevent_id);
    w.display = null;
    if (w.filtered) x11.unfilter(&onFilter3, self);
    w.filtered = false;
    const win = self.gtkwindow orelse return;
    const match = 8 | 16; // G_SIGNAL_MATCH_FUNC | G_SIGNAL_MATCH_DATA
    inline for (.{ &onRealize, &onUnrealize, &onMap, &onUnmap3, &onUnmap4 }) |func| {
        _ = gtk.api.g_signal_handlers_disconnect_matched(win, match, 0, 0, null, @ptrCast(@constCast(func)), self);
    }
}
