//! Clipboard integration only on a private display, e.g. xvfb-run in the
//! Linux test container. Ordinary test runs must never touch the clipboard.
const std = @import("std");
const testing = std.testing;
const gtk = @import("gtk.zig");
const native = @import("clipboard_gtk.zig");
const clipboard = @import("desktop.zig").clipboard;
const Obj = *anyopaque;

fn isolated() !void {
    const enable = std.c.getenv("NANOUI_TEST_PRIVATE_CLIPBOARD") orelse return error.SkipZigTest;
    if (!std.mem.eql(u8, std.mem.span(enable), "1")) return error.SkipZigTest;
    const backend = std.c.getenv("GDK_BACKEND") orelse return error.SkipZigTest;
    try testing.expect(std.mem.eql(u8, std.mem.span(backend), "x11") or std.mem.eql(u8, std.mem.span(backend), "wayland"));
    try testing.expect(gtk.ready());
    try testing.expectEqual(!gtk.wantsThree(), gtk.v4);
}

fn dispatchChanges() void {
    const api = native.load(struct {
        gdk_display_sync: *const fn (Obj) callconv(.c) void,
    }).?;
    api.gdk_display_sync(gtk.api.gdk_display_get_default().?);
    while (gtk.api.g_main_context_iteration(null, 0) != 0) {}
}

test "Linux clipboard UTF-8, missing formats and change notifications" {
    try isolated();
    const gpa = testing.allocator;
    dispatchChanges();
    const before = clipboard.changeCount();
    try testing.expectEqual(before, clipboard.changeCount());
    clipboard.writeText("Hello 剪贴板 🌱");
    const written = clipboard.changeCount();
    try testing.expect(written != before);
    const text = (try clipboard.readText(gpa)).?;
    defer gpa.free(text);
    try testing.expectEqualStrings("Hello 剪贴板 🌱", text);
    try testing.expect(try clipboard.readImage(gpa) == null);
    try testing.expect(try clipboard.readFiles(gpa) == null);
    dispatchChanges();
    try testing.expectEqual(written, clipboard.changeCount());
    clipboard.writeText("one");
    clipboard.writeText("two");
    const latest = clipboard.changeCount();
    try testing.expect(latest != written);
    dispatchChanges();
    try testing.expectEqual(latest, clipboard.changeCount());
    if (!gtk.v4 and std.mem.eql(u8, std.mem.span(std.c.getenv("GDK_BACKEND").?), "x11")) {
        gtk.v3.gtk_clipboard_set_text(Offer.board(), "other", 5);
        dispatchChanges();
        try testing.expect(clipboard.changeCount() != latest);
    }
}

const Target = extern struct { name: [*:0]const u8, flags: c_uint = 0, info: c_uint = 0 };
const Supply = *const fn (Obj, Obj, c_uint, Obj) callconv(.c) void;
const Set3 = struct {
    gtk_clipboard_set_with_data: *const fn (Obj, *const Target, c_uint, Supply, ?Obj, Obj) callconv(.c) c_int,
    gtk_selection_data_set: *const fn (Obj, Obj, c_int, [*]const u8, c_int) callconv(.c) void,
    gtk_clipboard_clear: *const fn (Obj) callconv(.c) void,
};
const Set4 = struct {
    g_bytes_new: *const fn ([*]const u8, usize) callconv(.c) Obj,
    g_bytes_unref: *const fn (Obj) callconv(.c) void,
    gdk_content_provider_new_for_bytes: *const fn ([*:0]const u8, Obj) callconv(.c) Obj,
    gdk_clipboard_set_content: *const fn (Obj, ?Obj) callconv(.c) c_int,
};

