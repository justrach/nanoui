//! The fonts of a text that names families (`TextStyle.family`), on CoreText: each
//! name to its face at this style (a font the app brought, else an installed
//! family, chosen as Chromium chooses them), and a text cut where its
//! characters' fonts change. A character no family has is left to CoreText's
//! own cascade.
const std = @import("std");
const cf = @import("cf.zig");
const objc = @import("../objc.zig");
const fonts = @import("fonts.zig");
const registry = @import("font_registry.zig");
const types = @import("types.zig");
const utf8 = @import("utf8.zig");
const faces = @import("text_faces_mac.zig");

pub const Installed = faces.Installed;
pub const familyFaces = faces.familyFaces;
pub const byName = faces.byName;

extern "c" fn CFDataCreate(alloc: ?*anyopaque, bytes: [*]const u8, len: cf.CFIndex) ?*anyopaque;
extern "c" fn CTFontManagerCreateFontDescriptorFromData(data: *anyopaque) ?*anyopaque;
extern "c" fn CTFontCreateWithFontDescriptor(desc: *anyopaque, size: f64, matrix: ?*const faces.Transform) ?cf.CTFontRef;
extern "c" fn CTFontCopyFontDescriptor(font: cf.CTFontRef) *anyopaque;
extern "c" fn CTFontCopyFamilyName(font: cf.CTFontRef) ?cf.CFStringRef;
extern "c" fn CTFontCopyVariationAxes(font: cf.CTFontRef) ?*anyopaque;
extern "c" fn CTFontGetSymbolicTraits(font: cf.CTFontRef) u32;
extern "c" fn CTFontGetGlyphsForCharacters(font: cf.CTFontRef, chars: [*]const u16, glyphs: [*]u16, n: cf.CFIndex) bool;
extern "c" fn CTFontDescriptorCreateCopyWithVariation(desc: *anyopaque, id: *anyopaque, value: f64) ?*anyopaque;
extern "c" fn CFArrayGetCount(arr: *anyopaque) cf.CFIndex;
extern "c" fn CFArrayGetValueAtIndex(arr: *anyopaque, i: cf.CFIndex) *anyopaque;
extern "c" fn CFDictionaryGetValue(dict: *anyopaque, key: *const anyopaque) ?*anyopaque;
extern "c" fn CFNumberCreate(alloc: ?*anyopaque, kind: cf.CFIndex, value: *const anyopaque) ?*anyopaque;
extern "c" fn CFAttributedStringCreateMutable(alloc: ?*anyopaque, max: cf.CFIndex) ?cf.CFAttributedStringRef;
extern "c" fn CFAttributedStringReplaceString(s: cf.CFAttributedStringRef, range: cf.CFRange, with: cf.CFStringRef) void;
extern "c" fn CFAttributedStringSetAttribute(s: cf.CFAttributedStringRef, range: cf.CFRange, name: cf.CFStringRef, value: *const anyopaque) void;
extern "c" fn CFAttributedStringBeginEditing(s: cf.CFAttributedStringRef) void;
extern "c" fn CFAttributedStringEndEditing(s: cf.CFAttributedStringRef) void;
extern "c" fn CFStringGetCString(s: cf.CFStringRef, buf: [*]u8, size: cf.CFIndex, encoding: u32) bool;
extern "c" fn CFEqual(a: *anyopaque, b: *anyopaque) bool;

extern "c" const kCTFontVariationAxisIdentifierKey: cf.CFStringRef;
extern "c" const kCTFontVariationAxisMinimumValueKey: cf.CFStringRef;
extern "c" const kCTFontVariationAxisMaximumValueKey: cf.CFStringRef;
extern "c" const kCTLigatureAttributeName: cf.CFStringRef;

const number_i32: cf.CFIndex = 3;
const number_u32_as_i64: cf.CFIndex = 4;
const none: u8 = 0xff;

fn axis(s: *const [4]u8) i32 {
    return std.mem.readInt(i32, s, .big);
}

/// A font descriptor of an sfnt's bytes, null if CoreText can't read it.
pub fn describe(bytes: []const u8) ?*anyopaque {
    const data = CFDataCreate(null, bytes.ptr, @intCast(bytes.len)) orelse return null;
    defer cf.CFRelease(data);
    return CTFontManagerCreateFontDescriptorFromData(data);
}

pub fn forget(native: *anyopaque) void {
    cf.CFRelease(native);
}

pub fn retain(native: *anyopaque) *anyopaque {
    return @constCast(cf.CFRetain(native));
}

