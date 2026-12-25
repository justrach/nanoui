//! Data shared by the shapers. All byte offsets in a glyph are relative
//! to the start of its line, even in a styled or wrapped paragraph.
const std = @import("std");

pub const Glyph = struct {
    // A spacing-only glyph (such as Pango's empty tab) has no atlas entry.
    pub const no_font = 0xffff;
    font: u16,
    glyph: u16,
    x: f32,
    y: f32,
    index: u32 = 0,
    cluster_end: u32 = 0,
    // Movement of the pen, independent of drawing offsets.
    advance: f32 = 0,
    rtl: bool = false,
    // Byte length of a cluster drawn by the host when no font has it.
    host: u16 = 0,
    color: bool = false,
    native: if (@import("builtin").os.tag == .windows) bool else void = if (@import("builtin").os.tag == .windows) false else {},
};

/// A backend can keep precise insertion points and the original wrapped
/// lines. No layout pointer is needed on hosts without native geometry.
pub fn Data(comptime Geometry: type) type {
    return struct {
        pub const Layout = struct {
            width: f32,
            glyphs: []const Glyph,
            geometry: if (Geometry == void) void else ?*const Geometry = if (Geometry == void) {} else null,

            pub fn deinit(l: Layout, gpa: std.mem.Allocator) void {
                gpa.free(l.glyphs);
                if (Geometry != void) if (l.geometry) |n| n.release(gpa);
            }
        };

        pub const Line = struct {
            start: usize,
            end: usize,
            width: f32,
            shaped: if (Geometry == void) void else ?*const Layout = if (Geometry == void) {} else null,

            pub fn deinit(l: Line, gpa: std.mem.Allocator) void {
                if (Geometry != void) if (l.shaped) |sh| {
                    // Native geometry embeds its layout. A fallback row owns
                    // a standalone layout instead.
                    const standalone = sh.geometry == null;
                    sh.deinit(gpa);
                    if (standalone) gpa.destroy(sh);
                };
            }
        };
    };
}

/// Walk one visual run in reverse logical order. Repeated indices share
/// a cluster. Reordered marks in CoreText can break monotonicity.
pub fn finishRun(glyphs: []Glyph, end: u32, rtl: bool) void {
    var next = end;
    var prev = end;
    for (0..glyphs.len) |i| {
        const g = &glyphs[if (rtl) i else glyphs.len - 1 - i];
        if (g.index > prev) return reordered(glyphs, end, rtl);
        if (g.index < prev) next = prev;
        g.cluster_end = next;
        g.rtl = rtl;
        prev = g.index;
    }
}

fn reordered(glyphs: []Glyph, end: u32, rtl: bool) void {
    for (glyphs) |*g| {
        g.rtl = rtl;
        g.cluster_end = end;
        for (glyphs) |other| {
            if (other.index > g.index) g.cluster_end = @min(g.cluster_end, other.index);
        }
    }
}

test "cluster ranges follow logical bytes despite direction, marks and blank advances" {
    const t = std.testing;
    const base: Glyph = .{ .font = 0, .glyph = 1, .x = 0, .y = 0 };
    var run: [4]Glyph = @splat(base);
    run[0].font = Glyph.no_font;
    run[0].advance = 24;
    for (&run, [_]u32{ 6, 4, 4, 0 }) |*g, index| g.index = index;
    finishRun(&run, 7, true);
    for (run, [_]u32{ 7, 6, 6, 4 }) |g, end| {
        try t.expectEqual(end, g.cluster_end);
        try t.expect(g.rtl);
    }
    try t.expectEqual(@as(f32, 24), run[0].advance);
    for (&run, [_]u32{ 0, 3, 1, 3 }) |*g, index| g.index = index;
    finishRun(&run, 6, false);
    for (run, [_]u32{ 1, 6, 3, 6 }) |g, end| try t.expectEqual(end, g.cluster_end);
}
