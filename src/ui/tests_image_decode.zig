//! `ui.decodeImage`: a picture decoded on an app's worker comes out as the UI
//! thread decodes it, and draws through `.pixels` as `ui.image` draws its bytes.
const std = @import("std");
const testing = std.testing;
const ui = @import("ui.zig");

const real_jpeg = &@import("jpeg_decode_test.zig").real_sips;

/// A 64 x 32 PNG: red across, green down, alpha falling to the right, so
/// premultiplying shows.
fn gradientPng(gpa: std.mem.Allocator) ![]u8 {
    const w = 64;
    const h = 32;
    var raw: [w * h * 4]u8 = undefined;
    for (0..h) |y| for (0..w) |x| {
        const a: u8 = @intCast(255 - x * 2);
        raw[(y * w + x) * 4 ..][0..4].* = .{ @intCast(y * 8), @intCast(x * 4), 128, a };
    };
    return ui.png.encode(gpa, .{ .bytes = &raw, .width = w, .height = h });
}

/// The sips JPEG (16 x 16, red across, green down) told by EXIF to turn a
/// quarter clockwise (orientation 6).
fn rotatedJpeg(gpa: std.mem.Allocator) ![]u8 {
    const body = "Exif\x00\x00MM\x00\x2A\x00\x00\x00\x08\x00\x01\x01\x12\x00\x03\x00\x00\x00\x01\x00\x06\x00\x00\x00\x00\x00\x00";
    const app1 = "\xFF\xE1\x00" ++ [_]u8{body.len + 2} ++ body;
    return std.mem.concat(gpa, u8, &.{ real_jpeg[0..2], app1, real_jpeg[2..] });
}

const Case = struct { bytes: []const u8, max_side: u32, decoded: ?ui.DecodedImage = null, err: ?anyerror = null };

fn decodeOnWorker(case: *Case) void {
    case.decoded = ui.decodeImage(testing.allocator, case.bytes, case.max_side) catch |e| blk: {
        case.err = e;
        break :blk null;
    };
}

fn expectSameOffThread(bytes: []const u8, max_side: u32) !ui.DecodedImage {
    var case: Case = .{ .bytes = bytes, .max_side = max_side };
    const thread = try std.Thread.spawn(.{}, decodeOnWorker, .{&case});
    thread.join();
    if (case.err) |e| return e;
    const off = case.decoded.?;
    defer off.deinit(testing.allocator);
    const here = try ui.decodeImage(testing.allocator, bytes, max_side);
    errdefer here.deinit(testing.allocator);
    try testing.expectEqual(here.w, off.w);
    try testing.expectEqual(here.h, off.h);
    try testing.expectEqual(here.width, off.width);
    try testing.expectEqual(here.height, off.height);
    try testing.expectEqualSlices(u8, here.bgra, off.bgra);
    try testing.expectEqual(@as(usize, here.w) * here.h * 4, here.bgra.len);
    return here;
}

test "ui.decodeImage on a worker thread decodes PNG and JPEG as the UI thread does" {
    const gpa = testing.allocator;
    const png = try gradientPng(gpa);
    defer gpa.free(png);
    {
        // Scaled down to the side asked, keeping its own size.
        const d = try expectSameOffThread(png, 16);
        defer d.deinit(gpa);
        try testing.expectEqual(@as(u32, 16), d.w);
        try testing.expectEqual(@as(u32, 8), d.h);
        try testing.expectEqual(@as(u32, 64), d.width);
        try testing.expectEqual(@as(u32, 32), d.height);
    }
    {
        // Premultiplied: no channel exceeds its alpha.
        const d = try expectSameOffThread(png, 64);
        defer d.deinit(gpa);
        try testing.expectEqual(@as(u32, 64), d.w);
        const right = d.bgra[(10 * 64 + 63) * 4 ..][0..4];
        try testing.expect(right[3] < 200);
        for (0..3) |k| try testing.expect(right[k] <= right[3]);
    }
    {
        const d = try expectSameOffThread(real_jpeg, 1024);
        defer d.deinit(gpa);
        try testing.expectEqual(@as(u32, 16), d.w);
        try testing.expectEqual(@as(u8, 255), d.bgra[3]);
    }
}

