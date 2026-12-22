//! The desktop CLIPBOARD selection, on GTK's main thread.
const std = @import("std");
const gtk = @import("gtk.zig");
const native = @import("clipboard_gtk.zig");
const Read = native.Read;
const Allocator = std.mem.Allocator;
const Obj = *anyopaque;

fn board() ?Obj {
    if (!gtk.ready()) return null;
    if (gtk.v4) return gtk.v4api.gdk_display_get_clipboard(gtk.api.gdk_display_get_default() orelse return null);
    return gtk.v3.gtk_clipboard_get(gtk.v3.gdk_atom_intern("CLIPBOARD", 0));
}

var observed: ?Obj = null;
var changes: isize = 0;
// GTK 3 on X11 queues one owner-change per write, even for the same owner.
var local_owner: ?Obj = null;
var pending_writes: usize = 0;

fn changed(b: Obj, _: ?Obj) callconv(.c) void {
    if (b == observed) changes +%= 1;
}

fn ownerChanged(b: Obj, event: *const gtk.EventOwnerChange, data: ?Obj) callconv(.c) void {
    if (b != observed) return;
    if (pending_writes != 0 and event.reason == 0 and event.owner == local_owner) {
        pending_writes -= 1;
        return;
    }
    changed(b, data);
}

fn gone(_: ?Obj, b: Obj) callconv(.c) void {
    if (b != observed) return;
    observed = null;
    pending_writes = 0;
    local_owner = null;
}

/// Process-local generation since the first call. Compare for inequality
/// after GTK has dispatched events, not for the exact number of writes.
pub fn changeCount() isize {
    const b = board() orelse return 0;
    if (observed != b) {
        if (gtk.v4) gtk.connect(b, "changed", @ptrCast(&changed), null) else gtk.connect(b, "owner-change", @ptrCast(&ownerChanged), null);
        gtk.api.g_object_weak_ref(b, gone, null);
        observed = b;
    }
    return changes;
}

fn text4(b: Obj) ?[*:0]u8 {
    var r: Read = undefined;
    if (!r.begin()) return null;
    defer r.end();
    gtk.v4api.gdk_clipboard_read_text_async(b, r.cancel, Read.done, r.ticket());
    const result = r.wait() orelse return null;
    defer gtk.api.g_object_unref(result);
    return gtk.v4api.gdk_clipboard_read_text_finish(b, result, null);
}

pub fn readText(gpa: Allocator) !?[]u8 {
    const b = board() orelse return null;
    const text = (if (gtk.v4) text4(b) else gtk.v3.gtk_clipboard_wait_for_text(b)) orelse return null;
    defer gtk.api.g_free(text);
    return try gpa.dupe(u8, std.mem.span(text));
}

pub fn writeText(text: []const u8) void {
    const b = board() orelse return;
    const before = changes;
    if (gtk.v4) {
        const buf = std.heap.c_allocator.dupeSentinel(u8, text, 0) catch return;
        defer std.heap.c_allocator.free(buf);
        gtk.v4api.gdk_clipboard_set_text(b, buf);
    } else gtk.v3.gtk_clipboard_set_text(b, text.ptr, @intCast(text.len));
    // GTK 3 on Wayland may not notify the owner of its own writes.
    if (b != observed or changes != before) return;
    changes +%= 1;
    if (!gtk.v4 and gtk.v3.gdk_display_supports_selection_notification(gtk.api.gdk_display_get_default().?) != 0) {
        local_owner = gtk.v3.gdk_selection_owner_get(gtk.v3.gdk_atom_intern("CLIPBOARD", 0)) orelse return;
        pending_writes +|= 1;
    }
}

fn pixbuf(b: Obj) ?Obj {
    if (!gtk.v4) {
        const api = native.load(native.Image3) orelse return null;
        return api.gtk_clipboard_wait_for_image(b);
    }
    const api = native.load(native.Image4) orelse return null;
    var r: Read = undefined;
    if (!r.begin()) return null;
    defer r.end();
    api.gdk_clipboard_read_texture_async(b, r.cancel, Read.done, r.ticket());
    const result = r.wait() orelse return null;
    defer gtk.api.g_object_unref(result);
    const texture = api.gdk_clipboard_read_texture_finish(b, result, null) orelse return null;
    defer gtk.api.g_object_unref(texture);
    return api.gdk_pixbuf_get_from_texture(texture);
}

