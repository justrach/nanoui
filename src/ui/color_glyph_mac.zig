//! CoreText color glyph rasters for the existing premultiplied BGRA image atlas.
const std = @import("std");
const cf = @import("cf.zig");
const text = @import("text_mac.zig");
const objc = @import("../objc.zig");

extern "c" fn CFHash(ref: *anyopaque) usize;
extern "c" fn CFEqual(a: *anyopaque, b: *anyopaque) bool;
extern "c" fn CTFontGetSymbolicTraits(font: cf.CTFontRef) u32;
extern "c" fn CTFontGetBoundingRectsForGlyphs(font: cf.CTFontRef, orientation: u32, glyphs: [*]const u16, rects: ?[*]objc.CGRect, count: cf.CFIndex) objc.CGRect;
extern "c" fn CTFontDrawGlyphs(font: cf.CTFontRef, glyphs: [*]const u16, positions: [*]const objc.CGPoint, count: usize, ctx: cf.CGContextRef) void;
extern "c" fn CGContextTranslateCTM(ctx: cf.CGContextRef, tx: f64, ty: f64) void;

fn isColorFont(font: cf.CTFontRef) bool {
    return CTFontGetSymbolicTraits(font) & (1 << 13) != 0; // kCTFontTraitColorGlyphs
}

pub const Raster = struct {
    font: cf.CTFontRef,
    glyph: u16,
    scale: f64,
    subpixel: f64,
    left: f64,
    bottom: f64,
    width: u32,
    height: u32,

    pub fn init(font: cf.CTFontRef, glyph: u16, scale: f64, subpixel: f64, side_limit: u32) ?Raster {
        const bounds = CTFontGetBoundingRectsForGlyphs(font, 0, &.{glyph}, null, 1);
        if (bounds.size.width <= 0 or bounds.size.height <= 0) return null;
        // Keep one transparent pixel on all sides for linear atlas sampling.
        const left = @floor(bounds.origin.x * scale + subpixel) - 1;
        const bottom = @floor(bounds.origin.y * scale) - 1;
        const w = @ceil((bounds.origin.x + bounds.size.width) * scale + subpixel) + 1 - left;
        const h = @ceil((bounds.origin.y + bounds.size.height) * scale) + 1 - bottom;
        const max: f64 = @floatFromInt(side_limit);
        if (!(w > 0 and w <= max and h > 0 and h <= max)) return null;
        return .{
            .font = font,
            .glyph = glyph,
            .scale = scale,
            .subpixel = subpixel,
            .left = left,
            .bottom = bottom,
            .width = @intFromFloat(w),
            .height = @intFromFloat(h),
        };
    }

    pub fn draw(r: Raster, gpa: std.mem.Allocator) ![]u8 {
        const stride = @as(usize, r.width) * 4;
        const pixels = try gpa.alloc(u8, stride * r.height);
        errdefer gpa.free(pixels);
        @memset(pixels, 0);
        const space = cf.CGColorSpaceCreateWithName(cf.kCGColorSpaceSRGB) orelse return error.ColorSpace;
        defer cf.CGColorSpaceRelease(space);
        const flags = 2 | (2 << 12); // Premultiplied BGRA8.
        const ctx = cf.CGBitmapContextCreate(pixels.ptr, r.width, r.height, 8, stride, space, flags) orelse return error.BitmapContext;
        defer cf.CGContextRelease(ctx);
        CGContextTranslateCTM(ctx, r.subpixel - r.left, -r.bottom);
        cf.CGContextScaleCTM(ctx, r.scale, r.scale);
        CTFontDrawGlyphs(r.font, &.{r.glyph}, &.{.{}}, 1, ctx);
        return pixels;
    }
};

pub const RunFont = struct { ref: cf.CTFontRef, stroke: f32, color: bool };

/// The same with `stroke` points of outline added, for a bold it lacks.
pub fn fontId(self: *text.TextSystem, f: cf.CTFontRef, stroke: f32) u16 {
    const h = CFHash(f);
    for (self.run_fonts.items, 0..) |known, i| {
        if (known.stroke != stroke) continue;
        if (known.ref == f or (CFHash(known.ref) == h and CFEqual(known.ref, f))) return @intCast(i);
    }
    self.run_fonts.append(self.gpa, .{
        .ref = f,
        .stroke = stroke,
        .color = isColorFont(f),
    }) catch return 0;
    _ = cf.CFRetain(f);
    return @intCast(self.run_fonts.items.len - 1);
}

pub fn place(self: *text.TextSystem, g: text.Glyph, bin: u8) ?text.Sprite {
    if (g.font >= self.run_fonts.items.len) return null;
    const face = self.run_fonts.items[g.font];
    if (!face.color) return null;
    const im = &self.images;
    const limit = @min(im.limits.picture_side, im.limits.atlas_side, im.device_side);
    const phase = @as(f64, @floatFromInt(bin)) / text.subpixel_bins;
    const raster = Raster.init(face.ref, g.glyph, self.scale, phase, limit) orelse return null;
    const identity = [_]u64{
        self.color_font_generation, g.font, g.glyph, bin, @as(u32, @bitCast(self.scale)),
    };
    const key_value = std.hash.Wyhash.hash(0x436f6c6f72476c79, std.mem.asBytes(&identity));
    const e = im.get(key_value, .{ .apple_glyph = raster }, @max(raster.width, raster.height)) orelse return null;
    const w: f64 = @floatFromInt(raster.width);
    const h: f64 = @floatFromInt(raster.height);
    return .{
        .uv = e.uv,
        .x = @floatCast(raster.left / self.scale),
        .y = @floatCast((-raster.bottom - h) / self.scale),
        .w = @floatCast(w / self.scale),
        .h = @floatCast(h / self.scale),
    };
}
