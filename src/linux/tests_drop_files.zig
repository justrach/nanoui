//! File drops on hidden GTK views, with no pointer or clipboard.
const std = @import("std");
const testing = std.testing;
const gtk = @import("gtk.zig");
const dnd = @import("drop_gtk.zig");
const files = @import("drop_files.zig");
const makeApp = @import("tests_window.zig").makeApp;
const Surface = @import("surface.zig").Surface;
const ui = @import("../ui/ui.zig");
const Obj = *anyopaque;
const inside: ui.Point = .{ .x = 70, .y = 30 };
const first = "file:///tmp/a%20b";
const second = "file:///tmp/%E6%96%87";

const Capture = struct {
    count: usize = 0,
    valid: bool = false,
    enabled: bool = true,
    show_on_drag: bool = false,

    fn view(self: *Capture, c: *ui.Context) void {
        if (self.show_on_drag and c.input.drag_over == null and c.input.drop == null) return;
        // Only the Import button accepts files. The space beside it does not.
        const box = ui.div(c).w(120);
        defer box.end();
        _ = ui.button(c, "Import", .{ .width = .fill, .size = 18, .disabled = !self.enabled });
        if (!self.enabled) return;
        c.acceptDrop(box.index);
        if (c.dropAt(box.index)) |d| {
            self.count += 1;
            self.valid = std.meta.eql(d.point, inside) and d.urls.len == 2 and
                std.mem.eql(u8, d.urls[0], first) and std.mem.eql(u8, d.urls[1], second);
        }
    }
};

fn make(capture: *Capture) !*Surface {
    const app = try makeApp(testing.allocator);
    errdefer app.destroy();
    const win = try app.newWindow(.{ .visible = false, .content = .{ .view = .init(capture, Capture.view) } });
    const s = win.surface.?;
    s.size = .{ .w = 200, .h = 100 };
    s.scale = 2;
    s.frame();
    try testing.expect(dnd.ensureLoaded());
    return s;
}

fn sym(comptime name: [:0]const u8, comptime T: type) !*const T {
    return @ptrCast(@alignCast(std.c.dlsym(null, name.ptr) orelse return error.MissingSymbol));
}

/// GValue: a GType and two data unions, zeroed before `g_value_init`.
const Value = extern struct { g_type: usize = 0, data: [2]u64 = @splat(0) };
const g_type_double: usize = 15 << 2;
const static_scope: usize = 1; // G_SIGNAL_TYPE_STATIC_SCOPE, in a signal's types

/// Emits a GTK 4 drop target's `drag-enter` or `drag-motion` at (x, y) with
/// no drop and returns the action it offers. The arguments travel in GValues
/// (`g_signal_emitv`), not C varargs (`g_signal_emit_by_name`): a variadic
/// callee only saves the doubles in vector registers when %al says it should,
/// and not every compiler's indirect call leaves %al as it set it.
fn dragAt(target: Obj, signal: [*:0]const u8, x: f64, y: f64) !c_uint {
    const Query = extern struct {
        id: c_uint,
        name: ?[*:0]const u8,
        itype: usize,
        flags: c_uint,
        return_type: usize,
        n_params: c_uint,
        param_types: [*]const usize,
    };
    const lookup = try sym("g_signal_lookup", fn ([*:0]const u8, usize) callconv(.c) c_uint);
    const query = try sym("g_signal_query", fn (c_uint, *Query) callconv(.c) void);
    const emitv = try sym("g_signal_emitv", fn ([*]const Value, c_uint, u32, *Value) callconv(.c) void);
    const init = try sym("g_value_init", fn (*Value, usize) callconv(.c) *Value);
    const unset = try sym("g_value_unset", fn (*Value) callconv(.c) void);
    const setObject = try sym("g_value_set_object", fn (*Value, ?Obj) callconv(.c) void);
    const setDouble = try sym("g_value_set_double", fn (*Value, f64) callconv(.c) void);
    const getFlags = try sym("g_value_get_flags", fn (*const Value) callconv(.c) c_uint);
    // G_TYPE_FROM_INSTANCE: an instance starts with its class, a class with its type.
    const itype = @as(*const *const usize, @ptrCast(@alignCast(target))).*.*;
    const id = lookup(signal, itype);
    if (id == 0) return error.NoSuchSignal;
    var q: Query = undefined;
    query(id, &q);
    // (GdkDrop *drop, double x, double y) -> GdkDragAction
    if (q.n_params != 3 or q.param_types[1] & ~static_scope != g_type_double or
        q.param_types[2] & ~static_scope != g_type_double) return error.UnexpectedSignature;
    var args: [4]Value = @splat(.{});
    _ = init(&args[0], itype);
    setObject(&args[0], target);
    _ = init(&args[1], q.param_types[0] & ~static_scope);
    _ = init(&args[2], g_type_double);
    setDouble(&args[2], x);
    _ = init(&args[3], g_type_double);
    setDouble(&args[3], y);
    var result: Value = .{};
    _ = init(&result, q.return_type & ~static_scope);
    emitv(&args, id, 0, &result);
    const action = getFlags(&result);
    for (&args) |*v| unset(v);
    unset(&result);
    return action;
}

