//! Native UI on Linux: a GtkGLArea that the OpenGL renderer draws
//! (`glarea.zig`), or, on CPU/no-GPU hosts (`NANOUI_RENDERER=cpu`, auto when
//! no hardware GPU is present, or shaped windows), a GtkDrawingArea and the
//! CPU renderer (`ui.Canvas` + cairo). Frames run on input and while
//! something animates (a tick callback); idle, nothing runs.
//! GTK 3's event signals are here; GTK 4's in `surface_gtk4.zig`, keys in
//! `surface_keys.zig`.
const std = @import("std");
const gtk = @import("gtk.zig");
const titlebar = @import("titlebar.zig");
const drop_files = @import("drop_files.zig");
const ime = @import("ime.zig");
const ui = @import("../ui/ui.zig");
const types = @import("../ui/types.zig");
const gpu = @import("../ui/gpu.zig");
const canvas = @import("../ui/canvas.zig");
const appearance = @import("appearance.zig");
const glarea = @import("glarea.zig");
const transparent = @import("transparent.zig");
const opengl = @import("../ui/opengl.zig");
const text = @import("../ui/text.zig");
const keys_side = @import("surface_keys.zig");
const theme_side = @import("surface_theme.zig");
const ctx_mod = @import("../ui/context.zig");
const clock = @import("../ui/clock.zig");
const next_frame = @import("../ui/next_frame.zig");
const Theme = @import("../ui/theme.zig").Theme;
const Context = ctx_mod.Context;
const Window = @import("window.zig").Window;

