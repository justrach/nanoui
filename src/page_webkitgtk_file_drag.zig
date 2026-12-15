//! A GTK drag source for a page's copy-only offers of prepared file paths.
//! GTK 3 uses `text/uri-list`; GTK 4 uses `GdkContentProvider` of the same.
const std = @import("std");
const gtk = @import("linux/gtk.zig");
const shared = @import("page_file_drag.zig");
const drag = @import("window_types.zig").PageFileDrag;
const Page = @import("page_webkitgtk.zig").Page;

pub const nextGesture = shared.nextGesture;
pub const validatePaths = shared.validatePaths;

const Obj = *anyopaque;
const Widget = gtk.Widget;
const button1_mask: c_uint = 1 << 8;
const action_copy3: c_uint = 2;
const action_copy4: c_uint = 1;

const Common = struct {
    g_object_ref: *const fn (Obj) callconv(.c) Obj,
    g_object_ref_sink: *const fn (Obj) callconv(.c) Obj,
    g_object_unref: *const fn (Obj) callconv(.c) void,
    g_signal_connect_data: *const fn (Obj, [*:0]const u8, gtk.Callback, ?*anyopaque, ?*anyopaque, c_uint) callconv(.c) c_ulong,
    g_signal_handler_disconnect: *const fn (Obj, c_ulong) callconv(.c) void,
};

const Api3 = struct {
    gtk_drag_begin_with_coordinates: *const fn (*Widget, Obj, c_uint, c_int, ?*gtk.Event, c_int, c_int) callconv(.c) ?Obj,
    gtk_drag_cancel: *const fn (Obj) callconv(.c) void,
    gtk_target_list_new: *const fn (?*anyopaque, c_uint) callconv(.c) ?Obj,
    gtk_target_list_add_uri_targets: *const fn (Obj, c_uint) callconv(.c) void,
    gtk_target_list_unref: *const fn (Obj) callconv(.c) void,
    gtk_selection_data_set_uris: *const fn (Obj, [*:null]?[*:0]u8) callconv(.c) c_int,
    gdk_drag_context_get_selected_action: *const fn (Obj) callconv(.c) c_uint,
    gtk_invisible_new: *const fn () callconv(.c) ?*Widget,
    gtk_widget_realize: *const fn (*Widget) callconv(.c) void,
    gtk_widget_destroy: *const fn (*Widget) callconv(.c) void,
    gtk_gesture_multi_press_new: *const fn (*Widget) callconv(.c) Obj,
    gtk_gesture_single_set_button: *const fn (Obj, c_uint) callconv(.c) void,
    gtk_event_controller_set_propagation_phase: *const fn (Obj, c_int) callconv(.c) void,
    gtk_get_current_event: *const fn () callconv(.c) ?*gtk.Event,
    gdk_event_free: *const fn (*gtk.Event) callconv(.c) void,
    gtk_widget_get_window: *const fn (*Widget) callconv(.c) ?Obj,
    gdk_window_get_device_position: *const fn (Obj, Obj, *c_int, *c_int, *c_uint) callconv(.c) Obj,
};

const Api4 = struct {
    gtk_gesture_click_new: *const fn () callconv(.c) Obj,
    gtk_gesture_single_set_button: *const fn (Obj, c_uint) callconv(.c) void,
    gtk_event_controller_set_propagation_phase: *const fn (Obj, c_int) callconv(.c) void,
    gtk_widget_add_controller: *const fn (*Widget, Obj) callconv(.c) void,
    gtk_widget_remove_controller: *const fn (*Widget, Obj) callconv(.c) void,
    gdk_surface_get_device_position: *const fn (Obj, Obj, *f64, *f64, ?*c_uint) callconv(.c) c_int,
    gdk_content_provider_new_for_bytes: *const fn ([*:0]const u8, Obj) callconv(.c) ?Obj,
    g_bytes_new: *const fn ([*]const u8, usize) callconv(.c) Obj,
    g_bytes_unref: *const fn (Obj) callconv(.c) void,
    gdk_drag_begin: *const fn (Obj, Obj, Obj, c_uint, f64, f64) callconv(.c) ?Obj,
    gdk_drag_get_selected_action: *const fn (Obj) callconv(.c) c_uint,
    gdk_drag_drop_done: *const fn (Obj, c_int) callconv(.c) void,
};

