//! The Windows clipboard. Data returned by GetClipboardData is borrowed
//! until CloseClipboard. Only memory allocated for a write is ours to free.
const std = @import("std");
const w = @import("win32.zig");
const open = @import("clipboard_open.zig").open;
const image = @import("clipboard_image.zig");
const png_decoder = @import("../ui/png_decode.zig");
const Allocator = std.mem.Allocator;
const Pixels = @import("../ui/gpu.zig").Pixels;

const CF_BITMAP = 2;
const CF_DIB = 8;
const CF_UNICODETEXT = 13;
const CF_HDROP = 15;
const CF_DIBV5 = 17;

const Locked = struct {
    mem: *anyopaque,
    bytes: []const u8,

    fn get(format: u32) ?Locked {
        if (format == 0) return null;
        const mem = w.GetClipboardData(format) orelse return null;
        const size = w.GlobalSize(mem);
        if (size == 0) return null;
        const ptr: [*]const u8 = @ptrCast(w.GlobalLock(mem) orelse return null);
        return .{ .mem = mem, .bytes = ptr[0..size] };
    }

    fn release(self: Locked) void {
        _ = w.GlobalUnlock(self.mem);
    }
};

pub fn readText(gpa: Allocator) !?[]u8 {
    if (!open(null)) return null;
    defer _ = w.CloseClipboard();
    const text = Locked.get(CF_UNICODETEXT) orelse return null;
    defer text.release();
    const ptr: [*]const u16 = @ptrCast(@alignCast(text.bytes.ptr));
    return decodeText(gpa, ptr[0 .. text.bytes.len / 2]);
}

