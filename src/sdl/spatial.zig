//! A remote's D-pad moves the focus to what lies that way on the screen,
//! not through the Tab order: in a row of buttons right is the next one,
//! in a grid down is the one below. The boxes are the last frame's Tab
//! stops, where the last frame laid them out. A stop scrolled out of
//! sight is brought into view.
const std = @import("std");
const types = @import("../ui/types.zig");
const Context = @import("../ui/context.zig").Context;
const Rect = types.Rect;

pub const Direction = enum { left, right, up, down };

/// Gives the keyboard to the Tab stop nearest in `dir` from the one that
/// has it, or to the first one when nothing has it yet. False when
/// nothing lies that way: the caller falls back on the Tab order.
pub fn move(c: *Context, dir: Direction) bool {
    const ids = if (c.last_focusable_ids.items.len > 0) c.last_focusable_ids.items else c.focusable_ids.items;
    if (ids.len == 0) return false;
    const held = c.focus != 0 and std.mem.indexOfScalar(u64, ids, c.focus) != null;
    var best: ?u64 = if (held) null else ids[0];
    if (held) {
        const from = lastRect(c, c.focus) orelse return false;
        var sight: Sight = .init(c, ids);
        var best_cost = std.math.inf(f32);
        for (ids) |id| {
            if (id == c.focus) continue;
            const cost = costOf(from, sight.rectOf(id) orelse continue, dir) orelse continue;
            if (cost < best_cost) {
                best_cost = cost;
                best = id;
            }
        }
    }
    const to = best orelse return false;
    c.focusId(to);
    c.focus_indicated = true;
    _ = reveal(c, to);
    return true;
}

const none = std.math.maxInt(u32);

/// Where the stops show, for one move of the focus.
const Sight = struct {
    c: *const Context,
    ids: []const u64,
    /// The node that has the focus.
    held: u32,
    /// The last stop's node: stops come in the tree's order.
    last: u32 = 0,
    /// The last box that hid a stop, and whether another stop shows in it.
    box: u32 = none,
    box_shows: bool = false,

    fn init(c: *const Context, ids: []const u64) Sight {
        var s: Sight = .{ .c = c, .ids = ids, .held = none };
        s.held = s.nodeOf(c.focus);
        return s;
    }

    /// A stop's node in the last frame, `none` when it had none.
    fn nodeOf(s: *Sight, id: u64) u32 {
        const nodes = s.c.nodes.items;
        for (0..nodes.len) |k| {
            const i = (s.last + k) % nodes.len;
            if (nodes[i].id != id) continue;
            s.last = @intCast(i);
            return s.last;
        }
        return none;
    }

    /// Where a stop is to be reached: the part of it that shows inside the
    /// boxes that clip it. A list's rows go on under what is below the
    /// list, and aren't there. In a box that has the focus too the whole
    /// stop counts, for that box scrolls to it; and where a box shows none
    /// of its stops (a long text over a button), the box stands for them.
    fn rectOf(s: *Sight, id: u64) ?Rect {
        const at = s.nodeOf(id);
        if (at == none) return lastRect(s.c, id);
        const hidden = switch (s.shows(at)) {
            .part => |r| return r,
            .hidden => |box| box,
        };
        if (hidden != s.box) {
            const last = s.last;
            defer s.last = last;
            s.box = hidden;
            s.box_shows = for (s.ids) |other| {
                const o = s.nodeOf(other);
                if (o != none and s.within(o, hidden) and s.shows(o) == .part) break true;
            } else false;
        }
        if (s.box_shows) return null;
        return switch (s.shows(hidden)) {
            .part => |r| r,
            .hidden => null,
        };
    }

    /// The part of a node that shows, or the box that hides all of it.
    fn shows(s: *const Sight, at: u32) union(enum) { part: Rect, hidden: u32 } {
        const nodes = s.c.nodes.items;
        var r = nodes[at].rect;
        var i = at;
        // A layer is drawn over the page, and nothing under it clips it.
        while (nodes[i].style.layer == 0 and nodes[i].parent != none) {
            i = nodes[i].parent;
            const st = &nodes[i].style;
            if (!st.scroll and !st.scroll_x and !st.clip) continue;
            if (s.held != none and s.within(s.held, i)) continue;
            r = r.intersect(nodes[i].rect);
            if (r.w <= 0 or r.h <= 0) return .{ .hidden = i };
        }
        return .{ .part = r };
    }

    fn within(s: *const Sight, node: u32, box: u32) bool {
        var i = node;
        while (i != none) : (i = s.c.nodes.items[i].parent) if (i == box) return true;
        return false;
    }
};

/// Where the last frame put a box.
fn lastRect(c: *const Context, id: u64) ?Rect {
    return c.rects.get(id) orelse c.prev_rects.get(id);
}