test "ui.decodeImage turns an EXIF-oriented JPEG upright on a worker thread" {
    const gpa = testing.allocator;
    const jpeg = try rotatedJpeg(gpa);
    defer gpa.free(jpeg);
    const d = try expectSameOffThread(jpeg, 1024);
    defer d.deinit(gpa);
    // Turned a quarter clockwise, the stored bottom-left (green, no red)
    // comes to the top-left, and the stored top-left to the top-right.
    const top_left = d.bgra[0..4];
    try testing.expect(top_left[1] > 200 and top_left[2] < 40);
    const top_right = d.bgra[(d.w - 1) * 4 ..][0..4];
    try testing.expect(top_right[1] < 40 and top_right[2] < 40);
}

test "ui.decodeImage turns EXIF-oriented PNGs upright on a worker thread (ImageIO)" {
    if (ui.portable or @import("builtin").os.tag != .macos) return error.SkipZigTest;
    const d = try expectSameOffThread(@embedFile("fixtures/image_orientation/large-rotate-270.png"), 128);
    defer d.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 600), d.width);
    try testing.expectEqual(@as(u32, 300), d.height);
    try testing.expectEqual(@as(u32, 128), d.w);
    try testing.expectEqual(@as(u32, 64), d.h);
}

const Draw = struct {
    source: ui.ImageSource,
    fn view(s: *Draw, c: *ui.Context) void {
        _ = ui.image(c, .{ .key = "picture", .source = s.source, .box = .{ .w = 32, .h = 32 }, .radius = 0 });
    }
};

fn render(source: ui.ImageSource) !@import("gpu.zig").Pixels {
    var s: Draw = .{ .source = source };
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, ui.View.init(&s, Draw.view), .{ .width = 40, .height = 40, .scale = 1 });
    defer t.deinit();
    t.frame();
    return t.render(testing.allocator);
}

test "a picture decoded off the UI thread draws through .pixels as ui.image draws its bytes" {
    const gpa = testing.allocator;
    const png = try gradientPng(gpa);
    defer gpa.free(png);
    const jpeg = try rotatedJpeg(gpa);
    defer gpa.free(jpeg);
    for ([_][]const u8{ png, jpeg }) |bytes| {
        // The box is 32 px on a side: what `ui.image` decodes its bytes at.
        var case: Case = .{ .bytes = bytes, .max_side = 32 };
        const thread = try std.Thread.spawn(.{}, decodeOnWorker, .{&case});
        thread.join();
        const d = case.decoded orelse return case.err.?;
        defer d.deinit(gpa);
        const want = try render(.{ .encoded = bytes });
        defer want.deinit(gpa);
        const got = try render(.{ .pixels = d.pixels() });
        defer got.deinit(gpa);
        try testing.expectEqualSlices(u8, want.bytes, got.bytes);
    }
}

/// Headers alone, of a picture 30000 pixels on a side: what nanoui's PNG
/// decoder reads, and a BMP, whose size ImageIO takes from so little.
const huge_png = "\x89PNG\r\n\x1a\n" ++ "\x00\x00\x00\x0dIHDR" ++ "\x00\x00\x75\x30\x00\x00\x75\x30" ++ "\x08\x06\x00\x00\x00" ++ zeros(4);
const huge_bmp = "BM\x3a\x00\x00\x00\x00\x00\x00\x00\x36\x00\x00\x00" ++ "\x28\x00\x00\x00" ++ "\x30\x75\x00\x00\x30\x75\x00\x00" ++ "\x01\x00\x18\x00" ++ zeros(28);

fn zeros(comptime n: usize) [n]u8 {
    return @splat(0);
}

test "ui.decodeImage refuses bytes that are no picture, whatever side is asked" {
    for ([_][]const u8{ "", "not a picture at all, only words", "\x89PNG\r\n\x1a\n" ++ zeros(40) }) |bytes|
        for ([_]u32{ 0, 64, std.math.maxInt(u32) }) |side| {
            if (ui.decodeImage(testing.allocator, bytes, side)) |d| {
                d.deinit(testing.allocator);
                return error.TestUnexpectedResult;
            } else |_| {}
        };
}

test "ui.decodeImage refuses a picture over 64 megapixels by its header" {
    const bytes: []const u8 = if (ui.portable) huge_png else huge_bmp;
    for ([_]u32{ 64, std.math.maxInt(u32) }) |side|
        try testing.expectError(error.TooLarge, ui.decodeImage(testing.allocator, bytes, side));
}