pub const Lazy = struct {
    desc: *anyopaque,
    size: f64,
    skew_italic: bool = false,
    tabular: bool = false,
};

pub const Entry = struct {
    ref: ?cf.CTFontRef = null,
    lazy: ?Lazy = null,
    /// The characters it serves, empty for all (owned).
    ranges: []const [2]u21 = &.{},
    /// Points of outline added, for a bold it lacks.
    stroke: f32 = 0,
    /// A font the app brought: its own shaping rules (an icon font's
    /// ligatures), so CoreText always shapes with it.
    brought: bool = false,

    pub fn release(e: *Entry, gpa: std.mem.Allocator) void {
        if (e.ref) |r| cf.CFRelease(r);
        if (e.lazy) |l| cf.CFRelease(l.desc);
        gpa.free(e.ranges);
    }
};

pub const Stack = struct {
    entries: []Entry,
    /// The first entry with the space: the one whose metrics a line takes.
    primary: u8 = 0,
    /// Printable ASCII is all the primary's own: the fast path may shape it.
    fast: bool = false,
    ascii: [128]u8 = @splat(0xfe),
    others: std.AutoHashMapUnmanaged(u21, u8) = .empty,
    prim_attrs: ?cf.CFDictionaryRef = null,
    /// A cascade each font made later takes (`simulator_emoji.zig`), not owned.
    cascade: ?*anyopaque = null,

    pub fn destroy(st: *Stack, gpa: std.mem.Allocator) void {
        if (st.prim_attrs) |pa| cf.CFRelease(pa);
        for (st.entries) |*e| e.release(gpa);
        gpa.free(st.entries);
        st.others.deinit(gpa);
        gpa.destroy(st);
    }

    pub fn ensurePrimAttrs(st: *Stack) cf.CFDictionaryRef {
        if (st.prim_attrs) |pa| return pa;
        const prim = st.primaryRef();
        const keys = [_]?*const anyopaque{ cf.kCTFontAttributeName, cf.kCTForegroundColorFromContextAttributeName };
        const values = [_]?*const anyopaque{ prim, cf.kCFBooleanTrue };
        const pa = cf.CFDictionaryCreate(null, &keys, &values, 2, &cf.kCFTypeDictionaryKeyCallBacks, &cf.kCFTypeDictionaryValueCallBacks).?;
        st.prim_attrs = pa;
        return pa;
    }

    /// Realizes a deferred fallback entry on first demand and returns its `CTFontRef`.
    pub fn entryRef(st: *Stack, idx: usize) ?cf.CTFontRef {
        const e = &st.entries[idx];
        if (e.ref) |r| return r;
        const l = e.lazy orelse return null;
        defer {
            cf.CFRelease(l.desc);
            e.lazy = null;
        }
        var ref = CTFontCreateWithFontDescriptor(l.desc, l.size, null) orelse return null;
        if (l.skew_italic) ref = faces.slanted(ref, l.size);
        if (l.tabular) ref = fonts.tabular(ref);
        ref = @import("simulator_emoji.zig").apply(ref, st.cascade);
        e.ref = ref;
        return ref;
    }

    pub fn primaryRef(st: *Stack) cf.CTFontRef {
        return st.entryRef(st.primary).?;
    }

    fn find(st: *Stack, cp: u21) u8 {
        var units: [2]u16 = undefined;
        const n: cf.CFIndex = if (cp >= 0x10000) 2 else 1;
        if (cp >= 0x10000) {
            const v = cp - 0x10000;
            units = .{ @intCast(0xd800 + (v >> 10)), @intCast(0xdc00 + (v & 0x3ff)) };
        } else units[0] = @intCast(cp);
        var glyphs: [2]u16 = undefined;
        for (st.entries, 0..) |e, i| {
            if (!registry.rangesCover(e.ranges, cp)) continue;
            const ref = st.entryRef(i) orelse continue;
            if (CTFontGetGlyphsForCharacters(ref, &units, &glyphs, n) and glyphs[0] != 0) return @intCast(i);
        }
        return none;
    }

    /// The entry that draws `cp`; `none` when none has it.
    pub fn pick(st: *Stack, gpa: std.mem.Allocator, cp: u21) u8 {
        if (cp < 128) {
            if (st.ascii[cp] == 0xfe) st.ascii[cp] = st.find(cp);
            return st.ascii[cp];
        }
        if (st.others.get(cp)) |v| return v;
        const v = st.find(cp);
        st.others.put(gpa, cp, v) catch {};
        return v;
    }

    pub fn strokeOf(st: *const Stack, run_font: *anyopaque) f32 {
        for (st.entries) |e| {
            if (e.stroke == 0) continue;
            const ref = e.ref orelse continue;
            if (@as(*anyopaque, ref) == run_font or CFEqual(ref, run_font)) return e.stroke;
        }
        return 0;
    }
};