pub const Surface = struct {
    const font_events = [_][*:0]const u8{
        "notify::gtk-font-name",
        "notify::gtk-xft-dpi",
        "notify::gtk-xft-antialias",
        "notify::gtk-xft-rgba",
        "notify::gtk-xft-hinting",
        "notify::gtk-xft-hintstyle",
        "notify::gtk-hint-font-metrics",
        "notify::gtk-font-rendering",
    };

    gpa: std.mem.Allocator,
    window: *Window,
    area: *gtk.Widget,
    im: *anyopaque,
    text: text.TextSystem,
    ctx: Context,
    view: ui.View,
    instances: std.ArrayList(gpu.Instance) = .empty,
    pixels: canvas.Canvas = .{},
    /// The area is a GL area: OpenGL draws it, once it is realized.
    gl: bool,
    renderer: ?opengl.Renderer = null,
    size: types.Size = .{},
    scale: f32 = 1,
    last_frame_time: f64 = 0,
    start_time: f64,
    tick: c_uint = 0,
    /// The tick callback is wanted after this frame (`next_frame.after`).
    ticking: bool = false,
    idle: c_uint = 0,
    close_idle: c_uint = 0,
    close_pending: bool = false,
    /// A frame asked for later (`frameIn`, or a pulse's next).
    later: c_uint = 0,
    theme_override: ?Theme = null,
    /// The theme the view last picked (`c.theme_chosen`); null: the system's.
    theme_chosen: ?Theme = null,
    /// Follows the system's appearance (`appearance.zig`).
    watches: appearance.Watch = .{},
    cursor: ctx_mod.Cursor = .arrow,
    drops: drop_files.State = .{},
    ime_state: ime.State = .{},
    caption: bool = false,
    /// A frame is being built, and another was asked for meanwhile.
    in_frame: bool = false,
    pending: bool = false,
    first_drawn: bool = false,
    font_signals: [font_events.len]c_ulong = @splat(0),
    fonts_changed: bool = false,
    active_signal: c_ulong = 0,
    /// A clipboard read can dispatch the close event in a nested loop.
    paste_waiter: ?*bool = null,
    pub fn create(window: *Window, view: ui.View, theme_override: ?Theme) !*Surface {
        const gpa = window.app.gpa;
        const self = try gpa.create(Surface);
        errdefer gpa.destroy(self);
        const g = &gtk.api;
        // A shaped window reads its shape from the CPU's pixels; otherwise
        // OpenGL is required. There is no silent CPU fallback.
        const use_cpu = window.app.cpu_only or window.transparent == .shape;
        const gl_area = if (use_cpu) null else (glarea.new(window.transparent == .alpha) orelse return error.OpenGLUnavailable);
        const area = gl_area orelse g.gtk_drawing_area_new();
        // Keep the area alive through removal of its tick and IM callbacks.
        _ = g.g_object_ref_sink(area);
        errdefer g.g_object_unref(area);
        self.* = .{
            .gpa = gpa,
            .window = window,
            .area = area,
            .gl = gl_area != null,
            .text = .init(gpa, .{ .pango = area }),
            .im = g.gtk_im_multicontext_new(),
            .ctx = undefined,
            .view = view,
            .theme_override = theme_override,
            .start_time = clock.now(),
        };
        if (window.app.gui and !window.app.flags.hidden) self.text.enablePersistence(window.app.options.name);
        if (g.gtk_settings_get_default()) |settings| {
            for (font_events, &self.font_signals) |event, *id| id.* = g.g_signal_connect_data(settings, event, @ptrCast(&onFontChanged), self, null, 0);
        }
        self.ctx = .init(gpa, &self.text);
        self.ctx.renderer = if (self.gl) "OpenGL" else "CPU";
        self.ctx.input.window_active = window.isFocused();
        self.active_signal = g.g_signal_connect_data(window.gtkwindow.?, "notify::is-active", @ptrCast(&onActive), self, null, 0);
        self.updateBackground();
        self.watches.start(self, &appearanceChanged);
        ime.connect(self);
        drop_files.connect(self);
        if (gtk.v4) {
            @import("surface_gtk4.zig").attachArea(self);
            return self;
        }
        self.attach(area);
        return self;
    }

    /// Feeds `area`'s events to the surface, and draws it (GTK 3).
    fn attach(self: *Surface, area: *gtk.Widget) void {
        gtk.v3.gtk_widget_set_can_focus(area, 1);
        gtk.v3.gtk_widget_add_events(area, gtk.pointer_motion_mask | gtk.button_press_mask | gtk.button_release_mask | gtk.key_press_mask | gtk.key_release_mask | gtk.leave_notify_mask | gtk.focus_change_mask | gtk.scroll_mask | gtk.smooth_scroll_mask);
        if (self.gl) {
            gtk.connect(area, "render", @ptrCast(&onRender), self);
        } else gtk.connect(area, "draw", @ptrCast(&onDraw), self);
        gtk.connect(area, "size-allocate", @ptrCast(&onSize), self);
        gtk.connect(area, "button-press-event", @ptrCast(&onPress), self);
        gtk.connect(area, "button-release-event", @ptrCast(&onRelease), self);
        gtk.connect(area, "motion-notify-event", @ptrCast(&onMotion), self);
        gtk.connect(area, "leave-notify-event", @ptrCast(&onLeave), self);
        gtk.connect(area, "scroll-event", @ptrCast(&onScroll), self);
        gtk.connect(area, "key-press-event", @ptrCast(&keys_side.onKey), self);
        gtk.connect(area, "key-release-event", @ptrCast(&keys_side.onKeyRelease), self);
        gtk.connect(area, "focus-in-event", @ptrCast(&onFocusIn), self);
        gtk.connect(area, "focus-out-event", @ptrCast(&onFocusOut), self);
        gtk.connect(area, "realize", @ptrCast(&onRealize), self);
    }

    pub fn destroy(self: *Surface) void {
        if (self.paste_waiter) |live| live.* = false;
        const g = &gtk.api;
        if (self.active_signal != 0) g.g_signal_handler_disconnect(self.window.gtkwindow.?, self.active_signal);
        self.watches.stop();
        if (g.gtk_settings_get_default()) |settings| for (self.font_signals) |id| if (id != 0) g.g_signal_handler_disconnect(settings, id);
        if (self.tick != 0) g.gtk_widget_remove_tick_callback(self.area, self.tick);
        if (self.idle != 0) _ = g.g_source_remove(self.idle);
        if (self.close_idle != 0) _ = g.g_source_remove(self.close_idle);
        if (self.later != 0) _ = g.g_source_remove(self.later);
        self.renderer = null;
        ime.disconnect(self);
        drop_files.disconnect(self);
        g.g_object_unref(self.area);
        g.g_object_unref(self.im);
        self.instances.deinit(self.gpa);
        self.pixels.deinit(self.gpa);
        self.ctx.deinit();
        self.text.deinit();
        self.gpa.destroy(self);
    }

    fn onFontChanged(_: *anyopaque, _: *anyopaque, data: ?*anyopaque) callconv(.c) void {
        const self: *Surface = @ptrCast(@alignCast(data.?));
        self.fonts_changed = true;
        self.requestFrame();
    }

    /// Builds, lays out and paints a frame; what it changed is drawn when
    /// GTK draws.
    pub fn frame(self: *Surface) void {
        // A dialog can run a nested GTK loop. Defer its redraw until this
        // frame has finished using the layout.
        if (self.window.closed) return;
        if (self.in_frame) {
            self.pending = true;
            return;
        }
        if (self.size.w <= 0 or self.size.h <= 0) return;
        self.pending = false;
        if (self.fonts_changed) {
            // Refresh clears the glyph atlas used by the retained quads.
            self.ctx.retain.scroll_scene_ok = false;
            self.text.refresh() catch |err| {
                std.log.warn("could not refresh GTK fonts ({s}), keeping the previous context", .{@errorName(err)});
            };
            self.ctx.truncates.clearRetainingCapacity();
            self.fonts_changed = false;
        }
        const c = &self.ctx;
        const now = clock.now();
        const dt: f32 = if (self.last_frame_time > 0) @floatCast(@min(now - self.last_frame_time, 0.1)) else 1.0 / 60.0;
        self.last_frame_time = now;
        self.in_frame = true;
        const drop = drop_files.beforeBuild(self);
        ime.beforeBuild(self);
        const r = theme_side.build(self, dt, now - self.start_time);
        if (self.window.controls) |*controls| controls.center(c.title_bar_height, gtk.v4 and self.gl);
        ime.afterBuild(self);
        if (drop) |item| item.finish(true);
        self.in_frame = false;
        if (self.close_pending) {
            self.close_pending = false;
            self.queueClose();
        }
        if (self.gl) {
            glarea.api.gtk_gl_area_queue_render(self.area);
        } else if (self.pixels.damage(self.shown())) |d| {
            // The points around those pixels.
            const x0 = @floor(@as(f32, @floatFromInt(d[0])) / self.scale);
            const y0 = @floor(@as(f32, @floatFromInt(d[1])) / self.scale);
            const x1 = @ceil(@as(f32, @floatFromInt(d[2])) / self.scale);
            const y1 = @ceil(@as(f32, @floatFromInt(d[3])) / self.scale);
            // GTK 4 redraws widgets whole (the canvas still draws only the damage).
            if (gtk.v4) gtk.api.gtk_widget_queue_draw(self.area) else gtk.v3.gtk_widget_queue_draw_area(self.area, @intFromFloat(x0), @intFromFloat(y0), @intFromFloat(x1 - x0), @intFromFloat(y1 - y0));
        }
        self.updateCursor();
        // A hidden window's spin or pulse waits on the tick callback, which
        // GTK first runs as the window shows again: nothing runs meanwhile.
        const seen = gtk.api.gtk_widget_is_visible(self.area) != 0;
        const next = next_frame.after(c.animating or r.hot_changed, c.frame_in, c.time_driven, seen);
        self.ticking = next == .beat or next_frame.owed(c.time_driven, seen);
        if (self.later != 0) _ = gtk.api.g_source_remove(self.later);
        self.later = 0;
        if (self.ticking and self.tick == 0) self.tick = gtk.api.gtk_widget_add_tick_callback(self.area, onTick, self, null);
        // Something changes now and then: one frame, that much later.
        if (next == .later) self.later = gtk.api.g_timeout_add(@intFromFloat(@max(1, next.later * 1000)), onLater, self);
        if (self.pending) self.requestFrame();
        if (!c.animating) self.last_frame_time = 0;
    }

    fn queueClose(self: *Surface) void {
        if (self.close_idle == 0) self.close_idle = gtk.api.g_idle_add(closeWindow, self);
    }

    /// A frame soon, for changes from outside the view (a process's output).
    pub fn requestFrame(self: *Surface) void {
        if (self.idle == 0) self.idle = gtk.api.g_idle_add(onIdle, self);
    }

    /// The system's appearance may have changed: the next frame draws it.
    fn appearanceChanged(ctx: ?*anyopaque) void {
        const self: *Surface = @ptrCast(@alignCast(ctx.?));
        self.requestFrame();
    }

    fn onLater(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Surface = @ptrCast(@alignCast(data));
        self.later = 0;
        self.frame();
        return 0;
    }

    fn onIdle(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Surface = @ptrCast(@alignCast(data));
        self.idle = 0;
        self.frame();
        return 0;
    }

    fn onTick(_: *gtk.Widget, _: ?*anyopaque, data: ?*anyopaque) callconv(.c) c_int {
        const self: *Surface = @ptrCast(@alignCast(data));
        self.frame();
        if (self.ticking) return 1;
        self.tick = 0;
        return 0;
    }

    pub fn shown(self: *Surface) canvas.Frame {
        return .{ .instances = self.instances.items, .text = &self.text, .clear = self.clearColor(), .size = self.size, .scale = self.scale, .textures = self.ctx.textures.items, .gradients = self.ctx.gradients.items, .time = self.ctx.time };
    }

    pub fn updateBackground(self: *Surface) void {
        const win = self.window;
        self.ctx.transparent_root = self.seeThrough();
        self.ctx.root_alpha = if (win.backdrop.isMaterial()) win.backdrop_tint.opacity else 0;
    }

    fn seeThrough(self: *const Surface) bool {
        return self.window.transparent != .none or self.window.backdrop.isMaterial();
    }

    /// What the frame is drawn over: nothing, in a transparent window. A view
    /// can also skip its root's background (`Context.transparent_root`) in one
    /// that isn't.
    fn clearColor(self: *const Surface) types.Color {
        return if (self.seeThrough()) .transparent else self.ctx.theme.background;
    }

    fn updateCursor(self: *Surface) void {
        const want: ctx_mod.Cursor = self.ctx.cursor orelse if (self.ctx.cursor_text) .text else if (self.ctx.cursor_hand) .hand else .arrow;
        if (want == self.cursor) return;
        self.cursor = want;
        const name: [*:0]const u8 = switch (want) {
            .arrow, .custom => "default",
            .hand => "pointer",
            .text => "text",
            .resize_left_right => "col-resize",
            .resize_up_down => "row-resize",
            .open_hand => "grab",
            .closed_hand => "grabbing",
            .not_allowed => "not-allowed",
            .crosshair => "crosshair",
        };
        if (gtk.v4) return gtk.v4api.gtk_widget_set_cursor_from_name(self.area, name);
        const win = gtk.v3.gtk_widget_get_window(self.area) orelse return;
        gtk.v3.gdk_window_set_cursor(win, gtk.v3.gdk_cursor_new_from_name(gtk.api.gdk_display_get_default(), name));
    }

    fn setMouse(self: *Surface, e: *gtk.Event) c_uint {
        var x: f64 = 0;
        var y: f64 = 0;
        _ = gtk.v3.gdk_event_get_coords(e, &x, &y);
        var state: c_uint = 0;
        _ = gtk.v3.gdk_event_get_state(e, &state);
        self.pointerAt(x, y, state);
        return state;
    }

    /// Where the pointer is, and the modifiers held.
    pub fn pointerAt(self: *Surface, x: f64, y: f64, state: c_uint) void {
        self.ctx.input.mouse = .{ .x = @floatCast(x), .y = @floatCast(y) };
        self.ctx.input.shift = state & gtk.shift_mask != 0;
        self.ctx.input.cmd = false;
        self.ctx.input.ctrl = state & gtk.control_mask != 0;
    }
};

