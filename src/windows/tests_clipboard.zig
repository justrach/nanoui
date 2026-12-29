//! Tests using the native clipboard require an isolated desktop (Windows
//! hosted CI or a private Wine prefix with its own virtual X server).
const std = @import("std");
const testing = std.testing;
const w = @import("win32.zig");
const clipboard = @import("desktop.zig").clipboard;
const clipboardOpen = @import("clipboard_open.zig").open;
const png = @import("../ui/png.zig");
const gpa = testing.allocator;
/// The DIB with a BITMAPV5HEADER that `clipboard.write` adds beside a PNG.
const CF_DIBV5 = 17;

fn isolated() !void {
    var value: [2]u16 = undefined;
    const flag = std.unicode.utf8ToUtf16LeStringLiteral("NANOUI_TEST_PRIVATE_CLIPBOARD");
    if (w.GetEnvironmentVariableW(flag, &value, value.len) != 1 or value[0] != '1') return error.SkipZigTest;
}

test "Windows clipboard Unicode text, empty text, missing formats and changes" {
    try isolated();
    const generation = clipboard.changeCount();
    clipboard.writeText("Hello 剪贴板 🌱");
    try testing.expect(clipboard.changeCount() != generation);
    const text = (try clipboard.readText(gpa)) orelse return error.NoText;
    defer gpa.free(text);
    try testing.expectEqualStrings("Hello 剪贴板 🌱", text);
    try testing.expect(try clipboard.readImage(gpa) == null);
    try testing.expect(try clipboard.readFiles(gpa) == null);
    clipboard.writeText("");
    const empty = (try clipboard.readText(gpa)) orelse return error.NoText;
    defer gpa.free(empty);
    try testing.expectEqual(0, empty.len);
}

fn openEmpty() !void {
    const owner = @import("fdwatch.zig").messageWindow() orelse return error.NoOwner;
    if (!clipboardOpen(owner)) return error.OpenClipboard;
    errdefer _ = w.CloseClipboard();
    if (w.EmptyClipboard() == 0) return error.EmptyClipboard;
}

fn offer(format: u32, bytes: []const u8) !void {
    const mem = w.GlobalAlloc(w.GMEM_MOVEABLE, bytes.len) orelse return error.GlobalAlloc;
    errdefer _ = w.GlobalFree(mem);
    const ptr: [*]u8 = @ptrCast(w.GlobalLock(mem) orelse return error.GlobalLock);
    @memcpy(ptr[0..bytes.len], bytes);
    _ = w.GlobalUnlock(mem);
    if (w.SetClipboardData(format, mem) == null) return error.SetClipboardData;
}

/// Another program that has the clipboard open for a moment: whose it is goes
/// by the thread.
const Holder = struct {
    held: std.atomic.Value(bool) = .init(false),

    extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;

    fn run(self: *Holder) void {
        const opened = clipboardOpen(null);
        self.held.store(true, .release);
        Sleep(20);
        if (opened) _ = w.CloseClipboard();
    }

    fn start(self: *Holder) !std.Thread {
        const thread = try std.Thread.spawn(.{}, run, .{self});
        while (!self.held.load(.acquire)) Sleep(1);
        return thread;
    }
};

test "Windows clipboard waits for a program that has it open" {
    try isolated();
    clipboard.writeText("before");
    {
        var other: Holder = .{};
        const thread = try other.start();
        defer thread.join();
        clipboard.writeText("copied");
    }
    var other: Holder = .{};
    const thread = try other.start();
    defer thread.join();
    const text = (try clipboard.readText(gpa)) orelse return error.NoText;
    defer gpa.free(text);
    try testing.expectEqualStrings("copied", text);
}

test "Windows clipboard keeps file paths, Unicode, UNC, long names and ownership" {
    try isolated();
    const tail: [280]u8 = @splat('a');
    const long = "\\\\?\\C:\\temp\\" ++ tail ++ "\\image.png";
    const expected = [_][]const u8{ "C:\\测试 #1.txt", "D:\\folder", "\\\\server\\share\\a b", long };
    {
        try openEmpty();
        defer _ = w.CloseClipboard();
        const hdrop = try @import("tests_drop_files.zig").makeHDrop(&expected, .{});
        errdefer w.DragFinish(hdrop);
        if (w.SetClipboardData(15, hdrop) == null) return error.SetClipboardData;
    }
    // Read the same borrowed HDROP after every possible allocation failure.
    try testing.checkAllAllocationFailures(gpa, checkFiles, .{&expected});
    try checkFiles(gpa, &expected);
}

