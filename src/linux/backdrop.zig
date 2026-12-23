//! GTK 4.24+ on Wayland derives ext-background-effect-v1 regions from the
//! snapshot. Add blur before the native or WebKit widget draws its content
//! to keep the system title bar outside the region and the content sharp.
//! GTK 4.24.2's CSS backdrop filter adds a clip and repeats the edges.
//! The smaller snapshot tree used less CPU and GPU time in both native
//! and WebView animation tests. The compositor chooses the blur strength.
const std = @import("std");
const gtk = @import("gtk.zig");

const Snapshot = opaque {};
const Rect = extern struct { x: f32 = 0, y: f32 = 0, width: f32, height: f32 };
const SnapshotFn = *const fn (*gtk.Widget, *Snapshot) callconv(.c) void;

// GTK 4's public GtkWidgetClass ABI (gtkwidget.h). Only override snapshot
// on our own subclasses. Check the class size before using this layout.
const WidgetClass = extern struct {
    g_object_class: [17]usize,
    show_through_direction_changed: [11]gtk.Callback,
    get_request_mode_through_measure: [2]gtk.Callback,
    mnemonic_activate_through_keynav_failed: [6]gtk.Callback,
    query_tooltip_through_system_setting_changed: [4]gtk.Callback,
    snapshot: SnapshotFn,
    contains: gtk.Callback,
    private: ?*anyopaque,
    padding: [8]?*anyopaque,
};

const TypeQuery = extern struct {
    kind: usize,
    name: [*:0]const u8,
    class_size: c_uint,
    instance_size: c_uint,
};

const ClassInit = *const fn (*WidgetClass, ?*anyopaque) callconv(.c) void;
const Api = struct {
    g_type_query: *const fn (usize, *TypeQuery) callconv(.c) void,
    g_type_register_static_simple: *const fn (usize, [*:0]const u8, c_uint, ClassInit, c_uint, ?gtk.Callback, c_uint) callconv(.c) usize,
    gtk_widget_get_type: *const fn () callconv(.c) usize,
    gtk_box_get_type: *const fn () callconv(.c) usize,
    gtk_box_append: *const fn (*gtk.Widget, *gtk.Widget) callconv(.c) void,
    gtk_graphics_offload_new: *const fn (*gtk.Widget) callconv(.c) *gtk.Widget,
    gtk_widget_get_root: *const fn (*gtk.Widget) callconv(.c) ?*gtk.Widget,
    gtk_widget_has_css_class: *const fn (*gtk.Widget, [*:0]const u8) callconv(.c) c_int,
    gtk_widget_get_width: *const fn (*gtk.Widget) callconv(.c) c_int,
    gtk_widget_get_height: *const fn (*gtk.Widget) callconv(.c) c_int,
    gtk_snapshot_push_copy: *const fn (*Snapshot) callconv(.c) void,
    gtk_snapshot_push_blur: *const fn (*Snapshot, f64) callconv(.c) void,
    gtk_snapshot_append_paste: *const fn (*Snapshot, *const Rect, usize) callconv(.c) void,
    gtk_snapshot_pop: *const fn (*Snapshot) callconv(.c) void,
};

var api: Api = undefined;
var loaded: ?bool = null;

/// Called only after the GTK 4.24+ Wayland capability check.
fn load() bool {
    if (loaded) |ok| return ok;
    loaded = false;
    inline for (@typeInfo(Api).@"struct".field_names) |name| {
        const sym = std.c.dlsym(null, name) orelse return false;
        @field(api, name) = @ptrCast(@alignCast(sym));
    }
    var query: TypeQuery = undefined;
    api.g_type_query(api.gtk_widget_get_type(), &query);
    loaded = query.class_size == @sizeOf(WidgetClass);
    return loaded.?;
}

var box_type: usize = 0;
var parent_snapshot: SnapshotFn = undefined;

/// Keep blur on the parent so GTK can submit the GL or WebKit texture to
/// a Wayland subsurface independently. GtkGraphicsOffload (GTK 4.14+)
/// preserves transparency by default and lets GSK handle clipped content.
pub fn wrap(content: *gtk.Widget, offload: bool) ?*gtk.Widget {
    if (!load()) return null;
    if (box_type == 0) {
        const base = api.gtk_box_get_type();
        var query: TypeQuery = undefined;
        api.g_type_query(base, &query);
        box_type = api.g_type_register_static_simple(base, "NanouiBackdrop", query.class_size, init, query.instance_size, null, 0);
    }
    const box: *gtk.Widget = gtk.api.g_object_new(box_type, null).?;
    const child = if (offload) api.gtk_graphics_offload_new(content) else content;
    gtk.api.g_object_set(child, "hexpand", @as(c_int, 1), "vexpand", @as(c_int, 1), @as(?*anyopaque, null));
    api.gtk_box_append(box, child);
    return box;
}

fn init(class: *WidgetClass, _: ?*anyopaque) callconv(.c) void {
    parent_snapshot = class.snapshot;
    class.snapshot = snapshot;
}

fn snapshot(widget: *gtk.Widget, snap: *Snapshot) callconv(.c) void {
    if (api.gtk_widget_get_root(widget)) |win| {
        if (api.gtk_widget_has_css_class(win, "nanoui-blur") != 0) draw(widget, snap);
    }
    parent_snapshot(widget, snap);
}

