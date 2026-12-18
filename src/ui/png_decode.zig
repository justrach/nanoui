//! PNG to pixels, where nanoui decodes images itself (Linux, Windows, Android, and
//! `-Dportable`): every color type (gray, RGB, palette with transparency,
//! gray and RGB with alpha) at 1–16 bits, the five row filters, Adam7
//! interlacing. Out: premultiplied BGRA, as the renderers draw.
const std = @import("std");

pub const Decoded = struct {
    width: u32,
    height: u32,
    /// Premultiplied BGRA, `width * 4` bytes a row.
    bgra: []u8,

    pub fn deinit(d: Decoded, gpa: std.mem.Allocator) void {
        gpa.free(d.bgra);
    }
};

pub const Error = error{ NotPng, Unsupported, Corrupt, TooLarge, OutOfMemory };

const signature = "\x89PNG\r\n\x1a\n";
/// Larger images are refused rather than decoded (64 megapixels).
const max_pixels = 64 * 1024 * 1024;

fn be32(b: []const u8) u32 {
    return std.mem.readInt(u32, b[0..4], .big);
}

/// A fixed-size check before copying a borrowed PNG. The full stream
/// still needs validation once the clipboard is released.
pub fn validHeader(bytes: []const u8) bool {
    if (bytes.len < 33 or !std.mem.startsWith(u8, bytes, signature)) return false;
    if (be32(bytes[8..]) != 13 or !std.mem.eql(u8, bytes[12..16], "IHDR")) return false;
    const pixels = @as(u64, be32(bytes[16..])) * be32(bytes[20..]);
    return pixels > 0 and pixels <= max_pixels and std.hash.Crc32.hash(bytes[12..29]) == be32(bytes[29..]);
}

pub fn decode(gpa: std.mem.Allocator, bytes: []const u8) Error!Decoded {
    return parse(gpa, bytes, false);
}

/// Validate a PNG embedded in a larger allocation. Return its length
/// through IEND without allocating scanlines or converting pixels.
pub fn validatedLength(gpa: std.mem.Allocator, bytes: []const u8) Error!usize {
    return parse(gpa, bytes, true);
}

