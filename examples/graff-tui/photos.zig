//! Explicit photo attachments, kept in memory until removed or sent.
const std = @import("std");
const tui = @import("nanoui_tui");
const images = @import("nanoui_tui_images");
const pasteboard = @import("photo_clipboard.zig");
const Allocator = std.mem.Allocator;

const thumbnail_side = 192;
const matte: u24 = 0x171a20;

pub const Photo = struct {
    bytes: []u8,
    name: []const u8,
    width: usize,
    height: usize,
    allocator: Allocator,
    preview: Thumbnail,

    pub fn deinit(photo: Photo) void {
        photo.allocator.free(photo.preview.colors);
        photo.allocator.free(photo.name);
        photo.allocator.free(photo.bytes);
    }

    /// Render using two near-square half-block pixels per terminal cell. Cells
    /// outside the fitted image are left alone for the caller's letterbox.
    pub fn paint(photo: Photo, frame: *tui.Frame, x: usize, y: usize, w: usize, h: usize) void {
        if (w == 0 or h == 0 or x >= frame.cols or y >= frame.rows) return;
        const pixel_h = h *| 2;
        const sized = fit(photo.width, photo.height, w, pixel_h);
        const left = (w - sized.w) / 2;
        const top = (pixel_h - sized.h) / 2;
        const bottom = top + sized.h;
        const end_row = @min(ceilDiv(bottom, 2), frame.rows - y);
        if (left >= frame.cols - x or top / 2 >= end_row) return;
        const draw_cols = @min(sized.w, frame.cols - x - left);
        for (top / 2..end_row) |row| {
            const py = row * 2;
            const sy_upper = if (py >= top) Axis.init(py - top, sized.h, photo.preview.size.h) else null;
            const sy_lower = if (py + 1 < bottom) Axis.init(py + 1 - top, sized.h, photo.preview.size.h) else null;
            for (0..draw_cols) |col| {
                const sx = Axis.init(col, sized.w, photo.preview.size.w);
                const upper = if (sy_upper) |sy| photo.preview.sample(sx, sy) else matte;
                const lower = if (sy_lower) |sy| photo.preview.sample(sx, sy) else matte;
                frame.pixel(x + left + col, y + row, upper, lower);
            }
        }
    }
};

/// Load only the path the caller explicitly requested. Relative paths are
/// resolved against the supplied workspace, not interpreted as commands.
pub fn fromFile(a: Allocator, io: std.Io, cwd: []const u8, path: []const u8) !Photo {
    if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidImagePath;
    const open_cwd = cwd.len != 0 and !std.Io.Dir.path.isAbsolute(path);
    if (open_cwd and std.mem.indexOfScalar(u8, cwd, 0) != null) return error.InvalidImagePath;
    const dir = if (open_cwd) try std.Io.Dir.cwd().openDir(io, cwd, .{}) else std.Io.Dir.cwd();
    defer if (open_cwd) dir.close(io);

    // Check the kind by name first so accidentally selecting a FIFO does not
    // block on open. Check the open handle as well before reading from it.
    try checkFile(try dir.statFile(io, path, .{}));
    const file = try dir.openFile(io, path, .{ .allow_directory = false });
    defer file.close(io);
    try checkFile(try file.stat(io));
    var buf: [8192]u8 = undefined;
    var reader = file.reader(io, &buf);
    const bytes = reader.interface.allocRemaining(a, .limited(images.max_png_bytes + 1)) catch |err| switch (err) {
        error.StreamTooLong => return error.ImageTooLarge,
        error.ReadFailed => return reader.err orelse error.ReadFailed,
        error.OutOfMemory => return error.OutOfMemory,
    };
    return finish(a, path, .{ .owned = bytes });
}

fn checkFile(stat: std.Io.File.Stat) !void {
    if (stat.kind != .file) return error.NotRegularFile;
    if (stat.size > images.max_png_bytes) return error.ImageTooLarge;
}

/// Decode a PNG and keep an independent copy of the original encoded bytes.
pub fn fromBytes(a: Allocator, name: []const u8, data: []const u8) !Photo {
    return finish(a, name, .{ .borrowed = data });
}

pub const Paste = union(enum) { image: Photo, text: []u8 };

/// Called on explicit clipboard paste. The caller owns the returned Photo or
/// UTF-8 slice. Clipboard text is never used as a file path.
pub fn clipboard(a: Allocator, io: std.Io) !Paste {
    return finishPaste(a, try pasteboard.read(a, io));
}

