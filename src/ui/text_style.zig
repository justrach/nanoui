//! Text styling and line layout options.
const types = @import("types.zig");
const Color = types.Color;
const Weight = types.Weight;

/// Bytes [start, end) of a text drawn their own way: a color (ANSI
/// output, syntax), and for rich text a weight, italics, the monospaced
/// font (inline code), a background, an underline or a line through.
pub const Span = struct {
    start: u32,
    end: u32,
    color: ?Color = null,
    weight: ?Weight = null,
    /// A family list for this span (`TextStyle.family`).
    family: ?[]const u8 = null,
    italic: bool = false,
    mono: bool = false,
    background: ?Color = null,
    underline: bool = false,
    strike: bool = false,

    /// Whether it changes the font, so the text is shaped with its runs.
    pub fn styled(s: Span) bool {
        return s.weight != null or s.family != null or s.italic or s.mono;
    }
};

/// How text breaks into lines (`TextSystem.wrap_rule`).
pub const WrapRule = enum {
    /// Where the platform's typesetter suggests (CoreText on Apple systems).
    typesetter,
    /// A paragraph's glyph positions, breaking before the overflowing word
    /// or glyph, as GPUI's `LineLayout::compute_wrap_boundaries` does.
    glyph_positions,
};

/// What is centered within a line's extra height (`TextSystem.baseline_rule`).
pub const BaselineRule = enum {
    /// The font's line: ascent, descent and leading, rounded up.
    font_line,
    /// Ascent and descent alone, as GPUI and CSS place the glyphs.
    glyph_box,
};

/// How glyph origins land on device pixels (`TextSystem.glyph_snap`).
pub const GlyphSnap = enum {
    /// Baseline to the nearest pixel, x down to a quarter pixel.
    nearest,
    /// Both to nearest (quarters across), with ties toward zero, as GPUI.
    half_toward_zero,
};

/// A span's background relative to its line's box: horizontal padding,
/// vertical inset from the line's edges, and corner radius, in points.
pub const SpanBox = struct {
    pad_x: f32,
    inset_y: f32,
    radius: f32,
};

pub const TextAlign = enum { start, center, end };

pub const TextStyle = struct {
    size: f32 = 14,
    weight: Weight = .regular,
    color: ?Color = null,
    /// Break lines to fit the width the parent gives.
    wrap: bool = false,
    /// Horizontal alignment of each wrapped line within the text box.
    text_align: TextAlign = .start,
    mono: bool = false,
    italic: bool = false,
    /// Use the system's proportional font, not the theme's (tooltips).
    /// Monospaced text still uses the theme's monospaced family.
    system_font: bool = false,
    /// Line height as a multiple of the font's (1.5 for airy prose).
    leading: f32 = 1,
    /// Line height in points (CSS's `line-height: 22px`), taking the place
    /// of `leading` when above 0; the extra room goes half above, half below.
    line_height: f32 = 0,
    /// Inline code's size (`Span.mono`) over the text's: smaller, as the
    /// monospaced font looks larger at the same size; 1 keeps it.
    mono_scale: f32 = 0.9,
    /// A span background's padding, inset and radius relative to its line.
    /// Null keeps the default background fitted to the font's glyph box.
    span_box: ?SpanBox = null,
    /// A line longer than its box (text that doesn't wrap): cut before an
    /// ellipsis, faded toward its end, or shortened through its middle.
    truncate: Truncate = .none,
    fade_width: f32 = 24,
    /// Glyphs fade out toward the box's right edge.
    fade: ?Fade = null,
    /// Wrapped text keeps at most this many lines (0: all of them), the
    /// last ending in "…" when text was dropped.
    max_lines: u8 = 0,
    /// Digits all as wide (monospaced numbers): counters, clocks, sizes.
    tabular: bool = false,
    /// Points added after each character (letter spacing).
    tracking: f32 = 0,
    /// The system face's rounded design (SF Rounded); others keep their own.
    rounded: bool = false,
    /// The system face's serif design (New York on Apple systems); others
    /// keep their own.
    serif: bool = false,
    /// The fonts to draw this text in, by family, comma separated: each
    /// character in the first that has it (fonts brought with
    /// `ui.registerFontFace` honouring their ranges), then the system's
    /// fallback. `system-ui`, `ui-monospace`, `ui-serif` and `ui-rounded` name
    /// the system's own. Names not found are skipped; none found, or null, is
    /// the theme's font. Compared by contents; it needs to live as long as the
    /// style does.
    family: ?[]const u8 = null,
    /// A weight on CSS's scale (1 to 1000) in place of `weight` when above 0:
    /// nearest face, or the exact one on a variable font.
    css_weight: u16 = 0,
    /// A width as CSS's `font-stretch` percentage, where a face of it exists.
    stretch: u16 = 100,
    /// Standard ligatures (`fi`); CSS turns them off when letters are spaced.
    ligatures: bool = true,

    /// The weight asked for, on CSS's scale.
    pub fn weightValue(s: TextStyle) u16 {
        return if (s.css_weight != 0) s.css_weight else s.weight.css();
    }

    /// Cut to one line that fits, at its end or in its middle.
    pub fn cuts(s: TextStyle) bool {
        return s.truncate == .ellipsis or s.truncate == .middle;
    }
};

pub const Truncate = enum { none, ellipsis, middle, fade };

/// Glyphs within `clear` points of the box's right edge are transparent;
/// they reach full opacity `ramp` points further left.
pub const Fade = struct {
    clear: f32,
    ramp: f32,
};