/// Scrolls the boxes around `id` until it is inside them, as far as they
/// go. True when one scrolled: draw another frame.
pub fn reveal(c: *Context, id: u64) bool {
    var i: u32 = none;
    for (c.nodes.items, 0..) |n, k| if (n.id == id) {
        i = @intCast(k);
        break;
    };
    if (i == none) return false;
    var r = c.nodes.items[i].rect;
    var scrolled = false;
    i = c.nodes.items[i].parent;
    while (i != none and i < c.nodes.items.len) : (i = c.nodes.items[i].parent) {
        const n = c.nodes.items[i];
        if (n.style.scroll_x) {
            // The next layout keeps it within the content.
            const now = c.scroll_x.get(n.id) orelse 0;
            const want = @max(0, now + offsetInto(n.rect.x, n.rect.w, r.x, r.w));
            if (@abs(want - now) > 0.5) {
                c.setScroll(n.id, .x, want);
                r.x -= want - now;
                scrolled = true;
            }
        }
        if (!n.style.scroll) continue;
        const max = c.scroll_max.get(n.id) orelse 0;
        const s = c.scroll.getOrPut(c.gpa, n.id) catch return scrolled;
        if (!s.found_existing) s.value_ptr.* = 0;
        const now = s.value_ptr.*;
        const want = std.math.clamp(now + offsetInto(n.rect.y, n.rect.h, r.y, r.h), 0, @max(0, max));
        if (@abs(want - now) <= 0.5) continue;
        s.value_ptr.* = want;
        r.y -= want - now;
        scrolled = true;
    }
    return scrolled;
}

/// How far a view scrolls on to hold a span: 0 when it already does.
fn offsetInto(view: f32, view_len: f32, at: f32, len: f32) f32 {
    const margin: f32 = 8;
    if (at < view + margin) return at - view - margin;
    const over = at + len + margin - (view + view_len);
    return if (over > 0) @min(over, at - view - margin) else 0;
}

/// How far `to` is from `from` going `dir`, or null when it isn't that
/// way. The gap along the direction counts once, the sideways offset
/// three times: what is straight ahead wins over what is nearer but aside.
pub fn costOf(from: Rect, to: Rect, dir: Direction) ?f32 {
    const fx = from.x + from.w / 2;
    const fy = from.y + from.h / 2;
    const tx = to.x + to.w / 2;
    const ty = to.y + to.h / 2;
    const ahead, const aside = switch (dir) {
        .right => .{ tx - fx, sideways(from.y, from.h, to.y, to.h) },
        .left => .{ fx - tx, sideways(from.y, from.h, to.y, to.h) },
        .down => .{ ty - fy, sideways(from.x, from.w, to.x, to.w) },
        .up => .{ fy - ty, sideways(from.x, from.w, to.x, to.w) },
    };
    if (ahead <= 0.5) return null;
    // Beside more than ahead: that box belongs to another direction.
    if (aside > ahead) return null;
    return ahead + 3 * aside;
}

/// The gap between two spans on the axis across the direction; 0 when
/// they overlap.
fn sideways(a: f32, a_len: f32, b: f32, b_len: f32) f32 {
    return @max(0, @max(a, b) - @min(a + a_len, b + b_len));
}

const testing = std.testing;

fn rect(x: f32, y: f32) Rect {
    return .{ .x = x, .y = y, .w = 100, .h = 40 };
}

test "in a grid each arrow goes to the neighbor that way" {
    const from = rect(200, 100);
    try testing.expect(costOf(from, rect(320, 100), .right) != null);
    try testing.expectEqual(@as(?f32, null), costOf(from, rect(320, 100), .left));
    try testing.expectEqual(@as(?f32, null), costOf(from, rect(320, 100), .down));
    try testing.expect(costOf(from, rect(200, 160), .down) != null);
    try testing.expect(costOf(from, rect(200, 40), .up) != null);
    // Itself, or a box at the same place, is nowhere.
    try testing.expectEqual(@as(?f32, null), costOf(from, from, .right));
}

test "straight ahead beats nearer but aside" {
    const from = rect(200, 100);
    const ahead = costOf(from, rect(200, 300), .down).?;
    const aside = costOf(from, rect(360, 180), .down).?;
    try testing.expect(ahead < aside);
    // The nearer of two in the same column.
    try testing.expect(costOf(from, rect(200, 160), .down).? < ahead);
}

test "a span out of view scrolls just into it" {
    try testing.expectEqual(@as(f32, 0), offsetInto(100, 300, 200, 40));
    try testing.expectEqual(@as(f32, 48), offsetInto(100, 300, 400, 40));
    try testing.expectEqual(@as(f32, -68), offsetInto(100, 300, 40, 40));
}

test "a box far to the side is not below" {
    try testing.expectEqual(@as(?f32, null), costOf(rect(0, 0), rect(900, 60), .down));
}
