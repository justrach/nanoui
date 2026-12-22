//! Characters no font has, drawn by Android's own text (`android/glyphs.zig`):
//! `Paint` measures them and gives their bounds, `Canvas` draws them into a
//! bitmap. This turns those into `glyph_fallback.Hooks`. Platform-free, so a
//! fake drawer covers the pixel order `Bitmap.copyPixelsToBuffer` writes.
const std = @import("std");
const glyph_fallback = @import("../ui/glyph_fallback.zig");
const Raster = glyph_fallback.Raster;

/// `Paint.getTextBounds`: pixels from the pen and the baseline, y down.
pub const Bounds = struct { left: i32, top: i32, right: i32, bottom: i32 };

/// What Android does for a cluster. `draw` fills `rgba` the way
/// `Bitmap.copyPixelsToBuffer` copies ARGB_8888: premultiplied R, G, B, A.
pub const Drawer = struct {
    ctx: ?*anyopaque = null,
    /// `Paint.measureText` at `size`.
    measure: *const fn (ctx: ?*anyopaque, text: []const u8, size: f32) f32,
    /// `Paint.getTextBounds` at `px`; null when it can't tell.
    bounds: *const fn (ctx: ?*anyopaque, text: []const u8, px: f32) ?Bounds,
    /// Draws `text` at `px` with its pen at `x`, `y` into `rgba`, `width` ×
    /// `height`: premultiplied RGBA, as `copyPixelsToBuffer` copies it.
    draw: *const fn (ctx: ?*anyopaque, text: []const u8, px: f32, x: f32, y: f32, width: u32, height: u32, rgba: []u8) bool,
};

/// The hooks for `d`, which outlives them. `premultiplied`: rasterize only
/// swaps R and B into BGRA, it does not unpremultiply.
pub fn hooks(d: *const Drawer) glyph_fallback.Hooks {
    return .{ .ctx = @constCast(d), .measure = measure, .box = rasterBox, .draw = draw, .premultiplied = true };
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
    const b = d.bounds(d.ctx, text, px) orelse return null;
    return glyph_fallback.around(b.left, b.top, b.right, b.bottom);
}

fn draw(ctx: ?*anyopaque, text: []const u8, px: f32, r: Raster, rgba: []u8) bool {
    const d = drawerOf(ctx);
    return d.draw(d.ctx, text, px, r.left, r.ascent, r.width, r.height, rgba);
}

/// A Paint whose clusters are 9 points wide, ink a pixel right of the pen,
/// 5 above the baseline and 1 below; drawn half-covered red, premultiplied
/// RGBA, as `copyPixelsToBuffer` writes ARGB_8888.
const Fake = struct {
    pen: [2]f32 = .{ -1, -1 },
    size: [2]u32 = .{ 0, 0 },
    /// Last four bytes written, so tests can see RGBA before the cache swap.
    last_rgba: [4]u8 = .{ 0, 0, 0, 0 },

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
        // Premultiplied half-red in RGBA: R, G, B, A. BGRA would be 0,0,128,128.
        const pixel = [_]u8{ 128, 0, 0, 128 };
        var i: usize = 0;
        while (i < rgba.len) : (i += 4) @memcpy(rgba[i..][0..4], &pixel);
        f.last_rgba = pixel;
        return true;
    }
};

test "android glyphs: copyPixelsToBuffer RGBA becomes atlas BGRA" {
    const gpa = std.testing.allocator;
    var images: @import("../ui/images.zig").Images = .{ .gpa = gpa };
    defer images.deinit();
    var cache: glyph_fallback.Cache = .{};
    defer cache.deinit(gpa);
    var fake: Fake = .{};
    const drawer: Drawer = .{ .ctx = &fake, .measure = Fake.measure, .bounds = Fake.bounds, .draw = Fake.draw };
    const h = hooks(&drawer);
    try std.testing.expect(h.premultiplied);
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
    // The drawer wrote RGBA {128,0,0,128}; a BGRA copy would have been {0,0,128,128}
    // and the swap would have turned red into blue.
    try std.testing.expectEqualSlices(u8, &.{ 128, 0, 0, 128 }, &fake.last_rgba);
    var it = cache.pixels.valueIterator();
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 128, 128 }, it.next().?.*.?.bgra[0..4]);
}

test "android glyphs: treating copyPixelsToBuffer as BGRA would swap red to blue" {
    const gpa = std.testing.allocator;
    var images: @import("../ui/images.zig").Images = .{ .gpa = gpa };
    defer images.deinit();
    var cache: glyph_fallback.Cache = .{};
    defer cache.deinit(gpa);
    const Bgra = struct {
        fn measure(_: ?*anyopaque, _: []const u8, _: f32) f32 {
            return 9;
        }
        fn bounds(_: ?*anyopaque, _: []const u8, _: f32) ?Bounds {
            return .{ .left = 0, .top = -1, .right = 1, .bottom = 1 };
        }
        /// Wrong: BGRA as if the native packed int were copied as-is.
        fn draw(_: ?*anyopaque, _: []const u8, _: f32, _: f32, _: f32, _: u32, _: u32, rgba: []u8) bool {
            var i: usize = 0;
            while (i < rgba.len) : (i += 4) @memcpy(rgba[i..][0..4], &[_]u8{ 0, 0, 128, 128 });
            return true;
        }
    };
    const drawer: Drawer = .{ .measure = Bgra.measure, .bounds = Bgra.bounds, .draw = Bgra.draw };
    _ = cache.place(gpa, &images, hooks(&drawer), "\u{1f600}", 4, 2).?;
    var it = cache.pixels.valueIterator();
    // R and B swapped: the atlas is now blue, not the red the bitmap held.
    try std.testing.expectEqualSlices(u8, &.{ 128, 0, 0, 128 }, it.next().?.*.?.bgra[0..4]);
}
