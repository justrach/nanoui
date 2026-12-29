//! The blocks `clipboard.write` hands Windows: a CF_DIBV5 copy of the
//! image for programs that read no PNG, and a CF_HDROP file list. No
//! Win32 calls here: both are checked against the readers on every desktop.
const std = @import("std");
const w = @import("win32.zig");
const Pixels = @import("../ui/gpu.zig").Pixels;
const straightAlpha = @import("tray_model.zig").straightAlpha;

/// The bytes of `pixels`' CF_DIBV5 block (`writeDibV5`).
pub fn dibV5Len(width: usize, height: usize) usize {
    return @sizeOf(w.BITMAPV5HEADER) + width * height * 4;
}

/// Writes a bottom-up 32-bit BITMAPV5HEADER DIB with straight alpha, from
/// premultiplied BGRA `pixels`, into `out` of `dibV5Len` bytes: the
/// clipboard's own block, so no copy of it is made first.
pub fn writeDibV5(out: []u8, pixels: Pixels) void {
    const size = pixels.width * pixels.height * 4;
    std.debug.assert(pixels.bytes.len == size);
    std.debug.assert(out.len == dibV5Len(pixels.width, pixels.height));
    const header: w.BITMAPV5HEADER = .{
        // Positive: the rows run bottom-up, as most readers expect.
        .width = @intCast(pixels.width),
        .height = @intCast(pixels.height),
        .size_image = @intCast(size),
        // LCS_GM_IMAGES: the intent for photographs and pictures.
        .intent = 4,
    };
    @memcpy(out[0..@sizeOf(w.BITMAPV5HEADER)], std.mem.asBytes(&header));
    const row = pixels.width * 4;
    for (0..pixels.height) |y| {
        const dst = out[@sizeOf(w.BITMAPV5HEADER) + (pixels.height - 1 - y) * row ..][0..row];
        straightAlpha(dst, pixels.bytes[y * row ..][0..row]);
    }
}

/// The bytes of `paths`' CF_HDROP block (`writeDropFiles`); an error for
/// a path that is not UTF-8.
pub fn dropFilesLen(paths: []const []const u8) !usize {
    var units: usize = 1;
    for (paths) |path| units += try std.unicode.calcUtf16LeLen(path) + 1;
    return @sizeOf(w.DROPFILES) + units * 2;
}

/// Writes a DROPFILES block of wide, NUL-separated `paths` with a final
/// NUL, as CF_HDROP takes it, into `out` of `dropFilesLen` bytes.
pub fn writeDropFiles(out: []align(2) u8, paths: []const []const u8) void {
    @memset(out, 0);
    @memcpy(out[0..@sizeOf(w.DROPFILES)], std.mem.asBytes(&w.DROPFILES{}));
    const wide = std.mem.bytesAsSlice(u16, out[@sizeOf(w.DROPFILES)..]);
    var at: usize = 0;
    for (paths) |path| at += (std.unicode.utf8ToUtf16Le(wide[at..], path) catch unreachable) + 1;
    std.debug.assert(at + 1 == wide.len);
}

const dib = @import("clipboard_image.zig");

test "Windows clipboard DIBV5 round-trips through the reader, alpha and rows included" {
    const gpa = std.testing.allocator;
    // Premultiplied BGRA, two rows: opaque red and half-transparent blue, then clear and white.
    var bytes = [_]u8{ 0, 0, 255, 255, 128, 0, 0, 128, 0, 0, 0, 0, 255, 255, 255, 255 };
    const block = try gpa.alloc(u8, dibV5Len(2, 2));
    defer gpa.free(block);
    writeDibV5(block, .{ .bytes = &bytes, .width = 2, .height = 2 });
    try std.testing.expectEqual(124 + 16, block.len);
    // Bottom-up: the second row comes first, with straight alpha.
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 255, 255, 255, 255 }, block[124..][0..8]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255, 255, 0, 0, 128 }, block[132..][0..8]);
    const back = (try dib.dibPixels(gpa, block)) orelse return error.NoPixels;
    defer back.deinit(gpa);
    try std.testing.expectEqual(2, back.width);
    try std.testing.expectEqual(2, back.height);
    try std.testing.expectEqualSlices(u8, &bytes, back.bytes);
}

test "Windows clipboard file list is DROPFILES with wide, doubly terminated paths" {
    const gpa = std.testing.allocator;
    const paths: []const []const u8 = &.{ "C:\\a.txt", "\\\\server\\share\\\u{4e2d}\u{1f331}" };
    const block = try gpa.alignedAlloc(u8, .of(u16), try dropFilesLen(paths));
    defer gpa.free(block);
    writeDropFiles(block, paths);
    try std.testing.expectEqual(20, std.mem.readInt(u32, block[0..4], .little));
    try std.testing.expectEqual(1, std.mem.readInt(u32, block[16..20], .little));
    const wide = try gpa.alloc(u16, (block.len - 20) / 2);
    defer gpa.free(wide);
    for (wide, 0..) |*unit, i| unit.* = std.mem.readInt(u16, block[20 + 2 * i ..][0..2], .little);
    const first = std.unicode.utf8ToUtf16LeStringLiteral("C:\\a.txt");
    try std.testing.expectEqualSlices(u16, first, wide[0..first.len]);
    try std.testing.expectEqual(0, wide[first.len]);
    const second = std.unicode.utf8ToUtf16LeStringLiteral("\\\\server\\share\\\u{4e2d}\u{1f331}");
    try std.testing.expectEqualSlices(u16, second, wide[first.len + 1 ..][0..second.len]);
    try std.testing.expectEqualSlices(u16, &.{ 0, 0 }, wide[wide.len - 2 ..]);
    try std.testing.expectEqual(first.len + second.len + 3, wide.len);
}
