//! GTK file targets and URL decoding shared by native surfaces and WebKitGTK.
const std = @import("std");
const gtk = @import("gtk.zig");
const page_drop = @import("../page_drop.zig");

const Obj = *anyopaque;
const Widget = gtk.Widget;

const Api = struct {
    g_value_get_boxed: *const fn (*const anyopaque) callconv(.c) ?Obj,
    g_value_get_object: *const fn (*const anyopaque) callconv(.c) ?Obj,
    g_type_check_value_holds: *const fn (*const anyopaque, usize) callconv(.c) c_int,
    g_signal_stop_emission_by_name: *const fn (Obj, [*:0]const u8) callconv(.c) void,
    g_file_get_type: *const fn () callconv(.c) usize,
    g_file_get_uri: *const fn (Obj) callconv(.c) ?[*:0]u8,
};

const Api4 = struct {
    gtk_drop_target_async_new: *const fn (Obj, c_uint) callconv(.c) ?Obj,
    gtk_drop_target_async_get_formats: *const fn (Obj) callconv(.c) Obj,
    gdk_content_formats_new_for_gtype: *const fn (usize) callconv(.c) Obj,
    gdk_content_formats_union: *const fn (Obj, Obj) callconv(.c) Obj,
    gdk_content_formats_unref: *const fn (Obj) callconv(.c) void,
    gdk_content_formats_match_gtype: *const fn (Obj, Obj) callconv(.c) usize,
    gdk_drop_get_formats: *const fn (Obj) callconv(.c) Obj,
    gdk_drop_read_value_async: *const fn (Obj, usize, c_int, ?Obj, *const fn (Obj, Obj, ?Obj) callconv(.c) void, ?Obj) callconv(.c) void,
    gdk_drop_read_value_finish: *const fn (Obj, Obj, ?*?Obj) callconv(.c) ?*const anyopaque,
    gdk_drop_finish: *const fn (Obj, c_uint) callconv(.c) void,
    g_object_set_data: *const fn (Obj, [*:0]const u8, ?Obj) callconv(.c) void,
    g_object_get_data: *const fn (Obj, [*:0]const u8) callconv(.c) ?Obj,
    gtk_drop_target_new: *const fn (usize, c_uint) callconv(.c) ?Obj,
    gtk_drop_target_set_gtypes: *const fn (Obj, [*]const usize, usize) callconv(.c) void,
    gtk_drop_target_set_preload: *const fn (Obj, c_int) callconv(.c) void,
    gtk_drop_target_get_value: *const fn (Obj) callconv(.c) ?*const anyopaque,
    gtk_drop_target_reject: *const fn (Obj) callconv(.c) void,
};

const FileList = struct {
    gdk_file_list_get_type: *const fn () callconv(.c) usize,
    gdk_file_list_get_files: *const fn (Obj) callconv(.c) ?*gtk.SList,
};

const Api3 = struct {
    gtk_drag_dest_set: *const fn (*Widget, c_uint, ?*const anyopaque, c_int, c_uint) callconv(.c) void,
    gdk_drag_context_get_actions: *const fn (Obj) callconv(.c) c_uint,
    gtk_drag_dest_get_target_list: *const fn (*Widget) callconv(.c) ?Obj,
    gtk_drag_dest_add_uri_targets: *const fn (*Widget) callconv(.c) void,
    gtk_drag_dest_find_target: *const fn (*Widget, Obj, ?Obj) callconv(.c) ?Obj,
    gtk_drag_get_data: *const fn (*Widget, Obj, ?Obj, u32) callconv(.c) void,
    gdk_drag_status: *const fn (Obj, c_uint, u32) callconv(.c) void,
    gtk_drag_finish: *const fn (Obj, c_int, c_int, u32) callconv(.c) void,
    gtk_selection_data_get_uris: *const fn (Obj) callconv(.c) ?[*:null]?[*:0]u8,
    gtk_selection_data_get_data: *const fn (Obj) callconv(.c) ?[*]const u8,
    gtk_selection_data_get_length: *const fn (Obj) callconv(.c) c_int,
    g_strfreev: *const fn (?[*:null]?[*:0]u8) callconv(.c) void,
};

pub var common: Api = undefined;
pub var v4_api: Api4 = undefined;
pub var v3_api: Api3 = undefined;
var file_list: ?FileList = null;
var resolved: enum { untried, ok, unavailable } = .untried;