fn varied(base: cf.CTFontRef, size: f64, weight: f64, stretch: f64, optical: bool) cf.CTFontRef {
    const axes = CTFontCopyVariationAxes(base) orelse return base;
    defer cf.CFRelease(axes);
    var desc: *anyopaque = CTFontCopyFontDescriptor(base);
    defer cf.CFRelease(desc);
    var changed = false;
    var i: cf.CFIndex = 0;
    const n = CFArrayGetCount(axes);
    while (i < n) : (i += 1) {
        const ax = CFArrayGetValueAtIndex(axes, i);
        const id_num = CFDictionaryGetValue(ax, kCTFontVariationAxisIdentifierKey) orelse continue;
        var id: i64 = 0;
        _ = cf.CFNumberGetValue(id_num, number_u32_as_i64, &id);
        const value: f64 = if (id == axis("wght")) weight else if (id == axis("wdth")) stretch else if (id == axis("opsz") and optical) size else continue;
        const lo = faces.numberIn(ax, kCTFontVariationAxisMinimumValueKey);
        const hi = faces.numberIn(ax, kCTFontVariationAxisMaximumValueKey);
        const next = CTFontDescriptorCreateCopyWithVariation(desc, id_num, std.math.clamp(value, lo, @max(lo, hi))) orelse continue;
        cf.CFRelease(desc);
        desc = next;
        changed = true;
    }
    if (!changed) return base;
    const made = CTFontCreateWithFontDescriptor(desc, size, null) orelse return base;
    cf.CFRelease(base);
    return made;
}

/// The fonts of a family list, at a style. Null when not one of them exists.
pub fn build(gpa: std.mem.Allocator, list: []const u8, style: types.TextStyle, zoom: f32, installed: anytype) ?*Stack {
    const size: f64 = style.size * zoom;
    const weight = style.weightValue();
    var entries: std.ArrayList(Entry) = .empty;
    defer {
        for (entries.items) |*e| e.release(gpa);
        entries.deinit(gpa);
    }
    var seen: [16][]const u8 = undefined;
    var seen_len: usize = 0;
    var primary_found = false;
    var names = std.mem.splitScalar(u8, list, ',');
    while (names.next()) |raw| {
        const name = std.mem.trim(u8, raw, " \t");
        if (name.len == 0 or entries.items.len >= 200) continue;
        var dup = false;
        for (seen[0..seen_len]) |prev| if (std.ascii.eqlIgnoreCase(prev, name)) {
            dup = true;
            break;
        };
        if (dup) continue;
        if (seen_len < seen.len) {
            seen[seen_len] = name;
            seen_len += 1;
        }
        var chosen: [64]*const registry.Face = undefined;
        const n = registry.best(name, weight, style.italic, style.stretch, &chosen);
        if (n > 0) {
            for (chosen[0..n]) |face| {
                var e = brought(gpa, face, style, size, weight) orelse continue;
                if (registry.rangesCover(e.ranges, ' ')) primary_found = true;
                entries.append(gpa, e) catch e.release(gpa);
            }
            continue;
        }
        var e = system(name, style, zoom) orelse named(name, style, size, weight, installed, primary_found) orelse continue;
        primary_found = true;
        entries.append(gpa, e) catch e.release(gpa);
    }
    if (entries.items.len == 0) return null;
    if (style.tabular) for (entries.items) |*e| {
        if (e.ref) |r| {
            e.ref = fonts.tabular(r);
        } else if (e.lazy) |*l| {
            l.tabular = true;
        }
    };
    const st = gpa.create(Stack) catch return null;
    const owned = entries.toOwnedSlice(gpa) catch {
        gpa.destroy(st);
        return null;
    };
    st.* = .{ .entries = owned };
    for (owned, 0..) |e, i| if (registry.rangesCover(e.ranges, ' ') and i < none) {
        st.primary = @intCast(i);
        break;
    };
    // Ensure the primary font itself is materialized (no-op when already eager).
    if (st.entryRef(st.primary) == null) {
        st.destroy(gpa);
        return null;
    }
    const p = st.entries[st.primary];
    st.fast = !p.brought and p.stroke == 0 and !earlierTouchesAscii(st.entries[0..st.primary]) and registry.rangesCoverPrintableAscii(p.ranges);
    return st;
}

