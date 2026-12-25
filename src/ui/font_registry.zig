//! Fonts an app brings. `ui.registerFont`: a TrueType or OpenType file's bytes,
//! kept by the app, found by family name like an installed font. On macOS and
//! iOS CoreText registers them for the process; where nanoui reads fonts itself,
//! its font database adds them before the system's.
//!
//! `ui.registerFontFace`: a face from any bytes (WOFF and WOFF2 too) under a
//! family name of the app's choosing, with the weights, style, width and
//! characters it is for, as CSS's `@font-face` describes one. Nothing is
//! visible to other programs, and a family can be taken away again. Faces of
//! a family are chosen as CSS's font matching does (`best`), so a family split
//! into files by range works.
const std = @import("std");

const portable = @import("text.zig").portable;
const sfnt = @import("tt/sfnt.zig");

const State = struct {
    fonts: [64][]const u8 = @splat(""),
    count: usize = 0,
    /// The faces brought so far.
    faces: std.ArrayList(*Face) = .empty,
    faces_gpa: ?std.mem.Allocator = null,
    serial: u64 = 0,
    generation: u64 = 0,
    unscoped_generation: u64 = 0,
    only_scoped_at: bool = true,
    decoded_cache: [32]DecodedEntry = @splat(.{}),
    decoded_hand: usize = 0,
};
/// Touched on the main thread only. An app brings fonts, and the runtime
/// library's windows draw with them: one registry for both.
const state = @import("../rt_state.zig").Shared(State, "fonts", .{}).get;

/// Registers the font file `bytes` (kept by the caller: an `@embedFile`).
/// False if it can't be read or too many are registered. Register fonts
/// before the windows that use them.
pub fn register(bytes: []const u8) bool {
    const s = state();
    if (s.count == s.fonts.len) return false;
    if (portable) {
        sfnt.validate(bytes) catch return false;
    } else if (!@import("fonts.zig").registerData(bytes)) return false;
    s.fonts[s.count] = bytes;
    s.count += 1;
    s.unscoped_generation += 1;
    return true;
}

pub fn registeredFaces() []const *Face {
    return state().faces.items;
}

pub fn registered() []const []const u8 {
    const s = state();
    return s.fonts[0..s.count];
}

/// What `registerFontFace` is told of a face.
pub const FaceOptions = struct {
    /// The name `TextStyle.family` finds it by. Case doesn't matter.
    family: []const u8,
    /// A TrueType, OpenType, WOFF or WOFF2 file: copied, and decoded. Empty
    /// when `local` names an installed font instead.
    bytes: []const u8 = "",
    /// An installed font by its full or PostScript name (CSS's `local()`).
    local: ?[]const u8 = null,
    /// The weights it serves, on CSS's scale: a range on a variable font.
    weight: [2]u16 = .{ 400, 400 },
    italic: bool = false,
    /// The widths it serves, as `font-stretch` percentages.
    stretch: [2]u16 = .{ 100, 100 },
    /// The characters it serves, inclusive ranges; empty is all of them.
    ranges: []const [2]u21 = &.{},
    /// Nothing to draw with yet: the face counts when one is chosen, as CSS has it,
    /// and text goes to the next family until `fillFace` gives it its file.
    pending: bool = false,
    /// Among faces alike in the rest, higher is looked in first. A file can
    /// arrive long after a rule written later: this says which rule it was.
    order: u32 = 0,
};

pub const Face = struct {
    family: []const u8,
    /// The sfnt; empty for a local one.
    bytes: []const u8 = "",
    local: ?[]const u8 = null,
    weight: [2]u16,
    italic: bool,
    stretch: [2]u16,
    ranges: []const [2]u21,
    order: u32 = 0,
    /// Made in this order, per the registry: the later wins among equal orders.
    serial: u64,
    gpa: std.mem.Allocator,
    /// The text system's handle for it, where it has one (a font descriptor).
    native: ?*anyopaque = null,
    /// True when the sfnt carries AAT state tables or unshielded 3+-glyph ligatures.
    complex_ascii: bool = false,

    pub fn covers(f: *const Face, cp: u21) bool {
        return rangesCover(f.ranges, cp);
    }
};

pub fn rangesCover(ranges: []const [2]u21, cp: u21) bool {
    if (ranges.len == 0) return true;
    for (ranges) |r| if (cp >= r[0] and cp <= r[1]) return true;
    return false;
}

pub fn rangesCoverPrintableAscii(ranges: []const [2]u21) bool {
    if (ranges.len == 0) return true;
    var cp: u21 = 0x20;
    while (cp < 0x7f) : (cp += 1) if (!rangesCover(ranges, cp)) return false;
    return true;
}

