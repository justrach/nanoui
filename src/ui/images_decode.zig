//! Pictures from their sources, for the atlas (`images.zig`): headers read,
//! encoded pictures decoded (ImageIO on Apple systems, nanoui's own PNG, JPEG
//! and GIF decoders elsewhere), SVG drawn, caller-held pixels copied, and each
//! scaled down to the side it is kept at.
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const png_decode = @import("png_decode.zig");
const jpeg_decode = @import("jpeg_decode.zig");
const gif_decode = @import("gif_decode.zig");
const images = @import("images.zig");
const Info = images.Info;
const Decoded = images.Decoded;
const Source = images.Source;
const SvgSpec = images.SvgSpec;

const portable = build_options.portable or !(builtin.os.tag == .macos or builtin.os.tag == .ios);
const imageio = if (portable) void else @import("image.zig");

/// Larger pictures are refused rather than copied (64 megapixels).
const max_pixels: u64 = 64 * 1024 * 1024;

/// Whether pictures of a MIME type can be decoded here (`<source type>`).
pub fn decodes(mime_in: []const u8) bool {
    var mime = mime_in;
    if (std.mem.indexOfScalar(u8, mime, ';')) |semi| mime = mime[0..semi];
    mime = std.mem.trim(u8, mime, " \t\r\n");
    const eq = std.ascii.eqlIgnoreCase;
    for ([_][]const u8{ "image/png", "image/jpeg", "image/jpg", "image/gif", "image/svg+xml" }) |t| if (eq(mime, t)) return true;
    if (portable) return false;
    for ([_][]const u8{ "image/webp", "image/heic", "image/heif", "image/avif", "image/tiff", "image/bmp", "image/x-icon", "image/vnd.microsoft.icon" }) |t| if (eq(mime, t)) return true;
    return false;
}

pub fn probeHeader(bytes: []const u8) ?Info {
    if (!portable) {
        const d = imageio.dimensions(bytes) orelse return null;
        return .{ .width = d.width, .height = d.height };
    }
    if (bytes.len >= 24 and std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n") and std.mem.eql(u8, bytes[12..16], "IHDR")) {
        const w = std.mem.readInt(u32, bytes[16..20], .big);
        const h = std.mem.readInt(u32, bytes[20..24], .big);
        return sane(w, h);
    }
    if (jpeg_decode.matches(bytes)) {
        const d = jpeg_decode.size(bytes) orelse return null;
        return sane(d.width, d.height);
    }
    if (gif_decode.matches(bytes)) {
        const d = gif_decode.size(bytes) orelse return null;
        return sane(d.width, d.height);
    }
    return null;
}

/// A size worth decoding: what the decoders themselves refuse is refused here.
fn sane(w: u32, h: u32) ?Info {
    if (w > 0 and h > 0 and @as(u64, w) * h <= 64 * 1024 * 1024) return .{ .width = w, .height = h };
    return null;
}

pub fn drawSvg(gpa: std.mem.Allocator, bytes: []const u8, spec: SvgSpec) !Decoded {
    const px = try @import("svg.zig").render(gpa, bytes, .{ .width = spec.width, .height = spec.height, .current = spec.current });
    return .{ .width = spec.width, .height = spec.height, .w = spec.width, .h = spec.height, .bgra = px };
}

const Raw = struct { width: u32, height: u32, bgra: []u8 };

/// Decodes and scales a picture to keep.
pub fn load(gpa: std.mem.Allocator, bytes: []const u8, side: u32) !Decoded {
    if (!portable) {
        const f = try imageio.decodeFit(gpa, bytes, side);
        return .{ .width = f.width, .height = f.height, .w = f.w, .h = f.h, .bgra = f.bgra };
    }
    const d = try decode(gpa, bytes);
    const scaled = fit(gpa, d.bgra, d.width, d.height, side) catch |e| {
        gpa.free(d.bgra);
        return e;
    };
    if (scaled.bgra.ptr != d.bgra.ptr) gpa.free(d.bgra);
    return .{ .width = d.width, .height = d.height, .w = scaled.w, .h = scaled.h, .bgra = scaled.bgra };
}

/// A picture an app decoded (`ui.decodeImage`): BGRA8, premultiplied, top row
/// first, `width * 4` bytes a row. The caller owns it.
pub const Image = struct {
    /// The pixels' size, at most the side asked on the longer side.
    width: u32,
    height: u32,
    /// The picture's own size, upright.
    full_width: u32,
    full_height: u32,
    bgra: []u8,

    /// The pixels as `ui.image` takes them (`.source = .{ .pixels = ... }`),
    /// kept while they are shown.
    pub fn pixels(im: Image) Source.Pixels {
        return .{ .bgra = im.bgra, .width = im.width, .height = im.height };
    }

    pub fn deinit(im: Image, gpa: std.mem.Allocator) void {
        gpa.free(im.bgra);
    }
};

