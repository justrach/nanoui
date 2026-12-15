//! External files dropped on a native drawing area or GL area. GTK coordinates
//! are already in view points. Only ask for a copy, never a move or a delete.
const std = @import("std");
const gtk = @import("gtk.zig");
const dnd = @import("drop_gtk.zig");
const Surface = @import("surface.zig").Surface;
const Point = @import("../ui/types.zig").Point;
const Drop = @import("../ui/input.zig").Drop;
const Obj = *anyopaque;
const surface_key = "nanoui-drop-surface";

// One request owns the GTK reference and the URLs through the delivery
// frame. An empty URL list means the read is still outstanding.
const Request = struct {
    context: Obj,
    time: u32,
    arena: std.heap.ArenaAllocator,
    drop: Drop,

    pub fn finish(self: Request, ok: bool) void {
        self.arena.deinit();
        const ctx = self.context;
        if (gtk.v4) {
            dnd.v4_api.g_object_set_data(ctx, surface_key, null);
            dnd.v4_api.gdk_drop_finish(ctx, if (ok) dnd.copy4 else 0);
        } else {
            dnd.v3_api.gtk_drag_finish(ctx, @intFromBool(ok), 0, self.time);
        }
        gtk.api.g_object_unref(ctx);
    }
};

pub const State = struct {
    controller: ?Obj = null,
    request: ?Request = null,
};

pub fn connect(s: *Surface) void {
    if (!dnd.ensureLoaded()) return;
    // Losing focus while the window closes can run a frame before destroy.
    gtk.connect(s.area, "unmap", @ptrCast(&cancel), s);
    if (gtk.v4) {
        const target = dnd.newAsyncTarget4() orelse return;
        gtk.connect(target, "drag-enter", @ptrCast(&motion4), s);
        gtk.connect(target, "drag-motion", @ptrCast(&motion4), s);
        gtk.connect(target, "drag-leave", @ptrCast(&leave4), s);
        gtk.connect(target, "drop", @ptrCast(&drop4), s);
        gtk.v4api.gtk_widget_add_controller(s.area, target);
        s.drops.controller = target;
    } else {
        // No GTK_DEST_DEFAULT_DROP: we decide whether to read and finish.
        dnd.v3_api.gtk_drag_dest_set(s.area, 0, null, 0, dnd.copy3);
        dnd.v3_api.gtk_drag_dest_add_uri_targets(s.area);
        gtk.connect(s.area, "drag-motion", @ptrCast(&motion3), s);
        gtk.connect(s.area, "drag-leave", @ptrCast(&leave3), s);
        gtk.connect(s.area, "drag-drop", @ptrCast(&drop3), s);
        gtk.connect(s.area, "drag-data-received", @ptrCast(&data3), s);
    }
}

pub fn disconnect(s: *Surface) void {
    // The surface disconnects its area signals together in ime.disconnect.
    if (s.drops.controller) |target| {
        const match_data = 1 << 4;
        _ = gtk.api.g_signal_handlers_disconnect_matched(target, match_data, 0, 0, null, null, s);
        gtk.v4api.gtk_widget_remove_controller(s.area, target);
    }
    cancel(s.area, s);
}

fn cancel(_: Obj, s: *Surface) callconv(.c) void {
    const req = s.drops.request;
    s.drops.request = null;
    _ = hover(s, null);
    if (req) |r| r.finish(false);
}

fn accepts(s: *Surface, p: Point) bool {
    // A modal dialog can pump GTK while the view is rebuilding its targets.
    return !s.in_frame and !s.window.closed and s.drops.request == null and s.ctx.acceptsDropAt(p);
}

fn hover(s: *Surface, p: ?Point) bool {
    if (s.window.closed or s.drops.request != null) return false;
    if (!std.meta.eql(s.ctx.input.drag_over, p)) {
        s.ctx.input.drag_over = p;
        // The drag can reveal a drop zone. GTK 3 sends leave just before
        // drop, so defer hiding it until the drop has had a chance to land.
        if (p != null) s.frame() else s.requestFrame();
    }
    return p != null and accepts(s, p.?);
}

fn begin(s: *Surface, ctx: Obj, point: Point, time: u32) bool {
    if (!accepts(s, point)) return false;
    // Keep the zone visible while GTK reads the files.
    s.ctx.input.drag_over = point;
    s.drops.request = .{
        .context = gtk.api.g_object_ref(ctx),
        .time = time,
        .arena = .init(s.gpa),
        .drop = .{ .point = point },
    };
    return true;
}