// Use real GTK file values and control when the drag source replies.
const Source4 = struct {
    var offered: Obj = undefined;
    var requested: usize = 0;
    var ready: *const fn (Obj, Obj, ?Obj) callconv(.c) void = undefined;
    var finished: usize = 0;
    var action: c_uint = 0;

    fn formats(_: Obj) callconv(.c) Obj {
        return offered;
    }
    fn read(_: Obj, kind: usize, _: c_int, _: ?Obj, callback: @TypeOf(ready), _: ?Obj) callconv(.c) void {
        requested = kind;
        ready = callback;
    }
    fn value(_: Obj, result: Obj, _: ?*?Obj) callconv(.c) ?*const anyopaque {
        return result;
    }
    fn finish(_: Obj, result: c_uint) callconv(.c) void {
        finished += 1;
        action = result;
    }
};

test "GTK 4 native file drop reads GFile and GdkFileList and finishes after delivery" {
    if (!gtk.ready() or !gtk.v4) return error.SkipZigTest;
    try testing.expect(dnd.ensureLoaded());
    const saved = dnd.v4_api;
    defer dnd.v4_api = saved;
    var cap: Capture = .{ .show_on_drag = true };
    const s = try make(&cap);
    const app = s.window.app;
    defer app.destroy();
    const target = s.drops.controller orelse return error.NoDropController;
    const emit = try sym("g_signal_emit_by_name", fn (Obj, [*:0]const u8, ...) callconv(.c) void);
    const file = try sym("g_file_new_for_path", fn ([*:0]const u8) callconv(.c) Obj);
    const init = try sym("g_value_init", fn (Obj, usize) callconv(.c) Obj);
    const unset = try sym("g_value_unset", fn (Obj) callconv(.c) void);
    const set = try sym("g_value_set_object", fn (Obj, Obj) callconv(.c) void);
    const a = file("/tmp/a b");
    defer gtk.api.g_object_unref(a);
    Source4.finished = 0;
    const single = saved.gdk_content_formats_new_for_gtype(dnd.common.g_file_get_type());
    defer saved.gdk_content_formats_unref(single);
    Source4.offered = single;
    dnd.v4_api.gdk_drop_get_formats = Source4.formats;
    dnd.v4_api.gdk_drop_read_value_async = Source4.read;
    dnd.v4_api.gdk_drop_read_value_finish = Source4.value;
    dnd.v4_api.gdk_drop_finish = Source4.finish;

    try testing.expect(!s.ctx.acceptsDropAt(inside));
    try testing.expectEqual(dnd.copy4, try dragAt(target, "drag-enter", 70, 30));
    try testing.expectEqual(inside, s.ctx.input.drag_over.?);
    try testing.expectEqual(0, try dragAt(target, "drag-motion", 180, 30));
    try testing.expect(s.ctx.input.drag_over != null);
    emit(target, "drag-leave", @as(?Obj, null));
    s.frame();
    try testing.expect(s.ctx.input.drag_over == null);
    try testing.expect(!s.ctx.acceptsDropAt(inside));

    // GValue is a GType and two data unions.
    var value: [3]u64 = @splat(0);
    _ = init(&value, dnd.common.g_file_get_type());
    set(&value, a);
    try testing.expectEqual(0, files.drop4(target, a, 180, 30, s));
    try testing.expectEqual(dnd.copy4, try dragAt(target, "drag-enter", 70, 30));
    try testing.expectEqual(1, files.drop4(target, a, 70, 30, s));
    try testing.expectEqual(dnd.common.g_file_get_type(), Source4.requested);
    emit(target, "drag-leave", @as(?Obj, null));
    try testing.expectEqual(0, try dragAt(target, "drag-motion", 70, 30));
    s.frame();
    Source4.ready(a, &value, null);
    try testing.expectEqual(1, Source4.finished);
    try testing.expectEqual(dnd.copy4, Source4.action);
    try testing.expectEqual(1, cap.count);
    try testing.expect(s.ctx.input.drag_over == null);
    try testing.expect(!s.ctx.acceptsDropAt(inside));

    // The user can drop another file after the first transfer completes.
    cap.show_on_drag = false;
    s.frame();
    try testing.expectEqual(1, files.drop4(target, a, 70, 30, s));
    Source4.ready(a, &value, null);
    try testing.expectEqual(2, cap.count);
    unset(&value);

    // The public file-list constructor is available since 4.8.
    const list = sym("gdk_file_list_new_from_array", fn ([*]const Obj, usize) callconv(.c) Obj) catch return;
    const listType = try sym("gdk_file_list_get_type", fn () callconv(.c) usize);
    const take = try sym("g_value_take_boxed", fn (Obj, Obj) callconv(.c) void);
    const b = file("/tmp/文");
    defer gtk.api.g_object_unref(b);
    _ = init(&value, listType());
    take(&value, list(&.{ a, b }, 2));
    Source4.offered = saved.gtk_drop_target_async_get_formats(target);
    try testing.expectEqual(1, files.drop4(target, a, 70, 30, s));
    try testing.expectEqual(listType(), Source4.requested);
    Source4.ready(a, &value, null);
    try testing.expectEqual(3, cap.count);
    try testing.expect(cap.valid);

    try testing.expectEqual(1, files.drop4(target, a, 70, 30, s));
    s.window.close();
    Source4.ready(a, &value, null);
    unset(&value);
    try testing.expectEqual(4, Source4.finished);
    try testing.expectEqual(0, Source4.action);
    try testing.expectEqual(3, cap.count);
}