var common: Common = undefined;
var v3_api: Api3 = undefined;
var v4_api: Api4 = undefined;
var resolved: enum { untried, ok, unavailable } = .untried;
var global_releases: u32 = 0;

fn loadStruct(comptime T: type, out: *T) bool {
    inline for (@typeInfo(T).@"struct".field_names) |name| {
        const sym = std.c.dlsym(null, name) orelse return false;
        @field(out.*, name) = @ptrCast(@alignCast(sym));
    }
    return true;
}

fn ensureLoaded() bool {
    if (resolved != .untried) return resolved == .ok;
    const ok = loadStruct(Common, &common) and (if (gtk.v4) loadStruct(Api4, &v4_api) else loadStruct(Api3, &v3_api));
    resolved = if (ok) .ok else .unavailable;
    return ok;
}

pub const Host = struct {
    slot: Slot = .{},
    gesture: ?drag.Gesture = null,
    releases: u32 = 0,
    view: ?*Widget = null,
    press_event: ?*gtk.Event = null,
    click: ?Obj = null,
    press_signal: c_ulong = 0,
    release_signal: c_ulong = 0,
};

pub const Slot = struct {
    active: ?*Session = null,

    pub fn detach(slot: *Slot) void {
        if (slot.active) |session| session.owner = null;
        slot.active = null;
    }

    /// Another press says the last drag is over, whether or not the display
    /// server said so (a compositor that refuses a drag says nothing): the
    /// app hears its end and the next drag can start. Files already dropped
    /// keep their source, which the receiver may still be reading.
    pub fn retire(slot: *Slot) void {
        const state = slot.active orelse return;
        if (!state.dropped) {
            state.abandoned = true;
            return state.finish(false);
        }
        _ = state.complete();
        state.on_end(state.ctx, state.token, if (state.accepted) .copied else .cancelled);
    }
};

pub const Session = struct {
    owner: ?*Slot,
    token: u64,
    ctx: ?*anyopaque,
    on_end: drag.End,
    gpa: std.mem.Allocator,
    uris: [][*:0]u8 = &.{},
    uri_list: []u8 = &.{},
    /// GTK 3's hidden source widget. GTK 4 drags from the page's window.
    source: ?*Widget = null,
    /// The `GdkDragContext` (GTK 3) or `GdkDrag` (GTK 4), a reference.
    native: ?Obj = null,
    drop_signal: c_ulong = 0,
    data_signal: c_ulong = 0,
    end_signal: c_ulong = 0,
    cancel_signal: c_ulong = 0,
    finished: bool = false,
    /// The files were let go over a receiver, which took the copy.
    dropped: bool = false,
    accepted: bool = false,
    /// The native drag never ended by itself (`Slot.retire`).
    abandoned: bool = false,

    fn complete(state: *Session) bool {
        const owner = state.owner orelse return false;
        owner.active = null;
        state.owner = null;
        return true;
    }

    fn finish(state: *Session, copied: bool) void {
        if (state.finished) return;
        state.finished = true;
        const gpa = state.gpa;
        // The old drag is gone before the app hears: it may start another.
        const report = state.complete();
        destroySource(state);
        if (report) state.on_end(state.ctx, state.token, if (copied) .copied else .cancelled);
        for (state.uris) |u| gpa.free(std.mem.span(u));
        if (state.uris.len > 0) gpa.free(state.uris);
        if (state.uri_list.len > 0) gpa.free(state.uri_list);
        gpa.destroy(state);
    }
};

pub fn gesture(page: *const Page) ?drag.Gesture {
    if (page.queue.dead) return null;
    const id = page.file_drag.gesture orelse return null;
    return if (page.file_drag.releases == global_releases) id else null;
}

pub fn invalidate(page: *Page) void {
    page.file_drag.gesture = null;
}

