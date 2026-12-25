//! A fast path for shaping printable ASCII: each character's glyph and
//! advance, and each pair's kerning, are learned once from CoreText and
//! cached, so laying out "1234" again with other digits costs lookups,
//! not a CoreText line. A pair CoreText turns into one glyph (a ligature),
//! or anything outside printable ASCII, falls back to CoreText; the test
//! below checks the fast path places glyphs exactly as CoreText does.
const std = @import("std");
const objc = @import("../objc.zig");
const cf = @import("cf.zig");

extern "c" fn CTLineGetGlyphRuns(line: cf.CTLineRef) *anyopaque;
extern "c" fn CTLineGetGlyphCount(line: cf.CTLineRef) cf.CFIndex;
extern "c" fn CFArrayGetCount(arr: *anyopaque) cf.CFIndex;
extern "c" fn CFArrayGetValueAtIndex(arr: *anyopaque, i: cf.CFIndex) *anyopaque;
extern "c" fn CTRunGetGlyphCount(run: *anyopaque) cf.CFIndex;
extern "c" fn CTRunGetGlyphs(run: *anyopaque, range: cf.CFRange, out: [*]u16) void;
extern "c" fn CTRunGetPositions(run: *anyopaque, range: cf.CFRange, out: [*]objc.CGPoint) void;
extern "c" fn CTRunGetAttributes(run: *anyopaque) *anyopaque;
extern "c" fn CFDictionaryGetValue(dict: *anyopaque, key: *const anyopaque) ?*anyopaque;
extern "c" fn CTFontGetGlyphsForCharacters(font: cf.CTFontRef, chars: [*]const u16, glyphs: [*]u16, count: cf.CFIndex) bool;

const first: u8 = 0x20;
const count = 0x7f - 0x20;

pub fn isSimpleAscii(s: []const u8) bool {
    for (s) |c| if (c < first or c >= 0x7f) return false;
    return true;
}
/// What CoreText makes of a short string: its glyphs and their x positions.
const Shaped = struct {
    n: usize = 0,
    /// The font CoreText drew with (a variant of the one asked for).
    font: ?*anyopaque = null,
    glyphs: [2]u16 = .{ 0, 0 },
    x: [2]f32 = .{ 0, 0 },
    width: f32 = 0,
};

fn shapeShort(font: cf.CTFontRef, attrs: cf.CFDictionaryRef, chars: []const u16) Shaped {
    _ = font;
    const str = cf.CFStringCreateWithCharactersNoCopy(null, chars.ptr, @intCast(chars.len), cf.kCFAllocatorNull).?;
    defer cf.CFRelease(str);
    const attr = cf.CFAttributedStringCreate(null, str, attrs).?;
    defer cf.CFRelease(attr);
    const line = cf.CTLineCreateWithAttributedString(attr).?;
    defer cf.CFRelease(line);
    var out: Shaped = .{ .width = @floatCast(cf.CTLineGetTypographicBounds(line, null, null, null)) };
    const runs = CTLineGetGlyphRuns(line);
    var r: cf.CFIndex = 0;
    while (r < CFArrayGetCount(runs)) : (r += 1) {
        const run = CFArrayGetValueAtIndex(runs, r);
        const n: usize = @intCast(CTRunGetGlyphCount(run));
        if (out.n + n > 2) {
            out.n = 3; // more than the pair: not simple
            return out;
        }
        out.font = CFDictionaryGetValue(CTRunGetAttributes(run), cf.kCTFontAttributeName);
        var g: [2]u16 = undefined;
        var p: [2]objc.CGPoint = undefined;
        CTRunGetGlyphs(run, .{ .location = 0, .length = 0 }, &g);
        CTRunGetPositions(run, .{ .location = 0, .length = 0 }, &p);
        for (0..n) |i| {
            out.glyphs[out.n] = g[i];
            out.x[out.n] = @floatCast(p[i].x);
            out.n += 1;
        }
    }
    return out;
}