fn parse(gpa: std.mem.Allocator, bytes: []const u8, comptime check_only: bool) Error!(if (check_only) usize else Decoded) {
    if (!std.mem.startsWith(u8, bytes, signature)) return error.NotPng;
    var pos: usize = signature.len;
    var width: u32 = 0;
    var height: u32 = 0;
    var depth: u8 = 0;
    var color: u8 = 0;
    var interlace: u8 = 0;
    var has_palette = false;
    var palette: [256][4]u8 = @splat(.{ 0, 0, 0, 255 });
    var trns_gray: ?u16 = null;
    var trns_rgb: ?[3]u16 = null;
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(gpa);
    var ended = false;
    while (bytes.len - pos >= 12) {
        const len = be32(bytes[pos..]);
        if (len > bytes.len - pos - 12) return error.Corrupt;
        const kind = bytes[pos + 4 .. pos + 8];
        if (pos == signature.len and !std.mem.eql(u8, kind, "IHDR")) return error.Corrupt;
        const data = bytes[pos + 8 .. pos + 8 + len];
        if (check_only and std.hash.Crc32.hash(bytes[pos + 4 .. pos + 8 + len]) != be32(bytes[pos + 8 + len ..])) return error.Corrupt;
        pos += 12 + @as(usize, len);
        if (std.mem.eql(u8, kind, "IHDR")) {
            if (len != 13 or width != 0) return error.Corrupt;
            width = be32(data);
            height = be32(data[4..]);
            depth = data[8];
            color = data[9];
            if (data[10] != 0 or data[11] != 0) return error.Unsupported;
            interlace = data[12];
            if (width == 0 or height == 0) return error.Corrupt;
            if (@as(u64, width) * height > max_pixels) return error.TooLarge;
        } else if (std.mem.eql(u8, kind, "PLTE")) {
            if (has_palette or len == 0 or len > 3 * palette.len or len % 3 != 0) return error.Corrupt;
            has_palette = true;
            for (palette[0 .. len / 3], 0..) |*entry, i|
                entry.* = .{ data[i * 3], data[i * 3 + 1], data[i * 3 + 2], 255 };
        } else if (std.mem.eql(u8, kind, "tRNS")) {
            switch (color) {
                3 => for (data, 0..) |a, i| if (i < 256) {
                    palette[i][3] = a;
                },
                0 => if (len >= 2) {
                    trns_gray = std.mem.readInt(u16, data[0..2], .big);
                },
                2 => if (len >= 6) {
                    trns_rgb = .{ std.mem.readInt(u16, data[0..2], .big), std.mem.readInt(u16, data[2..4], .big), std.mem.readInt(u16, data[4..6], .big) };
                },
                else => {},
            }
        } else if (std.mem.eql(u8, kind, "IDAT")) {
            if (color == 3 and !has_palette) return error.Corrupt;
            try idat.appendSlice(gpa, data);
        } else if (std.mem.eql(u8, kind, "IEND")) {
            if (len != 0) return error.Corrupt;
            ended = true;
            break;
        }
    }
    if (width == 0 or !ended) return error.Corrupt;
    const channels: u8 = switch (color) {
        0 => 1,
        2 => 3,
        3 => 1,
        4 => 2,
        6 => 4,
        else => return error.Unsupported,
    };
    switch (depth) {
        1, 2, 4 => if (color != 0 and color != 3) return error.Unsupported,
        8 => {},
        16 => if (color == 3) return error.Unsupported,
        else => return error.Unsupported,
    }
    if (interlace > 1) return error.Unsupported;

    const bits_pp: usize = @as(usize, channels) * depth;
    const bpp: usize = @max(1, bits_pp / 8);
    // Adam7 contains seven sub-images. A non-interlaced image has just one
    // sub-image with unit steps in each direction.
    const adam7 = [_][4]u32{
        .{ 0, 0, 8, 8 }, .{ 4, 0, 8, 8 }, .{ 0, 4, 4, 8 }, .{ 2, 0, 4, 4 },
        .{ 0, 2, 2, 4 }, .{ 1, 0, 2, 2 }, .{ 0, 1, 1, 2 },
    };
    const grids: []const [4]u32 = if (interlace == 0) &.{.{ 0, 0, 1, 1 }} else &adam7;
    var passes: [adam7.len]SubImage = undefined;
    var pass_count: usize = 0;
    var scan_bytes: usize = 0;
    for (grids) |grid| {
        if (grid[0] >= width or grid[1] >= height) continue;
        const sub: SubImage = .{
            .grid = grid,
            .width = (width - grid[0] + grid[2] - 1) / grid[2],
            .height = (height - grid[1] + grid[3] - 1) / grid[3],
        };
        passes[pass_count] = sub;
        pass_count += 1;
        scan_bytes += (rowBytes(sub.width, bits_pp) + 1) * sub.height;
    }

    var input: std.Io.Reader = .fixed(idat.items);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var z: std.compress.flate.Decompress = .init(&input, .zlib, &window);
    if (check_only) {
        for (passes[0..pass_count]) |sub| {
            const stride = rowBytes(sub.width, bits_pp);
            for (0..sub.height) |_| {
                const filter = z.reader.takeByte() catch return error.Corrupt;
                if (filter > 4) return error.Corrupt;
                z.reader.discardAll(stride) catch return error.Corrupt;
            }
        }
        if ((z.reader.discardShort(1) catch return error.Corrupt) != 0) return error.Corrupt;
        return pos;
    }
    const raw = z.reader.allocRemaining(gpa, .limited(scan_bytes + 1)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Corrupt,
    };
    defer gpa.free(raw);
    if (raw.len != scan_bytes) return error.Corrupt;

    const out = try gpa.alloc(u8, @as(usize, width) * height * 4);
    errdefer gpa.free(out);
    const pass = Pass{ .palette = &palette, .trns_gray = trns_gray, .trns_rgb = trns_rgb, .color = color, .depth = depth, .channels = channels, .out = out, .width = width };
    var at: usize = 0;
    for (passes[0..pass_count]) |sub| {
        const grid = sub.grid;
        at = try pass.run(gpa, raw, at, sub.width, sub.height, bits_pp, bpp, grid[0], grid[1], grid[2], grid[3]);
    }
    return .{ .width = width, .height = height, .bgra = out };
}

const SubImage = struct {
    grid: [4]u32,
    width: u32,
    height: u32,
};

fn rowBytes(width: u32, bits_pp: usize) usize {
    return @intCast((@as(u64, width) * bits_pp + 7) / 8);
}