fn finishPaste(a: Allocator, input: pasteboard.Content) !Paste {
    switch (input) {
        .png => |bytes| return .{ .image = try finish(a, "clipboard.png", .{ .owned = bytes }) },
        .text => |text| {
            errdefer a.free(text);
            if (text.len > pasteboard.max_text_bytes) return error.ClipboardTextTooLarge;
            if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidClipboardText;
            return .{ .text = text };
        },
    }
}

const Input = union(enum) { owned: []u8, borrowed: []const u8 };

fn finish(a: Allocator, name: []const u8, input: Input) !Photo {
    const bytes: []const u8 = switch (input) {
        .owned => |b| b,
        .borrowed => |b| b,
    };
    errdefer if (input == .owned) a.free(input.owned);
    const pixels = try images.decodePng(a, bytes);
    defer pixels.deinit(a);
    const preview = try Thumbnail.create(a, pixels);
    errdefer a.free(preview.colors);
    const label = try safeName(a, name);
    errdefer a.free(label);
    return .{
        .allocator = a,
        .bytes = if (input == .owned) input.owned else try a.dupe(u8, bytes),
        .name = label,
        .width = pixels.width,
        .height = pixels.height,
        .preview = preview,
    };
}

fn safeName(a: Allocator, name: []const u8) ![]const u8 {
    var buf: [96]u8 = undefined;
    var used: usize = 0;
    const base = std.Io.Dir.path.basename(name);
    var i: usize = 0;
    // A narrow printable label: no escapes, line breaks, bidi controls, or
    // invisible/wide characters affecting adjacent terminal cells.
    while (i < base.len and used < buf.len) : (used += 1) {
        const ch = base[i];
        const seq = std.unicode.utf8ByteSequenceLength(ch) catch 1;
        const len: usize = if (seq <= base.len - i and std.unicode.utf8ValidateSlice(base[i..][0..seq])) seq else 1;
        buf[used] = if (ch >= 0x20 and ch <= 0x7e) ch else '_';
        i += len;
    }
    const label = std.mem.trim(u8, buf[0..used], " ");
    return try a.dupe(u8, if (label.len == 0) "image.png" else label);
}

const Size = struct { w: usize, h: usize };

fn fit(width: usize, height: usize, max_w: usize, max_h: usize) Size {
    const by_w = @as(u128, max_w) * height;
    const by_h = @as(u128, max_h) * width;
    return if (by_w <= by_h)
        .{ .w = max_w, .h = @max(1, @as(usize, @intCast((by_w + width / 2) / width))) }
    else
        .{ .w = @max(1, @as(usize, @intCast((by_h + height / 2) / height))), .h = max_h };
}

fn ceilDiv(n: usize, divisor: usize) usize {
    return n / divisor + @intFromBool(n % divisor != 0);
}

const Thumbnail = struct {
    size: Size,
    colors: []u24,

    fn create(a: Allocator, image: images.Decoded) !Thumbnail {
        const width: usize = image.width;
        const height: usize = image.height;
        const side = @min(thumbnail_side, @max(width, height));
        const size = fit(width, height, side, side);
        const colors = try a.alloc(u24, size.w * size.h);
        const area: u64 = @as(u64, width) * height;

        // Area resampling: each source pixel contributes only its fractional
        // overlap, in linear light. This preserves fine features on shrink.
        for (0..size.h) |y| {
            const y0 = y * height;
            const y1 = y0 + height;
            for (0..size.w) |x| {
                const x0 = x * width;
                const x1 = x0 + width;
                var sum: [3]u64 = @splat(0);
                for (y0 / size.h..ceilDiv(y1, size.h)) |sy| {
                    const dy = overlap(sy, size.h, y0, y1);
                    for (x0 / size.w..ceilDiv(x1, size.w)) |sx| {
                        const weight: u64 = @as(u64, dy) * overlap(sx, size.w, x0, x1);
                        const bgra = image.bgra[(sy * width + sx) * 4 ..][0..4];
                        const clear: u16 = 255 - @as(u16, bgra[3]);
                        inline for (0..3) |channel| {
                            const backing = (matte >> (channel * 8)) & 0xff;
                            const value = @as(u16, bgra[channel]) + (@as(u16, backing) * clear + 127) / 255;
                            sum[channel] += weight * linear[value];
                        }
                    }
                }
                const b = toSrgb((sum[0] + area / 2) / area);
                const g = toSrgb((sum[1] + area / 2) / area);
                const r = toSrgb((sum[2] + area / 2) / area);
                colors[y * size.w + x] = rgb(r, g, b);
            }
        }
        return .{ .size = size, .colors = colors };
    }

    fn sample(thumb: Thumbnail, sx: Axis, sy: Axis) u24 {
        const row0 = thumb.colors[sy.lo * thumb.size.w ..][0..thumb.size.w];
        const row1 = thumb.colors[sy.hi * thumb.size.w ..][0..thumb.size.w];
        return blend(blend(row0[sx.lo], row0[sx.hi], sx.fraction), blend(row1[sx.lo], row1[sx.hi], sx.fraction), sy.fraction);
    }
};

