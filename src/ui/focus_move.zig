//! Directional focus: a remote's arrows (Apple TV's) or a gamepad's pad
//! move the focus to the focusable box beside it, as tvOS's focus engine
//! moves between views. nanoui draws one view, so the system's engine
//! sees nothing to move between: the backend asks this instead, between
//! frames, with the boxes of the frame just drawn.
//!
//! The next box is the nearest one past the focused box's edge in that
//! direction, preferring one in its beam (overlapping it across the
//! direction), weighing distance along the direction above distance
//! across it. A box scrolled out of view is reached too, and the scroll
//! boxes it is in scroll it into view (`reveal`).
const std = @import("std");
const types = @import("types.zig");
const Context = @import("context.zig").Context;
const none = @import("context.zig").none;

pub const Direction = enum { up, down, left, right };

pub const Candidate = struct { id: u64, rect: types.Rect };

/// How far inside a scroll box's edge a box it reveals is kept, in points:
/// room for a focused box drawn larger than itself.
pub const reveal_margin: f32 = 24;

/// Moves `c`'s focus to the box beside it in `dir`, from the boxes laid
/// out in the frame just drawn; with nothing focused, to the first box
/// that takes the focus. Scrolls the box into view. True when the focus
/// moved: draw a frame. Call between frames.
pub fn move(c: *Context, dir: Direction) bool {
    const ids = c.last_focusable_ids.items;
    if (ids.len == 0) return false;
    const current = if (c.focus != 0) c.rects.get(c.focus) else null;
    var target: ?u64 = null;
    if (current == null or std.mem.indexOfScalar(u64, ids, c.focus) == null) {
        target = first(c, ids);
    } else {
        // Every focusable box is scored as it is walked: no list to fill,
        // so a view with thousands of them reaches every one.
        var best: Best = .{ .from = current.?, .dir = dir };
        for (ids) |id| {
            if (id == c.focus) continue;
            const r = c.rects.get(id) orelse continue;
            if (r.w <= 0 or r.h <= 0) continue;
            best.offer(.{ .id = id, .rect = r });
        }
        target = best.id;
    }
    const id = target orelse return false;
    focus(c, id);
    return true;
}

/// Focuses `id` as the keyboard would, its ring shown, and scrolls it into view.
pub fn focus(c: *Context, id: u64) void {
    c.focus = id;
    c.focus_indicated = true;
    c.keyboard_hides_hover = true;
    c.focus_select_all = true;
    c.caret_moved_at = c.time;
    c.changed = true;
    _ = reveal(c, id);
}

/// The first focusable box with a size, in the order the view built them.
fn first(c: *Context, ids: []const u64) ?u64 {
    for (ids) |id| {
        const r = c.rects.get(id) orelse continue;
        if (r.w > 0 and r.h > 0) return id;
    }
    return if (ids.len > 0) ids[0] else null;
}

/// The candidate beside `from` in `dir`, or none past that edge.
pub fn pick(from: types.Rect, candidates: []const Candidate, dir: Direction) ?u64 {
    var best: Best = .{ .from = from, .dir = dir };
    for (candidates) |cand| best.offer(cand);
    return best.id;
}

/// The best candidate so far for a move from `from` in `dir`.
const Best = struct {
    from: types.Rect,
    dir: Direction,
    id: ?u64 = null,
    beam: bool = false,
    score: f32 = std.math.inf(f32),

    fn offer(b: *Best, cand: Candidate) void {
        const major = gap(b.from, cand.rect, b.dir) orelse return;
        const in_beam = overlaps(b.from, cand.rect, b.dir);
        // A box in the beam beats every box out of it.
        if (b.beam and !in_beam) return;
        const minor = offAxis(b.from, cand.rect, b.dir);
        const score = 13 * major * major + minor * minor;
        if ((in_beam and !b.beam) or score < b.score) {
            b.id = cand.id;
            b.beam = in_beam;
            b.score = score;
        }
    }
};

/// How far past `from`'s edge in `dir` box `r` begins (0 when they touch
/// or overlap a little); null when it is not that way at all.
fn gap(from: types.Rect, r: types.Rect, dir: Direction) ?f32 {
    const fc = center(from);
    const rc = center(r);
    return switch (dir) {
        .right => if (rc.x > fc.x and r.x + r.w > from.x + from.w) @max(0, r.x - (from.x + from.w)) else null,
        .left => if (rc.x < fc.x and r.x < from.x) @max(0, from.x - (r.x + r.w)) else null,
        .down => if (rc.y > fc.y and r.y + r.h > from.y + from.h) @max(0, r.y - (from.y + from.h)) else null,
        .up => if (rc.y < fc.y and r.y < from.y) @max(0, from.y - (r.y + r.h)) else null,
    };
}

