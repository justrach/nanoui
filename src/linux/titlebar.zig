//! A hidden title widget keeps GTK's resize edges. The app can draw its
//! own buttons or let GTK place its controls over the content.
const std = @import("std");
const gtk = @import("gtk.zig");
const Window = @import("window.zig").Window;
const Surface = @import("surface.zig").Surface;
const ui = @import("../ui/ui.zig");
const Edges = @import("../ui/types.zig").Edges;

/// Re-applies GTK's button room after `Context.begin` clears it.
pub fn wrap(win: *Window, view: ui.View) ui.View {
    var wrapped = ui.View.init(win, applyInsets);
    wrapped.font_defaults = view.font_defaults;
    if (view.after_frame != null) wrapped.after_frame = afterFrame;
    return wrapped;
}

fn afterFrame(ptr: *anyopaque, c: *ui.Context) void {
    const win: *Window = @ptrCast(@alignCast(ptr));
    const view = win.view.?;
    view.after_frame.?(view.ptr, c);
}

fn applyInsets(win: *Window, c: *ui.Context) void {
    if (win.controls) |*controls| c.title_bar_insets = controls.room;
    const view = win.view.?;
    view.build(view.ptr, c);
}

pub fn hide(win: *gtk.Widget) void {
    const g = &gtk.api;
    const empty = g.gtk_box_new(0, 0);
    if (!gtk.v4) gtk.v3.gtk_widget_set_no_show_all(empty, 1);
    g.gtk_widget_set_visible(empty, 0);
    g.gtk_window_set_titlebar(win, empty);
}

pub const Controls = struct {
    sides: [2]*gtk.Widget = undefined,
    settings: ?*anyopaque = null,
    layout_signal: c_ulong = 0,
    room: Edges = .{},
    heights: [2]c_int = .{ 0, 0 },
    band: c_int = 0,
    center_idle: c_uint = 0,

    pub fn attach(self: *Controls, window: *Window, child: *gtk.Widget) void {
        const win = window.gtkwindow.?;
        const g = &gtk.api;
        const overlay = g.gtk_overlay_new();
        if (gtk.v4) {
            gtk.v4api.gtk_overlay_set_child(overlay, child);
            gtk.v4api.gtk_window_set_child(win, overlay);
        } else {
            gtk.v3.gtk_container_add(overlay, child);
            gtk.v3.gtk_container_add(win, overlay);
        }
        for (&self.sides, 0..) |*side, i| {
            const bar = if (gtk.v4) gtk.v4api.gtk_window_controls_new(@intCast(i)) else headerBar();
            side.* = bar;
            g.gtk_widget_set_halign(bar, if (i == 0) 1 else 2); // GTK_ALIGN_START, END
            g.gtk_widget_set_valign(bar, 1);
            g.gtk_overlay_add_overlay(overlay, bar);
            gtk.connect(bar, "direction-changed", @ptrCast(&directionChanged), window);
        }
        self.settings = g.gtk_settings_get_default();
        if (self.settings) |settings| {
            self.layout_signal = g.g_signal_connect_data(settings, "notify::gtk-decoration-layout", @ptrCast(&changed), window, null, 0);
        }
        self.update(window);
    }

    pub fn stop(self: *Controls) void {
        if (self.center_idle != 0) _ = gtk.api.g_source_remove(self.center_idle);
        if (self.layout_signal != 0) gtk.api.g_signal_handler_disconnect(self.settings.?, self.layout_signal);
    }

    fn changed(_: *anyopaque, _: *anyopaque, data: ?*anyopaque) callconv(.c) void {
        const window: *Window = @ptrCast(@alignCast(data));
        if (window.controls) |*controls| controls.update(window);
    }

    fn directionChanged(_: *gtk.Widget, _: c_int, window: *Window) callconv(.c) void {
        if (window.controls) |*controls| controls.update(window);
    }

    pub fn update(self: *Controls, window: *Window) void {
        const g = &gtk.api;
        var value: ?[*:0]u8 = null;
        if (self.settings) |settings| g.g_object_get(settings, "gtk-decoration-layout", &value, @as(?*anyopaque, null));
        defer if (value) |s| g.g_free(s);
        const layout = if (value) |s| std.mem.span(s) else ":minimize,maximize,close";
        var halves = std.mem.splitScalar(u8, layout, ':');
        var room: Edges = .{};
        self.band = 0;
        for (self.sides, 0..) |bar, i| {
            var buf: [32]u8 = undefined;
            const buttons = sideLayout(&buf, halves.next() orelse "", i == 1);
            const visible = buttons.len > 1 and !window.full_screen;
            g.g_object_set(bar, "decoration-layout", buttons.ptr, @as(?*anyopaque, null));
            g.gtk_widget_set_visible(bar, @intFromBool(visible));
            // Natural size includes margins. Measure before centering.
            g.gtk_widget_set_margin_top(bar, 0);
            self.heights[i] = 0;
            if (!visible) continue;
            var size: gtk.Requisition = undefined;
            g.gtk_widget_get_preferred_size(bar, null, &size);
            self.heights[i] = size.height;
            // GTK aligns to start and end. The insets name the physical edges.
            const rtl = g.gtk_widget_get_direction(bar) == 2; // GTK_TEXT_DIR_RTL
            const left = if (rtl) i == 1 else i == 0;
            if (left) room.left = @floatFromInt(size.width) else room.right = @floatFromInt(size.width);
            room.top = @max(room.top, @as(f32, @floatFromInt(size.height)));
        }
        if (window.surface) |s| self.center(s.ctx.title_bar_height, false);
        if (std.meta.eql(self.room, room)) return;
        self.room = room;
        if (window.surface) |s| {
            s.ctx.title_bar_insets = room;
            s.requestFrame();
        }
        if (window.page) |p| if (p.queue.dom_ready) self.sendInsets(p);
    }

    /// The two ends can have different natural heights under the same theme.
    pub fn center(self: *Controls, height: f32, after_snapshot: bool) void {
        const band: c_int = @intFromFloat(@round(@max(0, height)));
        if (band == self.band) return;
        self.band = band;
        // GTK 4's GL area can emit resize during its snapshot. Changing
        // the overlay's margins there invalidates its allocation mid-paint.
        if (after_snapshot) {
            if (self.center_idle == 0) self.center_idle = gtk.api.g_idle_add(centerLater, self);
        } else self.applyMargins();
    }

    fn centerLater(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Controls = @ptrCast(@alignCast(data.?));
        self.center_idle = 0;
        self.applyMargins();
        return 0;
    }

    fn applyMargins(self: *Controls) void {
        for (self.sides, self.heights) |bar, h| {
            if (h > 0) gtk.api.gtk_widget_set_margin_top(bar, @divTrunc(@max(0, self.band - h), 2));
        }
    }

    pub fn sendInsets(self: *const Controls, page: *@import("../page_webkitgtk.zig").Page) void {
        if (self.room.left > 0 or self.room.right > 0) std.debug.assert(self.room.top > 0);
        var buf: [320]u8 = undefined;
        const js = std.fmt.bufPrint(&buf,
            \\(()=>{{const s=document.documentElement.style;
            \\s.setProperty('--nanoui-titlebar-left','{d}px');
            \\s.setProperty('--nanoui-titlebar-right','{d}px');
            \\s.setProperty('--nanoui-titlebar-height','{d}px')}})()
        , .{ self.room.left, self.room.right, self.room.top }) catch return;
        page.queue.eval(js);
    }
};