fn decodeText(gpa: Allocator, units: []const u16) !?[]u8 {
    const end = std.mem.indexOfScalar(u16, units, 0) orelse return null;
    return std.unicode.utf16LeToUtf8Alloc(gpa, units[0..end]) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

pub fn writeText(text: []const u8) void {
    var blocks: Blocks = .{};
    defer blocks.free();
    blocks.add(CF_UNICODETEXT, textBlock(text) orelse return);
    _ = blocks.set();
}

/// A movable block of `len` bytes that `fill(bytes, args...)` writes,
/// for the clipboard to take; null when the system has no memory for it.
/// GlobalLock's memory is 8-aligned, enough for the UTF-16 a fill writes.
fn block(len: usize, comptime fill: anytype, args: anytype) ?*anyopaque {
    const mem = w.GlobalAlloc(w.GMEM_MOVEABLE, @max(len, 1)) orelse return null;
    const p: [*]align(8) u8 = @ptrCast(@alignCast(w.GlobalLock(mem) orelse {
        _ = w.GlobalFree(mem);
        return null;
    }));
    defer _ = w.GlobalUnlock(mem);
    @call(.auto, fill, .{p[0..len]} ++ args);
    return mem;
}

/// CF_UNICODETEXT's block: NUL-terminated UTF-16.
fn textBlock(text: []const u8) ?*anyopaque {
    const n = std.unicode.calcUtf16LeLen(text) catch return null;
    return block((n + 1) * 2, fillText, .{text});
}

fn fillText(out: []align(8) u8, text: []const u8) void {
    const units = std.mem.bytesAsSlice(u16, out);
    const n = std.unicode.utf8ToUtf16Le(units, text) catch unreachable;
    units[n] = 0;
}

fn fillCopy(out: []align(8) u8, bytes: []const u8) void {
    @memcpy(out, bytes);
}

/// Blocks made before the clipboard opens, so a failure leaves it as it
/// was. The clipboard takes each block it accepts; `free` frees the rest.
const Blocks = struct {
    formats: [4]u32 = undefined,
    mems: [4]?*anyopaque = @splat(null),
    n: usize = 0,

    fn add(self: *Blocks, format: u32, mem: *anyopaque) void {
        std.debug.assert(self.n < self.formats.len);
        self.formats[self.n] = format;
        self.mems[self.n] = mem;
        self.n += 1;
    }

    /// Replaces what the clipboard holds with these blocks, together.
    fn set(self: *Blocks) bool {
        // EmptyClipboard assigns ownership to the window that opened it.
        const owner = @import("fdwatch.zig").messageWindow() orelse return false;
        if (!open(owner)) return false;
        defer _ = w.CloseClipboard();
        if (w.EmptyClipboard() == 0) return false;
        var all = true;
        for (self.formats[0..self.n], self.mems[0..self.n]) |format, *mem| {
            if (w.SetClipboardData(format, mem.*) != null) mem.* = null else all = false;
        }
        return all;
    }

    fn free(self: *Blocks) void {
        for (self.mems[0..self.n]) |mem| if (mem) |m| {
            _ = w.GlobalFree(m);
        };
    }
};

const clipboard_formats = @import("clipboard_formats.zig");
pub const Content = @import("../clipboard_content.zig").Content;

pub const WriteError = @import("../clipboard_content.zig").WriteError;

/// Puts `content` on the clipboard, replacing what was there: its image
/// as its own PNG and as CF_DIBV5 for programs that read no PNG, its files
/// as CF_HDROP, its text as CF_UNICODETEXT. Content that is not `valid`,
/// or an image that does not decode, leaves the clipboard as it was. The
/// DIB is decoded from the PNG with `gpa`, then written straight into the
/// clipboard's block; its faintest pixels lose some precision, which the
/// PNG beside it keeps.
pub fn write(gpa: Allocator, content: Content) WriteError!void {
    if (!content.valid()) return error.InvalidContent;
    var blocks: Blocks = .{};
    defer blocks.free();
    if (content.png) |png| {
        const name = pngFormat();
        if (name == 0) return error.Refused;
        const decoded = png_decoder.decode(gpa, png) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidContent,
        };
        defer decoded.deinit(gpa);
        const pixels: Pixels = .{ .bytes = decoded.bgra, .width = decoded.width, .height = decoded.height };
        blocks.add(name, block(png.len, fillCopy, .{png}) orelse return error.OutOfMemory);
        const dib_len = clipboard_formats.dibV5Len(decoded.width, decoded.height);
        blocks.add(CF_DIBV5, block(dib_len, clipboard_formats.writeDibV5, .{pixels}) orelse return error.OutOfMemory);
    }
    if (content.files.len != 0) {
        // `valid` checked the paths are UTF-8.
        const len = clipboard_formats.dropFilesLen(content.files) catch unreachable;
        blocks.add(CF_HDROP, block(len, clipboard_formats.writeDropFiles, .{content.files}) orelse return error.OutOfMemory);
    }
    if (content.text) |text| blocks.add(CF_UNICODETEXT, textBlock(text) orelse return error.OutOfMemory);
    if (!blocks.set()) return error.Refused;
}

/// The registered "PNG" format browsers and image editors exchange: 0
/// when it cannot be registered.
fn pngFormat() u32 {
    return w.RegisterClipboardFormatW(std.unicode.utf8ToUtf16LeStringLiteral("PNG"));
}

/// Compare for inequality. The system sequence number can wrap.
pub fn changeCount() isize {
    return @bitCast(@as(usize, w.GetClipboardSequenceNumber()));
}

/// Check the DROPFILES offset and double terminator before passing this
/// untrusted block to the shell, whose API takes no buffer length.
fn validDrop(bytes: []const u8) bool {
    if (bytes.len < 20) return false;
    const offset = std.mem.readInt(u32, bytes[0..4], .little);
    if (offset < 20 or offset >= bytes.len) return false;
    const data = bytes[offset..];
    if (std.mem.readInt(u32, bytes[16..20], .little) == 0)
        return std.mem.indexOf(u8, data, "\x00\x00") != null;
    if (offset % 2 != 0) return false;
    var i: usize = 0;
    while (i + 4 <= data.len) : (i += 2) {
        if (std.mem.readInt(u32, data[i..][0..4], .little) == 0) return true;
    }
    return false;
}