fn of(data: ?*anyopaque) *Surface {
    return @ptrCast(@alignCast(data));
}

fn onRealize(_: *gtk.Widget, data: ?*anyopaque) callconv(.c) void {
    const s = of(data);
    ime.setClient(s, true);
    glStart(s);
}

/// The GL area was realized: start its renderer. OpenGL is required; when it
/// cannot start, the window closes instead of silently drawing on the CPU.
pub fn glStart(s: *Surface) void {
    if (!s.gl) return;
    s.renderer = glarea.start(s.area) catch {
        // Not from inside the area's own signal: closing destroys the surface.
        s.queueClose();
        return;
    };
    const name = if (s.renderer.?.es) "OpenGL ES" else "OpenGL";
    const changed = !std.mem.eql(u8, s.ctx.renderer, name);
    s.ctx.renderer = name;
    if (s.instances.items.len == 0 or changed) s.requestFrame() else glarea.api.gtk_gl_area_queue_render(s.area);
    if (s.window.app.debug) std.debug.print("nanoui: window {x} draws with {s} on {s}\n", .{ @intFromPtr(s.window), s.ctx.renderer, glarea.gpuName() });
}

fn noteFirstFrame(s: *Surface) void {
    if (s.first_drawn) return;
    s.first_drawn = true;
    if (s.window.app.debug) std.debug.print("nanoui: first-frame ({s})\n", .{s.ctx.renderer});
}