/// Whether `r` overlaps `from` across the direction (a row's neighbour
/// for left and right, a column's for up and down).
fn overlaps(from: types.Rect, r: types.Rect, dir: Direction) bool {
    return switch (dir) {
        .left, .right => r.y < from.y + from.h and r.y + r.h > from.y,
        .up, .down => r.x < from.x + from.w and r.x + r.w > from.x,
    };
}

/// The distance between the centres across the direction.
fn offAxis(from: types.Rect, r: types.Rect, dir: Direction) f32 {
    const fc = center(from);
    const rc = center(r);
    return switch (dir) {
        .left, .right => @abs(rc.y - fc.y),
        .up, .down => @abs(rc.x - fc.x),
    };
}

fn center(r: types.Rect) types.Point {
    return .{ .x = r.x + r.w / 2, .y = r.y + r.h / 2 };
}

/// Scrolls every scroll box `id` is in (as last laid out) until its box
/// is inside, `reveal_margin` from the edges where there is room. The
/// next layout takes the offsets. True when one scrolled.
pub fn reveal(c: *Context, id: u64) bool {
    var r = c.rects.get(id) orelse return false;
    var i: u32 = none;
    for (c.nodes.items, 0..) |n, k| if (n.id == id) {
        i = @intCast(k);
        break;
    };
    if (i == none) return false;
    var moved = false;
    i = c.nodes.items[i].parent;
    while (i != none) : (i = c.nodes.items[i].parent) {
        const n = c.nodes.items[i];
        if (n.style.scroll) {
            const old = c.scroll.get(n.id) orelse 0;
            const max = c.scroll_max.get(n.id) orelse std.math.inf(f32);
            const want = std.math.clamp(old + shift(n.rect.y, n.rect.h, r.y, r.h), 0, max);
            if (@abs(want - old) > 0.5) {
                c.scroll.put(c.gpa, n.id, want) catch {};
                r.y -= want - old;
                moved = true;
            }
        }
        if (n.style.scroll_x) {
            const old = c.scroll_x.get(n.id) orelse 0;
            const want = @max(0, old + shift(n.rect.x, n.rect.w, r.x, r.w));
            if (@abs(want - old) > 0.5) {
                c.scroll_x.put(c.gpa, n.id, want) catch {};
                r.x -= want - old;
                moved = true;
            }
        }
    }
    if (moved) c.changed = true;
    return moved;
}

/// How much a scroll box at `start` and `len` along an axis scrolls on to
/// bring a box at `at` and `size` inside it.
fn shift(start: f32, len: f32, at: f32, size: f32) f32 {
    const margin = @min(reveal_margin, @max(0, (len - size) / 2));
    if (at < start + margin) return at - (start + margin);
    if (at + size > start + len - margin) return (at + size) - (start + len - margin);
    return 0;
}

const testing = std.testing;

fn rect(x: f32, y: f32, w: f32, h: f32) types.Rect {
    return .{ .x = x, .y = y, .w = w, .h = h };
}

test "pick: the neighbour in the beam, then the nearest past the edge" {
    // A row of three over a row of two, the second row offset.
    const cands = [_]Candidate{
        .{ .id = 1, .rect = rect(0, 0, 100, 50) },
        .{ .id = 2, .rect = rect(120, 0, 100, 50) },
        .{ .id = 3, .rect = rect(240, 0, 100, 50) },
        .{ .id = 4, .rect = rect(60, 80, 100, 50) },
        .{ .id = 5, .rect = rect(300, 80, 100, 50) },
    };
    const from = cands[1].rect;
    try testing.expectEqual(@as(?u64, 3), pick(from, &cands, .right));
    try testing.expectEqual(@as(?u64, 1), pick(from, &cands, .left));
    try testing.expectEqual(@as(?u64, 4), pick(from, &cands, .down));
    try testing.expectEqual(@as(?u64, null), pick(from, &cands, .up));
    // From the far right of the top row, down goes to the box beneath it.
    try testing.expectEqual(@as(?u64, 5), pick(cands[2].rect, &cands, .down));
    // Past the row's end, the box below that reaches further right.
    try testing.expectEqual(@as(?u64, 5), pick(cands[2].rect, &cands, .right));
    try testing.expectEqual(@as(?u64, null), pick(cands[4].rect, &cands, .right));
}