// GTK 3 supplies the selection later. Keep a real drag context and signal
// connections, substituting only the source and its async data transfer.
const Source = struct {
    var reads: usize = 0;
    var offered: c_uint = 0;
    var finished: usize = 0;
    var success: c_int = 0;
    var deleted: c_int = 0;
    const raw = first ++ "\r\nhttps://example.com/\r\n" ++ second ++ "\r\n";

    fn status(_: Obj, action: c_uint, _: u32) callconv(.c) void {
        offered = action;
    }
    fn find(_: Obj, ctx: Obj, _: ?Obj) callconv(.c) ?Obj {
        return ctx;
    }
    fn get(_: Obj, _: Obj, _: ?Obj, _: u32) callconv(.c) void {
        reads += 1;
    }
    fn finish(_: Obj, ok: c_int, delete: c_int, _: u32) callconv(.c) void {
        finished += 1;
        success = ok;
        deleted = delete;
    }
    fn uris(_: Obj) callconv(.c) ?[*:null]?[*:0]u8 {
        return null;
    }
    fn bytes(_: Obj) callconv(.c) ?[*]const u8 {
        return raw.ptr;
    }
    fn length(_: Obj) callconv(.c) c_int {
        return raw.len;
    }
};

test "GTK 3 native file drop matches the async reply, finishes once and cancels on close" {
    if (!gtk.ready() or gtk.v4) return error.SkipZigTest;
    try testing.expect(dnd.ensureLoaded());
    const saved = dnd.v3_api;
    defer dnd.v3_api = saved;
    var cap: Capture = .{ .show_on_drag = true };
    const s = try make(&cap);
    const app = s.window.app;
    defer app.destroy();
    const contextType = try sym("gdk_drag_context_get_type", fn () callconv(.c) usize);
    const ctx = gtk.api.g_object_new(contextType(), null) orelse return error.NoDragContext;
    defer gtk.api.g_object_unref(ctx);
    const emit = try sym("g_signal_emit_by_name", fn (Obj, [*:0]const u8, ...) callconv(.c) void);
    Source.reads = 0;
    Source.finished = 0;
    dnd.v3_api.gdk_drag_status = Source.status;
    dnd.v3_api.gtk_drag_dest_find_target = Source.find;
    dnd.v3_api.gtk_drag_get_data = Source.get;
    dnd.v3_api.gtk_drag_finish = Source.finish;
    dnd.v3_api.gtk_selection_data_get_uris = Source.uris;
    dnd.v3_api.gtk_selection_data_get_data = Source.bytes;
    dnd.v3_api.gtk_selection_data_get_length = Source.length;

    var ok: c_int = 0;
    // Empty space beside the button must not offer a copy or request files.
    try testing.expect(!s.ctx.acceptsDropAt(inside));
    emit(s.area, "drag-motion", ctx, @as(c_int, 180), @as(c_int, 30), @as(u32, 1), &ok);
    try testing.expectEqual(0, Source.offered);
    try testing.expect(s.ctx.acceptsDropAt(inside));
    emit(s.area, "drag-drop", ctx, @as(c_int, 180), @as(c_int, 30), @as(u32, 1), &ok);
    try testing.expectEqual(0, Source.reads);

    emit(s.area, "drag-motion", ctx, @as(c_int, 70), @as(c_int, 30), @as(u32, 2), &ok);
    try testing.expectEqual(dnd.copy3, Source.offered);
    try testing.expectEqual(inside, s.ctx.input.drag_over.?);
    emit(s.area, "drag-leave", ctx, @as(u32, 2));
    try testing.expect(s.ctx.input.drag_over == null);
    emit(s.area, "drag-drop", ctx, @as(c_int, 70), @as(c_int, 30), @as(u32, 2), &ok);
    try testing.expectEqual(1, ok);
    try testing.expectEqual(1, Source.reads);
    try testing.expectEqual(0, Source.finished);

    // GTK 3 sends leave before drop. The button stays until the files arrive.
    emit(s.area, "drag-motion", ctx, @as(c_int, 70), @as(c_int, 30), @as(u32, 3), &ok);
    try testing.expectEqual(0, Source.offered);
    s.frame();
    files.data3(s.area, ctx, 0, 0, ctx, 0, 2, s);
    try testing.expectEqual(1, Source.finished);
    try testing.expectEqual(1, Source.success);
    try testing.expectEqual(0, Source.deleted);
    try testing.expect(cap.valid);
    try testing.expectEqual(1, cap.count);
    try testing.expect(s.ctx.input.drag_over == null);
    try testing.expect(!s.ctx.acceptsDropAt(inside));

    // Disabling Import before the files arrive cancels the drop.
    cap.show_on_drag = false;
    s.frame();
    emit(s.area, "drag-motion", ctx, @as(c_int, 70), @as(c_int, 30), @as(u32, 4), &ok);
    try testing.expectEqual(dnd.copy3, Source.offered);
    emit(s.area, "drag-drop", ctx, @as(c_int, 70), @as(c_int, 30), @as(u32, 4), &ok);
    cap.enabled = false;
    s.frame();
    files.data3(s.area, ctx, 0, 0, ctx, 0, 4, s);
    try testing.expectEqual(2, Source.finished);
    try testing.expectEqual(0, Source.success);
    try testing.expectEqual(1, cap.count);

    cap.enabled = true;
    s.frame();
    emit(s.area, "drag-drop", ctx, @as(c_int, 70), @as(c_int, 30), @as(u32, 5), &ok);
    try testing.expectEqual(3, Source.reads);
    s.window.close();
    try testing.expectEqual(3, Source.finished);
    try testing.expectEqual(0, Source.success);
    try testing.expectEqual(0, Source.deleted);
}