/// Serve data through GTK itself. GTK 3 borrows this until clear.
const Offer = struct {
    name: [*:0]const u8,
    bytes: []const u8,

    fn supply(_: Obj, selection: Obj, _: c_uint, data: Obj) callconv(.c) void {
        const self: *Offer = @ptrCast(@alignCast(data));
        const atom = gtk.v3.gdk_atom_intern(self.name, 0).?;
        native.load(Set3).?.gtk_selection_data_set(selection, atom, 8, self.bytes.ptr, @intCast(self.bytes.len));
    }

    fn set(self: *Offer) !void {
        if (gtk.v4) {
            const api = native.load(Set4).?;
            const bytes = api.g_bytes_new(self.bytes.ptr, self.bytes.len);
            defer api.g_bytes_unref(bytes);
            const provider = api.gdk_content_provider_new_for_bytes(self.name, bytes);
            defer gtk.api.g_object_unref(provider);
            try testing.expect(api.gdk_clipboard_set_content(board(), provider) != 0);
        } else {
            const target: Target = .{ .name = self.name };
            try testing.expect(native.load(Set3).?.gtk_clipboard_set_with_data(board(), &target, 1, supply, null, self) != 0);
        }
    }

    fn clear() void {
        if (gtk.v4) {
            _ = native.load(Set4).?.gdk_clipboard_set_content(board(), null);
        } else native.load(Set3).?.gtk_clipboard_clear(board());
    }

    fn board() Obj {
        if (gtk.v4) return gtk.v4api.gdk_display_get_clipboard(gtk.api.gdk_display_get_default().?);
        return gtk.v3.gtk_clipboard_get(gtk.v3.gdk_atom_intern("CLIPBOARD", 0));
    }
};

test "Linux clipboard PNG preserves size, color and alpha" {
    try isolated();
    const gpa = testing.allocator;
    const png = @import("../ui/png.zig");
    var pixels = [_]u8{ 0, 0, 128, 128, 255, 0, 0, 255 };
    const original = try png.encode(gpa, .{ .bytes = &pixels, .width = 2, .height = 1 });
    defer gpa.free(original);
    var offer: Offer = .{ .name = "image/png", .bytes = original };
    try offer.set();
    defer Offer.clear();
    const bytes = (try clipboard.readImage(gpa)) orelse return error.NoImage;
    defer gpa.free(bytes);
    const image = try png.decode(gpa, bytes);
    defer image.deinit(gpa);
    try testing.expectEqual(2, image.width);
    try testing.expectEqual(1, image.height);
    try testing.expectEqualSlices(u8, &pixels, image.bgra);
}

test "Linux clipboard file list crosses stream reads and skips remote files" {
    try isolated();
    const gpa = testing.allocator;
    const data = "#" ++ @as([16370]u8, @splat('x')) ++ "\r\nfile:///tmp/%E4%B8%AD%20a.txt\r\nfile://host/tmp/no\r\nhttps://example.org\r\nfile:///tmp/dir/\r\n";
    var offer: Offer = .{ .name = "text/uri-list", .bytes = data };
    try offer.set();
    defer Offer.clear();
    const files = (try clipboard.readFiles(gpa)) orelse return error.NoFiles;
    defer @import("dialog.zig").freePaths(gpa, files);
    try testing.expectEqual(2, files.len);
    try testing.expectEqualStrings("/tmp/中 a.txt", files[0]);
    try testing.expectEqualStrings("/tmp/dir/", files[1]);
}

const ui = @import("../ui/ui.zig");
const Editor = @import("../ui/tests_clipboard.zig").Editor;

test "Linux clipboard Ctrl+V offers the view first and undoes a paste separately" {
    try isolated();
    const keys = @import("surface_keys.zig");
    const app = try @import("tests_window.zig").makeApp(testing.allocator);
    defer app.destroy();
    var editor: Editor = .{};
    defer editor.buf.deinit();
    const win = try app.newWindow(.{ .visible = false, .content = .{ .view = .init(&editor, Editor.view) } });
    const s = win.surface.?;
    s.size = .{ .w = 300, .h = 150 };
    editor.buf.focus();
    s.frame();
    clipboard.writeText("one\ntwo");
    try testing.expect(keys.keyPress(s, 'v', gtk.control_mask, null));
    try testing.expectEqual(1, editor.taken);
    try testing.expectEqualStrings("", editor.buf.text());
    editor.claim = false;
    s.ctx.input.chars = "a";
    s.frame();
    try testing.expect(keys.keyPress(s, 'v', gtk.control_mask, null));
    try testing.expectEqualStrings("aone two", editor.buf.text());
    try testing.expect(keys.keyPress(s, 'z', gtk.control_mask, null));
    try testing.expectEqualStrings("a", editor.buf.text());
    editor.multiline = true;
    editor.buf.focus();
    s.frame();
    try testing.expect(keys.keyPress(s, 'v', gtk.control_mask, null));
    try testing.expectEqualStrings("aone\ntwo", editor.buf.text());
}