pub fn attach(page: *Page) void {
    if (!page.queue.options.file_drag or !ensureLoaded()) return;
    const view = page.view;
    page.file_drag.view = view;
    // Capture-phase press: WebKitGTK consumes button events before bubble.
    const click = if (gtk.v4) blk: {
        const g = v4_api.gtk_gesture_click_new();
        v4_api.gtk_gesture_single_set_button(g, 1);
        v4_api.gtk_event_controller_set_propagation_phase(g, 1);
        v4_api.gtk_widget_add_controller(view, g);
        break :blk g;
    } else blk: {
        const g = v3_api.gtk_gesture_multi_press_new(view);
        v3_api.gtk_gesture_single_set_button(g, 1);
        v3_api.gtk_event_controller_set_propagation_phase(g, 1);
        break :blk g;
    };
    page.file_drag.press_signal = common.g_signal_connect_data(click, "pressed", @ptrCast(&onPressed), page, null, 0);
    page.file_drag.release_signal = common.g_signal_connect_data(click, "released", @ptrCast(&onReleased), page, null, 0);
    page.file_drag.click = click;
}

pub fn detach(page: *Page) void {
    page.file_drag.slot.detach();
    invalidate(page);
    freePress(page);
    const view = page.file_drag.view orelse return;
    if (page.file_drag.click) |click| {
        if (page.file_drag.press_signal != 0) common.g_signal_handler_disconnect(click, page.file_drag.press_signal);
        if (page.file_drag.release_signal != 0) common.g_signal_handler_disconnect(click, page.file_drag.release_signal);
        // GTK 4's view owns the gesture; GTK 3 left the reference with us.
        if (gtk.v4) v4_api.gtk_widget_remove_controller(view, click) else common.g_object_unref(click);
    }
    page.file_drag.press_signal = 0;
    page.file_drag.release_signal = 0;
    page.file_drag.click = null;
    page.file_drag.view = null;
}

pub fn start(page: *Page, offer: drag) !void {
    if (gesture(page) != offer.gesture) return error.NoFileDragGesture;
    if (page.file_drag.slot.active != null) return error.FileDragBusy;
    if (!ensureLoaded()) return error.FileDragUnsupported;
    if (!pressIsLive(page)) return error.NoFileDragGesture;
    try validatePaths(page.queue.window.app.io, offer.paths);
    if (gesture(page) != offer.gesture or !pressIsLive(page)) return error.NoFileDragGesture;

    const gpa = page.queue.gpa;
    const state = try makeSession(gpa, offer);
    state.owner = &page.file_drag.slot;
    page.file_drag.slot.active = state;
    page.file_drag.gesture = null;
    errdefer if (!state.finished) {
        page.file_drag.slot.active = null;
        destroyFresh(state);
    };
    if (gtk.v4) try begin4(state, page) else try begin3(state, page.file_drag.press_event);
}

fn makeSession(gpa: std.mem.Allocator, offer: drag) !*Session {
    const state = try gpa.create(Session);
    errdefer gpa.destroy(state);
    state.* = .{ .owner = null, .token = offer.token, .ctx = offer.ctx, .on_end = offer.on_end, .gpa = gpa };
    const list = try shared.uriList(gpa, offer.paths);
    errdefer gpa.free(list);
    state.uri_list = list;
    const uris = try gpa.alloc([*:0]u8, offer.paths.len);
    errdefer gpa.free(uris);
    var filled: usize = 0;
    errdefer for (uris[0..filled]) |u| gpa.free(std.mem.span(u));
    for (offer.paths, 0..) |path, i| {
        const uri = try shared.fileUri(gpa, path);
        errdefer gpa.free(uri);
        uris[i] = try gpa.dupeSentinel(u8, uri, 0);
        gpa.free(uri);
        filled += 1;
    }
    state.uris = uris;
    return state;
}

fn destroyFresh(state: *Session) void {
    const gpa = state.gpa;
    for (state.uris) |u| gpa.free(std.mem.span(u));
    if (state.uris.len > 0) gpa.free(state.uris);
    if (state.uri_list.len > 0) gpa.free(state.uri_list);
    destroySource(state);
    gpa.destroy(state);
}