fn closeWindow(data: ?*anyopaque) callconv(.c) c_int {
    const s = of(data);
    s.close_idle = 0;
    s.window.close();
    return 0;
}

fn onRender(_: *gtk.Widget, _: *anyopaque, data: ?*anyopaque) callconv(.c) c_int {
    return @intFromBool(glRender(of(data)));
}

/// Draws the frame with OpenGL into the framebuffer GTK bound.
pub fn glRender(s: *Surface) bool {
    if (s.renderer) |*r| {
        s.text.images.device_side = opengl.Renderer.maxTextureSide();
        r.sync(s.text.atlas.mask(), s.text.atlas.generation, s.text.images.pictures(), s.text.images.generation);
        r.draw(s.instances.items, s.size, s.scale, s.clearColor(), glarea.target(), s.ctx.time);
        noteFirstFrame(s);
        return true;
    }
    return false;
}

fn onDraw(_: *gtk.Widget, cr: *anyopaque, data: ?*anyopaque) callconv(.c) c_int {
    return @intFromBool(paint(of(data), cr));
}

/// Puts the frame on `cr`, drawn first if it changed.
pub fn paint(s: *Surface, cr: *anyopaque) bool {
    const g = &gtk.api;
    s.pixels.draw(s.gpa, s.shown());
    const px = &s.pixels;
    if (px.bytes.len == 0) return false;
    // ARGB32 on a little-endian machine is BGRA: the renderer's order.
    const surf = g.cairo_image_surface_create_for_data(px.bytes.ptr, 0, @intCast(px.width), @intCast(px.height), @intCast(px.width * 4));
    defer g.cairo_surface_destroy(surf);
    g.cairo_surface_set_device_scale(surf, s.scale, s.scale);
    g.cairo_set_source_surface(cr, surf, 0, 0);
    if (s.window.transparent != .none) transparent.replace(cr);
    g.cairo_paint(cr);
    if (s.window.transparent == .shape) transparent.shapeTo(s.window.gtkwindow.?, surf, s.size.w, s.size.h);
    noteFirstFrame(s);
    return true;
}

