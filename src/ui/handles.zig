//! A selection's handles on a touch screen: where its two ends are, a bar with
//! a knob at each, and which one a finger landed on. The focused field's
//! selection if it has one, else the page's (`selection.zig`). Which fingers do
//! what is the platform's (`ios/selecting.zig`); this part has no platform in it.
const std = @import("std");
const types = @import("types.zig");
const gpu = @import("gpu.zig");
const Context = @import("context.zig").Context;

pub const Which = enum { start, end };

/// The line-tall rects of the selection's ends; null for an end out of view.
pub const Ends = struct { start: ?types.Rect = null, end: ?types.Rect = null };

const bar_width: f32 = 2;
const knob: f32 = 10;
/// How far from a handle a finger still takes it: Apple's 44-point target.
const reach_x: f32 = 22;
const reach_y: f32 = 14;
/// Toward the selected words a handle reaches only its knob and a little:
/// past it a finger is on the words, which a hold picks up to move.
const reach_in: f32 = 8;

pub fn ends(c: *const Context) ?Ends {
    if (c.focused_text) |f| if (f.ends) |e| {
        const field = f.selection_viewport orelse return .{ .start = e[0], .end = e[1] };
        const target = f.selection_hit orelse f.id;
        const viewport = for (c.hits.items) |hit| {
            if (hit.id == target and !hit.scroll and !hit.scroll_x) break field.intersect(hit.rect);
        } else return null;
        if (viewport.w <= 0 or viewport.h <= 0) return null;
        const start = visibleEnd(e[0], viewport);
        const end = visibleEnd(e[1], viewport);
        if (start == null and end == null) return null;
        return .{ .start = start, .end = end };
    };
    const s = &c.selection;
    if (s.start_rect == null and s.end_rect == null) return null;
    return .{ .start = s.start_rect, .end = s.end_rect };
}

fn visibleEnd(r: types.Rect, viewport: types.Rect) ?types.Rect {
    const mid_y = r.y + r.h / 2;
    if (r.x < viewport.x or r.x > viewport.x + viewport.w or
        mid_y < viewport.y or mid_y >= viewport.y + viewport.h) return null;
    return r;
}

/// The handle under `p`, if any: the nearer, when both reach it.
pub fn at(e: Ends, p: types.Point) ?Which {
    const near = struct {
        /// `inward`: the side the selected words are on, -1 or 1.
        fn f(rect: ?types.Rect, q: types.Point, inward: f32) ?f32 {
            const r = rect orelse return null;
            const dx = @abs(q.x - r.x);
            const reach = if ((q.x - r.x) * inward > 0) reach_in else reach_x;
            if (dx > reach or q.y < r.y - reach_y or q.y > r.y + r.h + reach_y) return null;
            return dx;
        }
    }.f;
    // Both ends on one line: the words lie between them. On their own
    // lines, each end's words run on to the far edge.
    const a = near(e.start, p, 1);
    const b = near(e.end, p, -1);
    if (a != null and b != null) return if (a.? < b.?) .start else .end;
    if (a != null) return .start;
    return if (b != null) .end else null;
}

/// What the finger should press to move a handle: the middle of its line,
/// wherever on the handle it landed.
pub fn grip(e: Ends, which: Which) ?types.Point {
    const r = (if (which == .start) e.start else e.end) orelse return null;
    return .{ .x = r.x, .y = r.y + r.h / 2 };
}

/// A handle keeps the point on the caret under the initial finger offset.
pub const Drag = struct {
    which: Which,
    offset: types.Point,

    pub fn begin(e: Ends, p: types.Point) ?Drag {
        const which = at(e, p) orelse return null;
        const g = grip(e, which) orelse return null;
        return .{ .which = which, .offset = .{ .x = g.x - p.x, .y = g.y - p.y } };
    }

    pub fn position(drag: Drag, p: types.Point) types.Point {
        return .{ .x = p.x + drag.offset.x, .y = p.y + drag.offset.y };
    }

    /// The stationary end becomes the anchor, independently of selection direction.
    pub fn range(drag: Drag, f: @import("input.zig").FocusedText) @import("input.zig").TextOp {
        const lo = @min(f.caret, f.anchor);
        const hi = @max(f.caret, f.anchor);
        return .{ .select = if (drag.which == .start) .{ .anchor = hi, .caret = lo } else .{ .anchor = lo, .caret = hi } };
    }
};

/// Whether a finger landing (on `c.hot`) may take a handle: one over
/// nothing interactive, or over the focused field or its hit target. A
/// button within a handle's reach is pressed, not the handle.
pub fn takeable(c: *const Context) bool {
    const hot = c.hot;
    if (hot == 0 or hot == c.focus) return true;
    const f = c.focused_text orelse return false;
    return hot == f.id or (f.selection_hit != null and hot == f.selection_hit.?);
}

/// A hold becomes a double press only over a field or selectable text.
pub fn overText(c: *const Context) bool {
    if (c.focused_text) |f| {
        if (c.hot == f.id) return true;
        if (f.selection_hit) |id| if (c.hot == id) return true;
    }
    for (c.selection.lines.items) |r| if (r.contains(c.input.mouse)) return true;
    return false;
}

/// A finger held still on text: its word, as a double press selects it. A
/// real press, held down with the primary button, even when the finger's
/// landing pressed nothing (it landed on the selection), so a widget that
/// asks whether it is pressed (`Interaction.pressed`) sees one.
pub fn holdPress(c: *Context) void {
    c.input.click_count = 2;
    c.input.button = .left;
    c.input.down = true;
    c.input.pressed = true;
}

/// The handles, over everything else in the frame.
pub fn paint(gpa: std.mem.Allocator, out: *std.ArrayList(gpu.Instance), c: *const Context) void {
    const e = ends(c) orelse return;
    const color = gpu.color4(c.theme.accent);
    if (e.start) |r| one(gpa, out, r, r.y - knob + 1, color);
    if (e.end) |r| one(gpa, out, r, r.y + r.h - 1, color);
}

fn one(gpa: std.mem.Allocator, out: *std.ArrayList(gpu.Instance), r: types.Rect, knob_y: f32, color: [4]f32) void {
    out.append(gpa, .{ .rect = .{ r.x - bar_width / 2, r.y, bar_width, r.h }, .color = color, .radius = 1, .kind = gpu.Kind.quad }) catch {};
    out.append(gpa, .{ .rect = .{ r.x - knob / 2, knob_y, knob, knob }, .color = color, .radius = knob / 2, .kind = gpu.Kind.quad }) catch {};
}
