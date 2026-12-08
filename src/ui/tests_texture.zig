//! Textures the app gives a frame (`ui.texture`, a video's frames): the
//! CPU renderer draws what Metal draws, a CVPixelBuffer draws as its bytes
//! do, and `uv` shows only that part of it (a zoom).
const std = @import("std");
const testing = std.testing;
const ui = @import("ui.zig");
const raster = @import("raster.zig");
const text = @import("text.zig");

const w = 64;
const h = 48;

/// A test card: a gradient with a white square in its top-left quarter.
fn card() [w * h * 4]u8 {
    var px: [w * h * 4]u8 = undefined;
    for (0..h) |y| for (0..w) |x| {
        const i = (y * w + x) * 4;
        const white = x >= 4 and x < 20 and y >= 4 and y < 20;
        px[i + 0] = if (white) 255 else @intCast(x * 4); // b
        px[i + 1] = if (white) 255 else @intCast(y * 5); // g
        px[i + 2] = if (white) 255 else 200; // r
        px[i + 3] = 255;
    };
    return px;
}

const Scene = struct {
    source: ui.Texture,
    uv: [4]f32 = .{ 0, 0, 1, 1 },
    fn view(s: *Scene, c: *ui.Context) void {
        const root = ui.div(c).column().sizeFull().p(10);
        defer root.end();
        ui.texture(c, .{ .width = .{ .px = 128 }, .height = .{ .px = 96 }, .radius = 12 }, s.source, s.uv, 1);
    }
};

fn at(p: @import("gpu.zig").Pixels, scale: f32, x: f32, y: f32) [4]u8 {
    const px: usize = @intFromFloat(x * scale);
    const py: usize = @intFromFloat(y * scale);
    return p.bytes[(py * p.width + px) * 4 ..][0..4].*;
}

test "a texture draws the same on the CPU and with Metal; uv shows a part" {
    const gpa = testing.allocator;
    const px = card();
    var s: Scene = .{ .source = .{ .width = w, .height = h, .bgra = &px } };
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, Scene.view), .{ .width = 160, .height = 120 });
    defer t.deinit();
    t.settle(0.1);
    const shown = try t.render(gpa);
    defer shown.deinit(gpa);
    // The white square at the card's top left (texels 4 to 20 of 64, 48).
    try testing.expectEqual([4]u8{ 255, 255, 255, 255 }, at(shown, t.scale, 10 + 12 * 2, 10 + 12 * 2));
    // A corner, rounded away: the background shows.
    try testing.expect(at(shown, t.scale, 11, 11)[2] != 200);
    if (!text.portable) {
        var pictures = t.text.images.pictures();
        pictures.textures = t.ctx.textures.items;
        const cpu = try gpa.alloc(u8, shown.bytes.len);
        defer gpa.free(cpu);
        raster.draw(.{ .bytes = cpu, .width = shown.width, .height = shown.height }, t.instances.items, .{ .pixels = &.{}, .size = 0 }, pictures, t.scale, t.theme.background);
        var total: u64 = 0;
        for (cpu, shown.bytes) |a, b| total += if (a > b) a - b else b - a;
        try testing.expect(@as(f64, @floatFromInt(total)) / @as(f64, @floatFromInt(cpu.len)) < 1.5);
    }
    // Zoomed: uv the top-left quarter, so the square fills more of the box.
    s.uv = .{ 0, 0, 0.5, 0.5 };
    t.settle(0.1);
    const zoomed = try t.render(gpa);
    defer zoomed.deinit(gpa);
    try testing.expectEqual([4]u8{ 255, 255, 255, 255 }, at(zoomed, t.scale, 10 + 50, 10 + 50));
}

extern "c" fn CVPixelBufferCreate(allocator: ?*anyopaque, width: usize, height: usize, format: u32, attrs: ?*anyopaque, out: *?*anyopaque) i32;
extern "c" fn CVPixelBufferLockBaseAddress(pb: *anyopaque, flags: u64) i32;
extern "c" fn CVPixelBufferUnlockBaseAddress(pb: *anyopaque, flags: u64) i32;
extern "c" fn CVPixelBufferGetBaseAddress(pb: *anyopaque) ?[*]u8;
extern "c" fn CVPixelBufferGetBytesPerRow(pb: *anyopaque) usize;
extern "c" fn CFRelease(obj: *anyopaque) void;
extern "c" const kCVPixelBufferMetalCompatibilityKey: *anyopaque;
extern "c" const kCVPixelBufferIOSurfacePropertiesKey: *anyopaque;