/// PNG, including alpha. Caller frees it.
pub fn readImage(gpa: Allocator) !?[]u8 {
    const b = board() orelse return null;
    const api = native.load(native.Png) orelse return null;
    const image = pixbuf(b) orelse return null;
    defer gtk.api.g_object_unref(image);
    var bytes: ?[*]u8 = null;
    var len: usize = 0;
    if (api.gdk_pixbuf_save_to_bufferv(image, &bytes, &len, "png", null, null, null) == 0) return null;
    const data = bytes orelse return null;
    defer gtk.api.g_free(data);
    return try gpa.dupe(u8, data[0..len]);
}

const Paths = struct {
    gpa: Allocator,
    list: std.ArrayList([]u8) = .empty,

    fn deinit(self: *Paths) void {
        for (self.list.items) |path| self.gpa.free(path);
        self.list.deinit(self.gpa);
    }

    fn add(self: *Paths, uri: []const u8) !void {
        if (!std.ascii.startsWithIgnoreCase(uri, "file:/")) return;
        var path = uri["file:".len..];
        if (std.mem.startsWith(u8, path, "//")) {
            path = path[2..];
            if (std.ascii.startsWithIgnoreCase(path, "localhost/")) path = path["localhost".len..];
        }
        if (path.len == 0 or path[0] != '/') return;
        var decoded: std.ArrayList(u8) = .empty;
        defer decoded.deinit(self.gpa);
        try decoded.ensureTotalCapacity(self.gpa, path.len);
        var i: usize = 0;
        while (i < path.len) : (i += 1) {
            var ch = path[i];
            if (ch == '?' or ch == '#') return;
            if (ch == '%') {
                if (path.len - i < 3) return;
                const hi = std.fmt.charToDigit(path[i + 1], 16) catch return;
                const lo = std.fmt.charToDigit(path[i + 2], 16) catch return;
                ch = (hi << 4) | lo;
                if (ch == '/') return;
                i += 2;
            }
            if (ch == 0) return;
            decoded.appendAssumeCapacity(ch);
        }
        if (!std.unicode.utf8ValidateSlice(decoded.items)) return;
        try self.list.ensureUnusedCapacity(self.gpa, 1);
        self.list.appendAssumeCapacity(try decoded.toOwnedSlice(self.gpa));
    }

    fn parse(self: *Paths, raw: []const u8) !void {
        var lines = std.mem.tokenizeAny(u8, raw, "\r\n");
        while (lines.next()) |line| try self.add(line);
    }

    fn take(self: *Paths) !?[][]u8 {
        if (self.list.items.len == 0) return null;
        return try self.list.toOwnedSlice(self.gpa);
    }
};

fn fileList(b: Obj, r: *Read, paths: *Paths) !void {
    const api = native.load(native.Files4) orelse return;
    api.gdk_clipboard_read_value_async(b, api.gdk_file_list_get_type(), 0, r.cancel, Read.done, r.ticket());
    const result = r.wait() orelse return;
    defer gtk.api.g_object_unref(result);
    const value = api.gdk_clipboard_read_value_finish(b, result, null) orelse return;
    const boxed = api.g_value_get_boxed(value) orelse return;
    const files = api.gdk_file_list_get_files(boxed);
    defer gtk.api.g_slist_free(files);
    var it = files;
    while (it) |node| : (it = node.next) {
        const uri = api.g_file_get_uri(node.data orelse continue) orelse continue;
        defer gtk.api.g_free(uri);
        try paths.add(std.mem.span(uri));
    }
}

const mime = "text/uri-list";
const types = [_:null]?[*:0]const u8{mime};