fn begin3(state: *Session, event: ?*gtk.Event) !void {
    const inv = v3_api.gtk_invisible_new() orelse return error.FileDragNotStarted;
    const source: *Widget = @ptrCast(common.g_object_ref_sink(@ptrCast(inv)));
    state.source = source;
    v3_api.gtk_widget_realize(source);
    const list = v3_api.gtk_target_list_new(null, 0) orelse return error.FileDragNotStarted;
    defer v3_api.gtk_target_list_unref(list);
    v3_api.gtk_target_list_add_uri_targets(list, 0);
    state.data_signal = common.g_signal_connect_data(@ptrCast(source), "drag-data-get", @ptrCast(&onData3), state, null, 0);
    state.end_signal = common.g_signal_connect_data(@ptrCast(source), "drag-end", @ptrCast(&onEnd3), state, null, 0);
    const ctx = v3_api.gtk_drag_begin_with_coordinates(source, list, action_copy3, 1, event, 0, 0);
    state.native = common.g_object_ref(ctx orelse return error.FileDragNotStarted);
    state.drop_signal = common.g_signal_connect_data(state.native.?, "drop-performed", @ptrCast(&onDrop3), state, null, 0);
}

/// From the surface that has the press: a Wayland compositor ignores a drag
/// from any other, without a word. Where the window closes under the drag,
/// Wayland cancels it.
fn begin4(state: *Session, page: *Page) !void {
    const win = page.queue.window.gtkwindow orelse return error.FileDragNotStarted;
    const surface = gtk.v4api.gtk_native_get_surface(win) orelse return error.FileDragNotStarted;
    const display = gtk.api.gdk_display_get_default() orelse return error.FileDragNotStarted;
    const pointer = gtk.api.gdk_seat_get_pointer(gtk.api.gdk_display_get_default_seat(display)) orelse return error.FileDragNotStarted;
    const bytes = v4_api.g_bytes_new(state.uri_list.ptr, state.uri_list.len);
    defer v4_api.g_bytes_unref(bytes);
    const provider = v4_api.gdk_content_provider_new_for_bytes("text/uri-list", bytes) orelse return error.FileDragNotStarted;
    defer common.g_object_unref(@ptrCast(provider));
    const dnd = v4_api.gdk_drag_begin(surface, pointer, provider, action_copy4, 0, 0) orelse return error.FileDragNotStarted;
    state.native = dnd;
    state.end_signal = common.g_signal_connect_data(dnd, "dnd-finished", @ptrCast(&onFinished4), state, null, 0);
    state.cancel_signal = common.g_signal_connect_data(dnd, "cancel", @ptrCast(&onCancel4), state, null, 0);
    state.drop_signal = common.g_signal_connect_data(dnd, "drop-performed", @ptrCast(&onDrop4), state, null, 0);
}

/// Drops what the native drag holds of the session, so it calls back no
/// more, and ends the drag if it never ended by itself.
fn destroySource(state: *Session) void {
    if (state.source) |source| {
        if (state.data_signal != 0) common.g_signal_handler_disconnect(@ptrCast(source), state.data_signal);
        if (state.end_signal != 0) common.g_signal_handler_disconnect(@ptrCast(source), state.end_signal);
    } else if (state.native) |native| {
        if (state.end_signal != 0) common.g_signal_handler_disconnect(native, state.end_signal);
        if (state.cancel_signal != 0) common.g_signal_handler_disconnect(native, state.cancel_signal);
    }
    state.data_signal = 0;
    state.end_signal = 0;
    state.cancel_signal = 0;
    if (state.native) |native| {
        state.native = null;
        if (state.drop_signal != 0) common.g_signal_handler_disconnect(native, state.drop_signal);
        state.drop_signal = 0;
        if (state.abandoned) {
            if (gtk.v4) v4_api.gdk_drag_drop_done(native, 0) else v3_api.gtk_drag_cancel(native);
        }
        common.g_object_unref(native);
    }
    const source = state.source orelse return;
    state.source = null;
    v3_api.gtk_widget_destroy(source);
    common.g_object_unref(@ptrCast(source));
}

