//! The caption glyphs and colours shared by Kit and the buttons over WebView2.
const types = @import("../ui/types.zig");
const Color = types.Color;

pub const glyph_points: f32 = 10;
const Colors = struct { background: Color, foreground: Color };

/// Which of the four glyphs a button shows.
pub const Glyph = enum {
    minimize,
    maximize,
    restore,
    close,

    pub fn icon(g: Glyph) []const u8 {
        return switch (g) {
            .minimize => "minus",
            .maximize => "square",
            .restore => "square.on.square",
            .close => "xmark",
        };
    }

    /// The size to ask the atlas for so the glyph is ten points across. It
    /// draws on a 24-unit grid at `size * 1.2`, and each glyph fills a
    /// different part of that grid (`icons.zig`).
    pub fn size(g: Glyph) f32 {
        return glyph_points * 24 / (g.units() * 1.2);
    }

    /// How much of the 24-unit grid the glyph spans, and where.
    pub fn units(g: Glyph) f32 {
        return switch (g) {
            .minimize, .maximize => 14, // x and y 5..19
            .restore => 16, // x 5..18.5, y 3..19.5
            .close => 12, // x and y 6..18
        };
    }

    /// The weight that evens the glyphs' strokes out. The atlas draws a stroke
    /// `1.6 + 0.35 * weight` grid units wide, and a smaller glyph's grid is
    /// scaled up more, so its stroke would come out thicker: this asks for the
    /// heavier bucket when that would pull it back towards the others. Two
    /// buckets cannot be exact — the three land within about a fifth of a
    /// point of each other.
    pub fn weight(g: Glyph) types.Weight {
        const target: f32 = 1.6 * (g.units() / 14);
        const n = (target - 1.6) / 0.35;
        return if (n <= 0.05) .regular else .medium;
    }

    pub fn colors(g: Glyph, text: Color, hover: f32, press: f32) Colors {
        if (g == .close) return .{
            .background = Color.hex(0xc42b1c).mix(.black, press * 0.12).alpha(hover),
            .foreground = text.mix(.white, hover),
        };
        return .{
            .background = text.alpha((0.06 + 0.04 * press) * hover),
            .foreground = text,
        };
    }
};