fn loadStruct(comptime T: type, out: *T) bool {
    inline for (@typeInfo(T).@"struct".field_names) |name| {
        const sym = std.c.dlsym(null, name) orelse return false;
        @field(out.*, name) = @ptrCast(@alignCast(sym));
    }
    return true;
}

pub fn ensureLoaded() bool {
    if (resolved != .untried) return resolved == .ok;
    const ok = loadStruct(Api, &common) and (if (gtk.v4) loadStruct(Api4, &v4_api) else loadStruct(Api3, &v3_api));
    if (ok and gtk.v4) {
        // GTK before 4.6 has only GFile.
        var api: FileList = undefined;
        if (loadStruct(FileList, &api)) file_list = api;
    }
    resolved = if (ok) .ok else .unavailable;
    return ok;
}

pub const copy3 = 1 << 1;
pub const copy4 = 1 << 0;

/// Native views can finish the drop after a nested GTK loop has unwound.
pub fn newAsyncTarget4() ?Obj {
    const api = &v4_api;
    const file = api.gdk_content_formats_new_for_gtype(common.g_file_get_type());
    const list = file_list orelse return api.gtk_drop_target_async_new(file, copy4);
    defer api.gdk_content_formats_unref(file);
    const files = api.gdk_content_formats_new_for_gtype(list.gdk_file_list_get_type());
    return api.gtk_drop_target_async_new(api.gdk_content_formats_union(files, file), copy4);
}

/// Prefer the whole list over a conversion to just the first file.
pub fn newTarget4() ?Obj {
    const file = common.g_file_get_type();
    const api = file_list orelse return v4_api.gtk_drop_target_new(file, copy4);
    const target = v4_api.gtk_drop_target_new(0, copy4) orelse return null;
    const types = [_]usize{ api.gdk_file_list_get_type(), file };
    v4_api.gtk_drop_target_set_gtypes(target, &types, types.len);
    return target;
}

pub fn extractUrls4(gpa: std.mem.Allocator, value: ?*const anyopaque) []const []const u8 {
    const v = value orelse return &.{};
    var list: std.ArrayList([]const u8) = .empty;
    if (file_list != null and common.g_type_check_value_holds(v, file_list.?.gdk_file_list_get_type()) != 0) {
        const boxed = common.g_value_get_boxed(v) orelse return &.{};
        var cur = file_list.?.gdk_file_list_get_files(boxed);
        defer if (cur) |head| gtk.api.g_slist_free(head);
        while (cur) |node| : (cur = node.next) {
            if (node.data) |f| appendGFileUri(gpa, &list, f);
        }
    } else if (common.g_type_check_value_holds(v, common.g_file_get_type()) != 0) {
        if (common.g_value_get_object(v)) |obj| appendGFileUri(gpa, &list, obj);
    }
    return list.toOwnedSlice(gpa) catch &.{};
}

fn appendGFileUri(gpa: std.mem.Allocator, list: *std.ArrayList([]const u8), file: Obj) void {
    const raw = common.g_file_get_uri(file) orelse return;
    defer gtk.api.g_free(raw);
    const slice = std.mem.span(raw);
    if (!page_drop.startsWithFileScheme(slice) or slice.len <= "file://".len) return;
    const copy = gpa.dupe(u8, slice) catch return;
    list.append(gpa, copy) catch gpa.free(copy);
}

pub fn readUrls3(gpa: std.mem.Allocator, sel_data: Obj) []const []const u8 {
    if (v3_api.gtk_selection_data_get_uris(sel_data)) |uris| {
        defer v3_api.g_strfreev(uris);
        var list: std.ArrayList([]const u8) = .empty;
        var i: usize = 0;
        while (uris[i]) |p| : (i += 1) {
            const s = std.mem.span(p);
            if (!page_drop.startsWithFileScheme(s) or s.len <= "file://".len) continue;
            const dup = gpa.dupe(u8, s) catch continue;
            list.append(gpa, dup) catch gpa.free(dup);
        }
        return list.toOwnedSlice(gpa) catch &.{};
    }
    const raw_ptr = v3_api.gtk_selection_data_get_data(sel_data) orelse return &.{};
    const raw_len = v3_api.gtk_selection_data_get_length(sel_data);
    if (raw_len <= 0) return &.{};
    return page_drop.parseUriList(gpa, raw_ptr[0..@intCast(raw_len)]) catch &.{};
}