fn earlierTouchesAscii(slice: []const Entry) bool {
    for (slice) |e| {
        if (e.ranges.len == 0) return true;
        for (e.ranges) |r| if (r[0] <= 0x7e and r[1] >= 0x20) return true;
    }
    return false;
}

fn brought(gpa: std.mem.Allocator, face: *const registry.Face, style: types.TextStyle, size: f64, weight: u16) ?Entry {
    var ref: cf.CTFontRef = undefined;
    if (face.native) |d| {
        ref = CTFontCreateWithFontDescriptor(d, size, null) orelse return null;
        ref = varied(ref, size, @floatFromInt(std.math.clamp(weight, face.weight[0], face.weight[1])), @floatFromInt(std.math.clamp(style.stretch, face.stretch[0], face.stretch[1])), true);
    } else {
        ref = byName(face.local orelse return null, size) orelse return null;
    }
    if (style.italic and !face.italic and CTFontGetSymbolicTraits(ref) & faces.italic_trait == 0) ref = faces.slanted(ref, size);
    const ranges = gpa.dupe([2]u21, face.ranges) catch {
        cf.CFRelease(ref);
        return null;
    };
    const bold = weight >= 600 and face.weight[1] < 600;
    return .{ .ref = ref, .ranges = ranges, .stroke = if (bold) faces.strokeFor(@floatCast(size)) else 0, .brought = face.complex_ascii };
}

fn system(name: []const u8, style: types.TextStyle, zoom: f32) ?Entry {
    const eq = std.ascii.eqlIgnoreCase;
    const mono = eq(name, "ui-monospace");
    const serif = eq(name, "ui-serif");
    const round = eq(name, "ui-rounded");
    if (!mono and !serif and !round and !eq(name, "system-ui")) return null;
    if (mono or serif or round) {
        var ref = fonts.create(null, style.size * zoom, types.Weight.of(style.weightValue()), style.italic, mono);
        if (serif) ref = fonts.serif(ref);
        if (round) ref = fonts.rounded(ref);
        return .{ .ref = ref };
    }
    const ref = fonts.create(null, style.size * zoom, .regular, style.italic, false);
    if (style.weightValue() == 400 and style.stretch == 100) return .{ .ref = ref };
    return .{ .ref = varied(ref, style.size * zoom, @floatFromInt(style.weightValue()), @floatFromInt(style.stretch), false) };
}

fn named(name: []const u8, style: types.TextStyle, size: f64, weight: u16, installed: anytype, defer_font: bool) ?Entry {
    if (installed.facesEntry(name)) |entry| {
        if (entry.all) |all| {
            const picked = faces.pickFace(all, entry.css, weight, style.italic, style.stretch) orelse return null;
            const stroke = if (weight >= 600 and picked.weight < 600) faces.strokeFor(@floatCast(size)) else 0;
            const skew_italic = style.italic and !picked.italic;
            if (defer_font) {
                return .{
                    .lazy = .{ .desc = @constCast(cf.CFRetain(picked.desc)), .size = size, .skew_italic = skew_italic },
                    .stroke = stroke,
                };
            }
            var ref = CTFontCreateWithFontDescriptor(picked.desc, size, null) orelse return null;
            if (skew_italic) ref = faces.slanted(ref, size);
            return .{ .ref = ref, .stroke = stroke };
        }
        if (!@TypeOf(installed.*).ensureByName(entry, name)) return null;
        var ref = byName(name, size) orelse return null;
        if (style.italic and !entry.ps_italic) ref = faces.slanted(ref, size);
        return .{ .ref = ref, .stroke = if (weight >= 600 and entry.ps_weight < 600) faces.strokeFor(@floatCast(size)) else 0 };
    }
    if (installed.facesOf(name)) |_| return null;
    var ref = byName(name, size) orelse return null;
    const has_italic = CTFontGetSymbolicTraits(ref) & faces.italic_trait != 0;
    const own = CTFontCopyFontDescriptor(ref);
    defer cf.CFRelease(own);
    const has_weight: u16 = @intCast(@max(1, faces.cssOf(faces.traitsOf(own)).weight));
    if (style.italic and !has_italic) ref = faces.slanted(ref, size);
    return .{ .ref = ref, .stroke = if (weight >= 600 and has_weight < 600) faces.strokeFor(@floatCast(size)) else 0 };
}

fn joins(cp: u21) bool {
    return (cp >= 0x300 and cp <= 0x36f) or cp == 0x200c or cp == 0x200d or (cp >= 0xfe00 and cp <= 0xfe0f) or (cp >= 0x1f3fb and cp <= 0x1f3ff) or (cp >= 0xe0100 and cp <= 0xe01ef);
}