fn checkFiles(a: std.mem.Allocator, expected: []const []const u8) !void {
    const paths = (try clipboard.readFiles(a)) orelse return error.NoFiles;
    defer @import("../dialog_types.zig").freePaths(a, paths);
    try testing.expectEqual(expected.len, paths.len);
    for (expected, paths) |want, got| try testing.expectEqualStrings(want, got);
}

fn setImages(raw: []const u8) !void {
    try openEmpty();
    defer _ = w.CloseClipboard();
    const format = w.RegisterClipboardFormatW(std.unicode.utf8ToUtf16LeStringLiteral("PNG"));
    try offer(format, raw);
    var dib: [44]u8 = @splat(0);
    const header: w.BITMAPINFOHEADER = .{ .biWidth = 1, .biHeight = 1, .biBitCount = 24, .biSizeImage = 4 };
    @memcpy(dib[0..40], std.mem.asBytes(&header));
    dib[40..44].* = .{ 1, 2, 3, 0 };
    try offer(8, &dib);
}

test "Windows clipboard prefers original PNG then falls back to a DIB" {
    try isolated();
    var pixels = [_]u8{ 0, 0, 128, 128, 255, 0, 0, 255 };
    const original = try png.encode(gpa, .{ .bytes = &pixels, .width = 2, .height = 1 });
    defer gpa.free(original);
    try setImages(original);
    try testing.checkAllAllocationFailures(gpa, checkPng, .{original});
    original[original.len - 1] ^= 1; // Valid header, corrupt IEND checksum.
    try setImages(original);
    const converted = (try clipboard.readImage(gpa)) orelse return error.NoImage;
    defer gpa.free(converted);
    const decoded = try png.decode(gpa, converted);
    defer decoded.deinit(gpa);
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 255 }, decoded.bgra);
}

test "Windows clipboard writes an image, its files and its text together" {
    try isolated();
    var pixels = [_]u8{ 0, 0, 128, 128, 255, 0, 0, 255 };
    const original = try png.encode(gpa, .{ .bytes = &pixels, .width = 2, .height = 1 });
    defer gpa.free(original);
    const files = [_][]const u8{ "C:\\测试 #1.txt", "\\\\server\\share\\a b" };
    const generation = clipboard.changeCount();
    try clipboard.write(gpa, .{ .text = "Harbor 港", .png = original, .files = &files });
    try testing.expect(clipboard.changeCount() != generation);
    // The PNG is read back as written; the DIB copy is there for others.
    const image = (try clipboard.readImage(gpa)) orelse return error.NoImage;
    defer gpa.free(image);
    try testing.expectEqualSlices(u8, original, image);
    try testing.expect(w.IsClipboardFormatAvailable(CF_DIBV5) != 0);
    try checkFiles(gpa, &files);
    const text = (try clipboard.readText(gpa)) orelse return error.NoText;
    defer gpa.free(text);
    try testing.expectEqualStrings("Harbor 港", text);
    // Refused content, and an image that does not decode, leave it as it was.
    var broken = try gpa.dupe(u8, original);
    defer gpa.free(broken);
    @memset(broken[16..20], 0); // A PNG header with no width.
    try testing.expectError(error.InvalidContent, clipboard.write(gpa, .{ .png = broken }));
    try testing.expectError(error.InvalidContent, clipboard.write(gpa, .{ .files = &.{"relative.txt"} }));
    try testing.expectError(error.InvalidContent, clipboard.write(gpa, .{ .files = &.{"\\rooted.txt"} }));
    const kept = (try clipboard.readText(gpa)) orelse return error.NoText;
    defer gpa.free(kept);
    try testing.expectEqualStrings("Harbor 港", kept);
}

test "Windows clipboard rejects a large invalid PNG before allocating a copy" {
    try isolated();
    const bad = try gpa.alloc(u8, 1024 * 1024);
    defer gpa.free(bad);
    @memset(bad, 0);
    @memcpy(bad[0..16], "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR");
    try setImages(bad);
    var budget: [64 * 1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&budget);
    const bytes = (try clipboard.readImage(fba.allocator())) orelse return error.NoImage;
    const decoded = try png.decode(gpa, bytes);
    defer decoded.deinit(gpa);
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 255 }, decoded.bgra);
}

fn checkPng(a: std.mem.Allocator, original: []const u8) !void {
    const copy = (try clipboard.readImage(a)) orelse return error.NoImage;
    defer a.free(copy);
    try testing.expectEqualSlices(u8, original, copy);
}

const ui = @import("../ui/ui.zig");
const Editor = @import("../ui/tests_clipboard.zig").Editor;