/// The cached shaping of one font's printable ASCII.
pub const Table = struct {
    font: cf.CTFontRef,
    attrs: ?cf.CFDictionaryRef = null,
    /// The font CoreText's runs of this text use; null until learned, and
    /// the fast path holds only while every character uses this one.
    run_font: ?*anyopaque = null,
    glyph: [count]u16 = @splat(0),
    advance: [count]f32 = @splat(0),
    known: [count]bool = @splat(false),
    missing: [count]bool = @splat(false),
    /// Flat 95×95 kerning table (`nan` = unshaped, `inf` = complex/ligature).
    pairs: ?*[count * count]f32 = null,

    pub fn deinit(t: *Table, gpa: std.mem.Allocator) void {
        if (t.attrs) |a| cf.CFRelease(a);
        if (t.pairs) |p| gpa.destroy(p);
    }

    fn ensureAttrs(t: *Table) cf.CFDictionaryRef {
        if (t.attrs) |a| return a;
        const keys = [_]?*const anyopaque{ cf.kCTFontAttributeName, cf.kCTForegroundColorFromContextAttributeName };
        const values = [_]?*const anyopaque{ t.font, cf.kCFBooleanTrue };
        const d = cf.CFDictionaryCreate(null, &keys, &values, 2, &cf.kCFTypeDictionaryKeyCallBacks, &cf.kCFTypeDictionaryValueCallBacks).?;
        t.attrs = d;
        return d;
    }

    fn char(t: *Table, c: u8) ?usize {
        const i = c - first;
        if (!t.known[i]) {
            if (t.missing[i]) return null;
            const u: [1]u16 = .{c};
            var g: [1]u16 = .{0};
            if (!CTFontGetGlyphsForCharacters(t.font, &u, &g, 1) or g[0] == 0) {
                t.missing[i] = true;
                return null;
            }
            const s = shapeShort(t.font, t.ensureAttrs(), &u);
            if (s.n != 1) {
                t.missing[i] = true;
                return null;
            }
            if (t.run_font == null) t.run_font = s.font;
            if (s.font != t.run_font) {
                t.missing[i] = true;
                return null;
            }
            t.glyph[i] = s.glyphs[0];
            t.advance[i] = s.width;
            t.known[i] = true;
        }
        return i;
    }

    fn pair(t: *Table, gpa: std.mem.Allocator, a: u8, b: u8) ?f32 {
        const ps = t.pairs orelse blk: {
            const p = gpa.create([count * count]f32) catch return null;
            p.* = @splat(std.math.nan(f32));
            t.pairs = p;
            break :blk p;
        };
        const idx = @as(usize, a - first) * count + (b - first);
        const v = ps[idx];
        if (!std.math.isNan(v)) return if (std.math.isInf(v)) null else v;
        const ia = t.char(a) orelse return null;
        const ib = t.char(b) orelse return null;
        const u: [2]u16 = .{ a, b };
        const s = shapeShort(t.font, t.ensureAttrs(), &u);
        if (s.n != 2 or s.glyphs[0] != t.glyph[ia] or s.glyphs[1] != t.glyph[ib]) {
            ps[idx] = std.math.inf(f32);
            return null;
        }
        const k = s.x[1] - t.advance[ia];
        ps[idx] = k;
        return k;
    }

    /// Additive kerning delta for `[a, ' ', b]`: `pair(a, ' ') + pair(' ', b)`.
    pub fn spaceKern(t: *Table, gpa: std.mem.Allocator, a: u8, b: u8) ?f32 {
        const k1 = t.pair(gpa, a, ' ') orelse return null;
        const k2 = t.pair(gpa, ' ', b) orelse return null;
        return k1 + k2;
    }

    /// Measures `s` through the cached ASCII tables without building a glyph slice.
    pub fn width(t: *Table, gpa: std.mem.Allocator, s: []const u8, out: *f32) bool {
        var x: f32 = 0;
        for (s, 0..) |c, i| {
            if (c < first or c >= 0x7f) return false;
            const ci = t.char(c) orelse return false;
            if (i > 0) x += t.pair(gpa, s[i - 1], c) orelse return false;
            x += t.advance[ci];
        }
        out.* = x;
        return true;
    }

    /// Lays out `s` as CoreText would, writing its glyphs, pen positions
    /// and `width`; false when `s` needs CoreText itself.
    // Not `?f32`: zorg's self-hosted aarch64 backend read that answer's null
    // flag in `TextSystem.shapeFast` from a stack slot it never wrote, so
    // every declined run (any non-ASCII text) drew as nothing.
    pub fn layout(t: *Table, gpa: std.mem.Allocator, s: []const u8, glyphs: []u16, xs: []f32, advances: ?[]f32, out_width: *f32) bool {
        var x: f32 = 0;
        for (s, 0..) |c, i| {
            if (c < first or c >= 0x7f) return false;
            const ci = t.char(c) orelse return false;
            if (i > 0) {
                const kern = t.pair(gpa, s[i - 1], c) orelse return false;
                x += kern;
                if (advances) |a| a[i - 1] += kern;
            }
            if (advances) |a| a[i] = t.advance[ci];
            glyphs[i] = t.glyph[ci];
            xs[i] = x;
            x += t.advance[ci];
        }
        out_width.* = x;
        return true;
    }
};

