//! Installed CoreText font lookup and CSS font-matching for macOS/iOS: caches
//! per-family descriptor traits and negative lookups so repeated uninstalled
//! fallback fonts in web `font-family` lists cost one hash lookup.
const std = @import("std");
const cf = @import("cf.zig");
const types = @import("types.zig");

extern "c" fn CTFontCreateWithFontDescriptor(desc: *anyopaque, size: f64, matrix: ?*const Transform) ?cf.CTFontRef;
extern "c" fn CTFontCreateWithName(name: cf.CFStringRef, size: f64, matrix: ?*const Transform) ?cf.CTFontRef;
extern "c" fn CTFontCreateCopyWithAttributes(font: cf.CTFontRef, size: f64, matrix: ?*const Transform, attrs: ?*anyopaque) ?cf.CTFontRef;
extern "c" fn CTFontCopyFontDescriptor(font: cf.CTFontRef) *anyopaque;
extern "c" fn CTFontCopyPostScriptName(font: cf.CTFontRef) ?cf.CFStringRef;
extern "c" fn CTFontCopyFullName(font: cf.CTFontRef) ?cf.CFStringRef;
extern "c" fn CTFontGetSymbolicTraits(font: cf.CTFontRef) u32;
extern "c" fn CTFontDescriptorCreateWithAttributes(attrs: cf.CFDictionaryRef) ?*anyopaque;
extern "c" fn CTFontDescriptorCreateMatchingFontDescriptors(desc: *anyopaque, mandatory: ?*anyopaque) ?*anyopaque;
extern "c" fn CTFontDescriptorCopyAttribute(desc: *anyopaque, name: cf.CFStringRef) ?*anyopaque;
extern "c" fn CFArrayGetCount(arr: *anyopaque) cf.CFIndex;
extern "c" fn CFArrayGetValueAtIndex(arr: *anyopaque, i: cf.CFIndex) *anyopaque;
extern "c" fn CFDictionaryGetValue(dict: *anyopaque, key: *const anyopaque) ?*anyopaque;
extern "c" fn CFStringCompare(a: cf.CFStringRef, b: cf.CFStringRef, options: u64) cf.CFIndex;

extern "c" const kCTFontFamilyNameAttribute: cf.CFStringRef;
extern "c" const kCTFontTraitsAttribute: cf.CFStringRef;
extern "c" const kCTFontWeightTrait: cf.CFStringRef;
extern "c" const kCTFontWidthTrait: cf.CFStringRef;
extern "c" const kCTFontSymbolicTrait: cf.CFStringRef;

pub const Transform = extern struct { a: f64, b: f64, c: f64, d: f64, tx: f64, ty: f64 };
/// Chromium's synthesized italics: a skew of a quarter.
const skew: Transform = .{ .a = 1, .b = 0, .c = 0.25, .d = 1, .tx = 0, .ty = 0 };
pub const italic_trait: u32 = 1;
const number_f64: cf.CFIndex = 6;
const number_u32_as_i64: cf.CFIndex = 4;
const case_insensitive: u64 = 1;

pub fn slanted(base: cf.CTFontRef, size: f64) cf.CTFontRef {
    const made = CTFontCreateCopyWithAttributes(base, size, &skew, null) orelse return base;
    cf.CFRelease(base);
    return made;
}

pub fn numberIn(dict: *anyopaque, key: cf.CFStringRef) f64 {
    const n = CFDictionaryGetValue(dict, key) orelse return 0;
    var v: f64 = 0;
    _ = cf.CFNumberGetValue(n, number_f64, &v);
    return v;
}

pub const Traits = struct { weight: f64, width: f64, italic: bool };
/// What a face is on Skia's scale: width 1 to 9, weight 1 to 1000.
pub const Css = struct { width: i32, italic: bool, weight: i32 };

pub fn traitsOf(desc: *anyopaque) Traits {
    const t = CTFontDescriptorCopyAttribute(desc, kCTFontTraitsAttribute) orelse return .{ .weight = 0, .width = 0, .italic = false };
    defer cf.CFRelease(t);
    var sym: i64 = 0;
    if (CFDictionaryGetValue(t, kCTFontSymbolicTrait)) |n| _ = cf.CFNumberGetValue(n, number_u32_as_i64, &sym);
    return .{ .weight = numberIn(t, kCTFontWeightTrait), .width = numberIn(t, kCTFontWidthTrait), .italic = sym & italic_trait != 0 };
}

fn interpolate(v: f64, comptime from: anytype, comptime to: anytype) f64 {
    if (v <= from[0]) return to[0];
    for (1..from.len) |i| if (v <= from[i]) {
        return to[i - 1] + (to[i] - to[i - 1]) * (v - from[i - 1]) / (from[i] - from[i - 1]);
    };
    return to[to.len - 1];
}