fn pressIsLive(page: *Page) bool {
    const win = page.queue.window.gtkwindow orelse return false;
    if (gtk.api.gtk_window_is_active(win) == 0) return false;
    const display = gtk.api.gdk_display_get_default() orelse return false;
    const pointer = gtk.api.gdk_seat_get_pointer(gtk.api.gdk_display_get_default_seat(display)) orelse return false;
    var mask: c_uint = 0;
    if (gtk.v4) {
        const surface = gtk.v4api.gtk_native_get_surface(win) orelse return false;
        var x: f64 = 0;
        var y: f64 = 0;
        _ = v4_api.gdk_surface_get_device_position(surface, pointer, &x, &y, &mask);
    } else {
        const view = page.file_drag.view orelse page.view;
        const window = v3_api.gtk_widget_get_window(view) orelse return false;
        var x: c_int = 0;
        var y: c_int = 0;
        _ = v3_api.gdk_window_get_device_position(window, pointer, &x, &y, &mask);
    }
    return mask & button1_mask != 0;
}

fn freePress(page: *Page) void {
    if (!gtk.v4) if (page.file_drag.press_event) |e| v3_api.gdk_event_free(e);
    page.file_drag.press_event = null;
}

fn armPress(page: *Page) void {
    page.file_drag.releases = global_releases;
    page.file_drag.gesture = nextGesture();
}

fn onPressed(_: Obj, _: c_int, _: f64, _: f64, data: ?*anyopaque) callconv(.c) void {
    const page: *Page = @ptrCast(@alignCast(data));
    if (!gtk.v4) {
        freePress(page);
        page.file_drag.press_event = v3_api.gtk_get_current_event();
    }
    armPress(page);
    // The app may close the page here: `page` is not used after this.
    page.file_drag.slot.retire();
}

fn onReleased(_: Obj, _: c_int, _: f64, _: f64, data: ?*anyopaque) callconv(.c) void {
    const page: *Page = @ptrCast(@alignCast(data));
    global_releases +%= 1;
    invalidate(page);
}

fn onData3(_: *Widget, _: Obj, sel: Obj, _: c_uint, _: c_uint, data: ?*anyopaque) callconv(.c) void {
    const state: *Session = @ptrCast(@alignCast(data));
    if (state.uris.len == 0) return;
    var buf: [65]?[*:0]u8 = undefined;
    for (state.uris, 0..) |u, i| buf[i] = u;
    buf[state.uris.len] = null;
    _ = v3_api.gtk_selection_data_set_uris(sel, @ptrCast(&buf));
}

fn onEnd3(_: *Widget, ctx: Obj, data: ?*anyopaque) callconv(.c) void {
    const state: *Session = @ptrCast(@alignCast(data));
    state.finish(v3_api.gdk_drag_context_get_selected_action(ctx) & action_copy3 != 0);
}

fn onDrop3(ctx: Obj, _: c_int, data: ?*anyopaque) callconv(.c) void {
    const state: *Session = @ptrCast(@alignCast(data));
    state.dropped = true;
    state.accepted = v3_api.gdk_drag_context_get_selected_action(ctx) & action_copy3 != 0;
}

fn onDrop4(dnd: Obj, data: ?*anyopaque) callconv(.c) void {
    const state: *Session = @ptrCast(@alignCast(data));
    state.dropped = true;
    state.accepted = v4_api.gdk_drag_get_selected_action(dnd) & action_copy4 != 0;
}

fn onFinished4(_: Obj, data: ?*anyopaque) callconv(.c) void {
    const state: *Session = @ptrCast(@alignCast(data));
    state.finish(state.accepted);
}

fn onCancel4(_: Obj, _: c_int, data: ?*anyopaque) callconv(.c) void {
    const state: *Session = @ptrCast(@alignCast(data));
    state.finish(false);
}