test "the fast path places glyphs as CoreText does" {
    const gpa = std.testing.allocator;
    const nsfont = objc.msg(objc.Object, objc.class(objc.font_class), "systemFontOfSize:weight:", .{ @as(f64, 13), @as(f64, 0) });
    var t: Table = .{ .font = @ptrCast(nsfont) };
    defer t.deinit(gpa);
    const samples = [_][]const u8{ "1234", "9876", "Hello, World!", "AVATAR To Ty", "fi fl ffi", "Row 42 - a line", "(x) = [y]", "WAVE", "Typography" };
    var compared: usize = 0;
    defer std.testing.expect(compared >= samples.len - 1) catch @panic("the fast path declined too many samples");
    for (samples) |s| {
        var g: [64]u16 = undefined;
        var xs: [64]f32 = undefined;
        var w: f32 = 0;
        if (!t.layout(gpa, s, &g, &xs, null, &w)) continue; // a ligature: CoreText's own
        var w_only: f32 = 0;
        try std.testing.expect(t.width(gpa, s, &w_only));
        try std.testing.expectEqual(w, w_only);
        compared += 1;
        const attr = cf.attributed(s, @ptrCast(nsfont));
        defer cf.CFRelease(attr);
        const line = cf.CTLineCreateWithAttributedString(attr).?;
        defer cf.CFRelease(line);
        const ref_w: f32 = @floatCast(cf.CTLineGetTypographicBounds(line, null, null, null));
        try std.testing.expectApproxEqAbs(ref_w, w, 0.01);
        const run = CFArrayGetValueAtIndex(CTLineGetGlyphRuns(line), 0);
        var rg: [64]u16 = undefined;
        var rp: [64]objc.CGPoint = undefined;
        CTRunGetGlyphs(run, .{ .location = 0, .length = 0 }, &rg);
        CTRunGetPositions(run, .{ .location = 0, .length = 0 }, &rp);
        for (0..s.len) |i| {
            try std.testing.expectEqual(rg[i], g[i]);
            try std.testing.expectApproxEqAbs(@as(f32, @floatCast(rp[i].x)), xs[i], 0.01);
        }
    }
}

/// Fills a large stretch of the stack below the caller with 0xAA, so a
/// frame slot read before it is written holds garbage, not a lucky zero.
noinline fn scrubStack() void {
    var junk: [64 * 1024]u8 = undefined;
    @memset(&junk, 0xAA);
    std.mem.doNotOptimizeAway(&junk);
}

test "a run with a non-ASCII character is shaped by CoreText, not the fast path" {
    // zorg's self-hosted aarch64 backend read the null flag of the fast
    // path's answer from a stack slot it never wrote, so a declined run (an
    // em dash, a middle dot) came back as zero width and 0xAAAA glyphs.
    const text = @import("text.zig");
    const gpa = std.testing.allocator;
    const device = cf.MTLCreateSystemDefaultDevice() orelse return error.SkipZigTest;
    defer objc.release(device);
    var ts = text.TextSystem.init(gpa, device);
    defer ts.deinit();
    const samples = [_][]const u8{ "Coastline \u{2014} Rough Cut", "Ready \u{b7} 13 clips", " \u{b7} ", "caf\u{e9}", "A中B" };
    for (samples) |s| {
        _ = ts.layout("Rough Cut", .{}); // the table learns ASCII first
        scrubStack();
        const l = ts.layout(s, .{});
        const attr = cf.attributed(s, ts.font(.{}).ref);
        defer cf.CFRelease(attr);
        const line = cf.CTLineCreateWithAttributedString(attr).?;
        defer cf.CFRelease(line);
        const ref_w: f32 = @floatCast(cf.CTLineGetTypographicBounds(line, null, null, null));
        try std.testing.expectApproxEqAbs(ref_w, l.width, 0.01);
        // Font fallback can put even the middle dot in a separate run.
        try std.testing.expectEqual(@as(usize, @intCast(CTLineGetGlyphCount(line))), l.glyphs.len);
        for (l.glyphs) |g| try std.testing.expect(g.glyph != 0xAAAA);
    }
}

test "spaceKernAscii matches full three-char ASCII shaping width" {
    const objc_mod = @import("../objc.zig");
    const cf_mod = @import("cf.zig");
    const text_mod = @import("text.zig");
    const types_mod = @import("types.zig");

    const gpa = std.testing.allocator;
    const device = cf_mod.MTLCreateSystemDefaultDevice() orelse return error.SkipZigTest;
    defer objc_mod.release(device);

    var ts = text_mod.TextSystem.init(gpa, device);
    defer ts.deinit();

    const style: types_mod.TextStyle = .{ .size = 16 };
    try std.testing.expectEqual(@as(?f32, null), ts.spaceKernAscii(.{ .size = 16, .tabular = true }, 'A', 'V'));
    try std.testing.expectEqual(@as(?f32, null), ts.spaceKernAscii(.{ .size = 16, .ligatures = false }, 'A', 'V'));

    const pairs = [_][2]u8{
        .{ 'T', 'o' },
        .{ 'A', 'V' },
        .{ 'W', 'a' },
        .{ 'L', 'T' },
        .{ ' ', ' ' },
        .{ 'x', 'y' },
    };
    const w_sp = ts.layout(" ", style).width;
    for (pairs) |pair| {
        const delta = ts.spaceKernAscii(style, pair[0], pair[1]).?;
        const s3 = [3]u8{ pair[0], ' ', pair[1] };
        const full = ts.layout(&s3, style).width;
        const split = ts.layout(s3[0..1], style).width + w_sp + ts.layout(s3[2..3], style).width + delta;
        try std.testing.expectApproxEqAbs(full, split, 0.001);
    }
}
