//! A scroll box moved a page for assistive clients, from the last frame's
//! layout: what VoiceOver's three-finger swipe, TalkBack's scroll actions
//! and UI Automation's ScrollPattern ask for. No host calls it yet
//! (`tools/platform_matrix.zig`). Offsets set here are clamped by the next
//! layout, which draws the change. An element is brought into view with
//! `Context.reveal` (`scroll_x.zig`).
const std = @import("std");
const Context = @import("context.zig").Context;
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
    const page = pageLength(if (axis == .x) view.w else view.h);
    const to = if (dir == .up or dir == .left) now - page else now + page;
    const want = std.math.clamp(to, 0, scroll_x.maxAlong(c, id, axis));
    if (@abs(want - now) <= 0.5) return false;
    scroll_x.setScroll(c, id, axis, want);
    return true;
}

test "access scroll: a page keeps a strip of the last one in view" {
    try std.testing.expectEqual(@as(f32, 175), pageLength(200));
    try std.testing.expectEqual(@as(f32, 760), pageLength(800));
    try std.testing.expectEqual(@as(f32, 0), pageLength(0));
}