pub fn cssOf(t: Traits) Css {
    const weights = [_]f64{ -1, -0.8, -0.6, -0.4, 0, 0.23, 0.3, 0.4, 0.56, 0.62, 1 };
    const css_w = [_]f64{ 1, 100, 200, 300, 400, 500, 600, 700, 800, 900, 1000 };
    const widths = [_]f64{ -0.5, -0.4, -0.3, -0.2, 0, 0.2, 0.4, 0.6, 0.8 };
    const steps = [_]f64{ 1, 2, 3, 4, 5, 6, 7, 8, 9 };
    return .{
        .width = @intFromFloat(@round(interpolate(t.width, widths, steps))),
        .italic = t.italic,
        .weight = @intFromFloat(@round(interpolate(t.weight, weights, css_w))),
    };
}

fn widthStep(percent: u16) i32 {
    const bounds = [_]u16{ 56, 68, 81, 93, 106, 118, 137, 175 };
    for (bounds, 0..) |b, i| if (percent < b) return @intCast(i + 1);
    return 9;
}

/// How well a face fits a style, as Skia's `matchStyleCSS3`, which is how
/// Chromium picks among a family's faces: width over style, style over weight.
fn styleScore(want: Css, have: Css) i32 {
    var score: i32 = 0;
    if (want.width <= 5) {
        score += if (have.width <= want.width) 10 - want.width + have.width else 10 - have.width;
    } else {
        score += if (have.width > want.width) 10 + want.width - have.width else have.width;
    }
    score <<= 8;
    score += if (have.italic == want.italic) 3 else 1;
    score <<= 8;
    const w = want.weight;
    const h = have.weight;
    if (w == h) {
        score += 1000;
    } else if (w < 400) {
        score += if (h <= w) 1000 - w + h else 1000 - h;
    } else if (w <= 500) {
        if (h >= w and h <= 500) {
            score += 1000 + w - h;
        } else if (h <= w) {
            score += 500 + h;
        } else {
            score += 1000 - h;
        }
    } else {
        score += if (h > w) 1000 + w - h else h;
    }
    return score;
}

pub const FaceMatch = struct {
    desc: *anyopaque,
    weight: u16,
    italic: bool,
};

/// Picks the best matching face descriptor from a `FamilyEntry`'s precomputed traits.
pub fn pickFace(all: *anyopaque, css: []const Css, weight: u16, italic: bool, stretch: u16) ?FaceMatch {
    const want: Css = .{ .width = widthStep(stretch), .italic = italic, .weight = weight };
    var best: ?*anyopaque = null;
    var best_css: Css = .{ .width = 5, .italic = false, .weight = 400 };
    var best_score: i32 = 0;
    var i: cf.CFIndex = 0;
    const n = CFArrayGetCount(all);
    while (i < n) : (i += 1) {
        const d = CFArrayGetValueAtIndex(all, i);
        const ui: usize = @intCast(i);
        const c = if (ui < css.len) css[ui] else cssOf(traitsOf(d));
        const score = styleScore(want, c);
        if (score > best_score) {
            best_score = score;
            best = d;
            best_css = c;
        }
    }
    const chosen = best orelse return null;
    return .{ .desc = chosen, .weight = @intCast(@max(1, best_css.weight)), .italic = best_css.italic };
}

/// An installed family's faces: a retained array of descriptors, null when
/// nothing is installed under the name.
pub fn familyFaces(name: []const u8) ?*anyopaque {
    const family = cf.string(name);
    defer cf.CFRelease(family);
    const keys = [_]?*const anyopaque{kCTFontFamilyNameAttribute};
    const vals = [_]?*const anyopaque{family};
    const attrs = cf.CFDictionaryCreate(null, &keys, &vals, 1, &cf.kCFTypeDictionaryKeyCallBacks, &cf.kCFTypeDictionaryValueCallBacks) orelse return null;
    defer cf.CFRelease(attrs);
    const desc = CTFontDescriptorCreateWithAttributes(attrs) orelse return null;
    defer cf.CFRelease(desc);
    const all = CTFontDescriptorCreateMatchingFontDescriptors(desc, null) orelse return null;
    if (CFArrayGetCount(all) > 0) {
        const got = CTFontDescriptorCopyAttribute(CFArrayGetValueAtIndex(all, 0), kCTFontFamilyNameAttribute);
        defer if (got) |g| cf.CFRelease(g);
        if (got != null and CFStringCompare(@ptrCast(got.?), family, case_insensitive) == 0) return all;
    }
    cf.CFRelease(all);
    return null;
}