test "a CVPixelBuffer draws as its bytes do" {
    if (text.portable) return error.SkipZigTest;
    const objc = @import("../objc.zig");
    const gpa = testing.allocator;
    const px = card();
    const keys = [2]*anyopaque{ kCVPixelBufferMetalCompatibilityKey, kCVPixelBufferIOSurfacePropertiesKey };
    const values = [2]objc.Object{ objc.msg(objc.Object, objc.class("NSNumber"), "numberWithBool:", .{objc.YES}), objc.msg(objc.Object, objc.class("NSDictionary"), "dictionary", .{}) };
    const attrs = objc.msg(objc.Object, objc.class("NSDictionary"), "dictionaryWithObjects:forKeys:count:", .{ @as(*const anyopaque, &values), @as(*const anyopaque, &keys), @as(objc.NSUInteger, 2) });
    var pb: ?*anyopaque = null;
    try testing.expectEqual(@as(i32, 0), CVPixelBufferCreate(null, w, h, std.mem.readInt(u32, "BGRA", .big), @ptrCast(attrs), &pb));
    defer CFRelease(pb.?);
    _ = CVPixelBufferLockBaseAddress(pb.?, 0);
    const base = CVPixelBufferGetBaseAddress(pb.?).?;
    const stride = CVPixelBufferGetBytesPerRow(pb.?);
    for (0..h) |y| @memcpy(base[y * stride ..][0 .. w * 4], px[y * w * 4 ..][0 .. w * 4]);
    _ = CVPixelBufferUnlockBaseAddress(pb.?, 0);

    var s: Scene = .{ .source = .{ .width = w, .height = h, .bgra = &px } };
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, Scene.view), .{ .width = 160, .height = 120 });
    defer t.deinit();
    t.settle(0.1);
    const from_bytes = try t.render(gpa);
    defer from_bytes.deinit(gpa);
    s.source = .{ .width = w, .height = h, .pixel_buffer = pb };
    t.settle(0.1);
    const from_buffer = try t.render(gpa);
    defer from_buffer.deinit(gpa);
    try testing.expectEqualSlices(u8, from_bytes.bytes, from_buffer.bytes);
}

/// Mean and standard deviation of the green channel over `n` × `n` pixels
/// from (`x0`, `x0`).
fn spread(p: @import("gpu.zig").Pixels, x0: usize, n: usize) [2]f64 {
    var sum: f64 = 0;
    var sq: f64 = 0;
    for (x0..x0 + n) |y| for (x0..x0 + n) |x| {
        const v: f64 = @floatFromInt(p.bytes[(y * p.width + x) * 4 + 1]);
        sum += v;
        sq += v * v;
    };
    const count: f64 = @floatFromInt(n * n);
    const m = sum / count;
    return .{ m, @sqrt(@max(0, sq / count - m * m)) };
}

test "an app's texture shown smaller than it is is sampled from its mips, when it has them" {
    if (text.portable) return error.SkipZigTest;
    const objc = @import("../objc.zig");
    const gpa = testing.allocator;
    const device: objc.Object = @ptrCast(ui.metalDevice() orelse return error.SkipZigTest);
    // Columns one texel wide, black and white: at 300 px for 1024 they
    // alias into bars unless they are averaged first.
    const n: usize = 1024;
    const px = try gpa.alloc(u8, n * n * 4);
    defer gpa.free(px);
    for (0..n) |y| for (0..n) |x| {
        const v: u8 = if (x % 2 == 0) 255 else 0;
        px[(y * n + x) * 4 ..][0..4].* = .{ v, v, v, 255 };
    };
    const Region = extern struct { x: usize, y: usize, z: usize, w: usize, h: usize, d: usize };
    var textures: [2]objc.Object = undefined;
    for (&textures, [2]bool{ true, false }) |*tex, mipmapped| {
        const desc = objc.msg(objc.Object, objc.class("MTLTextureDescriptor"), "texture2DDescriptorWithPixelFormat:width:height:mipmapped:", .{ @as(objc.NSUInteger, 80), n, n, if (mipmapped) objc.YES else objc.NO });
        objc.msg(void, desc, "setStorageMode:", .{@as(objc.NSUInteger, 0)}); // shared
        tex.* = objc.msg(objc.Object, device, "newTextureWithDescriptor:", .{desc});
        objc.msg(void, tex.*, "replaceRegion:mipmapLevel:withBytes:bytesPerRow:", .{ Region{ .x = 0, .y = 0, .z = 0, .w = n, .h = n, .d = 1 }, @as(objc.NSUInteger, 0), @as(*const anyopaque, px.ptr), n * 4 });
    }
    defer for (textures) |tex| objc.release(tex);
    const queue = objc.msg(objc.Object, device, "newCommandQueue", .{});
    defer objc.release(queue);
    const cmd = objc.msg(objc.Object, queue, "commandBuffer", .{});
    const blit = objc.msg(objc.Object, cmd, "blitCommandEncoder", .{});
    objc.msg(void, blit, "generateMipmapsForTexture:", .{textures[0]});
    objc.msg(void, blit, "endEncoding", .{});
    objc.msg(void, cmd, "commit", .{});
    objc.msg(void, cmd, "waitUntilCompleted", .{});

    const Shown = struct {
        source: ui.Texture,
        fn view(s: *@This(), c: *ui.Context) void {
            const root = ui.div(c).column().sizeFull().p(10);
            defer root.end();
            ui.texture(c, .{ .width = .{ .px = 150 }, .height = .{ .px = 150 } }, s.source, .{ 0, 0, 1, 1 }, 1);
        }
    };
    var stats: [2][2]f64 = undefined;
    for (textures, &stats) |tex, *st| {
        var s: Shown = .{ .source = .{ .width = n, .height = n, .mtl_texture = @ptrCast(tex), .encoding = .display_sdr } };
        var t: ui.Tester = undefined;
        try t.init(gpa, .init(&s, Shown.view), .{ .width = 170, .height = 170, .scale = 2 });
        defer t.deinit();
        t.settle(0.1);
        const shown = try t.render(gpa);
        defer shown.deinit(gpa);
        st.* = spread(shown, 30, 260);
    }
    // With its mips: an even grey.
    try testing.expectApproxEqAbs(@as(f64, 127.5), stats[0][0], 2);
    try testing.expect(stats[0][1] < 2);
    // A texture of one level is sampled as before: its stripes alias.
    try testing.expect(stats[1][1] > 20);
}