pub const RegisterError = sfnt.Error;

/// Bumped when faces come or go: text systems drop what they shaped.
pub fn generation() u64 {
    return state().generation;
}

/// Bumped when unscoped fonts (`register` or non-`@` `registerFace`) change.
pub fn unscopedGeneration() u64 {
    return state().unscoped_generation;
}

/// True while every registered `@font-face` family contains `'@'` (page-scoped web fonts).
pub fn onlyScopedAt() bool {
    return state().only_scoped_at;
}

const DecodedEntry = struct {
    h1: u64 = 0,
    h2: u64 = 0,
    raw_len: usize = 0,
    sfnt: []u8 = &.{},
    native: ?*anyopaque = null,
    complex_ascii: bool = false,
};

const DecodedResult = struct {
    bytes: []const u8,
    native: ?*anyopaque,
    complex_ascii: bool,
};

fn decodeCached(gpa: std.mem.Allocator, raw: []const u8) RegisterError!DecodedResult {
    const h1 = std.hash.Wyhash.hash(0, raw);
    const h2 = std.hash.Wyhash.hash(0x9e3779b97f4a7c15, raw);
    const s = state();
    for (s.decoded_cache) |e| {
        if (e.raw_len == raw.len and e.h1 == h1 and e.h2 == h2 and e.sfnt.len > 0) {
            const bytes = try gpa.dupe(u8, e.sfnt);
            const native: ?*anyopaque = if (!portable) (if (e.native) |n| @import("text_stack_mac.zig").retain(n) else null) else null;
            return .{ .bytes = bytes, .native = native, .complex_ascii = e.complex_ascii };
        }
    }
    const bytes = try sfnt.decode(gpa, raw);
    errdefer gpa.free(bytes);
    var native: ?*anyopaque = null;
    if (!portable) {
        native = @import("text_stack_mac.zig").describe(bytes) orelse return error.Unsupported;
    }
    errdefer if (!portable) if (native) |n| @import("text_stack_mac.zig").forget(n);
    const complex_ascii = sfnt.hasUnshieldedMultiLigature(bytes);
    if (std.heap.page_allocator.dupe(u8, bytes)) |cached_bytes| {
        const slot = &s.decoded_cache[s.decoded_hand];
        s.decoded_hand = (s.decoded_hand + 1) & 31;
        if (slot.sfnt.len > 0) std.heap.page_allocator.free(slot.sfnt);
        if (!portable) if (slot.native) |n| @import("text_stack_mac.zig").forget(n);
        slot.* = .{
            .h1 = h1,
            .h2 = h2,
            .raw_len = raw.len,
            .sfnt = cached_bytes,
            .native = if (!portable) (if (native) |n| @import("text_stack_mac.zig").retain(n) else null) else null,
            .complex_ascii = complex_ascii,
        };
    } else |_| {}
    return .{ .bytes = bytes, .native = native, .complex_ascii = complex_ascii };
}

/// Frees any decoded web font bytes and native font descriptors retained in the cache.
pub fn clearDecodedCache() void {
    const s = state();
    for (&s.decoded_cache) |*slot| {
        if (slot.sfnt.len > 0) std.heap.page_allocator.free(slot.sfnt);
        if (!portable) if (slot.native) |n| @import("text_stack_mac.zig").forget(n);
        slot.* = .{};
    }
    s.decoded_hand = 0;
}

/// Adds a face (`FaceOptions`). The bytes need not outlive the call. `gpa` is
/// used until the family is unregistered.
pub fn registerFace(gpa: std.mem.Allocator, o: FaceOptions) RegisterError!void {
    if (o.family.len == 0) return error.NotAFont;
    const is_unscoped = std.mem.indexOfScalar(u8, o.family, '@') == null;
    const s = state();
    if (is_unscoped) s.only_scoped_at = false;
    const f = try gpa.create(Face);
    errdefer gpa.destroy(f);
    const family = try gpa.dupe(u8, o.family);
    errdefer gpa.free(family);
    const ranges = try gpa.dupe([2]u21, o.ranges);
    errdefer gpa.free(ranges);
    const local = if (o.local) |l| try gpa.dupe(u8, l) else null;
    errdefer if (local) |l| gpa.free(l);
    var bytes: []const u8 = "";
    var native: ?*anyopaque = null;
    var complex_ascii = false;
    if (o.bytes.len > 0) {
        const res = try decodeCached(gpa, o.bytes);
        bytes = res.bytes;
        native = res.native;
        complex_ascii = res.complex_ascii;
    } else if (local == null and !o.pending) {
        return error.NotAFont;
    }
    errdefer {
        if (!portable) if (native) |n| @import("text_stack_mac.zig").forget(n);
        if (bytes.len > 0) gpa.free(bytes);
    }
    s.serial += 1;
    f.* = .{
        .family = family,
        .bytes = bytes,
        .local = local,
        .weight = .{ @min(o.weight[0], o.weight[1]), @max(o.weight[0], o.weight[1]) },
        .italic = o.italic,
        .stretch = .{ @min(o.stretch[0], o.stretch[1]), @max(o.stretch[0], o.stretch[1]) },
        .ranges = ranges,
        .order = o.order,
        .serial = s.serial,
        .gpa = gpa,
        .native = native,
        .complex_ascii = complex_ascii,
    };
    const list_gpa = s.faces_gpa orelse gpa;
    s.faces_gpa = list_gpa;
    s.faces.append(list_gpa, f) catch |e| {
        release(f);
        return e;
    };
    s.generation += 1;
    if (is_unscoped) s.unscoped_generation += 1;
}