fn onSize(w: *gtk.Widget, _: *anyopaque, data: ?*anyopaque) callconv(.c) void {
    resized(of(data), w);
}

/// The widget's size or scale changed: a frame at the new one.
pub fn resized(s: *Surface, w: *gtk.Widget) void {
    const g = &gtk.api;
    const size: types.Size = .{ .w = @floatFromInt(g.gtk_widget_get_allocated_width(w)), .h = @floatFromInt(g.gtk_widget_get_allocated_height(w)) };
    const scale: f32 = @floatFromInt(@max(1, g.gtk_widget_get_scale_factor(w)));
    if (size.w == s.size.w and size.h == s.size.h and scale == s.scale) return;
    if (scale != s.scale) s.fonts_changed = true;
    s.size = size;
    s.scale = scale;
    s.text.setScale(scale);
    s.frame();
}

fn onPress(w: *gtk.Widget, e: *gtk.Event, data: ?*anyopaque) callconv(.c) c_int {
    const s = of(data);
    const g = &gtk.api;
    g.gtk_widget_grab_focus(w);
    var button: c_uint = 0;
    _ = gtk.v3.gdk_event_get_button(e, &button);
    if (button == 3) {
        _ = s.setMouse(e);
        s.ctx.updateHot();
        s.ctx.secondaryDown();
        s.frame();
        return 1;
    }
    if (button != 1) return 0;
    _ = s.setMouse(e);
    var count: c_uint = 1;
    _ = gtk.v3.gdk_event_get_click_count(e, &count);
    const kind = gtk.api.gdk_event_get_event_type(e);
    s.ctx.input.click_count = count;
    if (titlebar.press(s, kind == gtk.double_press)) return 1;
    // GTK sends a press for each click and then one more for a double
    // or triple click: that one only tells the count.
    if (kind == gtk.double_press or kind == gtk.triple_press) {
        s.ctx.input.pressed = true;
        s.frame();
        return 1;
    }
    s.ctx.pointerDown();
    s.frame();
    return 1;
}