fn overlap(index: usize, step: usize, lo: usize, hi: usize) usize {
    return @min((index + 1) * step, hi) - @max(index * step, lo);
}

const Axis = struct {
    lo: usize,
    hi: usize,
    fraction: u16,

    fn init(i: usize, target: usize, source: usize) Axis {
        // Map pixel centers with 8 bits of fraction and clamp at the edges.
        const center = ((@as(u128, i) * 2 + 1) * source * 128 / target) -| 128;
        const lo: usize = @intCast(center / 256);
        return .{ .lo = lo, .hi = @min(lo + 1, source - 1), .fraction = @intCast(center % 256) };
    }
};

fn rgb(r: u8, g: u8, b: u8) u24 {
    return (@as(u24, r) << 16) | (@as(u24, g) << 8) | b;
}

fn blend(a: u24, b: u24, fraction: u16) u24 {
    var out: u24 = 0;
    inline for (0..3) |i| {
        const av: u16 = @intCast(a >> (i * 8) & 0xff);
        const bv: u16 = @intCast(b >> (i * 8) & 0xff);
        const value: u24 = (av * (256 - fraction) + bv * fraction + 128) / 256;
        out |= value << (i * 8);
    }
    return out;
}

const linear: [256]u16 = blk: {
    @setEvalBranchQuota(100_000);
    var table: [256]u16 = undefined;
    for (&table, 0..) |*entry, i| {
        const s = @as(f64, @floatFromInt(i)) / 255;
        const v = if (s <= 0.04045) s / 12.92 else std.math.pow(f64, (s + 0.055) / 1.055, 2.4);
        entry.* = @intFromFloat(@round(v * 65535));
    }
    break :blk table;
};

fn toSrgb(value: u64) u8 {
    var lo: usize = 0;
    var hi: usize = 255;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const threshold = (@as(u32, linear[mid]) + linear[mid + 1] + 1) / 2;
        if (value < threshold) hi = mid else lo = mid + 1;
    }
    return @intCast(lo);
}

// A generated 2x2 RGBA image: red/green, blue/transparent.
const sample_png = "\x89\x50\x4e\x47\x0d\x0a\x1a\x0a\x00\x00\x00\x0d\x49\x48\x44\x52" ++
    "\x00\x00\x00\x02\x00\x00\x00\x02\x08\x06\x00\x00\x00\x72\xb6\x0d" ++
    "\x24\x00\x00\x00\x13\x49\x44\x41\x54\x78\x9c\x63\xf8\xcf\xc0\xf0" ++
    "\x1f\x0c\x81\x34\x08\x30\x00\x00\x48\xc9\x08\xf8\x71\xc5\x31\xe0" ++
    "\x00\x00\x00\x00\x49\x45\x4e\x44\xae\x42\x60\x82";

test "PNG bytes are owned, dimensions are retained and labels are terminal safe" {
    const a = std.testing.allocator;
    var mutable = sample_png.*;
    const pic = try fromBytes(a, "album/ré\x1b[31md\r\n.png", &mutable);
    defer pic.deinit();
    mutable[0] = 0;
    try std.testing.expectEqualSlices(u8, sample_png, pic.bytes);
    try std.testing.expectEqualStrings("r__[31md__.png", pic.name);
    try std.testing.expectEqual(@as(usize, 2), pic.width);
    try std.testing.expectEqual(@as(usize, 2), pic.height);
    try std.testing.expectEqualSlices(u24, &.{ 0xff0000, 0x00ff00, 0x0000ff, matte }, pic.preview.colors);
}

