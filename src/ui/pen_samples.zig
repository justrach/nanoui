//! A pen's path between two frames, and what the system says about it
//! beyond its latest point: every sample the pen took since the last frame
//! (`Input.pen_samples`), where it is expected next (`Input.pen_predicted`),
//! late values for samples already reported (`Input.pen_revised`), and an
//! Apple Pencil's double-tap and squeeze (`Input.pen_gesture`). A drawing
//! view strokes through the samples rather than from frame to frame, which
//! is what keeps a fast curve round.
const std = @import("std");
const types = @import("types.zig");
const Pen = @import("pen.zig").Pen;
const Context = @import("context.zig").Context;

pub const Sample = struct {
    at: types.Point,
    pen: Pen,
    /// Seconds on the host's monotonic clock (`CACurrentMediaTime` on iOS).
    time: f64 = 0,
    /// Nonzero while some of `pen` is the system's estimate: a sample in a
    /// later `Input.pen_revised` with the same index has the real values.
    estimate: u32 = 0,
};

/// At most `cap` samples, oldest first. Full, a new one replaces the
/// newest, so the pen's latest point is never the one lost.
pub fn List(comptime cap: usize) type {
    return struct {
        buf: [cap]Sample = undefined,
        len: u8 = 0,

        const Self = @This();
        pub const capacity = cap;

        pub fn items(l: *const Self) []const Sample {
            return l.buf[0..l.len];
        }

        pub fn push(l: *Self, s: Sample) void {
            if (l.len < cap) {
                l.buf[l.len] = s;
                l.len += 1;
            } else l.buf[cap - 1] = s;
        }

        pub fn clear(l: *Self) void {
            l.len = 0;
        }

        pub fn last(l: *const Self) ?Sample {
            return if (l.len == 0) null else l.buf[l.len - 1];
        }
    };
}

/// An Apple Pencil reports 240 samples a second; a frame comes 60 or 120
/// times a second, or later when one is slow.
pub const Trail = List(48);
pub const Predicted = List(8);
/// Every sample of a frame may have been an estimate.
pub const Revised = List(Trail.capacity);

/// Adds a point to a frame's samples. A hovering pen asks for no frame the
/// view doesn't want, so its points pile up; a press starts without them, or
/// they would take the room of its first ones. The point where a stroke
/// before it was lifted stays, and keeps the two apart.
pub fn add(l: *Trail, s: Sample) void {
    if (s.pen.contact) while (l.len > 0 and !l.buf[l.len - 1].pen.contact) : (l.len -= 1) {
        if (l.len > 1 and l.buf[l.len - 2].pen.contact) break;
    };
    l.push(s);
}

/// What the user chose for a Pencil gesture in Settings (UIKit's
/// `UIPencilPreferredAction`). A view honours it: `switch_eraser` swaps
/// between its current tool and the eraser, `switch_previous` to the tool
/// before, the palettes show its colours or ink. `run_system_shortcut` and
/// `ignore` are the system's: the view does nothing.
pub const Action = enum(u8) {
    ignore,
    switch_eraser,
    switch_previous,
    show_color_palette,
    show_ink_attributes,
    show_contextual_palette,
    run_system_shortcut,

    pub fn fromUIKit(raw: isize) Action {
        return if (raw >= 0 and raw <= @backingInt(Action.run_system_shortcut)) @fromBackingInt(@as(u8, @intCast(raw))) else .ignore;
    }
};

/// A double-tap on the Pencil's flat side (2nd generation, Pro), or a
/// squeeze (Pro), let go.
pub const Gesture = struct {
    kind: enum { tap, squeeze },
    preferred: Action,
    /// Where the pen hovered when it came, and how (iPadOS 17.5, on an
    /// iPad that senses hover): a palette opens there.
    at: ?types.Point = null,
    hover: ?Pen = null,
};

/// Box `index` is a canvas the pen draws on: a pen pressed on it drags in
/// it as a mouse does, where on a touch screen it would otherwise scroll
/// what holds it, as a finger does. Fingers still scroll (and, unless
/// `Input.pen_only_drawing`, a view may let them draw). Call each frame,
/// after the box's `interact`.
pub fn draws(c: *Context, index: u32) void {
    c.node(index).pen_input = true;
}

/// The pointer is over a box that takes the pen (`draws`).
pub fn overCanvas(c: *const Context) bool {
    return c.hot != 0 and c.hot_index < c.nodes.items.len and c.nodes.items[c.hot_index].pen_input;
}

/// Whether a pen that lands at `at` draws there. The pointer is over that
/// canvas from then on, and stays where it was over anything else.
pub fn lands(c: *Context, at: types.Point) bool {
    const before = c.input.mouse;
    c.input.mouse = at;
    c.updateHot();
    if (overCanvas(c)) return true;
    c.input.mouse = before;
    c.updateHot();
    return false;
}

const testing = std.testing;

test "a full list keeps the oldest samples and the newest" {
    var l: List(3) = .{};
    for (0..5) |i| l.push(.{ .at = .{ .x = @floatFromInt(i) }, .pen = .{} });
    try testing.expectEqual(@as(usize, 3), l.items().len);
    try testing.expectEqual(@as(f32, 0), l.items()[0].at.x);
    try testing.expectEqual(@as(f32, 1), l.items()[1].at.x);
    try testing.expectEqual(@as(f32, 4), l.last().?.at.x);
    l.clear();
    try testing.expect(l.last() == null);
}

test "a press starts without the points the pen hovered over" {
    const hover: Pen = .{};
    const tip: Pen = .{ .contact = true };
    var l: Trail = .{};
    for (0..Trail.capacity + 9) |i| add(&l, .{ .at = .{ .x = @floatFromInt(i) }, .pen = hover });
    try testing.expectEqual(Trail.capacity, l.items().len);
    for (0..3) |i| add(&l, .{ .at = .{ .x = @floatFromInt(100 + i) }, .pen = tip });
    try testing.expectEqual(@as(usize, 3), l.items().len);
    for (l.items(), 100..) |s, x| try testing.expectEqual(@as(f32, @floatFromInt(x)), s.at.x);
    // Lifted, moved over the glass and pressed again before a frame.
    for (0..4) |i| add(&l, .{ .at = .{ .x = @floatFromInt(200 + i) }, .pen = hover });
    add(&l, .{ .at = .{ .x = 300 }, .pen = tip });
    try testing.expectEqual(@as(usize, 5), l.items().len);
    try testing.expectEqual(@as(f32, 200), l.items()[3].at.x);
    try testing.expect(!l.items()[3].pen.contact);
    try testing.expectEqual(@as(f32, 300), l.last().?.at.x);
}

test "a frame's samples can all be revised" {
    try testing.expect(Revised.capacity >= Trail.capacity);
}

test "unknown preferred actions read as ignore" {
    try testing.expectEqual(Action.switch_eraser, Action.fromUIKit(1));
    try testing.expectEqual(Action.run_system_shortcut, Action.fromUIKit(6));
    try testing.expectEqual(Action.ignore, Action.fromUIKit(99));
    try testing.expectEqual(Action.ignore, Action.fromUIKit(-1));
}