test "pick: a box in the beam beats a nearer one beside it" {
    const cands = [_]Candidate{
        // Far below, straight down.
        .{ .id = 1, .rect = rect(0, 400, 100, 50) },
        // Just below but off to the side.
        .{ .id = 2, .rect = rect(150, 60, 100, 50) },
    };
    try testing.expectEqual(@as(?u64, 1), pick(rect(0, 0, 100, 50), &cands, .down));
}

test "shift keeps a box inside a scroll box, margin where there is room" {
    try testing.expectEqual(@as(f32, 0), shift(0, 500, 100, 50));
    try testing.expectEqual(@as(f32, 600 + 50 - (500 - reveal_margin)), shift(0, 500, 600, 50));
    try testing.expectEqual(@as(f32, -20 - reveal_margin), shift(0, 500, -20, 50));
}

const ui = @import("ui.zig");

const Grid = struct {
    focused: u32 = 99,
    clicked: u32 = 99,
    scroll_id: u64 = 0,
    fn view(g: *Grid, c: *ui.Context) void {
        g.scroll_id = ui.scrollBox(c, .{ .width = .fill, .height = .{ .px = 200 }, .gap = 10 }, "list");
        for (0..12) |i| {
            const b = c.open(.{ .width = .{ .px = 80 }, .height = .{ .px = 40 }, .background = .hex(0x333333) }, c.print("item{d}", .{i}));
            const it = c.interact(b, .{ .focusable = true });
            if (it.focused) g.focused = @intCast(i);
            if (it.clicked) g.clicked = @intCast(i);
            c.end();
        }
        ui.end(c);
    }
};

test "move: arrows walk a list, scrolling what is out of view into it; Return clicks" {
    var g: Grid = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&g, Grid.view), .{ .width = 300, .height = 300, .scale = 1 });
    defer t.deinit();
    t.frame();
    try testing.expect(move(&t.ctx, .down));
    t.frame();
    try testing.expectEqual(@as(u32, 0), g.focused);
    for (0..7) |_| {
        try testing.expect(move(&t.ctx, .down));
        t.frame();
    }
    try testing.expectEqual(@as(u32, 7), g.focused);
    // Item 7's top is at 350 unscrolled: the list scrolled to show it.
    try testing.expect(ui.scrollOffset(&t.ctx, g.scroll_id, .y) > 100);
    const r = t.ctx.rects.get(t.ctx.focus).?;
    try testing.expect(r.y >= 0 and r.y + r.h <= 200);
    try testing.expect(move(&t.ctx, .up));
    t.frame();
    try testing.expectEqual(@as(u32, 6), g.focused);
    // Nothing beside it.
    try testing.expect(!move(&t.ctx, .right));
    t.key(.enter);
    try testing.expectEqual(@as(u32, 6), g.clicked);
}

test "pick: reaches a box past the first few hundred" {
    var cands: [400]Candidate = undefined;
    for (&cands, 0..) |*cand, i| {
        const y: f32 = @floatFromInt(i * 50);
        cand.* = .{ .id = i + 1, .rect = .{ .x = 0, .y = y, .w = 100, .h = 40 } };
    }
    // From box 300 (id 301), down is box 301: one a capped list would drop.
    try testing.expectEqual(@as(?u64, 302), pick(cands[300].rect, &cands, .down));
}

const Level = struct {
    v: f32 = 0.5,
    fn view(s: *Level, c: *ui.Context) void {
        _ = ui.slider(c, &s.v, .{ .focusable = true });
    }
};

test "a focused slider steps with Left and Right, from a remote or a keyboard" {
    var s: Level = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Level.view), .{});
    defer t.deinit();
    t.frame();
    try testing.expect(move(&t.ctx, .down));
    t.frame();
    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.right }));
    try testing.expectApproxEqAbs(@as(f32, 0.6), s.v, 0.001);
    t.key(.left);
    t.key(.left);
    try testing.expectApproxEqAbs(@as(f32, 0.4), s.v, 0.001);
}
