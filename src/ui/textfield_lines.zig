//! A multiline text field's lines, as Harness's composer has them: the
//! text broken at its newlines and wrapped at the field's width, the caret
//! moved between them (up, down, a click), and the field drawn growing with
//! them up to its most lines, then scrolling inside.
const std = @import("std");
const types = @import("types.zig");
const utf8 = @import("utf8.zig");
const Context = @import("context.zig").Context;
const EditState = @import("context.zig").EditState;

/// The caret's bar: `width` points wide, `inset` points short of the line
/// box at its top and bottom, its corners rounded `radius`. A chat composer
/// draws a thicker rounded bar.
pub const Caret = struct {
    width: f32 = 1.5,
    inset: f32 = 0,
    radius: f32 = 0,
};

/// One line as drawn: bytes [start, end) shown, and the caret positions up
/// to `stop` (the next line's start, or the newline) belonging to it.
pub const Line = struct { start: usize, end: usize, stop: usize };

/// A byte index in the displayed text (one three-byte bullet per codepoint).
pub fn shownIndex(s: []const u8, password: bool, index: usize) usize {
    if (!password) return index;
    return (std.unicode.utf8CountCodepoints(s[0..index]) catch index) * 3;
}

/// `s` in lines no wider than `width`, in the frame's memory.
pub fn layout(c: *Context, s: []const u8, style: types.TextStyle, width: f32) []const Line {
    var out: std.ArrayList(Line) = .empty;
    var p: usize = 0;
    while (true) {
        const nl = std.mem.indexOfScalarPos(u8, s, p, '\n') orelse s.len;
        const wrapped = c.text.wrap(s[p..nl], style, width);
        for (wrapped, 0..) |l, k| {
            const stop = if (k + 1 < wrapped.len) p + wrapped[k + 1].start else nl;
            out.append(c.alloc(), .{ .start = p + l.start, .end = p + l.end, .stop = stop }) catch break;
        }
        if (wrapped.len == 0) out.append(c.alloc(), .{ .start = p, .end = p, .stop = nl }) catch {};
        if (nl == s.len) break;
        p = nl + 1;
    }
    return out.items;
}

/// A one-line field's text as its only line, from `origin`, for range
/// geometry (`FocusedText.lines`).
pub fn single(c: *Context, s: []const u8, origin: types.Point, lh: f32) ?@import("input.zig").TextLines {
    const one = c.alloc().dupe(Line, &.{.{ .start = 0, .end = s.len, .stop = s.len }}) catch return null;
    return .{ .lines = one, .origin = origin, .line_height = lh };
}

/// `style` with the color its text is drawn in, for text attributes.
pub fn drawn(style: types.TextStyle, color: types.Color) types.TextStyle {
    var out = style;
    out.color = color;
    return out;
}

/// The line the caret at byte `at` is drawn on: at a wrap, the next one.
pub fn lineOf(lines: []const Line, at: usize) usize {
    var lo: usize = 0;
    var hi = lines.len;
    while (lo + 1 < hi) {
        const mid = lo + (hi - lo) / 2;
        if (lines[mid].start <= at) lo = mid else hi = mid;
    }
    return lo;
}

/// First row whose bottom touches the view. Compare the same rounded
/// coordinates as drawing: dividing scroll by lh can skip an edge row.
pub fn firstVisible(count: usize, lh: f32, scroll: f32) usize {
    if (scroll <= lh) return 0;
    var lo: usize = 0;
    var hi = count;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const y = @as(f32, @floatFromInt(mid)) * lh;
        if (y + lh < scroll) lo = mid + 1 else hi = mid;
    }
    return lo;
}

test "caret lookup matches a scan at wraps, empty lines and beyond the end" {
    var lines: [129]Line = undefined;
    var start: usize = 0;
    for (&lines, 0..) |*l, i| {
        const end = start + i % 7;
        l.* = .{ .start = start, .end = end, .stop = end };
        start = end + i % 2;
    }
    for (0..start + 2) |at| {
        var expected: usize = 0;
        for (lines, 0..) |line, i| {
            if (line.start > at) break;
            expected = i;
        }
        try std.testing.expectEqual(expected, lineOf(&lines, at));
    }
}