test "GTK 3 page drag-leave cancels an exit but keeps a drop for the host" {
    if (!gtk.ready() or gtk.v4) return error.SkipZigTest;
    if (!@import("webkit.zig").load()) return error.SkipZigTest;
    const PageDrop = struct {
        var cancels: usize = 0;
        var event_type: c_int = 23; // GDK_DRAG_LEAVE
        var newEvent: *const fn (c_int) callconv(.c) *gtk.Event = undefined;

        fn current() callconv(.c) ?*gtk.Event {
            return newEvent(event_type);
        }
        fn cancel(_: ?Obj) void {
            cancels += 1;
        }
        fn drop(_: ?Obj, _: @import("../page_drop.zig").Event) bool {
            return true;
        }
    };
    const app = try makeApp(testing.allocator);
    defer app.destroy();
    const win = try app.newWindow(.{ .visible = false, .content = .{ .page = .{
        .url = "/",
        .defer_initial_load = true,
        .file_drop = .{ .on_drop = PageDrop.drop, .on_cancel = PageDrop.cancel },
    } } });
    const page = win.page.?;
    const contextType = try sym("gdk_drag_context_get_type", fn () callconv(.c) usize);
    const ctx = gtk.api.g_object_new(contextType(), null) orelse return error.NoDragContext;
    defer gtk.api.g_object_unref(ctx);
    const emit = try sym("g_signal_emit_by_name", fn (Obj, [*:0]const u8, ...) callconv(.c) void);
    const saved = dnd.v3_api;
    defer dnd.v3_api = saved;
    const current = gtk.v3.gtk_get_current_event;
    defer gtk.v3.gtk_get_current_event = current;
    PageDrop.newEvent = try sym("gdk_event_new", fn (c_int) callconv(.c) *gtk.Event);
    gtk.v3.gtk_get_current_event = PageDrop.current;
    dnd.v3_api.gdk_drag_status = Source.status;
    dnd.v3_api.gtk_drag_dest_find_target = Source.find;
    dnd.v3_api.gtk_drag_get_data = Source.get;
    dnd.v3_api.gtk_drag_finish = Source.finish;
    Source.reads = 0;
    var ok: c_int = 0;
    emit(page.view, "drag-motion", ctx, @as(c_int, 70), @as(c_int, 30), @as(u32, 1), &ok);
    emit(page.view, "drag-leave", ctx, @as(u32, 1));
    try testing.expectEqual(1, PageDrop.cancels);
    try testing.expect(!page.drop_session.active);

    emit(page.view, "drag-motion", ctx, @as(c_int, 70), @as(c_int, 30), @as(u32, 2), &ok);
    PageDrop.event_type = gtk.drop_start;
    emit(page.view, "drag-leave", ctx, @as(u32, 2));
    emit(page.view, "drag-drop", ctx, @as(c_int, 70), @as(c_int, 30), @as(u32, 2), &ok);
    try testing.expectEqual(1, PageDrop.cancels);
    try testing.expectEqual(1, Source.reads);
    try testing.expect(page.drop_gtk.pending_epoch != null);
}