/// Decodes `bytes` as `ui.image` does, upright (EXIF orientation applied) and
/// no larger than `max_side` pixels on its longer side: PNG, JPEG and GIF
/// everywhere, and what ImageIO reads on Apple systems. Safe on any thread:
/// nothing is shared between calls (ImageIO and CoreGraphics get objects of
/// their own), so an app decodes on its worker and draws the result through
/// `.pixels` without stalling a frame. `gpa` is used from the calling thread.
pub fn decodeImage(gpa: std.mem.Allocator, bytes: []const u8, max_side: u32) !Image {
    std.debug.assert(max_side > 0);
    const d = try load(gpa, bytes, max_side);
    return .{ .width = d.w, .height = d.h, .full_width = d.width, .full_height = d.height, .bgra = d.bgra };
}

/// Whether `p` holds whole rows within the picture and allocation limits.
pub fn pixelsOk(p: Source.Pixels) bool {
    const w: u64 = p.width;
    const h: u64 = p.height;
    if (w == 0 or h == 0 or w * h > max_pixels) return false;
    const stride: u64 = if (p.stride == 0) w * 4 else @intCast(p.stride);
    if (stride < w * 4 or stride > max_pixels * 4) return false;
    return @as(u64, p.bgra.len) >= (h - 1) * stride + w * 4;
}

/// Copies rows apart from their stride, then scales to the requested side.
pub fn loadPixels(gpa: std.mem.Allocator, p: Source.Pixels, side: u32) !Decoded {
    const w: usize = p.width;
    const h: usize = p.height;
    const stride: usize = if (p.stride == 0) w * 4 else p.stride;
    const tight = w * 4;
    const pixels = try gpa.alloc(u8, tight * h);
    errdefer gpa.free(pixels);
    if (stride == tight) {
        @memcpy(pixels, p.bgra[0 .. tight * h]);
    } else for (0..h) |y| {
        @memcpy(pixels[y * tight ..][0..tight], p.bgra[y * stride ..][0..tight]);
    }
    const scaled = try fit(gpa, pixels, p.width, p.height, side);
    if (scaled.bgra.ptr != pixels.ptr) gpa.free(pixels);
    return .{ .width = p.width, .height = p.height, .w = scaled.w, .h = scaled.h, .bgra = scaled.bgra };
}

fn decode(gpa: std.mem.Allocator, bytes: []const u8) !Raw {
    if (!portable) {
        const d = try imageio.decode(gpa, bytes);
        return .{ .width = d.width, .height = d.height, .bgra = d.bgra };
    }
    if (jpeg_decode.matches(bytes)) {
        const d = try jpeg_decode.decode(gpa, bytes);
        return .{ .width = d.width, .height = d.height, .bgra = d.bgra };
    }
    if (gif_decode.matches(bytes)) {
        const d = try gif_decode.decode(gpa, bytes);
        return .{ .width = d.width, .height = d.height, .bgra = d.bgra };
    }
    const d = try png_decode.decode(gpa, bytes);
    return .{ .width = d.width, .height = d.height, .bgra = d.bgra };
}

const Scaled = struct { w: u32, h: u32, bgra: []u8 };

/// The picture within `max_side`, averaging the pixels each new one covers.
pub fn fit(gpa: std.mem.Allocator, bgra: []u8, w: u32, h: u32, limit: u32) !Scaled {
    const longest = @max(w, h);
    if (longest <= limit) return .{ .w = w, .h = h, .bgra = bgra };
    const nw = @max(1, w * limit / longest);
    const nh = @max(1, h * limit / longest);
    const out = try gpa.alloc(u8, nw * nh * 4);
    for (0..nh) |y| {
        const sy0 = y * h / nh;
        const sy1 = @max(sy0 + 1, (y + 1) * h / nh);
        for (0..nw) |x| {
            const sx0 = x * w / nw;
            const sx1 = @max(sx0 + 1, (x + 1) * w / nw);
            var acc: [4]u32 = .{ 0, 0, 0, 0 };
            for (sy0..sy1) |sy| for (sx0..sx1) |sx| {
                const p = bgra[(sy * w + sx) * 4 ..][0..4];
                for (0..4) |k| acc[k] += p[k];
            };
            const n: u32 = @intCast((sy1 - sy0) * (sx1 - sx0));
            for (0..4) |k| out[(y * nw + x) * 4 + k] = @intCast(acc[k] / n);
        }
    }
    return .{ .w = nw, .h = nh, .bgra = out };
}

test "a picture too big is averaged down to the longest side" {
    const gpa = std.testing.allocator;
    const big = try gpa.alloc(u8, 2048 * 2 * 4);
    defer gpa.free(big);
    @memset(big, 200);
    const s = try fit(gpa, big, 2048, 2, images.max_side);
    defer gpa.free(s.bgra);
    try std.testing.expectEqual(@as(u32, 1024), s.w);
    try std.testing.expectEqual(@as(u32, 1), s.h);
    try std.testing.expectEqual(@as(u8, 200), s.bgra[0]);
}