test "first visible row matches a scan at fractional heights and scroll positions" {
    const count = 301;
    for ([_]f32{ 12, 17.3, 22.625 }) |lh| {
        for (0..count + 1) |row| {
            const top = @as(f32, @floatFromInt(row)) * lh;
            for ([_]f32{ top, top + 0.25, top + lh }) |scroll| {
                var expected: usize = 0;
                while (expected < count and @as(f32, @floatFromInt(expected)) * lh + lh < scroll) expected += 1;
                try std.testing.expectEqual(expected, firstVisible(count, lh, scroll));
            }
        }
    }
}

/// The caret's x in its line. A line's `end` leaves its trailing spaces out
/// (nothing of them is drawn), but the caret can sit among and after them, up
/// to `stop`: measure through them to it. Measured in the whole line, as it
/// is shaped and drawn: a prefix alone loses the kerning across the caret.
/// Every field and `access_range` place carets and range ends with this.
pub fn caretX(c: *Context, s: []const u8, style: types.TextStyle, l: Line, at: usize) f32 {
    const to = @min(@max(at, l.start), l.stop);
    return c.text.caretX(s[l.start..l.stop], style, to - l.start);
}

/// The byte nearest to `x` on line `l`.
pub fn indexAt(c: *Context, s: []const u8, style: types.TextStyle, l: Line, x: f32) usize {
    return l.start + c.text.indexAt(s[l.start..l.end], style, x);
}

/// Where the caret goes a line up (`dir` -1) or down (1), keeping its x;
/// before the first line, the text's start; past the last, its end.
pub fn vertical(c: *Context, s: []const u8, style: types.TextStyle, lines: []const Line, at: usize, dir: i2) usize {
    const k = lineOf(lines, at);
    const x = caretX(c, s, style, lines[k], at);
    if (dir < 0) return if (k == 0) 0 else indexAt(c, s, style, lines[k - 1], x);
    return if (k + 1 >= lines.len) s.len else indexAt(c, s, style, lines[k + 1], x);
}

/// The byte under a point of the field's content (scroll included).
pub fn indexAtPoint(c: *Context, s: []const u8, style: types.TextStyle, lines: []const Line, x: f32, y: f32, lh: f32, word: bool) usize {
    const row: usize = @intFromFloat(@max(0, @min(@as(f32, @floatFromInt(lines.len - 1)), @floor(y / lh))));
    const line = lines[row];
    return line.start + @import("textedit.zig").pointerIndex(c, s[line.start..line.end], style, x, word);
}

/// The selection's ends, for a field whose lines start at (x, y): the text's
/// own place on the screen, its scroll taken off.
pub fn ends(c: *Context, s: []const u8, style: types.TextStyle, lines: []const Line, lo: usize, hi: usize, x: f32, y: f32, lh: f32) [2]types.Rect {
    var out: [2]types.Rect = undefined;
    for ([2]usize{ lo, hi }, &out) |at, *r| {
        const k = lineOf(lines, at);
        r.* = .{ .x = x + caretX(c, s, style, lines[k], at), .y = y + @as(f32, @floatFromInt(k)) * lh, .w = 0, .h = lh };
    }
    return out;
}

/// The byte of a password's `n`th bullet.
pub fn byteOfCodepoint(s: []const u8, n: usize) usize {
    var i: usize = 0;
    var k: usize = 0;
    while (i < s.len and k < n) : (k += 1) i += utf8.seqLen(s[i]);
    return @min(i, s.len);
}

pub const Drawn = struct {
    /// The caret's place in the field's content, scrolled.
    caret: types.Point,
    line: usize,
    lines: usize,
};

