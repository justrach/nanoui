//! Where a range of an element's text is drawn, for the platforms'
//! accessibility text ranges (UI Automation's GetBoundingRectangles): one
//! rectangle per contiguous visual range the range covers. Built-in fields answer from
//! the lines they laid out (`FocusedText.lines` and `style`), a custom
//! editor from its `services.rect_for_range`. Only the focused text keeps
//! its layout between frames; for another element the caller has its bounds.
//! Also how the focused text is drawn (`attributes`), for its text attributes,
//! and which of it is misspelled (`spelling`), for spelling annotations.
const types = @import("types.zig");
const input = @import("input.zig");
const lines_mod = @import("textfield_lines.zig");
const text_services = @import("text_services.zig");
const text_spell = @import("text_spell.zig");
const Context = @import("context.zig").Context;

pub const ByteRange = text_services.ByteRange;

/// The rectangles of `range` (UTF-8 bytes) in element `element_id`'s text,
/// in view points: several on a line for disjoint bidi runs. An empty range is the caret's place at it. Writes the
/// first `out.len` and returns how many there are: more than `out.len`
/// when it is too short (call again with room). 0 when the element is not
/// the focused text.
pub fn rangeRects(c: *Context, element_id: u64, range: ByteRange, out: []types.Rect) usize {
    const f = c.focused_text orelse return 0;
    if (f.id != element_id) return 0;
    const r = range.clampIn(f.text);
    if (f.services.rect_for_range) |cb| {
        const n = fromCallback(f, cb, r, out);
        if (n > 0) return n;
    }
    if (f.lines) |l| if (f.style) |style| if (l.lines.len > 0) return fromLines(c, f, l, style, r, out);
    return put(out, 0, frameRect(f, r));
}

/// Keeps the parts of `rects` inside `bounds` (the element's visible box),
/// in order at the front, dropping lines scrolled out of it; returns how
/// many are left. A caret's zero width is kept.
pub fn clip(rects: []types.Rect, bounds: types.Rect) usize {
    var n: usize = 0;
    for (rects) |r| {
        const x0 = @max(r.x, bounds.x);
        const x1 = @min(r.x + r.w, bounds.x + bounds.w);
        const y0 = @max(r.y, bounds.y);
        const y1 = @min(r.y + r.h, bounds.y + bounds.h);
        if (x1 < x0 or y1 <= y0) continue;
        rects[n] = .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
        n += 1;
    }
    return n;
}

fn put(out: []types.Rect, n: usize, rect: types.Rect) usize {
    if (n < out.len) out[n] = rect;
    return n + 1;
}

const RectForRange = *const fn (?*anyopaque, ByteRange) ?text_services.RangeRect;

/// A custom editor's lines: each answer covers the range up to its line's
/// end (`actual`), and the next question starts there.
fn fromCallback(f: input.FocusedText, cb: RectForRange, r: ByteRange, out: []types.Rect) usize {
    var n: usize = 0;
    var at = r.start;
    while (cb(f.services.ctx, .{ .start = at, .end = r.end })) |rr| {
        n = put(out, n, rr.rect);
        const next = rr.actual.clampIn(f.text).end;
        if (next <= at or next >= r.end) break;
        at = next;
    }
    return n;
}

fn fromLines(c: *Context, f: input.FocusedText, l: input.TextLines, style: types.TextStyle, r: ByteRange, out: []types.Rect) usize {
    if (r.start == r.end) {
        if (r.start == f.caret) return put(out, 0, f.caret_rect);
        const k = lines_mod.lineOf(l.lines, r.start);
        const x = lines_mod.caretX(c, f.text, style, l.lines[k], r.start);
        return put(out, 0, .{ .x = l.origin.x + x, .y = lineY(l, k), .w = f.caret_rect.w, .h = l.line_height });
    }
    var n: usize = 0;
    for (l.lines, 0..) |line, k| {
        const lo = @max(r.start, line.start);
        const hi = @min(r.end, line.stop);
        // An empty line counts when the range takes its newline.
        const empty = line.start == line.stop and r.start <= line.start and r.end > line.start;
        if (lo >= hi and !empty) continue;
        var spans = lines_mod.ranges(c, f.text, style, line, lo, @max(lo, hi), 0);
        defer spans.deinit();
        while (spans.next()) |pair| {
            n = put(out, n, .{ .x = l.origin.x + pair[0], .y = lineY(l, k), .w = pair[1] - pair[0], .h = l.line_height });
        }
    }
    // Only a newline (or what a wrap dropped): where its line ends, not
    // nothing, which a caller reads as a text with no lines.
    if (n == 0) return fromLines(c, f, l, style, .{ .start = r.start, .end = r.start }, out);
    return n;
}

fn lineY(l: input.TextLines, k: usize) f32 {
    return l.origin.y + @as(f32, @floatFromInt(k)) * l.line_height;
}

