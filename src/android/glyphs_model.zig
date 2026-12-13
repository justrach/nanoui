//! Characters no font has, drawn by Android's own text (`android/glyphs.zig`):
//! `Paint` measures them and gives their bounds, `Canvas` draws them into a
//! bitmap. This turns those into `glyph_fallback.Hooks`: the box around the
//! bounds, a pixel of room on each side, and the bitmap's premultiplied
//! pixels as the unpremultiplied RGBA the hooks give. Platform-free, so it
//! is tested on any host.
const std = @import("std");
const glyph_fallback = @import("../ui/glyph_fallback.zig");
const Raster = glyph_fallback.Raster;

/// `Paint.getTextBounds`: pixels from the pen and the baseline, y down.
pub const Bounds = struct { left: i32, top: i32, right: i32, bottom: i32 };

/// What Android does for a cluster.
pub const Drawer = struct {
    ctx: ?*anyopaque = null,
    /// `Paint.measureText` at `size`.
    measure: *const fn (ctx: ?*anyopaque, text: []const u8, size: f32) f32,
    /// `Paint.getTextBounds` at `px`; null when it can't tell.
    bounds: *const fn (ctx: ?*anyopaque, text: []const u8, px: f32) ?Bounds,
    /// Draws `text` at `px` with its pen at `x`, `y` into `rgba`, `width` ×
    /// `height`: premultiplied, as `Bitmap.copyPixelsToBuffer` copies it.
    draw: *const fn (ctx: ?*anyopaque, text: []const u8, px: f32, x: f32, y: f32, width: u32, height: u32, rgba: []u8) bool,
};

/// The bitmap that holds `b`, a pixel of room around it; null when empty
/// or larger than the fallback cache takes.
pub fn box(b: Bounds) ?Raster {
    if (b.right <= b.left or b.bottom <= b.top) return null;
    const w = @as(i64, b.right) - b.left + 2;
    const h = @as(i64, b.bottom) - b.top + 2;
    if (w > 512 or h > 512) return null;
    return .{
        .width = @intCast(w),
        .height = @intCast(h),
        .ascent = @floatFromInt(1 - @as(i64, b.top)),
        .left = @floatFromInt(1 - @as(i64, b.left)),
    };
}

/// Premultiplied RGBA to unpremultiplied, in place.
pub fn unpremultiply(rgba: []u8) void {
    var i: usize = 0;
    while (i + 4 <= rgba.len) : (i += 4) {
        const a: u16 = rgba[i + 3];
        for (rgba[i..][0..3]) |*c| c.* = if (a == 0) 0 else @intCast(@min(255, (@as(u16, c.*) * 255 + a / 2) / a));
    }
}

/// The hooks for `d`, which outlives them.
pub fn hooks(d: *const Drawer) glyph_fallback.Hooks {
    return .{ .ctx = @constCast(d), .measure = measure, .box = rasterBox, .draw = draw };
}

fn drawerOf(ctx: ?*anyopaque) *const Drawer {
    return @ptrCast(@alignCast(ctx.?));
}

fn measure(ctx: ?*anyopaque, text: []const u8, size: f32) f32 {
    const d = drawerOf(ctx);
    return d.measure(d.ctx, text, size);
}

fn rasterBox(ctx: ?*anyopaque, text: []const u8, px: f32) ?Raster {
    const d = drawerOf(ctx);
    return box(d.bounds(d.ctx, text, px) orelse return null);
}

fn draw(ctx: ?*anyopaque, text: []const u8, px: f32, r: Raster, rgba: []u8) bool {
    const d = drawerOf(ctx);
    if (!d.draw(d.ctx, text, px, r.left, r.ascent, r.width, r.height, rgba)) return false;
    unpremultiply(rgba);
    return true;
}

