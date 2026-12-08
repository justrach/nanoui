//! An opt-in horizontal gesture for a wheel-driven text page.
const std = @import("std");
const Context = @import("context.zig").Context;
const Point = @import("types.zig").Point;
const Swipe = @import("input.zig").Swipe;

/// Register the current text page for swipes and take its pending event, if
/// any. Call after interact(.{ .text = true }). Keep equivalent keyboard
/// and accessibility actions available separately.
pub fn track(c: *Context, index: u32) ?Swipe {
    const node = c.node(index);
    node.swipe_input = true;
    const event = c.input.swipe orelse return null;
    if (event.owner != node.id) return null;
    c.input.swipe = null;
    return event;
}

pub fn ownerAt(c: *const Context, point: Point) ?u64 {
    var i = c.hits.items.len;
    while (i > 0) {
        i -= 1;
        const hit = c.hits.items[i];
        if (!hit.rect.contains(point)) continue;
        return if (hit.wheel and hit.text and hit.swipe) hit.id else null;
    }
    return null;
}

pub fn classify(start: Point, end: Point) ?f32 {
    const dx = end.x - start.x;
    const dy = end.y - start.y;
    return if (@abs(dx) >= 40 and @abs(dx) > 2 * @abs(dy)) dx else null;
}

pub fn release(c: *Context, owner: ?u64, start: Point, end: Point) bool {
    const id = owner orelse return false;
    if (ownerAt(c, start) != id) return false;
    const dx = classify(start, end) orelse return false;
    c.input.swipe = .{ .owner = id, .at = start, .dx = dx };
    return true;
}

test "horizontal swipe uses the final sample and rejects short or diagonal paths" {
    const start: Point = .{ .x = 50, .y = 100 };
    try std.testing.expectEqual(@as(?f32, 40), classify(start, .{ .x = 90, .y = 119 }));
    try std.testing.expectEqual(@as(?f32, -40), classify(start, .{ .x = 10, .y = 100 }));
    try std.testing.expectEqual(@as(?f32, null), classify(start, .{ .x = 89, .y = 100 }));
    try std.testing.expectEqual(@as(?f32, null), classify(start, .{ .x = 90, .y = 120 }));
}
