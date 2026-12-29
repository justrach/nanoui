//! Optional GTK clipboard APIs. Resolve each format separately so e.g.
//! GTK 4 before 4.6 can still read text, images and text/uri-list.
const std = @import("std");
const gtk = @import("gtk.zig");
const Obj = *anyopaque;
const Async = gtk.AsyncFn;
const Finish = *const fn (Obj, Obj, ?*anyopaque) callconv(.c) ?Obj;
pub const Strv = [*:null]?[*:0]u8;

pub fn load(comptime T: type) ?T {
    var api: T = undefined;
    inline for (@typeInfo(T).@"struct".field_names) |name| {
        const sym = std.c.dlsym(null, name) orelse return null;
        @field(api, name) = @ptrCast(@alignCast(sym));
    }
    return api;
}

pub const Image3 = struct {
    gtk_clipboard_wait_for_image: *const fn (Obj) callconv(.c) ?Obj,
};

pub const Image4 = struct {
    gdk_clipboard_read_texture_async: *const fn (Obj, Obj, Async, ?Obj) callconv(.c) void,
    gdk_clipboard_read_texture_finish: Finish,
    gdk_pixbuf_get_from_texture: *const fn (Obj) callconv(.c) ?Obj,
};

pub const Png = struct {
    gdk_pixbuf_save_to_bufferv: *const fn (Obj, *?[*]u8, *usize, [*:0]const u8, ?Strv, ?Strv, ?Obj) callconv(.c) c_int,
};

pub const Files3 = struct {
    gtk_clipboard_wait_for_uris: *const fn (Obj) callconv(.c) ?Strv,
    g_strfreev: *const fn (Strv) callconv(.c) void,
};

pub const Files4 = struct {
    gdk_file_list_get_type: *const fn () callconv(.c) usize,
    gdk_file_list_get_files: *const fn (Obj) callconv(.c) ?*gtk.SList,
    gdk_clipboard_read_value_async: *const fn (Obj, usize, c_int, Obj, Async, ?Obj) callconv(.c) void,
    gdk_clipboard_read_value_finish: *const fn (Obj, Obj, ?Obj) callconv(.c) ?*const anyopaque,
    g_value_get_boxed: *const fn (*const anyopaque) callconv(.c) ?Obj,
    g_file_get_uri: *const fn (Obj) callconv(.c) ?[*:0]u8,
};

pub const Uris4 = struct {
    gdk_clipboard_get_formats: *const fn (Obj) callconv(.c) Obj,
    gdk_content_formats_contain_mime_type: *const fn (Obj, [*:0]const u8) callconv(.c) c_int,
    gdk_clipboard_read_async: *const fn (Obj, [*:null]const ?[*:0]const u8, c_int, Obj, Async, ?Obj) callconv(.c) void,
    gdk_clipboard_read_finish: *const fn (Obj, Obj, ?*?[*:0]const u8, ?Obj) callconv(.c) ?Obj,
    g_input_stream_read_bytes_async: *const fn (Obj, usize, c_int, Obj, Async, ?Obj) callconv(.c) void,
    g_input_stream_read_bytes_finish: Finish,
    g_bytes_get_data: *const fn (Obj, *usize) callconv(.c) ?[*]const u8,
    g_bytes_unref: *const fn (Obj) callconv(.c) void,
};

pub const Target = extern struct { name: [*:0]const u8, flags: c_uint = 0, info: c_uint = 0 };
pub const Supply = *const fn (Obj, Obj, c_uint, ?Obj) callconv(.c) void;
pub const Release = *const fn (Obj, ?Obj) callconv(.c) void;

pub const Write3 = struct {
    gtk_clipboard_set_with_data: *const fn (Obj, [*]const Target, c_uint, Supply, ?Release, ?Obj) callconv(.c) c_int,
    /// What a clipboard manager may keep once the app quits, as
    /// `gtk_clipboard_set_text` and `set_image` offer it.
    gtk_clipboard_set_can_store: *const fn (Obj, ?[*]const Target, c_int) callconv(.c) void,
    gtk_selection_data_set: *const fn (Obj, ?Obj, c_int, [*]const u8, c_int) callconv(.c) void,
    gtk_selection_data_set_text: *const fn (Obj, [*]const u8, c_int) callconv(.c) c_int,
    gtk_selection_data_get_target: *const fn (Obj) callconv(.c) ?Obj,
};