fn draw(widget: *gtk.Widget, snap: *Snapshot) void {
    const width = api.gtk_widget_get_width(widget);
    const height = api.gtk_widget_get_height(widget);
    if (width <= 0 or height <= 0) return;
    api.gtk_snapshot_push_copy(snap);
    defer api.gtk_snapshot_pop(snap);
    // GTK 4.24's GSK recognizes background blur at radius >= 20.
    api.gtk_snapshot_push_blur(snap, 20);
    defer api.gtk_snapshot_pop(snap);
    api.gtk_snapshot_append_paste(snap, &.{ .width = @floatFromInt(width), .height = @floatFromInt(height) }, 0);
}

// Exercise the real GTK snapshot without a display supporting blur. An empty
// GtkDrawingArea contributes no nodes of its own and needs no GL context.
test "Backdrop: GTK 4.24 content snapshots blur the current allocation only while enabled" {
    const testing = std.testing;
    const app = try @import("tests_window.zig").makeApp(testing.allocator);
    defer app.destroy();
    if (!gtk.v4 or gtk.v4api.gtk_check_version(4, 24, 0) != null) return error.SkipZigTest;

    const Node = opaque {};
    const Inspect = struct {
        gtk_widget_get_first_child: *const fn (*gtk.Widget) callconv(.c) ?*gtk.Widget,
        gtk_graphics_offload_get_child: *const fn (*gtk.Widget) callconv(.c) ?*gtk.Widget,
        gtk_graphics_offload_get_black_background: *const fn (*gtk.Widget) callconv(.c) c_int,
        gtk_widget_allocate: *const fn (*gtk.Widget, c_int, c_int, c_int, ?*anyopaque) callconv(.c) void,
        gtk_widget_add_css_class: *const fn (*gtk.Widget, [*:0]const u8) callconv(.c) void,
        gtk_widget_remove_css_class: *const fn (*gtk.Widget, [*:0]const u8) callconv(.c) void,
        gtk_snapshot_new: *const fn () callconv(.c) *Snapshot,
        gtk_snapshot_free_to_node: *const fn (*Snapshot) callconv(.c) ?*Node,
        gsk_render_node_unref: *const fn (*Node) callconv(.c) void,
        gsk_copy_node_get_child: *const fn (*Node) callconv(.c) ?*Node,
        gsk_blur_node_get_radius: *const fn (*Node) callconv(.c) f32,
        gsk_blur_node_get_child: *const fn (*Node) callconv(.c) ?*Node,
        gsk_render_node_get_bounds: *const fn (*Node, *Rect) callconv(.c) void,
        gsk_paste_node_get_depth: *const fn (*Node) callconv(.c) usize,
    };
    var inspect: Inspect = undefined;
    inline for (@typeInfo(Inspect).@"struct".field_names) |name| {
        @field(inspect, name) = @ptrCast(@alignCast(std.c.dlsym(null, name).?));
    }
    const win = gtk.v4api.gtk_window_new();
    defer gtk.v4api.gtk_window_destroy(win);
    for ([_]bool{ false, true }) |offload| {
        const content = gtk.api.gtk_drawing_area_new();
        const box = wrap(content, offload) orelse return error.MissingBackdrop;
        gtk.v4api.gtk_window_set_child(win, box);
        const child = inspect.gtk_widget_get_first_child(box) orelse return error.MissingChild;
        if (offload) {
            try testing.expectEqual(content, inspect.gtk_graphics_offload_get_child(child));
            try testing.expectEqual(0, inspect.gtk_graphics_offload_get_black_background(child));
        } else try testing.expectEqual(content, child);
        const class: *const *WidgetClass = @ptrCast(@alignCast(box));
        for ([_]c_int{ 0, 240, 360, 0 }) |width| {
            if (width == 0) inspect.gtk_widget_remove_css_class(win, "nanoui-blur") else inspect.gtk_widget_add_css_class(win, "nanoui-blur");
            inspect.gtk_widget_allocate(box, @max(240, width), 160, -1, null);
            try testing.expectEqual(@max(240, width), api.gtk_widget_get_width(content));
            try testing.expectEqual(160, api.gtk_widget_get_height(content));
            const snap = inspect.gtk_snapshot_new();
            class.*.snapshot(box, snap);
            const node = inspect.gtk_snapshot_free_to_node(snap);
            if (width == 0) {
                try testing.expect(node == null);
                continue;
            }
            const copy = node orelse return error.MissingSnapshot;
            defer inspect.gsk_render_node_unref(copy);
            const blur = inspect.gsk_copy_node_get_child(copy) orelse return error.MissingBlur;
            try testing.expectEqual(20, inspect.gsk_blur_node_get_radius(blur));
            const paste = inspect.gsk_blur_node_get_child(blur) orelse return error.MissingPaste;
            try testing.expectEqual(0, inspect.gsk_paste_node_get_depth(paste));
            var bounds: Rect = undefined;
            inspect.gsk_render_node_get_bounds(paste, &bounds);
            try testing.expectEqual(Rect{ .width = @floatFromInt(width), .height = 160 }, bounds);
        }
    }
}