/// An installed font by its full or PostScript name.
pub fn byName(name: []const u8, size: f64) ?cf.CTFontRef {
    const s = cf.string(name);
    defer cf.CFRelease(s);
    const f = CTFontCreateWithName(s, size, null) orelse return null;
    const ps = CTFontCopyPostScriptName(f);
    defer if (ps) |x| cf.CFRelease(x);
    const full = CTFontCopyFullName(f);
    defer if (full) |x| cf.CFRelease(x);
    if (ps) |x| if (CFStringCompare(x, s, case_insensitive) == 0) return f;
    if (full) |x| if (CFStringCompare(x, s, case_insensitive) == 0) return f;
    cf.CFRelease(f);
    return null;
}

pub const FamilyEntry = struct {
    all: ?*anyopaque = null,
    css: []Css = &.{},
    ps_checked: bool = false,
    ps_exists: bool = false,
    ps_italic: bool = false,
    ps_weight: u16 = 400,
};

fn lowerAscii(name: []const u8, buf: []u8) []const u8 {
    for (name, 0..) |c, j| buf[j] = if (c >= 'A' and c <= 'Z') c + 32 else c;
    return buf[0..name.len];
}

fn precomputeCss(gpa: std.mem.Allocator, all_opt: ?*anyopaque) []Css {
    const all = all_opt orelse return &.{};
    const count: usize = @intCast(@max(0, CFArrayGetCount(all)));
    if (count == 0) return &.{};
    const css = gpa.alloc(Css, count) catch return &.{};
    for (css, 0..) |*slot, idx| {
        slot.* = cssOf(traitsOf(CFArrayGetValueAtIndex(all, @intCast(idx))));
    }
    return css;
}

/// Installed families by name, looked up once (with negative caching).
pub const Installed = struct {
    gpa: std.mem.Allocator,
    faces: std.StringHashMapUnmanaged(FamilyEntry) = .empty,

    pub fn facesEntry(i: *Installed, name: []const u8) ?*FamilyEntry {
        var lbuf: [128]u8 = undefined;
        var heap_low: ?[]u8 = null;
        defer if (heap_low) |h| i.gpa.free(h);
        const low: []const u8 = if (name.len <= lbuf.len) lowerAscii(name, &lbuf) else blk: {
            heap_low = i.gpa.alloc(u8, name.len) catch return null;
            break :blk lowerAscii(name, heap_low.?);
        };
        if (i.faces.getPtr(low)) |e| return e;
        const all = familyFaces(name);
        const css = precomputeCss(i.gpa, all);
        const owned = i.gpa.dupe(u8, low) catch {
            if (css.len > 0) i.gpa.free(css);
            if (all) |a| cf.CFRelease(a);
            return null;
        };
        const gop = i.faces.getOrPut(i.gpa, owned) catch {
            i.gpa.free(owned);
            if (css.len > 0) i.gpa.free(css);
            if (all) |a| cf.CFRelease(a);
            return null;
        };
        gop.value_ptr.* = .{ .all = all, .css = css };
        return gop.value_ptr;
    }

    pub fn facesOf(i: *Installed, name: []const u8) ?*anyopaque {
        if (i.facesEntry(name)) |e| return e.all;
        return null;
    }

    /// Ensures PostScript/full-name lookup has been probed once for `e`.
    pub fn ensureByName(e: *FamilyEntry, name: []const u8) bool {
        if (e.ps_checked) return e.ps_exists;
        e.ps_checked = true;
        const f = byName(name, 12) orelse return false;
        defer cf.CFRelease(f);
        e.ps_exists = true;
        e.ps_italic = CTFontGetSymbolicTraits(f) & italic_trait != 0;
        const own = CTFontCopyFontDescriptor(f);
        defer cf.CFRelease(own);
        e.ps_weight = @intCast(@max(1, cssOf(traitsOf(own)).weight));
        return true;
    }

    /// Whether a name finds a font, as a family or a font's own name.
    pub fn has(i: *Installed, name: []const u8) bool {
        if (i.facesEntry(name)) |e| {
            if (e.all != null) return true;
            return ensureByName(e, name);
        }
        const f = byName(name, 12) orelse return false;
        cf.CFRelease(f);
        return true;
    }

    pub fn clear(i: *Installed) void {
        var it = i.faces.iterator();
        while (it.next()) |e| {
            i.gpa.free(e.key_ptr.*);
            if (e.value_ptr.css.len > 0) i.gpa.free(e.value_ptr.css);
            if (e.value_ptr.all) |all| cf.CFRelease(all);
        }
        i.faces.clearRetainingCapacity();
    }

    pub fn deinit(i: *Installed) void {
        i.clear();
        i.faces.deinit(i.gpa);
        @import("font_registry.zig").clearDecodedCache();
    }
};

/// How much Skia thickens a bold it makes up at this size, in points: what
/// Chromium draws.
pub fn strokeFor(size: f32) f32 {
    const k: f32 = if (size <= 9) 1.0 / 24.0 else if (size >= 36) 1.0 / 32.0 else 1.0 / 24.0 + (size - 9) / 27 * (1.0 / 32.0 - 1.0 / 24.0);
    return size * k;
}