/// One box from what the frame reported, for text with neither lines nor
/// a callback: the caret, or the union of the selection's ends.
fn frameRect(f: input.FocusedText, r: ByteRange) types.Rect {
    const e = f.ends orelse return f.caret_rect;
    if (r.start == r.end) return f.caret_rect;
    const x0 = @min(e[0].x, e[1].x);
    const y0 = @min(e[0].y, e[1].y);
    const x1 = @max(e[0].x + e[0].w, e[1].x + e[1].w);
    const y1 = @max(e[0].y + e[0].h, e[1].y + e[1].h);
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
}

pub const Edge = @FieldType(input.TextReveal, "edge");

/// The scroll offset that shows content [top, bottom) in a view `view_h`
/// tall now scrolled to `scroll`: `scroll` when it is all in view; else
/// `top` at the view's top, or `bottom` at its bottom (`edge`), keeping
/// `top` in view when the range is taller than the view.
pub fn revealOffset(scroll: f32, view_h: f32, top: f32, bottom: f32, edge: Edge) f32 {
    if (top >= scroll and bottom <= scroll + view_h) return scroll;
    return switch (edge) {
        .top => top,
        .bottom => @min(top, bottom - view_h),
    };
}

/// A text view's scroll after this frame's reveal request (`Input.a11y_reveal`)
/// for box `id`, whose `lines` are `lh` apart in a view `view_h` tall:
/// `scroll` when there is none for it. Unclamped: the view clamps it.
pub fn revealScroll(c: *const Context, id: u64, text: []const u8, lines: []const lines_mod.Line, lh: f32, scroll: f32, view_h: f32) f32 {
    const rv = c.input.a11y_reveal orelse return scroll;
    if (rv.id != id or lines.len == 0) return scroll;
    const r = rv.range.clampIn(text);
    const first = lines_mod.lineOf(lines, r.start);
    // A non-empty range ends on the line of its last byte.
    const last = if (r.end > r.start) @max(first, lines_mod.lineOf(lines, r.end - 1)) else first;
    const top = @as(f32, @floatFromInt(first)) * lh;
    const bottom = @as(f32, @floatFromInt(last + 1)) * lh;
    return revealOffset(scroll, view_h, top, bottom, rv.edge);
}

/// How the focused text is drawn, for the platforms' text attributes (UI
/// Automation's GetAttributeValue). A field draws all its text in one style.
pub const TextAttributes = struct {
    /// The family of the font the text system resolved, as a font menu
    /// names it; it lives in the caller's buffer.
    font_name: []const u8,
    /// The style's size, in points.
    size: f32,
    /// On CSS's scale, kept within UI Automation's 100 to 900.
    weight: u16,
    italic: bool,
    color: types.Color,
    /// The text cannot be edited (`services.capabilities.editable`).
    read_only: bool,
};

/// The attributes of element `element_id`'s text, from the style it is
/// drawn in (`FocusedText.style`, its color set); the font's name is
/// written to `name_buf`, cut to fit in whole characters. Null when the
/// element is not the focused text or publishes no style.
pub fn attributes(c: *Context, element_id: u64, name_buf: []u8) ?TextAttributes {
    const f = c.focused_text orelse return null;
    if (f.id != element_id) return null;
    return attributesOf(c, f, f.style orelse return null, name_buf);
}

fn attributesOf(c: *Context, f: input.FocusedText, style: types.TextStyle, name_buf: []u8) TextAttributes {
    return .{
        .font_name = c.text.familyName(style, name_buf),
        .size = style.size,
        .weight = @min(900, @max(100, style.weightValue())),
        .italic = style.italic,
        .color = style.color orelse c.theme.text,
        .read_only = !f.services.capabilities.editable,
    };
}

/// The attributes of the text at byte `offset` of element `element_id`'s
/// text: of the style run there (`runs`).
pub fn attributesAt(c: *Context, element_id: u64, offset: usize, name_buf: []u8) ?TextAttributes {
    var it = runs(c, element_id, .{ .start = offset, .end = offset }) orelse return null;
    const run = it.next(name_buf) orelse return null;
    return run.attributes;
}

/// A part of a range drawn in one style.
pub const Run = struct { range: ByteRange, attributes: TextAttributes };

/// The parts of `range` (UTF-8 bytes) of element `element_id`'s text in
/// one style, in order: all of it for a field, which has one style; a
/// custom editor's `services.style_run` where it has several. An empty
/// range is one run, at it. Null when the element is not the focused text.
pub fn runs(c: *Context, element_id: u64, range: ByteRange) ?Runs {
    const f = c.focused_text orelse return null;
    if (f.id != element_id) return null;
    const r = range.clampIn(f.text);
    return .{ .c = c, .f = f, .at = r.start, .end = r.end };
}

