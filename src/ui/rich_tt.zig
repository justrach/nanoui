//! Rich text where nanoui shapes it itself: a paragraph cut where its
//! spans change the font (bold, italics, inline code), each piece shaped in
//! its own style from where the last ended, cached as plain text is.
const std = @import("std");
const types = @import("types.zig");
const spans_mod = @import("spans.zig");
const text = @import("text_system.zig");

pub const mono_scale = spans_mod.mono_scale;
pub const styled = spans_mod.styled;
pub const spanStyle = spans_mod.spanStyle;
pub const spansHash = spans_mod.spansHash;

fn sameFont(a: types.TextStyle, b: types.TextStyle) bool {
    if ((a.family == null) != (b.family == null)) return false;
    if (a.family) |f| if (!std.mem.eql(u8, f, b.family.?)) return false;
    return a.size == b.size and a.weight == b.weight and a.css_weight == b.css_weight and a.stretch == b.stretch and a.mono == b.mono and a.italic == b.italic;
}

/// `s` shaped on one line, with the spans of the paragraph it starts at
/// byte `offset` of.
pub fn layout(engine: *@import("text_tt.zig").Engine, ts: *text.TextSystem, k: u64, s: []const u8, base: types.TextStyle, spans: []const types.Span, offset: usize) text.Layout {
    var glyphs: std.ArrayList(text.Glyph) = .empty;
    var x: f32 = 0;
    var start: usize = 0;
    while (start < s.len) {
        const run = spans_mod.runAt(base, spans, offset, start, s.len);
        const st = run.style;
        var end = run.end;
        while (end < s.len) {
            const next = spans_mod.runAt(base, spans, offset, end, s.len);
            if (!sameFont(next.style, st)) break;
            end = next.end;
        }
        x = engine.shapeInto(ts, &glyphs, s[start..end], st, x, start) catch break;
        start = end;
    }
    const owned = glyphs.toOwnedSlice(ts.gpa) catch {
        glyphs.deinit(ts.gpa);
        return .{ .width = x, .glyphs = &.{} };
    };
    return ts.keep(k, .{ .width = x, .glyphs = owned });
}
