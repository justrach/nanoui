//! A compositor move takes the pointer away from GTK and WebKit. Keep the
//! press until the content identifies a drag region AND the pointer crosses
//! GTK's drag threshold. WebKit's reply can arrive after the first motion.
const gtk = @import("gtk.zig");
const Window = @import("window.zig").Window;

const Press = struct {
    device: *anyopaque,
    time: u32,
    x: f64,
    y: f64,
    requested: bool = false,
    crossed: bool = false,
};

pub const Drag = struct {
    child: ?*gtk.Widget = null,
    controller: ?*anyopaque = null,
    signal: c_ulong = 0,
    held: ?Press = null,

    pub fn attach(self: *Drag, window: *Window, child: *gtk.Widget) void {
        self.child = child;
        if (gtk.v4) {
            const controller = gtk.v4api.gtk_event_controller_legacy_new();
            gtk.v4api.gtk_event_controller_set_propagation_phase(controller, 1); // GTK_PHASE_CAPTURE
            gtk.v4api.gtk_widget_add_controller(child, controller);
            self.controller = controller;
        } else if (window.page != null) {
            gtk.v3.gtk_widget_add_events(child, gtk.pointer_motion_mask | gtk.button_press_mask | gtk.button_release_mask);
        }
        self.signal = gtk.api.g_signal_connect_data(self.controller orelse child, "event", @ptrCast(&onEvent), window, null, 0);
    }

    pub fn detach(self: *Drag) void {
        self.cancel();
        const child = self.child orelse return;
        gtk.api.g_signal_handler_disconnect(self.controller orelse child, self.signal);
        if (self.controller) |controller| gtk.v4api.gtk_widget_remove_controller(child, controller);
        self.* = .{};
    }

    pub fn cancel(self: *Drag) void {
        if (self.held) |p| gtk.api.g_object_unref(p.device);
        self.held = null;
    }

    pub fn down(self: *Drag, device: ?*anyopaque, time: u32, x: f64, y: f64) void {
        self.cancel();
        self.held = .{ .device = gtk.api.g_object_ref(device orelse return), .time = time, .x = x, .y = y };
    }

    pub fn request(self: *Drag, window: *Window) void {
        const p = if (self.held) |*p| p else return;
        p.requested = true;
        if (p.crossed) self.begin(window);
    }

    pub fn motion(self: *Drag, window: *Window, x: f64, y: f64) void {
        const p = if (self.held) |*p| p else return;
        if (p.crossed) return;
        if (gtk.api.gtk_drag_check_threshold(self.child.?, @intFromFloat(p.x), @intFromFloat(p.y), @intFromFloat(x), @intFromFloat(y)) == 0) return;
        p.crossed = true;
        if (p.requested) self.begin(window);
    }

    fn begin(self: *Drag, window: *Window) void {
        const p = self.held.?;
        self.held = null; // A move can break the grab synchronously.
        defer gtk.api.g_object_unref(p.device);
        const win = window.gtkwindow orelse return;
        if (window.full_screen or window.closed) return;
        if (gtk.v4) {
            const surface = gtk.v4api.gtk_native_get_surface(win) orelse return;
            gtk.v4api.gdk_toplevel_begin_move(surface, p.device, 1, p.x, p.y, p.time);
        } else {
            const surface = gtk.v3.gtk_widget_get_window(win) orelse return;
            gtk.v3.gdk_window_begin_move_drag_for_device(surface, p.device, 1, @intFromFloat(p.x), @intFromFloat(p.y), p.time);
        }
    }
};

// Observe the content before it handles the event. Always let it propagate.
fn onEvent(_: *anyopaque, e: *gtk.Event, data: ?*anyopaque) callconv(.c) c_int {
    const window: *Window = @ptrCast(@alignCast(data));
    const drag = &window.drag;
    const kind = gtk.api.gdk_event_get_event_type(e);
    const press: c_int = if (gtk.v4) 2 else 4;
    const release: c_int = if (gtk.v4) 3 else 7;
    const motion: c_int = if (gtk.v4) 1 else 3;
    const grab_broken: c_int = if (gtk.v4) 16 else 35;
    if (kind == press or kind == release) {
        var button: c_uint = 0;
        if (gtk.v4) button = gtk.v4api.gdk_button_event_get_button(e) else _ = gtk.v3.gdk_event_get_button(e, &button);
        if (button != 1) return 0;
        if (kind == release or window.full_screen) {
            drag.cancel();
            return 0;
        }
    } else if (kind == motion) {
        const p = drag.held orelse return 0;
        if (gtk.api.gdk_event_get_device(e) != p.device) return 0;
        var state: c_uint = 0;
        if (gtk.v4) state = gtk.v4api.gdk_event_get_modifier_state(e) else _ = gtk.v3.gdk_event_get_state(e, &state);
        if (state & gtk.button1_mask == 0) {
            drag.cancel();
            return 0;
        }
    } else {
        if (kind == grab_broken) drag.cancel();
        return 0;
    }
    // GTK 4 begins a move in surface coordinates, GTK 3 in root coordinates.
    var x: f64 = undefined;
    var y: f64 = undefined;
    const coords = if (gtk.v4) gtk.v4api.gdk_event_get_position else gtk.v3.gdk_event_get_root_coords;
    if (coords(e, &x, &y) == 0) {
        drag.cancel();
        return 0;
    }
    if (kind == press) {
        drag.down(gtk.api.gdk_event_get_device(e), gtk.api.gdk_event_get_time(e), x, y);
    } else drag.motion(window, x, y);
    return 0;
}