test "android glyphs: a box holds the bounds with a pixel to spare" {
    // A glyph 5 wide from a pixel right of the pen, 7 above the baseline, 2 below.
    const r = box(.{ .left = 1, .top = -7, .right = 6, .bottom = 2 }).?;
    try std.testing.expectEqual(@as(u32, 7), r.width);
    try std.testing.expectEqual(@as(u32, 11), r.height);
    try std.testing.expectEqual(@as(f32, 8), r.ascent);
    try std.testing.expectEqual(@as(f32, 0), r.left);
    // Ink left of the pen moves the pen right.
    try std.testing.expectEqual(@as(f32, 4), box(.{ .left = -3, .top = -1, .right = 2, .bottom = 0 }).?.left);
    try std.testing.expect(box(.{ .left = 0, .top = 0, .right = 0, .bottom = 0 }) == null);
    try std.testing.expect(box(.{ .left = 4, .top = -2, .right = 1, .bottom = 3 }) == null);
    try std.testing.expect(box(.{ .left = 0, .top = -600, .right = 10, .bottom = 0 }) == null);
}

test "android glyphs: premultiplied pixels come back unpremultiplied" {
    var px = [_]u8{ 64, 32, 0, 128, 9, 9, 9, 0, 10, 20, 30, 255, 200, 0, 0, 100 };
    unpremultiply(&px);
    try std.testing.expectEqualSlices(u8, &.{ 128, 64, 0, 128, 0, 0, 0, 0, 10, 20, 30, 255, 255, 0, 0, 100 }, &px);
}

/// A Paint whose clusters are 9 points wide, ink a pixel right of the pen,
/// 5 above the baseline and 1 below; drawn half-covered red, premultiplied.
const Fake = struct {
    pen: [2]f32 = .{ -1, -1 },
    size: [2]u32 = .{ 0, 0 },

    fn measure(_: ?*anyopaque, _: []const u8, _: f32) f32 {
        return 9;
    }
    fn bounds(_: ?*anyopaque, _: []const u8, _: f32) ?Bounds {
        return .{ .left = 1, .top = -5, .right = 5, .bottom = 1 };
    }
    fn draw(ctx: ?*anyopaque, _: []const u8, _: f32, x: f32, y: f32, w: u32, h: u32, rgba: []u8) bool {
        const f: *Fake = @ptrCast(@alignCast(ctx.?));
        f.pen = .{ x, y };
        f.size = .{ w, h };
        var i: usize = 0;
        while (i < rgba.len) : (i += 4) @memcpy(rgba[i..][0..4], &[_]u8{ 128, 0, 0, 128 });
        return true;
    }
};

test "android glyphs: Paint's clusters reach the picture atlas" {
    const gpa = std.testing.allocator;
    var images: @import("../ui/images.zig").Images = .{ .gpa = gpa };
    defer images.deinit();
    var cache: glyph_fallback.Cache = .{};
    defer cache.deinit(gpa);
    var fake: Fake = .{};
    const drawer: Drawer = .{ .ctx = &fake, .measure = Fake.measure, .bounds = Fake.bounds, .draw = Fake.draw };
    const h = hooks(&drawer);
    try std.testing.expectEqual(@as(f32, 9), h.measure(h.ctx, "\u{1f600}", 12));
    const p = cache.place(gpa, &images, h, "\u{1f600}", 4, 2).?;
    try std.testing.expect(p.color);
    // 6 × 8 pixels, the pen a pixel in and the baseline 6 down, at scale 2.
    try std.testing.expectEqual([2]u32{ 6, 8 }, fake.size);
    try std.testing.expectEqual([2]f32{ 0, 6 }, fake.pen);
    try std.testing.expectApproxEqAbs(@as(f32, 3), p.w, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 4), p.h, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 3), p.ascent, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0), p.left, 0.001);
    // Unpremultiplied here, premultiplied again by the cache: the same red.
    var it = cache.pixels.valueIterator();
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 128, 128 }, it.next().?.*.?.bgra[0..4]);
}
