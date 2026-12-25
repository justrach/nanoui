//! A multiline text field's lines, as Harness's composer has them: the
//! text broken at its newlines and wrapped at the field's width, the caret
//! moved between them (up, down, a click), and the field drawn growing with
//! them up to its most lines, then scrolling inside.
const std = @import("std");
const types = @import("types.zig");
const text_mod = @import("text.zig");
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
pub const Line = struct {
    start: usize,
    end: usize,
    stop: usize,
    layout: text_mod.Wrapped = .{},
};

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
            out.append(c.alloc(), .{ .start = p + l.start, .end = p + l.end, .stop = stop, .layout = .init(c.text, l) }) catch break;
        }
        if (wrapped.len == 0) out.append(c.alloc(), .{ .start = p, .end = p, .stop = nl }) catch {};
        if (nl == s.len) break;
        p = nl + 1;
    }
    return out.items;
}

/// The same visual rectangles drive field selection, IME underlines and dragging.
pub fn ranges(c: *Context, s: []const u8, style: types.TextStyle, l: Line, lo: usize, hi: usize, past: f32) text_mod.Ranges {
    const a = std.math.clamp(lo, l.start, l.stop) - l.start;
    const b = std.math.clamp(hi, l.start, l.stop) - l.start;
    return text_mod.fieldRanges(c.text, l.layout.ref(), s[l.start..l.stop], style, a, b, past);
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
    var k: usize = 0;
    while (k + 1 < lines.len and lines[k + 1].start <= at) k += 1;
    return k;
}

/// The caret's x in its line. A line's `end` leaves its trailing spaces out
/// (nothing of them is drawn), but the caret can sit among and after them, up
/// to `stop`: measure through them to it. Measured in the whole line, as it
/// is shaped and drawn: a prefix alone loses the kerning across the caret.
/// Every field and `access_range` place carets and range ends with this.
pub fn caretX(c: *Context, s: []const u8, style: types.TextStyle, l: Line, at: usize) f32 {
    const to = @min(@max(at, l.start), l.stop);
    if (l.layout.ref().get(c.text)) |lay| return text_mod.xAt(lay, utf8.floorBoundary(s[l.start..l.end], to - l.start));
    return c.text.caretX(s[l.start..l.stop], style, to - l.start);
}

/// The byte nearest to `x` on line `l`.
pub fn indexAt(c: *Context, s: []const u8, style: types.TextStyle, l: Line, x: f32) usize {
    const bytes = s[l.start..l.end];
    if (l.layout.ref().get(c.text)) |lay| return l.start + text_mod.hit(lay, x, bytes);
    return l.start + c.text.indexAt(bytes, style, x);
}

pub fn caretLine(lines: []const Line, e: *const EditState) usize {
    const row = lineOf(lines, e.caret);
    if (e.wrap_end == e.caret and row > 0 and lines[row].start == e.caret and lines[row - 1].stop == e.caret) return row - 1;
    return row;
}

/// A caret placed on row `row` stays on that row: at the end of a
/// soft-wrapped row it is that row's end, not the next row's start.
pub fn keepOnRow(lines: []const Line, row: usize, e: *EditState) void {
    const i = @min(row, lines.len - 1);
    if (e.caret == lines[i].stop and i + 1 < lines.len and lines[i + 1].start == e.caret) e.wrap_end = e.caret;
}

pub fn resetNavigation(e: *EditState) void {
    e.vertical_goal = null;
    e.wrap_end = null;
    e.upstream = null;
}

/// ↑ or ↓: the caret to the line above or below, at about the same x.
pub fn vertical(c: *Context, s: []const u8, style: types.TextStyle, lines: []const Line, e: *EditState, down: bool, extend: bool) void {
    if (lines.len == 0) return;
    const i = caretLine(lines, e);
    const x = e.vertical_goal orelse activeX(c, s, style, lines[i], e);
    e.vertical_goal = x;
    const delta: i64 = if (down) 1 else -1;
    const target = @as(i64, @intCast(i)) + delta;
    e.wrap_end = null;
    e.upstream = null;
    if (target < 0) {
        e.caret = 0;
    } else if (target >= lines.len) {
        e.caret = s.len;
    } else {
        const row: usize = @intCast(target);
        e.caret = indexAt(c, s, style, lines[row], x);
        keepOnRow(lines, row, e);
        place(c, s, style, lines[row], e, x);
    }
    if (!extend) e.anchor = e.caret;
}