/// Absolute UTF-8 paths, including UNC and extended-length paths. Free
/// the returned list and its entries with dialog.freePaths.
pub fn readFiles(gpa: Allocator) !?[][]u8 {
    if (w.IsClipboardFormatAvailable(CF_HDROP) == 0) return null;
    if (!open(null)) return null;
    defer _ = w.CloseClipboard();
    const drop = Locked.get(CF_HDROP) orelse return null;
    defer drop.release();
    if (!validDrop(drop.bytes)) return null;
    const hdrop: w.HDROP = @ptrCast(drop.mem);
    const count = w.DragQueryFileW(hdrop, 0xffff_ffff, null, 0);
    var paths: std.ArrayList([]u8) = .empty;
    defer {
        for (paths.items) |path| gpa.free(path);
        paths.deinit(gpa);
    }
    for (0..count) |i| {
        const path = try @import("drop_files.zig").readPath(gpa, hdrop, @intCast(i)) orelse continue;
        if (!@import("../page_file_drag.zig").windowsAbsolute(path)) {
            gpa.free(path);
            continue;
        }
        errdefer gpa.free(path);
        try paths.append(gpa, path);
    }
    if (paths.items.len == 0) return null;
    return try paths.toOwnedSlice(gpa);
}

/// Copy the first available format, then release the clipboard before
/// validation or conversion. Only try a fallback for the same clipboard.
pub fn readImage(gpa: Allocator) !?[]u8 {
    const png = pngFormat();
    const formats = [_]u32{ png, CF_DIBV5, CF_DIB, CF_BITMAP };
    var sequence: ?isize = null;
    const pixels = for (formats) |kind| {
        if (kind == 0 or w.IsClipboardFormatAvailable(kind) == 0) continue;
        const bytes = copy: {
            if (!open(null)) return null;
            defer _ = w.CloseClipboard();
            if (sequence) |previous| if (changeCount() != previous) return null;
            if (kind == CF_BITMAP) {
                const bitmap = w.GetClipboardData(kind) orelse return null;
                break try bitmapPixels(gpa, bitmap) orelse return null;
            }
            const raw = Locked.get(kind) orelse continue;
            defer raw.release();
            sequence = changeCount();
            if (kind == png and !png_decoder.validHeader(raw.bytes)) continue;
            // Bound the snapshot before parsing. Allow 16-bit RGBA plus
            // a filter byte per pixel for a single-column PNG.
            if (raw.bytes.len > image.max_pixels * 9) continue;
            break :copy try gpa.dupe(u8, raw.bytes);
        };
        if (kind == png) {
            const len = png_decoder.validatedLength(gpa, bytes) catch |err| {
                gpa.free(bytes);
                if (err == error.OutOfMemory) return error.OutOfMemory;
                continue;
            };
            errdefer gpa.free(bytes);
            return try gpa.realloc(bytes, len);
        }
        defer gpa.free(bytes);
        if (try image.dibPixels(gpa, bytes)) |px| break px;
    } else return null;
    defer pixels.deinit(gpa);
    return try @import("../ui/png.zig").encode(gpa, pixels);
}

const Bitmap = extern struct {
    kind: i32,
    width: i32,
    height: i32,
    width_bytes: i32,
    planes: u16,
    depth: u16,
    bits: ?*anyopaque,
};

extern "gdi32" fn GetObjectW(obj: *anyopaque, size: i32, out: *Bitmap) callconv(.winapi) i32;
extern "gdi32" fn CreateCompatibleDC(dc: ?w.HDC) callconv(.winapi) ?w.HDC;
extern "gdi32" fn DeleteDC(dc: w.HDC) callconv(.winapi) w.BOOL;
extern "gdi32" fn GetDIBits(dc: w.HDC, bitmap: *anyopaque, start: u32, lines: u32, bits: [*]u8, info: *w.BITMAPINFOHEADER, usage: u32) callconv(.winapi) i32;