const Pass = struct {
    palette: *const [256][4]u8,
    trns_gray: ?u16,
    trns_rgb: ?[3]u16,
    color: u8,
    depth: u8,
    channels: u8,
    out: []u8,
    width: u32,

    /// Unfilters a (sub-)image of `w`×`h` from `raw` at `at` and writes its
    /// pixels at (x0 + x·dx, y0 + y·dy); returns where the next one starts.
    fn run(p: Pass, gpa: std.mem.Allocator, raw: []const u8, at_in: usize, w: u32, h: u32, bits_pp: usize, bpp: usize, x0: u32, y0: u32, dx: u32, dy: u32) Error!usize {
        const stride = rowBytes(w, bits_pp);
        const prev = try gpa.alloc(u8, stride);
        defer gpa.free(prev);
        @memset(prev, 0);
        var at = at_in;
        for (0..h) |y| {
            if (at + 1 + stride > raw.len) return error.Corrupt;
            const filter = raw[at];
            const line: []u8 = @constCast(raw[at + 1 .. at + 1 + stride]);
            at += 1 + stride;
            unfilter(filter, line, prev, bpp) catch return error.Corrupt;
            for (0..w) |x| {
                const px = p.pixel(line, x);
                const ox = x0 + @as(u32, @intCast(x)) * dx;
                const oy = y0 + @as(u32, @intCast(y)) * dy;
                const o = (@as(usize, oy) * p.width + ox) * 4;
                // Premultiplied BGRA.
                const a: u32 = px[3];
                p.out[o] = @intCast((@as(u32, px[2]) * a + 127) / 255);
                p.out[o + 1] = @intCast((@as(u32, px[1]) * a + 127) / 255);
                p.out[o + 2] = @intCast((@as(u32, px[0]) * a + 127) / 255);
                p.out[o + 3] = px[3];
            }
            @memcpy(prev, line);
        }
        return at;
    }

    /// Sample `i` of a row as 16 bits (or an index, for palettes).
    fn sample(p: Pass, line: []const u8, i: usize) u16 {
        return switch (p.depth) {
            16 => std.mem.readInt(u16, line[i * 2 ..][0..2], .big),
            8 => line[i],
            else => blk: {
                const per = 8 / p.depth;
                const byte = line[i / per];
                const shift: u3 = @intCast(8 - p.depth * (1 + i % per));
                const mask: u8 = (@as(u8, 1) << @intCast(p.depth)) - 1;
                break :blk (byte >> shift) & mask;
            },
        };
    }

    /// A sample scaled to 8 bits.
    fn to8(p: Pass, v: u16) u8 {
        return switch (p.depth) {
            16 => @intCast(v >> 8),
            8 => @intCast(v),
            else => @intCast(v * 255 / ((@as(u16, 1) << @intCast(p.depth)) - 1)),
        };
    }

    fn pixel(p: Pass, line: []const u8, x: usize) [4]u8 {
        const n = p.channels;
        return switch (p.color) {
            3 => p.palette[p.sample(line, x) & 0xff],
            0 => blk: {
                const v = p.sample(line, x);
                const g = p.to8(v);
                break :blk .{ g, g, g, if (p.trns_gray != null and p.trns_gray.? == v) 0 else 255 };
            },
            4 => blk: {
                const g = p.to8(p.sample(line, x * n));
                break :blk .{ g, g, g, p.to8(p.sample(line, x * n + 1)) };
            },
            2 => blk: {
                const r = p.sample(line, x * n);
                const g = p.sample(line, x * n + 1);
                const b = p.sample(line, x * n + 2);
                const clear = if (p.trns_rgb) |t| t[0] == r and t[1] == g and t[2] == b else false;
                break :blk .{ p.to8(r), p.to8(g), p.to8(b), if (clear) 0 else 255 };
            },
            else => .{ p.to8(p.sample(line, x * n)), p.to8(p.sample(line, x * n + 1)), p.to8(p.sample(line, x * n + 2)), p.to8(p.sample(line, x * n + 3)) },
        };
    }
};