/// The byte under a point of the field's content (scroll included).
pub fn indexAtPoint(c: *Context, s: []const u8, style: types.TextStyle, lines: []const Line, x: f32, y: f32, lh: f32, word: bool) usize {
    const row: usize = @intFromFloat(@max(0, @min(@as(f32, @floatFromInt(lines.len - 1)), @floor(y / lh))));
    const line = lines[row];
    if (!word) return indexAt(c, s, style, line, x);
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
    const k = caretLine(lines, e);
    const cx = activeX(c, s, style, lines[k], e);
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
    for (lines, 0..) |l, row| {
        const y = @as(f32, @floatFromInt(row)) * lh;
        if (y + lh < e.scroll_y or y > e.scroll_y + view_h) continue;
        if (focused and hi > lo and hi >= l.start and lo <= l.stop) {
            // A selection across the line's end covers a space's width past it.
            const past: f32 = if (hi > l.stop or (hi == l.stop and l.stop < s.len)) 4 else 0;
            var spans = ranges(c, s, style, l, lo, hi, past);
            defer spans.deinit();
            while (spans.next()) |pair| {
                const x0 = pair[0];
                const x1 = pair[1];
                if (x1 > x0) _ = c.leaf(.{ .absolute = true, .width = .{ .px = x1 - x0 }, .height = .{ .px = lh }, .radius = 2, .background = th.accent.alpha(0.3), .offset = .{ .x = x0, .y = y } }, .none, null);
            }
        }
        if (l.end > l.start) _ = c.leaf(.{ .absolute = true, .offset = .{ .y = y } }, .{ .text = .{ .str = s[l.start..l.end], .cut_lay = l.layout.ref(), .style = style, .color = th.text } }, null);
        if (focused) for (misspellings) |r| {
            if (r.end <= l.start or r.start >= l.stop) continue;
            @import("text_spell.zig").underlineRange(c, s, style, l, r, 0, y + lh - 2);
        };
        if (focused) if (e.marked) |m| if (m[1] > l.start and m[0] < l.stop) {
            var spans = ranges(c, s, style, l, m[0], m[1], 0);
            defer spans.deinit();
            while (spans.next()) |pair| _ = c.leaf(.{ .absolute = true, .width = .{ .px = pair[1] - pair[0] }, .height = .{ .px = 1.5 }, .background = th.text, .offset = .{ .x = pair[0], .y = y + lh - 1 } }, .none, null);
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

const visual = @import("text_visual.zig");

fn asciiOnly(s: []const u8) bool {
    for (s) |ch| if (ch >= 128) return false;
    return true;
}

const BidiLine = struct {
    ts: *text_mod.TextSystem,
    bytes: []const u8,
    style: types.TextStyle,
    lay: text_mod.Layout,

    fn get(c: *Context, s: []const u8, style: types.TextStyle, l: Line) ?BidiLine {
        const bytes = s[l.start..l.stop];
        if (asciiOnly(bytes)) return null;
        const lay = l.layout.ref().get(c.text) orelse c.text.layout(bytes, style);
        if (!visual.hasRtl(lay.glyphs)) return null;
        return .{ .ts = c.text, .bytes = bytes, .style = style, .lay = lay };
    }

    pub fn caret(b: BidiLine, at: usize) f32 {
        return if (text_mod.portable) text_mod.xAt(b.lay, at) else b.ts.caretX(b.bytes, b.style, at);
    }

    fn position(b: BidiLine, at: usize, upstream: bool) f32 {
        return visual.edges(b.lay.glyphs, at).x(upstream) orelse b.caret(at);
    }
};

pub fn singleLine(s: []const u8) Line {
    return .{ .start = 0, .end = s.len, .stop = s.len };
}

pub fn activeX(c: *Context, s: []const u8, style: types.TextStyle, l: Line, e: *const EditState) f32 {
    if (BidiLine.get(c, s, style, l)) |b| return b.position(e.caret -| l.start, e.upstream == e.caret);
    return caretX(c, s, style, l, e.caret);
}

pub fn place(c: *Context, s: []const u8, style: types.TextStyle, l: Line, e: *EditState, x: f32) void {
    e.upstream = null;
    if (e.caret < l.start or e.caret > l.stop) return;
    const b = BidiLine.get(c, s, style, l) orelse return;
    const pair = visual.edges(b.lay.glyphs, e.caret - l.start);
    if (pair.previous) |a| if (pair.following) |z| {
        if (@abs(a - x) < @abs(z - x)) e.upstream = e.caret;
    };
}

/// Move within the visual row first. At its edges, follow the row's
/// reading direction across the break, including a shared soft-wrap byte.
pub fn horizontal(c: *Context, s: []const u8, style: types.TextStyle, e: *EditState, width: ?f32, cmd: @import("input.zig").Command) bool {
    const right = switch (cmd) {
        .move_right, .select_right => true,
        .move_left, .select_left => false,
        else => return false,
    };
    if (asciiOnly(s) or e.marked != null) return false;
    const extend = cmd == .select_right or cmd == .select_left;
    const l = if (width) |w| blk: {
        const rows = layout(c, s, style, w);
        if (rows.len == 0) return false;
        break :blk rows[caretLine(rows, e)];
    } else singleLine(s);
    const b = BidiLine.get(c, s, style, l) orelse return false;
    const x = b.position(e.caret - l.start, e.upstream == e.caret);
    if (!extend and e.anchor != e.caret) {
        if (e.anchor < l.start or e.anchor > l.stop) return false;
        if ((b.position(e.anchor - l.start, false) > x) == right) {
            e.caret = e.anchor;
            e.upstream = null;
        }
    } else if (visual.move(b, x, right)) |stop| {
        e.caret = l.start + stop.at;
        e.upstream = if (stop.upstream) e.caret else null;
    } else {
        const rtl = b.position(0, false) > b.position(b.bytes.len, true);
        const forward = right != rtl;
        if (if (forward) l.stop == s.len else l.start == 0) return true;
        const tf = @import("textfield.zig");
        e.caret = if (forward) tf.nextBoundary(s, l.stop) else tf.prevBoundary(s, l.start);
        e.upstream = null;
    }
    if (!extend) e.anchor = e.caret;
    e.wrap_end = if (e.caret == l.stop and l.stop < s.len and s[l.stop] != '\n') e.caret else null;
    e.vertical_goal = null;
    return true;
}
