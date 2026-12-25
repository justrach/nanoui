//! Style keys, 4-entry MRU lookup cache, and printable-ASCII shaping for CoreText.
//! Tables are shared by run-font id, while each style keeps its own lookup.
const std = @import("std");
const types = @import("types.zig");
const shaper = @import("shaper.zig");
const text_mac = @import("text_mac.zig");
const TextSystem = text_mac.TextSystem;
const Layout = text_mac.Layout;
const Glyph = text_mac.Glyph;

pub const FontKey = struct { size_bits: u32, weight: types.Weight, mono: bool, italic: bool, system: bool, tabular: bool, rounded: bool, serif: bool, has_at: bool, family: u64, css_weight: u16, stretch: u16 };

pub const FastEntry = struct {
    valid: bool = false,
    has_family: bool = false,
    family_len: u8 = 0,
    family_buf: [64]u8 = undefined,
    size_bits: u32 = 0,
    flags: u16 = 0,
    css_weight: u16 = 0,
    stretch: u16 = 0,
    table: ?*shaper.Table = null,
};

pub const FastCache = struct {
    entries: [4]FastEntry = @splat(.{}),
    next: u2 = 0,
};

comptime {
    std.debug.assert(@typeInfo(types.Weight).@"enum".field_names.len <= 16);
}

inline fn styleFlags(style: types.TextStyle) u16 {
    return @as(u16, @backingInt(style.weight)) |
        (@as(u16, @intFromBool(style.mono)) << 4) |
        (@as(u16, @intFromBool(style.italic)) << 5) |
        (@as(u16, @intFromBool(style.system_font)) << 6) |
        (@as(u16, @intFromBool(style.rounded and !style.mono)) << 7) |
        (@as(u16, @intFromBool(style.serif and !style.mono)) << 8);
}

pub fn fontKey(style: types.TextStyle) FontKey {
    return .{
        .size_bits = @bitCast(style.size),
        .weight = style.weight,
        .mono = style.mono,
        .italic = style.italic,
        .system = style.system_font,
        .tabular = style.tabular,
        .rounded = style.rounded and !style.mono,
        .serif = style.serif and !style.mono,
        .has_at = if (style.family) |f| std.mem.indexOfScalar(u8, f, '@') != null else false,
        .family = if (style.family) |f| std.hash.Wyhash.hash(0x66, f) else 0,
        .css_weight = style.css_weight,
        .stretch = style.stretch,
    };
}

pub fn tableOf(self: *TextSystem, style: types.TextStyle) ?*shaper.Table {
    const fk = fontKey(style);
    if (self.tables.get(fk)) |t| return t;
    const fid = self.fontId(self.font(style).ref);
    const gop = self.font_tables.getOrPut(self.gpa, fid) catch return null;
    if (!gop.found_existing) {
        const t = self.gpa.create(shaper.Table) catch {
            _ = self.font_tables.remove(fid);
            return null;
        };
        t.* = .{ .font = self.run_fonts.items[fid].ref };
        gop.value_ptr.* = t;
    }
    self.tables.put(self.gpa, fk, gop.value_ptr.*) catch {};
    return gop.value_ptr.*;
}

/// Resolves the printable-ASCII table through a 4-entry MRU cache before falling back
/// to `stackOf` / `FontKey` hashing. Copies `style.family` by value so caller arenas
/// cannot dangle across incremental or full restyles.
pub fn fastTable(self: *TextSystem, style: types.TextStyle) ?*shaper.Table {
    if (style.tabular or !style.ligatures) return null;
    const fam = style.family orelse "";
    const has_family = style.family != null;
    if (fam.len > 64) {
        const fast = if (self.stackOf(style)) |st| st.fast else true;
        return if (fast) tableOf(self, style) else null;
    }
    const size_bits: u32 = @bitCast(style.size);
    const flags = styleFlags(style);
    for (&self.fast_cache.entries) |*e| {
        if (!e.valid or e.has_family != has_family) continue;
        if (e.size_bits == size_bits and e.flags == flags and e.css_weight == style.css_weight and e.stretch == style.stretch and
            (!has_family or (e.family_len == fam.len and std.mem.eql(u8, e.family_buf[0..e.family_len], fam))))
        {
            return e.table;
        }
    }
    // A style naming no family may still have a stack: the theme's (`stackOf`).
    const fast = if (self.stackOf(style)) |st| st.fast else true;
    const tbl = if (fast) tableOf(self, style) else null;
    const slot = &self.fast_cache.entries[self.fast_cache.next];
    slot.* = .{
        .valid = true,
        .has_family = has_family,
        .family_len = @intCast(fam.len),
        .size_bits = size_bits,
        .flags = flags,
        .css_weight = style.css_weight,
        .stretch = style.stretch,
        .table = tbl,
    };
    if (fam.len > 0) @memcpy(slot.family_buf[0..fam.len], fam);
    self.fast_cache.next +%= 1;
    return tbl;
}

/// Printable ASCII through the cached tables, null if it needs CoreText.
pub fn shapeFast(self: *TextSystem, s: []const u8, style: types.TextStyle) !?Layout {
    const t = tableOf(self, style) orelse return null;
    var gs: [256]u16 = undefined;
    var advances: [256]f32 = undefined;
    var xs: [256]f32 = undefined;
    var w: f32 = 0;
    if (!t.layout(self.gpa, s, gs[0..s.len], xs[0..s.len], &advances, &w)) return null;
    const fid = self.fontId(@ptrCast(t.run_font orelse return null));
    const glyphs = try self.gpa.alloc(Glyph, s.len);
    for (glyphs, gs[0..s.len], xs[0..s.len], 0..) |*g, id, x, i| g.* = .{ .font = fid, .glyph = id, .x = x, .y = 0, .index = @intCast(i), .cluster_end = @intCast(i + 1), .advance = advances[i] };
    return .{ .width = w, .glyphs = glyphs };
}

/// The width of `s` on one line, fast-pathing printable ASCII via `FastCache`;
/// else the shaped line's (`TextSystem.layout`), as the fast path matches it.
pub fn width(self: *TextSystem, s: []const u8, style: types.TextStyle) f32 {
    if (s.len == 0) return 0;
    if (s.len <= 256) if (fastTable(self, style)) |t| {
        var w: f32 = 0;
        if (t.width(self.gpa, s, &w)) return if (style.tracking != 0) w + style.tracking * @as(f32, @floatFromInt(s.len)) else w;
    };
    if (self.cached(TextSystem.key(s, style, 1))) |l| return l.width;
    return self.layout(s, style).width;
}

pub fn spaceKernAscii(self: *TextSystem, s: types.TextStyle, a: u8, b: u8) ?f32 {
    const t = fastTable(self, s) orelse return null;
    return t.spaceKern(self.gpa, a, b);
}