// Ignore stale replies and duplicates while the URLs wait for a frame.
fn reader(s: *Surface, ctx: Obj) ?std.mem.Allocator {
    const req = if (s.drops.request) |*r| r else return null;
    if (req.context != ctx or req.drop.urls.len != 0) return null;
    return req.arena.allocator();
}

fn received(s: *Surface, urls: []const []const u8) void {
    if (urls.len == 0 or s.window.closed or s.size.w <= 0 or s.size.h <= 0) {
        return cancel(s.area, s);
    }
    s.drops.request.?.drop.urls = urls;
    // Surface.frame runs now, or schedules the next frame on reentry.
    s.frame();
}

/// Check the point against the last completed layout before handing the
/// request to this frame. The frame owns the URLs until the view returns.
pub fn beforeBuild(s: *Surface) ?Request {
    const req = s.drops.request orelse return null;
    if (req.drop.urls.len == 0) return null;
    s.drops.request = null;
    s.ctx.input.drag_over = null;
    if (!s.ctx.acceptsDropAt(req.drop.point)) {
        req.finish(false);
        return null;
    }
    s.ctx.retain.scroll_delta = false;
    s.ctx.input.drop = req.drop;
    return req;
}

fn motion4(_: Obj, _: ?Obj, x: f64, y: f64, s: *Surface) callconv(.c) c_uint {
    return if (hover(s, .{ .x = @floatCast(x), .y = @floatCast(y) })) dnd.copy4 else 0;
}

fn leave4(_: Obj, _: ?Obj, s: *Surface) callconv(.c) void {
    _ = hover(s, null);
}

pub fn drop4(target: Obj, drop: Obj, x: f64, y: f64, s: *Surface) callconv(.c) c_int {
    _ = hover(s, null);
    const point: Point = .{ .x = @floatCast(x), .y = @floatCast(y) };
    const api = &dnd.v4_api;
    const kind = api.gdk_content_formats_match_gtype(api.gtk_drop_target_async_get_formats(target), api.gdk_drop_get_formats(drop));
    if (kind == 0 or !begin(s, drop, point, 0)) return 0;
    // A late read can outlive the surface. Disconnect clears its link.
    api.g_object_set_data(drop, surface_key, s);
    api.gdk_drop_read_value_async(drop, kind, 0, null, data4, null);
    return 1;
}

fn data4(drop: Obj, result: Obj, _: ?Obj) callconv(.c) void {
    const api = &dnd.v4_api;
    const value = api.gdk_drop_read_value_finish(drop, result, null);
    const s: *Surface = @ptrCast(@alignCast(api.g_object_get_data(drop, surface_key) orelse return));
    received(s, dnd.extractUrls4(reader(s, drop) orelse return, value));
}

fn target3(area: Obj, ctx: Obj) ?Obj {
    const actions = dnd.v3_api.gdk_drag_context_get_actions(ctx);
    if (actions != 0 and actions & dnd.copy3 == 0) return null;
    return dnd.v3_api.gtk_drag_dest_find_target(area, ctx, null);
}

fn motion3(area: Obj, ctx: Obj, x: c_int, y: c_int, time: u32, s: *Surface) callconv(.c) c_int {
    const p: Point = .{ .x = @floatFromInt(x), .y = @floatFromInt(y) };
    const ok = hover(s, if (target3(area, ctx) != null) p else null);
    dnd.v3_api.gdk_drag_status(ctx, if (ok) dnd.copy3 else 0, time);
    return 1;
}

fn leave3(_: Obj, _: Obj, _: u32, s: *Surface) callconv(.c) void {
    _ = hover(s, null);
}

fn drop3(area: Obj, ctx: Obj, x: c_int, y: c_int, time: u32, s: *Surface) callconv(.c) c_int {
    const p: Point = .{ .x = @floatFromInt(x), .y = @floatFromInt(y) };
    _ = hover(s, null);
    const target = target3(area, ctx) orelse return 0;
    if (!begin(s, ctx, p, time)) return 0;
    dnd.v3_api.gtk_drag_get_data(area, ctx, target, time);
    return 1;
}

pub fn data3(_: Obj, ctx: Obj, _: c_int, _: c_int, selection: Obj, _: c_uint, _: u32, s: *Surface) callconv(.c) void {
    received(s, dnd.readUrls3(reader(s, ctx) orelse return, selection));
}