/// Gives a pending face of `family`, the one registered with `order`, its file or
/// the installed font it is.
pub fn fillFace(family: []const u8, order: u32, bytes: []const u8, local: ?[]const u8) RegisterError!void {
    const s = state();
    for (s.faces.items) |f| {
        if (f.order != order or f.bytes.len > 0 or f.local != null or !std.ascii.eqlIgnoreCase(f.family, family)) continue;
        if (local) |l| {
            f.local = try f.gpa.dupe(u8, l);
        } else {
            if (bytes.len == 0) return error.NotAFont;
            const res = try decodeCached(f.gpa, bytes);
            f.bytes = res.bytes;
            f.native = res.native;
            f.complex_ascii = res.complex_ascii;
        }
        s.generation += 1;
        if (std.mem.indexOfScalar(u8, f.family, '@') == null) s.unscoped_generation += 1;
        return;
    }
    return error.NotAFont;
}

fn release(f: *Face) void {
    if (!portable) if (f.native) |n| @import("text_stack_mac.zig").forget(n);
    const gpa = f.gpa;
    gpa.free(f.family);
    if (f.bytes.len > 0) gpa.free(f.bytes);
    if (f.local) |l| gpa.free(l);
    gpa.free(f.ranges);
    gpa.destroy(f);
}

/// Takes away the families whose names start with `prefix`.
pub fn unregisterFamilies(prefix: []const u8) void {
    const s = state();
    var kept: usize = 0;
    var gone = false;
    var gone_unscoped = false;
    for (s.faces.items) |f| {
        if (std.ascii.startsWithIgnoreCase(f.family, prefix)) {
            if (std.mem.indexOfScalar(u8, f.family, '@') == null) gone_unscoped = true;
            release(f);
            gone = true;
        } else {
            s.faces.items[kept] = f;
            kept += 1;
        }
    }
    s.faces.items.len = kept;
    if (gone) s.generation += 1;
    if (gone_unscoped) s.unscoped_generation += 1;
    if (kept == 0) if (s.faces_gpa) |g| {
        s.faces.deinit(g);
        s.faces = .empty;
        s.faces_gpa = null;
    };
}

pub fn hasFamily(name: []const u8) bool {
    for (state().faces.items) |f| if (std.ascii.eqlIgnoreCase(f.family, name)) return true;
    return false;
}

/// CSS's distance of a face's weights from the one asked for: 400 to 500 look
/// up to 500 first, then down, then up; lighter ones down first; heavier up.
fn weightDistance(have: [2]u16, want: u16) u32 {
    if (want >= have[0] and want <= have[1]) return 0;
    const up: u32 = if (have[0] > want) have[0] - want else 0;
    const down: u32 = if (have[1] < want) want - have[1] else 0;
    if (want >= 400 and want <= 500) {
        if (up > 0 and have[0] <= 500) return up;
        if (down > 0) return 1000 + down;
        return 2000 + up;
    }
    if (want < 400) return if (down > 0) down else 1000 + up;
    return if (up > 0) up else 1000 + down;
}

fn stretchDistance(have: [2]u16, want: u16) u32 {
    if (want >= have[0] and want <= have[1]) return 0;
    const up: u32 = if (have[0] > want) have[0] - want else 0;
    const down: u32 = if (have[1] < want) want - have[1] else 0;
    if (want <= 100) return if (down > 0) down else 1000 + up;
    return if (up > 0) up else 1000 + down;
}

/// How far a face's description is from a style: the lowest is what CSS's font
/// matching takes, width first, then style, then weight.
pub fn score(weight: [2]u16, italic: bool, stretch: [2]u16, want_weight: u16, want_italic: bool, want_stretch: u16) u64 {
    return (@as(u64, stretchDistance(stretch, want_stretch)) << 32) +
        (@as(u64, @intFromBool(italic != want_italic)) << 31) + weightDistance(weight, want_weight);
}