fn onRelease(_: *gtk.Widget, e: *gtk.Event, data: ?*anyopaque) callconv(.c) c_int {
    const s = of(data);
    var button: c_uint = 0;
    _ = gtk.v3.gdk_event_get_button(e, &button);
    if (button != 1) return 0;
    _ = s.setMouse(e);
    released(s);
    return 1;
}

pub fn released(s: *Surface) void {
    if (s.caption) {
        s.caption = false;
        return;
    }
    s.ctx.updateHot();
    s.ctx.pointerUp();
    s.frame();
}

fn onMotion(_: *gtk.Widget, e: *gtk.Event, data: ?*anyopaque) callconv(.c) c_int {
    const s = of(data);
    moved(s, s.setMouse(e));
    return 1;
}

pub fn moved(s: *Surface, state: c_uint) void {
    if (state & gtk.button1_mask == 0) s.caption = false;
    if (s.caption) return;
    const before = s.ctx.hot;
    s.ctx.updateHot();
    if (s.ctx.input.down or s.ctx.hot != before or s.ctx.wants_moves) {
        s.frame();
    } else if (s.ctx.pointerOverText() != s.ctx.cursor_text) {
        // Onto or off text that selects: the cursor only.
        s.ctx.cursor_text = !s.ctx.cursor_text;
        s.updateCursor();
    }
}

fn onLeave(_: *gtk.Widget, _: *gtk.Event, data: ?*anyopaque) callconv(.c) c_int {
    left(of(data));
    return 0;
}

pub fn left(s: *Surface) void {
    s.ctx.input.mouse = .{ .x = -1e6, .y = -1e6 };
    if (s.ctx.hot != 0) {
        s.ctx.updateHot();
        s.frame();
    }
}

fn onScroll(_: *gtk.Widget, e: *gtk.Event, data: ?*anyopaque) callconv(.c) c_int {
    const s = of(data);
    _ = s.setMouse(e);
    var dx: f64 = 0;
    var dy: f64 = 0;
    var delta: f32 = 0;
    if (gtk.v3.gdk_event_get_scroll_deltas(e, &dx, &dy) != 0) {
        // Smooth deltas are in lines of about 40 pixels; up is negative.
        delta = @floatCast(-dy * 40);
    } else {
        var dir: c_int = 0;
        _ = gtk.v3.gdk_event_get_scroll_direction(e, &dir);
        delta = if (dir == 0) 48 else if (dir == 1) -48 else 0;
    }
    scrolled(s, delta);
    return 1;
}

pub fn scrolled(s: *Surface, delta: f32) void {
    if (s.ctx.applyScroll(delta)) {
        s.frame();
        s.ctx.updateHot();
    } else if (s.ctx.wants_wheel) {
        s.ctx.input.scroll = .{ .y = delta };
        s.frame();
    }
}

fn onActive(_: *gtk.Widget, _: *anyopaque, data: ?*anyopaque) callconv(.c) void {
    const s = of(data);
    const active = s.window.isFocused();
    if (active == s.ctx.input.window_active) return;
    s.ctx.input.window_active = active;
    s.frame();
}
fn onFocusIn(_: *gtk.Widget, _: *gtk.Event, data: ?*anyopaque) callconv(.c) c_int {
    const s = of(data);
    ime.focusIn(s);
    s.ctx.input.window_active = s.window.isFocused();
    s.frame();
    return 0;
}

fn onFocusOut(_: *gtk.Widget, _: *gtk.Event, data: ?*anyopaque) callconv(.c) c_int {
    const s = of(data);
    ime.focusOut(s);
    s.ctx.input.window_active = false;
    s.frame();
    return 0;
}

/// Key events delegated to `surface_keys.zig` (`surface_gtk4.zig` calls this).
pub const keyPress = keys_side.keyPress;