pub const Runs = struct {
    c: *Context,
    f: input.FocusedText,
    at: usize,
    end: usize,
    done: bool = false,

    /// The next run, its font's name in `name_buf`; null after the last,
    /// or where neither the editor nor `FocusedText.style` tells a style.
    pub fn next(self: *Runs, name_buf: []u8) ?Run {
        if (self.done) return null;
        var stop = self.end;
        var style = self.f.style;
        if (self.f.services.style_run) |cb| if (cb(self.f.services.ctx, self.at)) |run| {
            // Only an answer that holds `at` counts; it ends on a character.
            const to = (ByteRange{ .start = self.at, .end = run.range.end }).clampIn(self.f.text).end;
            if (run.range.start <= self.at and to > self.at) {
                style = run.style;
                stop = @min(stop, to);
            }
        };
        self.done = true;
        const s = style orelse return null;
        const r: ByteRange = .{ .start = self.at, .end = stop };
        self.at = stop;
        self.done = stop >= self.end;
        return .{ .range = r, .attributes = attributesOf(self.c, self.f, s, name_buf) };
    }
};

/// Where the caret is on its visual line, for UI Automation's caret
/// position attribute; `unknown` is neither end (UIA's name for it).
pub const CaretPosition = enum { unknown, end_of_line, beginning_of_line };

/// Where on its line element `element_id`'s caret is: from the lines the
/// focused text publishes and the one its caret is drawn on. An empty line
/// is its beginning. `unknown` for text without lines (a password, a custom
/// editor); null when the element is not the focused text.
pub fn caretPosition(c: *Context, element_id: u64) ?CaretPosition {
    const f = c.focused_text orelse return null;
    if (f.id != element_id) return null;
    const l = f.lines orelse return .unknown;
    // A custom editor may publish no lines.
    if (l.lines.len == 0) return .unknown;
    return placeOnLine(f.text, l.lines, @min(l.caret_line, l.lines.len - 1), f.caret);
}

/// Where byte `at` of `text` is on line `k` of `lines`: its start, its end
/// (`stop`), or neither. Where a line wraps, the spaces it ends with are
/// not drawn: before them is its end too, where End puts the caret.
fn placeOnLine(text: []const u8, lines: []const lines_mod.Line, k: usize, at: usize) CaretPosition {
    const line = lines[k];
    if (at == line.start) return .beginning_of_line;
    if (at == line.stop) return .end_of_line;
    const wraps = k + 1 < lines.len and lines[k + 1].start == line.stop;
    if (!wraps or at < line.start or at > line.stop or line.stop > text.len) return .unknown;
    for (text[at..line.stop]) |b| if (b != ' ' and b != '\t') return .unknown;
    return .end_of_line;
}

/// Where element `element_id`'s caret is, a byte of its text: the focused
/// text's, or the one a field keeps while another has the focus (it may be
/// past the text's end if the app changed it). Null when it has none.
pub fn caret(c: *const Context, element_id: u64) ?usize {
    if (c.focused_text) |f| if (f.id == element_id) return f.caret;
    const e = c.edits.get(element_id) orelse return null;
    return e.caret;
}

pub const Spelling = text_spell.Presence;

/// How much of `range` (UTF-8 bytes) of element `element_id`'s text is
/// misspelled, by the focused text's misspellings (none of a password's):
/// `all`, `none` or `mixed`. An empty range is misspelled inside a
/// misspelled word. Null when the element is not the focused text: only its
/// misspellings are known.
pub fn spelling(c: *Context, element_id: u64, range: ByteRange) ?Spelling {
    const f = c.focused_text orelse return null;
    if (f.id != element_id) return null;
    return text_spell.presence(text_spell.published(c), range.clampIn(f.text));
}

/// The first run of `range` that is misspelled (`misspelled`) or spelled
/// right, as far as it goes within `range`; with `backward`, the last. For
/// a search by attribute (UI Automation's FindAttribute). Null when there
/// is none, the range is empty, or the element is not the focused text.
pub fn spellingRun(c: *Context, element_id: u64, range: ByteRange, misspelled: bool, backward: bool) ?ByteRange {
    const f = c.focused_text orelse return null;
    if (f.id != element_id) return null;
    const r = range.clampIn(f.text);
    if (r.start == r.end) return null;
    var found: ?ByteRange = null;
    // Where the text after the last misspelling seen starts.
    var at = r.start;
    // Misspellings are sorted and apart (`FocusedText.misspellings`).
    for (text_spell.published(c)) |m| {
        if (m.start >= r.end) break;
        const lo = @max(m.start, r.start);
        const hi = @min(m.end, r.end);
        if (hi <= lo) continue;
        const run: ByteRange = if (misspelled) .{ .start = lo, .end = hi } else .{ .start = at, .end = lo };
        at = hi;
        if (run.start == run.end) continue;
        if (!backward) return run;
        found = run;
    }
    if (!misspelled and at < r.end) found = .{ .start = at, .end = r.end };
    return found;
}