fn paeth(a: u8, b: u8, c: u8) u8 {
    const p: i16 = @as(i16, a) + b - c;
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

fn unfilter(filter: u8, line: []u8, prev: []const u8, bpp: usize) !void {
    switch (filter) {
        0 => {},
        1 => for (bpp..line.len) |i| {
            line[i] +%= line[i - bpp];
        },
        2 => for (line, prev) |*l, u| {
            l.* +%= u;
        },
        3 => for (line, 0..) |*l, i| {
            const left: u16 = if (i >= bpp) line[i - bpp] else 0;
            l.* +%= @intCast((left + prev[i]) / 2);
        },
        4 => for (line, 0..) |*l, i| {
            const left = if (i >= bpp) line[i - bpp] else 0;
            const ul = if (i >= bpp) prev[i - bpp] else 0;
            l.* +%= paeth(left, prev[i], ul);
        },
        else => return error.Corrupt,
    }
}

test "PNGs nanoui writes read back, and a palette with transparency" {
    const gpa = std.testing.allocator;
    // A 3×2 image through nanoui's own encoder.
    var px = [_]u8{ 255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 10, 20, 30, 255, 0, 0, 0, 0, 40, 40, 40, 128 };
    const bytes = try @import("png.zig").encode(gpa, .{ .bytes = &px, .width = 3, .height = 2 });
    defer gpa.free(bytes);
    const d = try decode(gpa, bytes);
    defer d.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 3), d.width);
    try std.testing.expectEqualSlices(u8, &px, d.bgra);

    // 1×2, palette (2 bits): red opaque, then index 1 half transparent green.
    const pal_png = [_]u8{
        0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n',
        0,    0,   0,   13,  'I',  'H',  'D',  'R',
        0,    0,   0,   1,   0,    0,    0,    2,
        2,    3,   0,   0,   0,    0,    0,    0,
        0,    0,   0,   0,   6,    'P',  'L',  'T',
        'E',  255, 0,   0,   0,    255,  0,    0,
        0,    0,   0,   0,   0,    0,    2,    't',
        'R',  'N', 'S', 255, 128,  0,    0,    0,
        0,
    };
    var with_data: std.ArrayList(u8) = .empty;
    defer with_data.deinit(gpa);
    try with_data.appendSlice(gpa, &pal_png);
    // IDAT: rows "0 00" and "0 40" (filter none; index in the top 2 bits), stored deflate.
    const zlib = [_]u8{ 0x78, 0x01, 0x01, 4, 0, 0xfb, 0xff, 0, 0x00, 0, 0x40 } ++ adler(&.{ 0, 0x00, 0, 0x40 });
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, zlib.len, .big);
    try with_data.appendSlice(gpa, &len);
    try with_data.appendSlice(gpa, "IDAT");
    try with_data.appendSlice(gpa, &zlib);
    try with_data.appendSlice(gpa, &.{ 0, 0, 0, 0 });
    try with_data.appendSlice(gpa, &.{ 0, 0, 0, 0, 'I', 'E', 'N', 'D', 0, 0, 0, 0 });
    const p = try decode(gpa, with_data.items);
    defer p.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, p.bgra[0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 128, 0, 128 }, p.bgra[4..8]);
}

fn adler(data: []const u8) [4]u8 {
    var a: u32 = 1;
    var b: u32 = 0;
    for (data) |x| {
        a = (a + x) % 65521;
        b = (b + a) % 65521;
    }
    var out: [4]u8 = undefined;
    std.mem.writeInt(u32, &out, b << 16 | a, .big);
    return out;
}

test "Adam7 scanline bounds include filters for each nonempty pass" {
    const bytes = [_]u8{
        0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00,
        0x00, 0x0d, 0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x02,
        0x00, 0x00, 0x00, 0x02, 0x08, 0x06, 0x00, 0x00, 0x01, 0x05,
        0xb1, 0x3d, 0xb2, 0x00, 0x00, 0x00, 0x16, 0x49, 0x44, 0x41,
        0x54, 0x78, 0x9c, 0x63, 0xf8, 0xcf, 0xc0, 0x00, 0x46, 0x40,
        0x82, 0xe1, 0x7f, 0xc3, 0xff, 0xff, 0xff, 0x19, 0x00, 0x48,
        0x4d, 0x08, 0x79, 0x12, 0xd3, 0x92, 0x0e, 0x00, 0x00, 0x00,
        0x00, 0x49, 0x45, 0x4e, 0x44, 0xae, 0x42, 0x60, 0x82,
    };
    const gpa = std.testing.allocator;
    const image = try decode(gpa, &bytes);
    defer image.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255, 0, 255, 0, 255, 128, 0, 0, 128, 0, 0, 0, 0 }, image.bgra);
}