pub const Write4 = struct {
    g_bytes_new: *const fn ([*]const u8, usize) callconv(.c) Obj,
    g_bytes_unref: *const fn (Obj) callconv(.c) void,
    gdk_content_provider_new_for_bytes: *const fn ([*:0]const u8, Obj) callconv(.c) Obj,
    gdk_content_provider_new_union: *const fn ([*]const Obj, usize) callconv(.c) Obj,
    /// Text as a G_TYPE_STRING value, as `gdk_clipboard_set_text` offers it:
    /// GDK's serializers add every text type a reader may ask for.
    gdk_content_provider_new_typed: *const fn (usize, ...) callconv(.c) Obj,
    gdk_clipboard_set_content: *const fn (Obj, ?Obj) callconv(.c) c_int,
};

const Cancel = struct {
    g_cancellable_new: *const fn () callconv(.c) Obj,
    g_cancellable_cancel: *const fn (Obj) callconv(.c) void,
};

/// A GTK 4 read may run nested GTK loops, including another clipboard
/// read. Only the id goes to GIO: a completion after cancellation must
/// never dereference the stack of a caller that already returned.
pub const Read = struct {
    api: Cancel,
    cancel: Obj,
    timer: c_uint = 0,
    previous: ?*Read = null,
    id: usize = 0,
    result: ?Obj = null,

    var current: ?*Read = null;
    var serial: usize = 0;

    pub fn begin(self: *Read) bool {
        const api = load(Cancel) orelse return false;
        self.* = .{ .api = api, .cancel = api.g_cancellable_new(), .previous = current };
        current = self;
        self.timer = gtk.api.g_timeout_add(1000, timeout, self);
        return true;
    }

    pub fn end(self: *Read) void {
        current = self.previous;
        if (self.timer != 0) _ = gtk.api.g_source_remove(self.timer);
        gtk.api.g_object_unref(self.cancel);
    }

    fn timeout(data: ?Obj) callconv(.c) c_int {
        const self: *Read = @ptrCast(@alignCast(data));
        self.timer = 0;
        self.api.g_cancellable_cancel(self.cancel);
        return 0;
    }

    pub fn ticket(self: *Read) Obj {
        serial +%= 1;
        if (serial == 0) serial = 1;
        self.id = serial;
        return @ptrFromInt(serial);
    }

    pub fn done(_: Obj, result: Obj, data: ?Obj) callconv(.c) void {
        var it = current;
        while (it) |r| : (it = r.previous) {
            if (r.id != @intFromPtr(data)) continue;
            if (r.timer != 0) r.result = gtk.api.g_object_ref(result);
            return;
        }
    }

    /// One deadline covers opening the clipboard and all stream reads.
    /// Keep the GAsyncResult alive through finish and any borrowed GValue.
    pub fn wait(self: *Read) ?Obj {
        while (self.result == null and self.timer != 0)
            _ = gtk.api.g_main_context_iteration(null, 1);
        const result = self.result;
        self.result = null;
        return result;
    }
};

test "Linux clipboard timeout ignores a late completion during another read" {
    if (!gtk.load()) return error.SkipZigTest;
    var r: Read = undefined;
    if (!r.begin()) return error.SkipZigTest;
    const stale = r.ticket();
    // Use the same timer callback, with no producer to answer the read.
    _ = gtk.api.g_source_remove(r.timer);
    r.timer = gtk.api.g_timeout_add(1, Read.timeout, &r);
    const timed_out = r.wait() == null;
    r.end();
    try std.testing.expect(timed_out);

    try std.testing.expect(r.begin());
    defer r.end();
    const fresh = r.ticket();
    Read.done(r.cancel, r.cancel, stale);
    try std.testing.expect(r.result == null);
    Read.done(r.cancel, r.cancel, fresh);
    const result = r.wait().?;
    defer gtk.api.g_object_unref(result);
    try std.testing.expect(result == r.cancel);
}
