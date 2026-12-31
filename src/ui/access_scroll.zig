//! A scroll box moved a page for assistive clients, from the last frame's
//! layout: what VoiceOver's three-finger swipe, TalkBack's scroll actions
//! and UI Automation's ScrollPattern ask for. The macOS (`a11y_scroll.zig`)
//! and iOS (`ios/access.zig`) hosts call it; the rest do not yet
//! (`tools/platform_matrix.zig`). Offsets set here are clamped by the next
//! layout, which draws the change. An element is brought into view with
//! `Context.reveal` (`scroll_x.zig`).
const std = @import("std");
const ctx_mod = @import("context.zig");
const Context = ctx_mod.Context;
const access = @import("access.zig");
const types = @import("types.zig");
const scroll_x = @import("scroll_x.zig");

pub const Direction = enum { left, right, up, down };

/// How far a page moves a box `len` points long: all of it but a strip
/// that stays in view, so the reader keeps its place.
fn pageLength(len: f32) f32 {
    return len - @min(40, len / 8);
}

/// A screen reader asked to move box `id` a page in `dir`. Unlike the
/// `a11y` requests that wait for the next frame's input, the offset changes
/// now: true when it moved, and the host draws a frame to show it. False
/// when it does not scroll that way or is already at that end, which the
/// reader announces.
pub fn scroll(c: *Context, id: u64, dir: Direction) bool {
    const i = c.nodeIndex(id) orelse return false;
    const n = c.nodes.items[i];
    const axis: scroll_x.Axis = if (dir == .left or dir == .right) .x else .y;
    if (if (axis == .x) !n.style.scroll_x else !n.style.scroll) return false;
    const now = scroll_x.scrollOffset(c, id, axis);
    // The content shows between the padding, as layout clamps it.
    const view = n.rect.inset(n.style.padding);
    const step = pageLength(if (axis == .x) view.w else view.h);
    const to = if (dir == .up or dir == .left) now - step else now + step;
    const want = std.math.clamp(to, 0, scroll_x.maxAlong(c, id, axis));
    if (@abs(want - now) <= 0.5) return false;
    scroll_x.setScroll(c, id, axis, want);
    return true;
}

/// The ways a scroll box can still move a page.
pub const Room = packed struct { up: bool = false, down: bool = false, left: bool = false, right: bool = false };

pub fn room(c: *Context, id: u64) Room {
    const i = c.nodeIndex(id) orelse return .{};
    const st = c.nodes.items[i].style;
    var r: Room = .{};
    if (st.scroll) {
        const y = scroll_x.scrollOffset(c, id, .y);
        r.up = y > 0.5;
        r.down = y < scroll_x.maxAlong(c, id, .y) - 0.5;
    }
    if (st.scroll_x) {
        const x = scroll_x.scrollOffset(c, id, .x);
        r.left = x > 0.5;
        r.right = x < scroll_x.maxAlong(c, id, .x) - 0.5;
    }
    return r;
}

/// A scroll box as a host publishes it: a container node holding the
/// elements whose `scroller` it is, inside its `outer` box (0: the view).
pub const Box = struct { id: u64, outer: u64, rect: types.Rect, room: Room };

/// The boxes around `elements` (`Element.scroller`) and the boxes around
/// those, each once and each after its outer box, so a host can make a
/// box's node before the nodes inside it. `rect` is clipped to the view.
/// Owned by `arena`.
pub fn boxes(c: *Context, arena: std.mem.Allocator, elements: []const access.Element) ![]Box {
    var out: std.ArrayList(Box) = .empty;
    for (elements) |e| if (e.scroller != 0) try add(c, arena, &out, e.scroller);
    return out.items;
}

fn add(c: *Context, arena: std.mem.Allocator, out: *std.ArrayList(Box), id: u64) !void {
    for (out.items) |b| if (b.id == id) return;
    const i = c.nodeIndex(id) orelse return;
    const nodes = c.nodes.items;
    var outer: u64 = 0;
    var p = nodes[i].parent;
    while (p != ctx_mod.none) : (p = nodes[p].parent) {
        if (nodes[p].style.scroll or nodes[p].style.scroll_x) {
            outer = nodes[p].id;
            break;
        }
    }
    if (outer != 0) try add(c, arena, out, outer);
    const r = nodes[i].rect;
    const x0 = @max(r.x, 0);
    const y0 = @max(r.y, 0);
    const clipped: types.Rect = .{
        .x = x0,
        .y = y0,
        .w = @max(0, @min(r.x + r.w, c.size.w) - x0),
        .h = @max(0, @min(r.y + r.h, c.size.h) - y0),
    };
    try out.append(arena, .{ .id = id, .outer = outer, .rect = clipped, .room = room(c, id) });
}

/// Which page of how many a box shows along `axis`, for a reader to say
/// after a page scroll ("Page 2 of 5"); the last page is its end.
pub const Page = struct { page: u32, pages: u32 };

pub fn page(c: *Context, id: u64, axis: scroll_x.Axis) Page {
    const i = c.nodeIndex(id) orelse return .{ .page = 1, .pages = 1 };
    const n = c.nodes.items[i];
    const view = n.rect.inset(n.style.padding);
    const step = pageLength(if (axis == .x) view.w else view.h);
    const max = scroll_x.maxAlong(c, id, axis);
    if (max <= 0.5 or step <= 0) return .{ .page = 1, .pages = 1 };
    const pages: u32 = @intFromFloat(@ceil(max / step) + 1);
    const now = scroll_x.scrollOffset(c, id, axis);
    if (now >= max - 0.5) return .{ .page = pages, .pages = pages };
    const at: u32 = @intFromFloat(@round(now / step) + 1);
    return .{ .page = @min(at, pages), .pages = pages };
}

/// What a reader asks: a direction, or the next or previous page, which
/// is down or up, or right or left in a box that scrolls only across.
pub const Want = enum { up, down, left, right, next, previous };

/// Pages box `id` as asked; the page it shows now, along the axis that
/// moved, or null when it did not move. Unlike `scroll`, the page is read
/// after this frame's layout would place it, so the host draws a frame
/// before announcing it.
pub fn pageBy(c: *Context, id: u64, want: Want) ?Page {
    const tries: []const Direction = switch (want) {
        .up => &.{.up},
        .down => &.{.down},
        .left => &.{.left},
        .right => &.{.right},
        .next => &.{ .down, .right },
        .previous => &.{ .up, .left },
    };
    for (tries) |dir| if (scroll(c, id, dir))
        return page(c, id, if (dir == .left or dir == .right) .x else .y);
    return null;
}

test "access scroll: a page keeps a strip of the last one in view" {
    try std.testing.expectEqual(@as(f32, 175), pageLength(200));
    try std.testing.expectEqual(@as(f32, 760), pageLength(800));
    try std.testing.expectEqual(@as(f32, 0), pageLength(0));
}