test "outbound page file drag delivers the native result once while its owner lives" {
    const Probe = struct {
        calls: usize = 0,
        token: u64 = 0,
        result: ?drag.Result = null,

        fn done(ctx: ?*anyopaque, token: u64, result: drag.Result) void {
            const probe: *@This() = @ptrCast(@alignCast(ctx));
            probe.calls += 1;
            probe.token = token;
            probe.result = result;
        }
    };
    const gpa = std.testing.allocator;
    var probe: Probe = .{};
    var slot: Slot = .{};
    for ([_]bool{ true, false, true }, 0..) |copied, i| {
        const state = try gpa.create(Session);
        state.* = .{
            .owner = &slot,
            .ctx = &probe,
            .token = 42 + @as(u64, @intCast(i)),
            .on_end = Probe.done,
            .gpa = gpa,
        };
        slot.active = state;
        if (i == 2) slot.detach();
        state.finish(copied);
        try std.testing.expectEqual(null, slot.active);
        try std.testing.expectEqual(@min(i + 1, 2), probe.calls);
        try std.testing.expectEqual(if (i == 0) @as(u64, 42) else 43, probe.token);
        try std.testing.expectEqual(if (i == 0) drag.Result.copied else .cancelled, probe.result);
    }
}

test "a drag that never ended ends with the next press, and is not busy after" {
    const Probe = struct {
        copied: usize = 0,
        cancelled: usize = 0,

        fn done(ctx: ?*anyopaque, _: u64, result: drag.Result) void {
            const probe: *@This() = @ptrCast(@alignCast(ctx));
            if (result == .copied) probe.copied += 1 else probe.cancelled += 1;
        }
    };
    const gpa = std.testing.allocator;
    var probe: Probe = .{};
    var slot: Slot = .{};
    slot.retire();
    const refused = try gpa.create(Session);
    refused.* = .{ .owner = &slot, .ctx = &probe, .token = 1, .on_end = Probe.done, .gpa = gpa };
    slot.active = refused;
    slot.retire();
    try std.testing.expectEqual(null, slot.active);
    try std.testing.expectEqual(@as(usize, 1), probe.cancelled);

    // Dropped and still being read: reported now, freed at its own end.
    const reading = try gpa.create(Session);
    reading.* = .{ .owner = &slot, .ctx = &probe, .token = 2, .on_end = Probe.done, .gpa = gpa, .dropped = true, .accepted = true };
    slot.active = reading;
    slot.retire();
    try std.testing.expectEqual(null, slot.active);
    try std.testing.expectEqual(@as(usize, 1), probe.copied);
    reading.finish(true);
    try std.testing.expectEqual(@as(usize, 1), probe.copied);
    try std.testing.expectEqual(@as(usize, 1), probe.cancelled);
}

test "outbound page file drag rejects a captured previous press" {
    var page: Page = undefined;
    page.queue.dead = false;
    page.file_drag = .{};
    page.file_drag.releases = global_releases;
    page.file_drag.gesture = nextGesture();
    const stale = page.file_drag.gesture.?;
    page.file_drag.gesture = nextGesture();
    const current = gesture(&page).?;
    try std.testing.expectError(error.NoFileDragGesture, start(&page, .{
        .paths = &.{"/tmp/prepared.epub"},
        .gesture = stale,
        .token = 1,
        .on_end = struct {
            fn done(_: ?*anyopaque, _: u64, _: drag.Result) void {
                unreachable;
            }
        }.done,
    }));
    try std.testing.expectEqual(current, gesture(&page));
    invalidate(&page);
    try std.testing.expectEqual(null, gesture(&page));
}

test "outbound page file drag does not expose a press that has been released" {
    var page: Page = undefined;
    page.queue.dead = false;
    page.file_drag = .{};
    page.file_drag.releases = global_releases -% 1;
    page.file_drag.gesture = nextGesture();
    try std.testing.expectEqual(null, gesture(&page));
}

test "outbound page file drag prepares both file URLs in one uri-list" {
    const gpa = std.testing.allocator;
    const list = try shared.uriList(gpa, &.{ "/tmp/first export.txt", "/tmp/第二 export.txt" });
    defer gpa.free(list);
    try std.testing.expectEqualStrings(
        "file:///tmp/first%20export.txt\r\nfile:///tmp/%E7%AC%AC%E4%BA%8C%20export.txt\r\n",
        list,
    );
}