/// The faces of `family` CSS would draw this style in: those with the nearest
/// width, style and weight, whichever file holds the character, latest first.
/// Fills `out` and says how many.
pub fn best(family: []const u8, weight: u16, italic: bool, stretch: u16, out: []*const Face) usize {
    var top: ?*const Face = null;
    var top_score: u64 = std.math.maxInt(u64);
    const faces = state().faces.items;
    for (faces) |f| {
        if (!std.ascii.eqlIgnoreCase(f.family, family)) continue;
        const distance = score(f.weight, f.italic, f.stretch, weight, italic, stretch);
        if (distance < top_score) {
            top_score = distance;
            top = f;
        }
    }
    const t = top orelse return 0;
    var n: usize = 0;
    var i = faces.len;
    while (i > 0 and n < out.len) {
        i -= 1;
        const f = faces[i];
        if (!std.ascii.eqlIgnoreCase(f.family, family)) continue;
        if (f.italic != t.italic or !std.mem.eql(u16, &f.weight, &t.weight) or !std.mem.eql(u16, &f.stretch, &t.stretch)) continue;
        // By rule, the later first; faces of one rule by when they came.
        var at = n;
        while (at > 0 and out[at - 1].order < f.order) : (at -= 1) out[at] = out[at - 1];
        out[at] = f;
        n += 1;
    }
    return n;
}

test "a pending face is chosen by its description, and draws once it has a file" {
    const gpa = std.testing.allocator;
    const tf = @import("tt/testfont.zig");
    const bytes = try tf.build(gpa, .{ .family = "Pending" });
    defer gpa.free(bytes);
    defer unregisterFamilies("regpend-");
    try registerFace(gpa, .{ .family = "regpend-a", .bytes = bytes, .weight = .{ 700, 700 }, .order = 0 });
    try registerFace(gpa, .{ .family = "regpend-a", .pending = true, .weight = .{ 400, 400 }, .order = 1 });
    var out: [8]*const Face = undefined;
    try std.testing.expectEqual(@as(usize, 1), best("regpend-a", 400, false, 100, &out));
    try std.testing.expectEqual(@as(usize, 0), out[0].bytes.len);
    try fillFace("regpend-a", 1, bytes, null);
    _ = best("regpend-a", 400, false, 100, &out);
    try std.testing.expect(out[0].bytes.len > 0);
    try std.testing.expectError(error.NotAFont, fillFace("regpend-a", 1, bytes, null));
    try std.testing.expectError(error.NotAFont, fillFace("regpend-b", 0, bytes, null));
}

test "css's font matching picks the nearest weights and keeps a split family together" {
    const gpa = std.testing.allocator;
    const tf = @import("tt/testfont.zig");
    const bytes = try tf.build(gpa, .{ .family = "Reg Test" });
    defer gpa.free(bytes);
    defer unregisterFamilies("regtest-");
    try registerFace(gpa, .{ .family = "regtest-a", .bytes = bytes, .weight = .{ 400, 400 }, .ranges = &.{.{ 0, 0x7f }} });
    try registerFace(gpa, .{ .family = "regtest-a", .bytes = bytes, .weight = .{ 400, 400 }, .ranges = &.{.{ 0x400, 0x4ff }} });
    try registerFace(gpa, .{ .family = "regtest-a", .bytes = bytes, .weight = .{ 700, 700 } });
    try registerFace(gpa, .{ .family = "regtest-a", .bytes = bytes, .weight = .{ 300, 300 }, .italic = true });
    var out: [8]*const Face = undefined;
    // Two files of 400: the later first.
    const n = best("REGTEST-A", 400, false, 100, &out);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expect(out[0].covers(0x410) and !out[0].covers('a'));
    try std.testing.expect(out[1].covers('a'));
    try std.testing.expectEqual(@as(u16, 700), blk: {
        _ = best("regtest-a", 600, false, 100, &out);
        break :blk out[0].weight[0];
    });
    // 500 looks down to 400 before up to 700; style outranks weight.
    _ = best("regtest-a", 500, false, 100, &out);
    try std.testing.expectEqual(@as(u16, 400), out[0].weight[0]);
    _ = best("regtest-a", 900, true, 100, &out);
    try std.testing.expect(out[0].italic);
    try std.testing.expectEqual(@as(usize, 0), best("regtest-none", 400, false, 100, &out));
    // Variable: a range holds every weight in it.
    try std.testing.expectEqual(@as(u32, 0), weightDistance(.{ 100, 900 }, 450));
}
