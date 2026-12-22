//! Packed clipboard bitmaps to the premultiplied BGRA used by ui.png.
//! No Win32 calls here: malformed headers and pixel layouts are testable
//! on every desktop.
const std = @import("std");
const png = @import("../ui/png.zig");
const Pixels = @import("../ui/gpu.zig").Pixels;
const Allocator = std.mem.Allocator;
pub const max_pixels = 64 * 1024 * 1024;

fn word(data: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, data[offset..][0..4], .little);
}

const Channel = struct {
    shift: u5,
    max: u32,

    fn init(mask: u32) ?Channel {
        if (mask == 0) return null;
        const shift: u5 = @intCast(@ctz(mask));
        const max = mask >> shift;
        if (max & (max +% 1) != 0) return null;
        return .{ .shift = shift, .max = max };
    }

    fn value(self: Channel, bits: u32) u8 {
        const v = (bits >> self.shift) & self.max;
        return @intCast((@as(u64, v) * 255 + self.max / 2) / self.max);
    }
};

const Masks = struct {
    red: Channel,
    green: Channel,
    blue: Channel,
    alpha: ?Channel,

    fn parse(data: []const u8, has_alpha: bool) ?Masks {
        const r = word(data, 40);
        const g = word(data, 44);
        const b = word(data, 48);
        const a = if (has_alpha) word(data, 52) else 0;
        if ((r & g) | (r & b) | (g & b) | ((r | g | b) & a) != 0) return null;
        return .{
            .red = Channel.init(r) orelse return null,
            .green = Channel.init(g) orelse return null,
            .blue = Channel.init(b) orelse return null,
            .alpha = if (a == 0) null else Channel.init(a) orelse return null,
        };
    }

    fn pixel(self: Masks, bits: u32) [4]u8 {
        const a = if (self.alpha) |alpha| alpha.value(bits) else 255;
        return .{ premul(self.blue.value(bits), a), premul(self.green.value(bits), a), premul(self.red.value(bits), a), a };
    }

    fn premul(c: u8, a: u8) u8 {
        return @intCast((@as(u16, c) * a + 127) / 255);
    }
};

pub fn dibPixels(gpa: Allocator, data: []const u8) !?Pixels {
    if (data.len < 40) return null;
    const header: usize = word(data, 0);
    switch (header) {
        40, 52, 56, 108, 124 => {},
        else => return null,
    }
    if (header > data.len) return null;
    const w: i32 = @bitCast(word(data, 4));
    const h: i32 = @bitCast(word(data, 8));
    if (w <= 0 or h == 0) return null;
    const width: usize = @intCast(w);
    const height: usize = @abs(h);
    if (width > max_pixels / height) return null;
    if (std.mem.readInt(u16, data[12..14], .little) != 1) return null;
    const depth = std.mem.readInt(u16, data[14..16], .little);
    if (depth != 24 and depth != 32) return null;
    const compression = word(data, 16);
    var offset = header;
    var masks: ?Masks = null;
    switch (compression) {
        0 => {}, // BI_RGB: the fourth byte is reserved, not alpha.
        3, 6 => { // BI_BITFIELDS, BI_ALPHABITFIELDS
            if (depth != 32) return null;
            if (header == 40) offset = if (compression == 6) 56 else 52;
            if (offset > data.len) return null;
            masks = Masks.parse(data, offset >= 56) orelse return null;
            if (compression == 6 and masks.?.alpha == null) return null;
        },
        else => return null,
    }
    const colors: usize = word(data, 32);
    if (colors > (data.len - offset) / 4) return null;
    offset += colors * 4;
    const step: usize = depth / 8;
    const stride = std.mem.alignForward(usize, width * step, 4);
    if (height > (data.len - offset) / stride) return null;
    // In a packed V5 DIB any embedded profile follows the pixels.
    if (header == 124 and word(data, 116) != 0) {
        const profile: usize = word(data, 112);
        if (profile < offset + stride * height or profile > data.len or word(data, 116) > data.len - profile) return null;
    }

    const bytes = try gpa.alloc(u8, width * height * 4);
    for (0..height) |y| {
        const row = offset + (if (h < 0) y else height - 1 - y) * stride;
        for (0..width) |x| {
            const src = row + x * step;
            const dst = bytes[(y * width + x) * 4 ..][0..4];
            dst.* = if (masks) |m| m.pixel(word(data, src)) else .{ data[src], data[src + 1], data[src + 2], 255 };
        }
    }
    return .{ .bytes = bytes, .width = width, .height = height };
}