/// Draws `s` in `lines` into the open field, a scrolling box (absolute
/// boxes from its content's corner, which layout moves by `e.scroll_y`,
/// over a spacer as tall as the lines): selection, text, composition and
/// caret. When `follow` (the caret moved, the text changed), scrolled to
/// keep the caret in view within `view_h`; else where the wheel left it,
/// or where a reveal request for box `id` asks (`Input.a11y_reveal`).
pub fn draw(c: *Context, id: u64, s: []const u8, e: *EditState, style: types.TextStyle, lines: []const Line, view_h: f32, focused: bool, follow: bool, block: bool, caret_shown: bool, placeholder: []const u8, placeholder_color: types.Color, suggestion: []const u8, caret: Caret, caret_color: types.Color, misspellings: []const @import("text_services.zig").ByteRange) Drawn {
    const th = c.theme;
    const lh = c.text.lineHeight(style);
    const k = lineOf(lines, e.caret);
    const cx = caretX(c, s, style, lines[k], e.caret);
    const cy = @as(f32, @floatFromInt(k)) * lh;
    if (focused and follow) {
        if (cy - e.scroll_y < 0) e.scroll_y = cy;
        if (cy + lh - e.scroll_y > view_h) e.scroll_y = cy + lh - view_h;
    }
    e.scroll_y = @import("access_range.zig").revealScroll(c, id, s, lines, lh, e.scroll_y, view_h);
    const total = @as(f32, @floatFromInt(lines.len)) * lh;
    e.scroll_y = @max(0, @min(e.scroll_y, total - view_h));
    _ = c.leaf(.{ .width = .{ .px = 1 }, .height = .{ .px = total } }, .none, null);
    const lo = @min(e.caret, e.anchor);
    const hi = @max(e.caret, e.anchor);
    const first = firstVisible(lines.len, lh, e.scroll_y);
    for (lines[first..], first..) |l, row| {
        const y = @as(f32, @floatFromInt(row)) * lh;
        if (y > e.scroll_y + view_h) break;
        if (focused and hi > lo and hi >= l.start and lo <= l.stop) {
            const x0 = caretX(c, s, style, l, @max(lo, l.start));
            // A selection across the line's end covers a space's width past it.
            const past: f32 = if (hi > l.stop or (hi == l.stop and l.stop < s.len)) 4 else 0;
            const x1 = caretX(c, s, style, l, @min(hi, l.end)) + past;
            if (x1 > x0) _ = c.leaf(.{ .absolute = true, .width = .{ .px = x1 - x0 }, .height = .{ .px = lh }, .radius = 2, .background = th.accent.alpha(0.3), .offset = .{ .x = x0, .y = y } }, .none, null);
        }
        if (l.end > l.start) _ = c.leaf(.{ .absolute = true, .offset = .{ .y = y } }, .{ .text = .{ .str = s[l.start..l.end], .style = style, .color = th.text } }, null);
        if (focused) for (misspellings) |r| {
            if (r.end <= l.start or r.start >= l.stop) continue;
            const x0 = caretX(c, s, style, l, @max(r.start, l.start));
            const x1 = caretX(c, s, style, l, @min(r.end, l.end));
            @import("text_spell.zig").wave(c, x0, x1, y + lh - 2);
        };
        if (focused) if (e.marked) |m| if (m[1] > l.start and m[0] < l.stop) {
            const x0 = caretX(c, s, style, l, @max(m[0], l.start));
            const x1 = caretX(c, s, style, l, @min(m[1], l.end));
            _ = c.leaf(.{ .absolute = true, .width = .{ .px = x1 - x0 }, .height = .{ .px = 1.5 }, .background = th.text, .offset = .{ .x = x0, .y = y + lh - 1 } }, .none, null);
        };
    }
    // Only an empty field shows the placeholder. A second visual line is
    // still `s.len > 0`; painting the placeholder there covers the draft.
    if (s.len == 0 and placeholder.len > 0) _ = c.leaf(.{ .absolute = true }, .{ .text = .{ .str = placeholder, .style = style, .color = placeholder_color } }, null);
    if (suggestion.len > 0 and focused and e.caret == s.len)
        _ = c.leaf(.{ .absolute = true, .offset = .{ .x = cx, .y = cy } }, .{ .text = .{ .str = suggestion, .style = style, .color = th.muted.alpha(0.8) } }, null);
    // The field owns blink timing, including when this bar is not drawn.
    if (caret_shown) {
        const l = lines[k];
        const w: f32 = if (!block) caret.width else if (e.caret < l.end) @max(4, caretX(c, s, style, l, e.caret + 1) - cx) else c.text.width("m", style);
        const inset: f32 = if (block) 0 else caret.inset;
        _ = c.leaf(.{ .absolute = true, .width = .{ .px = w }, .height = .{ .px = @max(1, lh - 2 * inset) }, .radius = if (block) 0 else caret.radius, .background = if (block) th.accent.alpha(0.45) else caret_color, .offset = .{ .x = cx, .y = cy + inset } }, .none, null);
    }
    return .{ .caret = .{ .x = cx, .y = cy - e.scroll_y }, .line = k, .lines = lines.len };
}