/// Puts each character of `s`'s bytes [from, to) in the font of `st` that has
/// it, in `m`, whose text is `s`.
pub fn applyRuns(gpa: std.mem.Allocator, m: cf.CFAttributedStringRef, st: *Stack, s: []const u8, from: usize, to: usize) void {
    var i = from;
    var unit: cf.CFIndex = cf.utf16Offset(s, from);
    var run_start = unit;
    var cur: u8 = none;
    while (i < to) {
        const want = utf8.seqLen(s[i]);
        const n = @min(want, s.len - i);
        const cp: u21 = if (n == want) std.unicode.utf8Decode(s[i .. i + n]) catch 0xfffd else 0xfffd;
        var e = st.pick(gpa, cp);
        if (e == none or joins(cp)) e = if (cur != none) cur else st.primary;
        if (cur != e) {
            if (cur != none and unit > run_start) set(m, st, cur, run_start, unit);
            cur = e;
            run_start = unit;
        }
        unit += if (n == 4) 2 else 1;
        i += n;
    }
    if (cur != none and unit > run_start) set(m, st, cur, run_start, unit);
}

fn set(m: cf.CFAttributedStringRef, st: *Stack, e: u8, a: cf.CFIndex, b: cf.CFIndex) void {
    const ref = st.entryRef(e) orelse return;
    CFAttributedStringSetAttribute(m, .{ .location = a, .length = b - a }, cf.kCTFontAttributeName, ref);
}

fn allPrimary(gpa: std.mem.Allocator, st: *Stack, s: []const u8) bool {
    if (st.entries.len == 1 and st.entries[0].ranges.len == 0) return true;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] < 0x80) {
            const e = st.pick(gpa, s[i]);
            if (e != st.primary and e != none) return false;
            i += 1;
            continue;
        }
        const want = utf8.seqLen(s[i]);
        const n = @min(want, s.len - i);
        const cp: u21 = if (n == want) std.unicode.utf8Decode(s[i .. i + n]) catch 0xfffd else 0xfffd;
        if (!joins(cp)) {
            const e = st.pick(gpa, cp);
            if (e != st.primary and e != none) return false;
        }
        i += n;
    }
    return true;
}

/// `s` as an attributed string in a style's fonts; release with CFRelease.
pub fn attributed(gpa: std.mem.Allocator, st: *Stack, s: []const u8, ligatures: bool) cf.CFAttributedStringRef {
    if (ligatures and allPrimary(gpa, st, s)) {
        const str = cf.string(s);
        defer cf.CFRelease(str);
        return cf.CFAttributedStringCreate(null, str, st.ensurePrimAttrs()).?;
    }
    const prim = st.primaryRef();
    const m = CFAttributedStringCreateMutable(null, 0) orelse return cf.attributed(s, prim);
    const str = cf.string(s);
    defer cf.CFRelease(str);
    CFAttributedStringBeginEditing(m);
    CFAttributedStringReplaceString(m, .{ .location = 0, .length = 0 }, str);
    const total = cf.CFStringGetLength(str);
    CFAttributedStringSetAttribute(m, .{ .location = 0, .length = total }, cf.kCTFontAttributeName, prim);
    CFAttributedStringSetAttribute(m, .{ .location = 0, .length = total }, cf.kCTForegroundColorFromContextAttributeName, cf.kCFBooleanTrue);
    applyRuns(gpa, m, st, s, 0, s.len);
    if (!ligatures) noLigatures(m, total);
    CFAttributedStringEndEditing(m);
    return m;
}

/// Only the ligatures a script can't do without (`kCTLigatureAttributeName` 0).
fn noLigatures(m: cf.CFAttributedStringRef, total: cf.CFIndex) void {
    const zero: i32 = 0;
    const num = CFNumberCreate(null, number_i32, &zero) orelse return;
    defer cf.CFRelease(num);
    CFAttributedStringSetAttribute(m, .{ .location = 0, .length = total }, kCTLigatureAttributeName, num);
}

/// The primary font's family name, in `buf`.
pub fn familyName(ref: cf.CTFontRef, buf: []u8) []const u8 {
    const name = CTFontCopyFamilyName(ref) orelse return "";
    defer cf.CFRelease(name);
    if (!CFStringGetCString(name, buf.ptr, @intCast(buf.len), cf.utf8_encoding)) return "";
    return std.mem.sliceTo(buf, 0);
}