const testing = std.testing;

fn put(data: []u8, at: usize, n: u32) void {
    std.mem.writeInt(u32, data[at..][0..4], n, .little);
}

test "Windows clipboard bottom-up 24-bit DIB has padded rows and an optional palette" {
    const gpa = testing.allocator;
    var data: [52]u8 = @splat(0);
    put(&data, 0, 40);
    put(&data, 4, 1);
    put(&data, 8, 2);
    put(&data, 12, 24 << 16 | 1);
    put(&data, 32, 1);
    data[44..52].* = .{ 1, 2, 3, 0, 4, 5, 6, 99 };
    const px = (try dibPixels(gpa, &data)).?;
    defer px.deinit(gpa);
    try testing.expectEqual(1, px.width);
    try testing.expectEqual(2, px.height);
    try testing.expectEqualSlices(u8, &.{ 4, 5, 6, 255, 1, 2, 3, 255 }, px.bytes);
    for (0..data.len) |n| try testing.expect(try dibPixels(gpa, data[0..n]) == null);
}

test "Windows clipboard 32-bit RGB ignores padding, bitfields honor channel order" {
    const gpa = testing.allocator;
    var data: [56]u8 = @splat(0);
    put(&data, 0, 40);
    put(&data, 4, 1);
    put(&data, 8, 1);
    put(&data, 12, 32 << 16 | 1);
    data[40..44].* = .{ 1, 2, 3, 0 };
    const px = (try dibPixels(gpa, &data)).?;
    defer px.deinit(gpa);
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 255 }, px.bytes);

    put(&data, 16, 3);
    put(&data, 40, 0xff);
    put(&data, 44, 0xff00);
    put(&data, 48, 0xff0000);
    data[52..56].* = .{ 1, 2, 3, 0 };
    const swapped = (try dibPixels(gpa, &data)).?;
    defer swapped.deinit(gpa);
    try testing.expectEqualSlices(u8, &.{ 3, 2, 1, 255 }, swapped.bytes);
    put(&data, 48, 0xff);
    try testing.expect(try dibPixels(gpa, &data) == null);
    put(&data, 48, 0x550000);
    try testing.expect(try dibPixels(gpa, &data) == null);
}

test "Windows clipboard V5 top-down alpha masks and invalid dimensions" {
    const gpa = testing.allocator;
    var data: [132]u8 = @splat(0);
    put(&data, 0, 124);
    put(&data, 4, 1);
    put(&data, 8, @bitCast(@as(i32, -2)));
    put(&data, 12, 32 << 16 | 1);
    put(&data, 16, 3);
    put(&data, 40, 0x00ff0000);
    put(&data, 44, 0x0000ff00);
    put(&data, 48, 0x000000ff);
    put(&data, 52, 0xff000000);
    data[124..132].* = .{ 255, 0, 0, 128, 255, 255, 255, 0 };
    const px = (try dibPixels(gpa, &data)).?;
    defer px.deinit(gpa);
    try testing.expectEqualSlices(u8, &.{ 128, 0, 0, 128, 0, 0, 0, 0 }, px.bytes);
    for (0..data.len) |n| try testing.expect(try dibPixels(gpa, data[0..n]) == null);
    put(&data, 8, 0x80000000);
    try testing.expect(try dibPixels(gpa, &data) == null);
    put(&data, 8, 1);
    put(&data, 4, 0x7fffffff);
    try testing.expect(try dibPixels(gpa, &data) == null);
    put(&data, 4, 1);
    put(&data, 32, 0xffffffff);
    try testing.expect(try dibPixels(gpa, &data) == null);
}

test "Windows clipboard PNG strips allocation padding and rejects bad CRCs" {
    const gpa = testing.allocator;
    var pixels = [_]u8{ 0, 0, 128, 128 };
    const good = try png.encode(gpa, .{ .width = 1, .height = 1, .bytes = &pixels });
    defer gpa.free(good);
    const padded = try std.mem.concat(gpa, u8, &.{ good, "\x00\x00extra" });
    defer gpa.free(padded);
    const validate = @import("../ui/png_decode.zig").validatedLength;
    try testing.expectEqual(good.len, try validate(gpa, padded));
    try testing.expectError(error.Corrupt, validate(gpa, good[0 .. good.len - 1]));
    good[good.len - 1] ^= 1;
    try testing.expectError(error.Corrupt, validate(gpa, good));
}