fn uriList(api: native.Uris4, b: Obj, r: *Read, paths: *Paths) !void {
    api.gdk_clipboard_read_async(b, &types, 0, r.cancel, Read.done, r.ticket());
    const opened = r.wait() orelse return;
    defer gtk.api.g_object_unref(opened);
    var selected: ?[*:0]const u8 = null;
    const stream = api.gdk_clipboard_read_finish(b, opened, &selected, null) orelse return;
    defer gtk.api.g_object_unref(stream);
    // The producer may itself need this thread to supply the next chunk.
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(paths.gpa);
    while (true) {
        api.g_input_stream_read_bytes_async(stream, 16384, 0, r.cancel, Read.done, r.ticket());
        const result = r.wait() orelse return;
        defer gtk.api.g_object_unref(result);
        const chunk = api.g_input_stream_read_bytes_finish(stream, result, null) orelse return;
        defer api.g_bytes_unref(chunk);
        var len: usize = 0;
        const bytes = api.g_bytes_get_data(chunk, &len);
        if (len == 0) break;
        if (raw.items.len + len > 8 * 1024 * 1024) return;
        try raw.appendSlice(paths.gpa, (bytes orelse return)[0..len]);
    }
    try paths.parse(raw.items);
}

/// Absolute local UTF-8 paths in clipboard order. Free with dialog.freePaths.
pub fn readFiles(gpa: Allocator) !?[][]u8 {
    const b = board() orelse return null;
    var paths: Paths = .{ .gpa = gpa };
    defer paths.deinit();
    if (gtk.v4) {
        var r: Read = undefined;
        if (!r.begin()) return null;
        defer r.end();
        // Prefer the original URI authority before GFile can normalize it
        // away. This also works on GTK versions without GdkFileList.
        if (native.load(native.Uris4)) |api| {
            if (api.gdk_content_formats_contain_mime_type(api.gdk_clipboard_get_formats(b), mime) != 0) {
                try uriList(api, b, &r, &paths);
                return paths.take();
            }
        }
        try fileList(b, &r, &paths);
    } else {
        const api = native.load(native.Files3) orelse return null;
        const uris = api.gtk_clipboard_wait_for_uris(b) orelse return null;
        defer api.g_strfreev(uris);
        var i: usize = 0;
        while (uris[i]) |uri| : (i += 1) try paths.add(std.mem.span(uri));
    }
    return paths.take();
}

test "Linux clipboard GTK 4 reads the typed file list without URI negotiation" {
    const fixtures = @import("tests_clipboard.zig");
    try fixtures.offerNativeFiles();
    defer fixtures.clearNativeFiles();
    // GTK can advertise text/uri-list for a native offer too. Exercise
    // the typed fallback directly, even when readFiles prefers the URI.
    var paths: Paths = .{ .gpa = std.testing.allocator };
    defer paths.deinit();
    var r: Read = undefined;
    try std.testing.expect(r.begin());
    defer r.end();
    try fileList(board().?, &r, &paths);
    try std.testing.expectEqual(1, paths.list.items.len);
    try std.testing.expectEqualStrings("/tmp/文件 #1", paths.list.items[0]);
}

test "Linux clipboard filters remote and malformed URIs and decodes local paths once" {
    const gpa = std.testing.allocator;
    var paths: Paths = .{ .gpa = gpa };
    defer paths.deinit();
    try paths.parse("# comment\r\nhttps://host/img\nfile://remote/a\nfile:relative\nfile://\nfile:///a%00b\nfile:///bad%2Fname\nfile:///bad%gg\nfile:///%FF\n");
    try std.testing.expect(try paths.take() == null);
    try paths.parse("file:///tmp/%E4%B8%AD%20a%23%25\r\nfile://LOCALHOST/tmp/folder/\nfile:/tmp/%2520+");
    const result = (try paths.take()).?;
    defer @import("../dialog_types.zig").freePaths(gpa, result);
    try std.testing.expectEqual(3, result.len);
    try std.testing.expectEqualStrings("/tmp/中 a#%", result[0]);
    try std.testing.expectEqualStrings("/tmp/folder/", result[1]);
    try std.testing.expectEqualStrings("/tmp/%20+", result[2]);
}

test "Linux clipboard releases partially built file lists on allocation failure" {
    const Check = struct {
        fn run(gpa: Allocator) !void {
            var paths: Paths = .{ .gpa = gpa };
            defer paths.deinit();
            try paths.parse("file:///tmp/one\nfile:///tmp/two%20three");
            const result = (try paths.take()).?;
            @import("../dialog_types.zig").freePaths(gpa, result);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{});
}
