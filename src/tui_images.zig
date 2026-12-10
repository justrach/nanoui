//! Bounded PNG input for terminal clients. No desktop renderer is needed to decode it.
const std = @import("std");
const builtin = @import("builtin");
const png = @import("ui/png_decode.zig");

// Leave room for base64 and framing when a client eventually sends a PNG.
pub const max_png_bytes = 5 * 1024 * 1024;
pub const max_png_side = 8192;
pub const max_png_pixels = 16 * 1024 * 1024;

pub const Decoded = png.Decoded;
pub const DecodeError = error{ InvalidPng, UnsupportedPng, ImageTooLarge, OutOfMemory };

pub fn decodePng(a: std.mem.Allocator, bytes: []const u8) DecodeError!Decoded {
    try preflight(bytes);
    return png.decode(a, bytes) catch |err| switch (err) {
        error.NotPng, error.Corrupt => error.InvalidPng,
        error.Unsupported => error.UnsupportedPng,
        error.TooLarge => error.ImageTooLarge,
        error.OutOfMemory => error.OutOfMemory,
    };
}

const signature = "\x89PNG\r\n\x1a\n";

fn preflight(bytes: []const u8) DecodeError!void {
    if (bytes.len > max_png_bytes) return error.ImageTooLarge;
    if (bytes.len < 33 or !std.mem.startsWith(u8, bytes, signature)) return error.InvalidPng;
    if (be32(bytes[8..12]) != 13 or !std.mem.eql(u8, bytes[12..16], "IHDR")) return error.InvalidPng;
    const w = be32(bytes[16..20]);
    const h = be32(bytes[20..24]);
    if (w == 0 or h == 0) return error.InvalidPng;
    if (w > max_png_side or h > max_png_side or @as(u64, w) * h > max_png_pixels) return error.ImageTooLarge;

    // The shared pixel decoder skips CRCs and ancillary chunks. Reject damaged
    // input, nonconsecutive IDAT chunks, and unsupported critical extensions
    // here, before allocating for scanlines or pixels.
    var at: usize = signature.len;
    var data: enum { before, during, after } = .before;
    var palette_entries: usize = 0;
    var transparency = false;
    const color = bytes[25];
    while (bytes.len - at >= 12) {
        const len: usize = be32(bytes[at..][0..4]);
        if (len > bytes.len - at - 12) return error.InvalidPng;
        const kind = bytes[at + 4 ..][0..4];
        for (kind) |ch| if (!std.ascii.isAlphabetic(ch)) return error.InvalidPng;
        const crc_at = at + 8 + len;
        if (std.hash.Crc32.hash(bytes[at + 4 .. crc_at]) != be32(bytes[crc_at..][0..4])) return error.InvalidPng;
        const first = at == signature.len;
        at = crc_at + 4;

        if (std.mem.eql(u8, kind, "IDAT")) {
            if (data == .after or (color == 3 and palette_entries == 0)) return error.InvalidPng;
            data = .during;
            continue;
        }
        if (data == .during) data = .after;
        if (std.mem.eql(u8, kind, "IEND")) {
            if (len != 0 or data == .before or at != bytes.len) return error.InvalidPng;
            return;
        }
        if (std.mem.eql(u8, kind, "IHDR")) {
            if (!first) return error.InvalidPng;
        } else if (std.mem.eql(u8, kind, "PLTE")) {
            if (data != .before or palette_entries != 0 or transparency or color == 0 or color == 4 or
                len == 0 or len > 768 or len % 3 != 0) return error.InvalidPng;
            palette_entries = len / 3;
            if (color == 3 and bytes[24] <= 8 and palette_entries > @as(usize, 1) << @as(u4, @intCast(bytes[24])))
                return error.InvalidPng;
        } else if (std.mem.eql(u8, kind, "tRNS")) {
            if (data != .before or transparency) return error.InvalidPng;
            switch (color) {
                0 => if (len != 2) return error.InvalidPng,
                2 => if (len != 6) return error.InvalidPng,
                3 => if (len == 0 or len > palette_entries) return error.InvalidPng,
                else => return error.InvalidPng,
            }
            transparency = true;
        } else if (std.ascii.isUpper(kind[0])) {
            return error.UnsupportedPng;
        }
    }
    return error.InvalidPng;
}

fn be32(bytes: *const [4]u8) u32 {
    return std.mem.readInt(u32, bytes, .big);
}

/// Returned slices belong to the caller. A file URL is not an image source.
pub const ClipboardData = union(enum) { png: []u8, text: []u8 };

/// Called only for an explicit paste. Reads native PNGs or plain text, without
/// accessing file URLs or opening files named by text on the pasteboard.
pub fn readMacClipboard(a: std.mem.Allocator, text_limit: usize) !ClipboardData {
    if (comptime builtin.os.tag != .macos) return error.ClipboardUnavailable;
    return MacClipboard.read(a, text_limit);
}

const MacClipboard = struct {
    const objc = @import("objc.zig");
    extern "c" const NSPasteboardTypePNG: objc.Object;
    extern "c" const NSPasteboardTypeString: objc.Object;

    fn read(a: std.mem.Allocator, text_limit: usize) !ClipboardData {
        const pool = objc.Pool.push();
        defer pool.pop();
        const board = objc.msg(?objc.Object, objc.class("NSPasteboard"), "generalPasteboard", .{}) orelse
            return error.ClipboardUnavailable;
        if (objc.msg(?objc.Object, board, "dataForType:", .{NSPasteboardTypePNG})) |data| {
            const len = objc.msg(usize, data, "length", .{});
            if (len > max_png_bytes) return error.ImageTooLarge;
            const bytes = objc.msg(?[*]const u8, data, "bytes", .{}) orelse return error.InvalidPng;
            return .{ .png = try a.dupe(u8, bytes[0..len]) };
        }
        const text = objc.msg(?objc.Object, board, "stringForType:", .{NSPasteboardTypeString}) orelse
            return error.ClipboardEmpty;
        const utf8: usize = 4; // NSUTF8StringEncoding
        const len = objc.msg(usize, text, "lengthOfBytesUsingEncoding:", .{utf8});
        if (len > text_limit) return error.ClipboardTextTooLarge;
        const bytes = objc.msg(?[*]const u8, text, "UTF8String", .{}) orelse return error.InvalidClipboardText;
        // Copy by length, not by searching for a terminator (text may contain NUL).
        return .{ .text = try a.dupe(u8, bytes[0..len]) };
    }
};

test "dimension bomb is rejected before CRC, inflate, or allocation" {
    var header = (signature ++ "\x00\x00\x00\x0dIHDR" ++ "\x00\x00\x00\x01\x00\x00\x00\x01" ++ "\x08\x06\x00\x00\x00\x00\x00\x00\x00").*;
    const a = std.testing.failing_allocator;
    std.mem.writeInt(u32, header[16..20], max_png_side + 1, .big);
    try std.testing.expectError(error.ImageTooLarge, decodePng(a, &header));
    std.mem.writeInt(u32, header[16..20], 8192, .big);
    std.mem.writeInt(u32, header[20..24], 2049, .big);
    try std.testing.expectError(error.ImageTooLarge, decodePng(a, &header));
    std.mem.writeInt(u32, header[20..24], 0, .big);
    try std.testing.expectError(error.InvalidPng, decodePng(a, &header));
}