fn ctrl(s: *@import("surface.zig").Surface, key: u32) !void {
    s.ctx.input.ctrl = true;
    try testing.expect(@import("surface_win_keys.zig").keyWithMods(s, key, false));
}

test "Windows clipboard Ctrl+V respects view shortcuts, undo, multiline and password guards" {
    try isolated();
    const app = try makeApp();
    defer app.destroy();
    var editor: Editor = .{};
    defer editor.buf.deinit();
    const win = try app.newWindow(.{ .visible = false, .width = 300, .height = 150, .content = .{ .view = .init(&editor, Editor.view) } });
    const s = win.surface.?;
    editor.buf.focus();
    s.frame();
    clipboard.writeText("one\r\ntwo\rthree");
    try ctrl(s, 'V');
    try testing.expectEqual(1, editor.taken);
    try testing.expectEqualStrings("", editor.buf.text());
    editor.claim = false;
    s.ctx.input.chars = "a";
    s.frame();
    try ctrl(s, 'V');
    try testing.expectEqualStrings("aone  two three", editor.buf.text());
    try ctrl(s, 'Z');
    try testing.expectEqualStrings("a", editor.buf.text());
    editor.multiline = true;
    editor.buf.focus();
    s.frame();
    try ctrl(s, 'V');
    try testing.expectEqualStrings("aone\ntwo\nthree", editor.buf.text());
    try ctrl(s, 'A');
    try ctrl(s, 'X');
    try testing.expectEqualStrings("", editor.buf.text());
    editor.multiline = false;
    editor.password = true;
    editor.buf.set("private");
    editor.buf.focus();
    s.frame();
    try ctrl(s, 'A');
    try ctrl(s, 'C');
    try ctrl(s, 'X');
    try testing.expectEqualStrings("private", editor.buf.text());
    const text = (try clipboard.readText(gpa)) orelse return error.NoText;
    defer gpa.free(text);
    try testing.expectEqualStrings("aone\ntwo\nthree", text);
}

test "Windows clipboard reads CF_DIBV5 alpha through the native API" {
    try isolated();
    var dib: [128]u8 = @splat(0);
    const header: w.BITMAPINFOHEADER = .{
        .biSize = 124,
        .biWidth = 1,
        .biHeight = -1,
        .biCompression = 3,
        .biSizeImage = 4,
    };
    @memcpy(dib[0..40], std.mem.asBytes(&header));
    std.mem.writeInt(u32, dib[40..44], 0x00ff0000, .little);
    std.mem.writeInt(u32, dib[44..48], 0x0000ff00, .little);
    std.mem.writeInt(u32, dib[48..52], 0x000000ff, .little);
    std.mem.writeInt(u32, dib[52..56], 0xff000000, .little);
    std.mem.writeInt(u32, dib[56..60], 0x73524742, .little); // LCS_sRGB
    dib[124..128].* = .{ 0, 255, 0, 128 };
    {
        try openEmpty();
        defer _ = w.CloseClipboard();
        try offer(17, &dib);
    }
    const bytes = (try clipboard.readImage(gpa)) orelse return error.NoImage;
    defer gpa.free(bytes);
    const px = try png.decode(gpa, bytes);
    defer px.deinit(gpa);
    try testing.expectEqualSlices(u8, &.{ 0, 128, 0, 128 }, px.bgra);
}

fn makeApp() !*@import("app.zig").App {
    const app = try gpa.create(@import("app.zig").App);
    app.* = .{
        .gpa = gpa,
        .io = testing.io,
        .options = .{ .quit_on_last_window_closed = false },
        .flags = .{ .hidden = true },
        .gui = true,
    };
    return app;
}

test "Windows clipboard nested close waits until the shortcut view returns" {
    const Probe = struct {
        hwnd: ?w.HWND = null,
        returned: bool = false,

        fn view(p: *@This(), c: *ui.Context) void {
            if (!c.shortcut(.{ .cmd = true, .key = 'v' })) return;
            _ = w.SendMessageW(p.hwnd.?, w.WM_CLOSE, 0, 0);
            ui.text(c, "still building", .{});
            p.returned = true;
        }
    };
    const app = try makeApp();
    defer app.destroy();
    var probe: Probe = .{};
    const win = try app.newWindow(.{ .visible = false, .width = 200, .height = 120, .content = .{ .view = .init(&probe, Probe.view) } });
    probe.hwnd = win.hwnd;
    try ctrl(win.surface.?, 'V');
    try testing.expect(probe.returned);
    try testing.expectEqual(1, app.windows.items.len);
    @import("loop.zig").runFor(0.05);
    try testing.expectEqual(0, app.windows.items.len);
}