test "invalid PNGs are rejected without leaving allocations" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.InvalidPng, fromBytes(a, "bad.png", "not a PNG"));
    try std.testing.expectError(error.InvalidPng, fromBytes(a, "short.png", sample_png[0 .. sample_png.len - 1]));
    var damaged = sample_png.*;
    damaged[41] ^= 1;
    try std.testing.expectError(error.InvalidPng, fromBytes(a, "crc.png", &damaged));
    // A correct chunk CRC does not make a damaged zlib header decodable.
    std.mem.writeInt(u32, damaged[60..64], std.hash.Crc32.hash(damaged[37..60]), .big);
    try std.testing.expectError(error.InvalidPng, fromBytes(a, "zlib.png", &damaged));
    const input = try a.alloc(u8, images.max_png_bytes + 1);
    defer a.free(input);
    try std.testing.expectError(error.ImageTooLarge, fromBytes(std.testing.failing_allocator, "large.png", input));
}

test "a fitted preview is centered in half-block pixels, not square cells" {
    const a = std.testing.allocator;
    var frame: tui.Frame = try .init(a, 6, 2);
    defer frame.deinit();
    frame.put(0, 0, "[    ]", .normal);
    const pic = try fromBytes(a, "square.png", sample_png);
    defer pic.deinit();
    pic.paint(&frame, 0, 0, 6, 1);
    var buf: [256]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    try frame.writePlain(&out);
    try std.testing.expectEqualStrings("[ ▀▀ ]\n      \n", out.buffered());
    out = .fixed(&buf);
    try frame.renderAnsi(null, &out);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "\x1b[0;38;2;255;0;0;48;2;0;0;255m▀") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "\x1b[0;38;2;0;255;0;48;2;23;26;32m▀") != null);
    try std.testing.expectEqual(Size{ .w = 1, .h = 192 }, fit(1, 8192, 192, 192));
    try std.testing.expectEqual(Size{ .w = 192, .h = 1 }, fit(8192, 1, 192, 192));
}

test "thumbnail shrink averages coverage instead of picking a checkerboard sample" {
    var black_white: [384 * 4]u8 = undefined;
    for (0..384) |x| {
        const value: u8 = if (x % 2 == 0) 0 else 255;
        black_white[x * 4 ..][0..4].* = .{ value, value, value, 255 };
    }
    const a = std.testing.allocator;
    const thumb = try Thumbnail.create(a, .{ .width = 384, .height = 1, .bgra = &black_white });
    defer a.free(thumb.colors);
    try std.testing.expectEqual(Size{ .w = 192, .h = 1 }, thumb.size);
    for (thumb.colors) |px| try std.testing.expectEqual(@as(u24, 0xbcbcbc), px);
}

test "a fake clipboard returns one intact paste, not an implicit attachment path" {
    const a = std.testing.allocator;
    const text = "  ./photo.png\r\n café \n\x00";
    const paste = try finishPaste(a, .{ .text = try a.dupe(u8, text) });
    try std.testing.expect(paste == .text);
    defer a.free(paste.text);
    try std.testing.expectEqualStrings(text, paste.text);
    try std.testing.expectError(error.InvalidClipboardText, finishPaste(a, .{ .text = try a.dupe(u8, "\xff") }));
    try std.testing.expectError(error.InvalidPng, finishPaste(a, .{ .png = try a.dupe(u8, "not a PNG") }));
    const image = try finishPaste(a, .{ .png = try a.dupe(u8, sample_png) });
    try std.testing.expect(image == .image);
    defer image.image.deinit();
    try std.testing.expectEqualStrings("clipboard.png", image.image.name);
    try std.testing.expectEqualSlices(u8, sample_png, image.image.bytes);
}

test "fromFile resolves the requested file in the specified directory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = std.testing.allocator;
    const io = std.testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "test.png", .data = sample_png });
    const cwd = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer a.free(cwd);
    const image = try fromFile(a, io, cwd, "test.png");
    defer image.deinit();
    try std.testing.expectEqualStrings("test.png", image.name);
    try std.testing.expectEqualSlices(u8, sample_png, image.bytes);
    try std.testing.expectError(error.NotRegularFile, fromFile(a, io, cwd, "."));
    try std.testing.expectError(error.InvalidImagePath, fromFile(a, io, cwd, "test.png\x00suffix"));
}
