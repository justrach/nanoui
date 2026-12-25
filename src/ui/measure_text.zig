//! The size layout gives a text or a symbol, from the code layout uses
//! (`layout.measure`), and public (`ui.measureText`, `ui.measureIcon`):
//! for a widget that sizes a box before the frame is laid out.
const std = @import("std");
const types = @import("types.zig");
const Context = @import("context.zig").Context;
const icon_set = @import("icon_set.zig");
const text = @import("text.zig");
const rich = text.rich;

/// A text box as layout sizes it: its size, its wrapped lines (none for
/// one line), and the height of one.
pub const Laid = struct {
    size: types.Size,
    lines: []const text.Line,
    line_height: f32,
};

/// `str` in `style` as layout sizes its box: one line, its width rounded
/// up; or with `style.wrap`, wrapped at `width`, at most `max_lines`.
/// Rounded to the device pixel when text snaps to pixels, else to the
/// point. `spans` style parts of it (`ui.richText`).
pub fn laid(c: *Context, str: []const u8, style: types.TextStyle, spans: []const types.Span, width: f32, saved: ?text.Layout) Laid {
    if (!c.text_warmed) {
        text.warmCaches(c.text);
        c.text_warmed = true;
    }
    const snap = c.pixel_snap and c.pixel_snap_text;
    const lh = c.text.lineHeight(style);
    if (style.wrap) {
        var lines = c.text.wrapAttributed(str, style, spans, width);
        // At most `max_lines`; `arrange` ends the last in "…" (`text.fitLines`).
        if (style.max_lines > 0 and lines.len > style.max_lines) lines = lines[0..style.max_lines];
        var size: types.Size = .{};
        for (lines) |l| size.w = @max(size.w, l.width);
        size.h = lh * @as(f32, @floatFromInt(lines.len));
        if (snap) size = .{ .w = ceilDevice(size.w, c.scale), .h = ceilDevice(size.h, c.scale) };
        return .{ .size = size, .lines = lines, .line_height = lh };
    }
    const w = if (saved) |lay| lay.width else if (rich.styled(spans)) rich.layout(c.text, str, style, spans, 0).width else c.text.width(str, style);
    return .{
        .size = .{ .w = if (snap) ceilDevice(w, c.scale) else @ceil(w), .h = if (snap) ceilDevice(lh, c.scale) else lh },
        .lines = &.{},
        .line_height = lh,
    };
}

/// The symbol `name` as layout sizes its box: its bounds and their
/// padding, or a square of `size` when there is no such symbol.
pub fn icon(c: *Context, name: []const u8, size: f32, weight: types.Weight) types.Size {
    const sp = icon_set.sprite(&c.text.atlas, name, size, @backingInt(weight)) orelse return .{ .w = size, .h = size };
    return .{ .w = sp.w + 2 * sp.x, .h = sp.h + 2 * sp.y };
}

/// `v` rounded up to the device pixel at `scale`.
pub fn ceilDevice(v: f32, scale: f32) f32 {
    return @ceil(@max(v, 0) * scale - 0.001) / scale;
}

/// What `measureText` gives.
pub const TextSize = struct {
    /// The width a text box in the style asks for (wrapped, its widest
    /// line's: a wrapping box takes the room it is given), and its height,
    /// as layout measures them.
    w: f32,
    h: f32,
    /// How many lines: 1 for a text that doesn't wrap.
    lines: usize,
    /// The height of one line, unrounded.
    line_height: f32,
};

/// The box `ui.text` takes for `str` in `style`, as layout sizes it: one
/// line, or with `style.wrap`, wrapped at `max_width` (null: only at its
/// newlines), at most `max_lines`. In a frame, as the view is built: the
/// lines are the frame's.
pub fn measureText(c: *Context, str: []const u8, style: types.TextStyle, max_width: ?f32) TextSize {
    const m = laid(c, str, style, &.{}, max_width orelse std.math.inf(f32), null);
    return .{ .w = m.size.w, .h = m.size.h, .lines = if (style.wrap) m.lines.len else 1, .line_height = m.line_height };
}

/// The box `ui.icon` takes for the symbol `name` at `size` and `weight`,
/// without a `frame`: a square of `size` when there is no such symbol.
pub fn measureIcon(c: *Context, name: []const u8, size: f32, weight: types.Weight) types.Size {
    return icon(c, name, size, weight);
}