// GTK 3 has no GtkWindowControls. Each corner gets a header bar with an
// empty title. Scope the clear background to that bar, leaving its buttons
// and the rest of the application styled by the desktop.
fn headerBar() *gtk.Widget {
    const v3 = &gtk.v3;
    const bar = v3.gtk_header_bar_new();
    v3.gtk_header_bar_set_custom_title(bar, gtk.api.gtk_box_new(0, 0));
    v3.gtk_header_bar_set_show_close_button(bar, 1);
    const provider = v3.gtk_css_provider_new();
    defer gtk.api.g_object_unref(provider);
    _ = v3.gtk_css_provider_load_from_data(provider, "headerbar { background: none; border: none; box-shadow: none; min-height: 0; }", -1, null);
    v3.gtk_style_context_add_provider(v3.gtk_widget_get_style_context(bar), provider, 600);
    v3.gtk_widget_show_all(bar);
    v3.gtk_widget_set_no_show_all(bar, 1);
    return bar;
}

// Keep the desktop's order, omitting menus, icons and duplicate names.
// At most "minimize,maximize,close:" plus a terminator.
fn sideLayout(buf: *[32]u8, side: []const u8, end: bool) [:0]const u8 {
    var n: usize = 0;
    if (end) {
        buf[0] = ':';
        n = 1;
    }
    var names = std.mem.tokenizeScalar(u8, side, ',');
    while (names.next()) |name| {
        if (!std.mem.eql(u8, name, "minimize") and !std.mem.eql(u8, name, "maximize") and !std.mem.eql(u8, name, "close")) continue;
        if (std.mem.indexOf(u8, buf[0..n], name) != null) continue;
        if (n > @as(usize, @intFromBool(end))) {
            buf[n] = ',';
            n += 1;
        }
        @memcpy(buf[n..][0..name.len], name);
        n += name.len;
    }
    if (!end) {
        buf[n] = ':';
        n += 1;
    }
    buf[n] = 0;
    return buf[0..n :0];
}

/// Whether the press is the title bar's, not the view's. A double click
/// zooms a resizable window with a title bar the app draws. Anywhere else
/// (a borderless window's `window_drag` box) it is the box's own.
pub fn press(s: *Surface, double: bool) bool {
    const win = s.window;
    const c = &s.ctx;
    const part = if (win.full_screen) .client else c.framePartAt(c.input.mouse, win.title_band);
    const zooms = win.title_band and gtk.api.gtk_window_get_resizable(win.gtkwindow.?) != 0;
    const again = double or c.input.click_count > 1;
    const took_press = s.caption;
    s.caption = part == .caption and (zooms or !again);
    if (!s.caption or double) win.drag.cancel();
    if (!s.caption) {
        // GTK 3 sent this press once already, as a single one, and the title
        // bar took it: the box needs it before it can see the double click.
        if (!gtk.v4 and again and took_press) c.pointerDown();
        return false;
    }
    if (double) win.zoom() else win.drag.request(win);
    return true;
}

test "hidden title bar keeps GTK button order and skips icons and menus" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("close,maximize:", sideLayout(&buf, "icon,close,maximize,close", false));
    try std.testing.expectEqualStrings(":minimize,close", sideLayout(&buf, "minimize,menu,close", true));
    try std.testing.expectEqualStrings(":", sideLayout(&buf, "", true));
}