/// CF_BITMAP is an HBITMAP, not an HGLOBAL. Ask GDI for top-down BGRX.
fn bitmapPixels(gpa: Allocator, bitmap: *anyopaque) !?Pixels {
    var desc: Bitmap = undefined;
    if (GetObjectW(bitmap, @sizeOf(Bitmap), &desc) != @sizeOf(Bitmap)) return null;
    if (desc.width <= 0 or desc.height <= 0) return null;
    const width: usize = @intCast(desc.width);
    const height: usize = @intCast(desc.height);
    if (width > image.max_pixels / height) return null;
    const dc = CreateCompatibleDC(null) orelse return null;
    defer _ = DeleteDC(dc);
    var info: w.BITMAPINFOHEADER = .{ .biWidth = desc.width, .biHeight = -desc.height };
    const bytes = try gpa.alloc(u8, width * height * 4);
    if (GetDIBits(dc, bitmap, 0, @intCast(height), bytes.ptr, &info, 0) != desc.height) {
        gpa.free(bytes);
        return null;
    }
    var i: usize = 3;
    while (i < bytes.len) : (i += 4) bytes[i] = 255;
    return .{ .bytes = bytes, .width = width, .height = height };
}

test "Windows clipboard text requires bounded, valid, terminated UTF-16" {
    const gpa = std.testing.allocator;
    try std.testing.expect(try decodeText(gpa, &.{ 'a', 'b' }) == null);
    try std.testing.expect(try decodeText(gpa, &.{ 0xd800, 0 }) == null);
    const text = (try decodeText(gpa, &.{ 'a', 0, 'b' })).?;
    defer gpa.free(text);
    try std.testing.expectEqualStrings("a", text);
}

test "Windows clipboard HDROP rejects invalid offsets and unterminated file lists" {
    var drop: [28]u8 = @splat(0);
    drop[0] = 20;
    drop[16] = 1;
    drop[20] = 'a';
    drop[22] = 'b';
    try std.testing.expect(validDrop(&drop));
    try std.testing.expect(!validDrop(drop[0..26]));
    drop[0] = 21;
    try std.testing.expect(!validDrop(&drop));
    drop[0] = 19;
    try std.testing.expect(!validDrop(&drop));
    drop[0] = 255;
    try std.testing.expect(!validDrop(&drop));
    drop[0] = 20;
    drop[16] = 0;
    drop[21] = 'b';
    try std.testing.expect(!validDrop(drop[0..24]));
    try std.testing.expect(validDrop(&drop));
}

test "Windows clipboard GDI fallback converts a bottom-up HBITMAP to opaque top-down pixels" {
    const gdi = struct {
        extern "gdi32" fn CreateDIBSection(dc: ?w.HDC, info: *const w.BITMAPINFOHEADER, usage: u32, bits: *?*anyopaque, section: ?*anyopaque, offset: u32) callconv(.winapi) ?*anyopaque;
        extern "gdi32" fn DeleteObject(obj: *anyopaque) callconv(.winapi) w.BOOL;
    };
    const info: w.BITMAPINFOHEADER = .{ .biWidth = 1, .biHeight = 2 };
    var ptr: ?*anyopaque = null;
    const bitmap = gdi.CreateDIBSection(null, &info, 0, &ptr, null, 0) orelse return error.CreateBitmap;
    defer _ = gdi.DeleteObject(bitmap);
    const bytes: *[8]u8 = @ptrCast(ptr.?);
    bytes.* = .{ 1, 2, 3, 0, 4, 5, 6, 17 };
    const px = (try bitmapPixels(std.testing.allocator, bitmap)) orelse return error.NoBitmap;
    defer px.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(u8, &.{ 4, 5, 6, 255, 1, 2, 3, 255 }, px.bytes);
}