pub const clearNativeFiles = Offer.clear;

pub fn offerNativeFiles() !void {
    try isolated();
    if (!gtk.v4) return error.SkipZigTest;
    const api = native.load(struct {
        g_file_new_for_path: *const fn ([*:0]const u8) callconv(.c) Obj,
        gdk_file_list_new_from_array: *const fn ([*]const Obj, usize) callconv(.c) Obj,
        gdk_content_provider_new_typed: *const fn (usize, ...) callconv(.c) Obj,
        g_boxed_free: *const fn (usize, Obj) callconv(.c) void,
    }) orelse return error.SkipZigTest; // Constructing a list needs 4.8.
    const kind = native.load(native.Files4).?.gdk_file_list_get_type();
    const file = api.g_file_new_for_path("/tmp/文件 #1");
    defer gtk.api.g_object_unref(file);
    const list = api.gdk_file_list_new_from_array(&.{file}, 1);
    defer api.g_boxed_free(kind, list);
    const provider = api.gdk_content_provider_new_typed(kind, list);
    defer gtk.api.g_object_unref(provider);
    try testing.expect(native.load(Set4).?.gdk_clipboard_set_content(Offer.board(), provider) != 0);
}

test "Linux clipboard GTK 4 accepts a native file list" {
    try offerNativeFiles();
    defer Offer.clear();
    const paths = (try clipboard.readFiles(testing.allocator)) orelse return error.NoFiles;
    defer @import("dialog.zig").freePaths(testing.allocator, paths);
    try testing.expectEqual(1, paths.len);
    try testing.expectEqualStrings("/tmp/文件 #1", paths[0]);
}

test "Linux clipboard copy and cut preserve password fields and clipboard contents" {
    try isolated();
    const keys = @import("surface_keys.zig");
    const app = try @import("tests_window.zig").makeApp(testing.allocator);
    defer app.destroy();
    var editor: Editor = .{};
    defer editor.buf.deinit();
    const win = try app.newWindow(.{ .visible = false, .content = .{ .view = .init(&editor, Editor.view) } });
    const s = win.surface.?;
    s.size = .{ .w = 300, .h = 150 };
    editor.buf.set("public");
    editor.buf.focus();
    s.frame();
    try testing.expect(keys.keyPress(s, 'a', gtk.control_mask, null));
    try testing.expect(keys.keyPress(s, 'x', gtk.control_mask, null));
    try testing.expectEqualStrings("", editor.buf.text());
    editor.password = true;
    editor.buf.set("private");
    s.frame();
    try testing.expect(keys.keyPress(s, 'a', gtk.control_mask, null));
    try testing.expect(keys.keyPress(s, 'c', gtk.control_mask, null));
    try testing.expect(keys.keyPress(s, 'x', gtk.control_mask, null));
    try testing.expectEqualStrings("private", editor.buf.text());
    const text = (try clipboard.readText(testing.allocator)) orelse return error.NoText;
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("public", text);
}

test "Linux clipboard nested loop defers closing the window until after the view" {
    const Probe = struct {
        win: ?*@import("window.zig").Window = null,
        ran: bool = false,

        fn close(data: ?Obj) callconv(.c) c_int {
            const p: *@This() = @ptrCast(@alignCast(data.?));
            p.win.?.close();
            p.ran = true;
            return 0;
        }

        fn view(p: *@This(), c: *ui.Context) void {
            if (p.win == null or p.ran) return;
            _ = gtk.api.g_idle_add(close, p);
            while (!p.ran) _ = gtk.api.g_main_context_iteration(null, 1);
            ui.text(c, "still building", .{});
        }
    };
    const app = try @import("tests_window.zig").makeApp(testing.allocator);
    defer app.destroy();
    var probe: Probe = .{};
    const win = try app.newWindow(.{ .visible = false, .content = .{ .view = .init(&probe, Probe.view) } });
    probe.win = win;
    win.surface.?.size = .{ .w = 300, .h = 150 };
    win.surface.?.frame();
    try testing.expect(probe.ran);
    try testing.expectEqual(1, app.windows.items.len);
    for (0..100) |_| {
        if (app.windows.items.len == 0) break;
        _ = gtk.api.g_main_context_iteration(null, 0);
    }
    try testing.expectEqual(0, app.windows.items.len);
}
