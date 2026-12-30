//! Two fingers on a touch screen, measured the same on every touch host:
//! how far apart they are, and how far the line between them turned.

const std = @import("std");
const types = @import("types.zig");

/// The distance between the fingers.
pub fn spread(a: types.Point, b: types.Point) f32 {
    return @sqrt((a.x - b.x) * (a.x - b.x) + (a.y - b.y) * (a.y - b.y));
}

/// The direction from `a` to `b`, in radians; with y down, a larger angle
/// is further clockwise on screen.
pub fn angle(a: types.Point, b: types.Point) f32 {
    return std.math.atan2(b.y - a.y, b.x - a.x);
}

/// How far the line between the fingers turned from angle `before` to
/// `after`, the short way round: within -pi and pi, positive clockwise.
/// Fingers too close together have no reliable direction: no turn.
pub fn turn(before: f32, after: f32, apart: f32) f32 {
    if (!(apart > 1)) return 0;
    var d = after - before;
    while (d > std.math.pi) d -= 2 * std.math.pi;
    while (d < -std.math.pi) d += 2 * std.math.pi;
    return d;
}

const testing = std.testing;

test "two fingers: the spread is the distance between them" {
    try testing.expectApproxEqAbs(@as(f32, 5), spread(.{ .x = 1, .y = 2 }, .{ .x = 4, .y = 6 }), 1e-5);
}

test "two fingers: a quarter turn clockwise on screen is plus a half pi" {
    const before = angle(.{ .x = 0, .y = 0 }, .{ .x = 10, .y = 0 });
    const after = angle(.{ .x = 0, .y = 0 }, .{ .x = 0, .y = 10 });
    try testing.expectApproxEqAbs(std.math.pi / 2.0, turn(before, after, 10), 1e-5);
    try testing.expectApproxEqAbs(-std.math.pi / 2.0, turn(after, before, 10), 1e-5);
}

test "two fingers: a turn across the line behind them goes the short way" {
    // From just above the left-pointing line to just below it: a small
    // turn, not almost a whole one.
    const before = angle(.{ .x = 0, .y = 0 }, .{ .x = -10, .y = -0.1 });
    const after = angle(.{ .x = 0, .y = 0 }, .{ .x = -10, .y = 0.1 });
    const d = turn(before, after, 10);
    try testing.expect(@abs(d) < 0.05);
    try testing.expect(d < 0);
    // And back again, the other way across it.
    const back = turn(after, before, 10);
    try testing.expect(@abs(back) < 0.05);
    try testing.expect(back > 0);
}

test "two fingers: fingers on top of each other do not turn" {
    try testing.expectEqual(@as(f32, 0), turn(0, 2, 0.5));
}
