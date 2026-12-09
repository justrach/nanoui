//! The once-per-landing rule (`detents.zig`): entering, resting, leaving
//! and coming back, jitter on an edge, neighbours, and moves that aren't
//! drags.
const std = @import("std");
const testing = std.testing;
const d = @import("detents.zig");

const thirds = [_]f32{ 1.0 / 3.0, 0.5, 2.0 / 3.0 };
const snap: d.Detents.Options = .{ .radius = 0.03, .hysteresis = 0.01 };

/// Feeds `values` as one drag (the first is where it starts) and writes
/// what each frame answered.
fn drag(det: *d.Detents, targets: []const f32, o: d.Detents.Options, values: []const f32, out: []?usize) void {
    det.reset();
    for (values, out) |v, *r| r.* = det.update(v, targets, o, .drag);
}

fn expectFires(want: []const ?usize, got: []const ?usize) !void {
    try testing.expectEqualSlices(?usize, want, got);
}

test "detents: entering a target fires once, resting in it never again" {
    var det: d.Detents = .{};
    var got: [6]?usize = undefined;
    drag(&det, &thirds, snap, &.{ 0.40, 0.45, 0.48, 0.49, 0.50, 0.51 }, &got);
    try expectFires(&.{ null, null, 1, null, null, null }, &got);
    try testing.expectEqual(@as(?usize, 1), det.at);
}

test "detents: leaving past the hysteresis and coming back fires again" {
    var det: d.Detents = .{};
    var got: [5]?usize = undefined;
    // In at 0.5, out to 0.45 (0.05 away: past 0.03 + 0.01), back in.
    drag(&det, &thirds, snap, &.{ 0.40, 0.50, 0.45, 0.42, 0.49 }, &got);
    try expectFires(&.{ null, 1, null, null, 1 }, &got);
}

test "detents: jitter across the edge stays quiet until the value really leaves" {
    var det: d.Detents = .{};
    var got: [8]?usize = undefined;
    // The edge is 0.47; 0.465 is past it but inside the release band (0.46).
    drag(&det, &thirds, snap, &.{ 0.44, 0.471, 0.469, 0.471, 0.465, 0.4705, 0.461, 0.472 }, &got);
    try expectFires(&.{ null, 1, null, null, null, null, null, null }, &got);
    // Out past the band (0.459 < 0.46), then the edge again: a new landing.
    try testing.expectEqual(@as(?usize, null), det.update(0.459, &thirds, snap, .drag));
    try testing.expectEqual(@as(?usize, null), det.at);
    try testing.expectEqual(@as(?usize, 1), det.update(0.471, &thirds, snap, .drag));
}

test "detents: crossing from one target to its neighbour fires the neighbour once" {
    const close = [_]f32{ 0.0, 0.05 };
    const o: d.Detents.Options = .{ .radius = 0.03, .hysteresis = 0.01 };
    var det: d.Detents = .{};
    var got: [7]?usize = undefined;
    // The zones overlap between 0.02 and 0.03; the midpoint is 0.025.
    drag(&det, &close, o, &.{ -0.1, 0.0, 0.02, 0.026, 0.024, 0.04, 0.05 }, &got);
    // 0.026 and 0.024 are on the midpoint, neither clearly nearer: no
    // flicker. 0.04 is nearer the second by more than the hysteresis.
    try expectFires(&.{ null, 0, null, null, null, 1, null }, &got);
    // And back: the first fires once when it is clearly nearer again.
    try testing.expectEqual(@as(?usize, null), det.update(0.025, &close, o, .drag));
    try testing.expectEqual(@as(?usize, 0), det.update(0.01, &close, o, .drag));
    try testing.expectEqual(@as(?usize, null), det.update(0.0, &close, o, .drag));
}

test "detents: targets closer than the hysteresis still each land" {
    const tight = [_]f32{ 0.0, 0.004 };
    const o: d.Detents.Options = .{ .radius = 0.003, .hysteresis = 0.01 };
    var det: d.Detents = .{};
    var got: [4]?usize = undefined;
    drag(&det, &tight, o, &.{ -0.1, 0.0, 0.004, 0.0 }, &got);
    try expectFires(&.{ null, 0, 1, 0 }, &got);
}

test "detents: a move that isn't a drag never fires, and a drag starting in a target doesn't either" {
    var det: d.Detents = .{};
    det.reset();
    // A programmatic move (a spring settling, a key) through every target.
    for ([_]f32{ 0.2, 1.0 / 3.0, 0.5, 2.0 / 3.0, 0.5 }) |v|
        try testing.expectEqual(@as(?usize, null), det.update(v, &thirds, snap, .other));
    // It rests on 0.5; a drag starting there and moving within it is quiet.
    try testing.expectEqual(@as(?usize, null), det.update(0.5, &thirds, snap, .drag));
    try testing.expectEqual(@as(?usize, null), det.update(0.51, &thirds, snap, .drag));
    // Dragged on to the next target: that lands.
    try testing.expectEqual(@as(?usize, 2), det.update(0.66, &thirds, snap, .drag));
}

test "detents: the first value after a reset is where the drag starts, not a landing" {
    var det: d.Detents = .{};
    det.reset();
    try testing.expectEqual(@as(?usize, null), det.update(0.5, &thirds, snap, .drag));
    try testing.expectEqual(@as(?usize, 1), det.at);
    // A stale target from an old drag does not make a new drag's start fire.
    det.at = 0;
    det.reset();
    try testing.expectEqual(@as(?usize, null), det.update(0.5, &thirds, snap, .drag));
}

test "detents: an end stop is a target of radius zero" {
    const stops = [_]f32{ 0.1, 0.9 };
    const o: d.Detents.Options = .{ .radius = 0, .hysteresis = 0.02 };
    var det: d.Detents = .{};
    var got: [6]?usize = undefined;
    // Clamped at 0.1 for three frames, off it by less than the band, back.
    drag(&det, &stops, o, &.{ 0.3, 0.1, 0.1, 0.1, 0.11, 0.1 }, &got);
    try expectFires(&.{ null, 0, null, null, null, null }, &got);
    try testing.expectEqual(@as(?usize, null), det.update(0.13, &stops, o, .drag));
    try testing.expectEqual(@as(?usize, 0), det.update(0.1, &stops, o, .drag));
    try testing.expectEqual(@as(?usize, 1), det.update(0.9, &stops, o, .drag));
}

test "detents: no targets, fewer targets, and NaN are quiet" {
    var det: d.Detents = .{};
    det.reset();
    try testing.expectEqual(@as(?usize, null), det.update(0.5, &.{}, snap, .drag));
    try testing.expectEqual(@as(?usize, 1), det.update(0.5, &thirds, snap, .drag));
    // The target list shrank under the value: no out-of-range index.
    try testing.expectEqual(@as(?usize, null), det.update(0.5, thirds[0..1], snap, .drag));
    try testing.expectEqual(@as(?usize, null), det.update(std.math.nan(f32), &thirds, snap, .drag));
    try testing.expectEqual(@as(?usize, null), det.at);
}

test "detents: a random walk fires only on an entry, and on every clean one" {
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    const r = prng.random();
    var det: d.Detents = .{};
    det.reset();
    var v: f32 = 0.2;
    _ = det.update(v, &thirds, snap, .drag);
    // Since each target last fired, has the value been past its band?
    var left = [_]bool{ true, true, true };
    var fires: usize = 0;
    for (0..20_000) |_| {
        const prev_at = det.at;
        v = std.math.clamp(v + (r.float(f32) - 0.5) * 0.02, 0, 1);
        const got = det.update(v, &thirds, snap, .drag);
        if (got) |j| {
            fires += 1;
            // The thirds' bands don't overlap: a repeat needs a real exit.
            try testing.expect(left[j]);
            try testing.expect(prev_at != j);
            left[j] = false;
        }
        for (thirds, 0..) |t, i| if (@abs(v - t) > snap.radius + snap.hysteresis) {
            left[i] = true;
        };
        // Clean entry: was in no band, now within a radius of exactly one.
        if (prev_at == null) {
            var n: usize = 0;
            for (thirds) |t| n += @intFromBool(@abs(v - t) <= snap.radius);
            if (n == 1) try testing.expect(got != null);
        }
    }
    try testing.expect(fires > 10);
}

test "steps: each crossing into a slot fires once, jitter on an edge doesn't" {
    // Three tabs 100 wide: slots split at their midpoints.
    const edges = [_]f32{ 50, 150, 250 };
    var s: d.Steps = .{};
    s.reset();
    try testing.expectEqual(@as(?usize, null), s.update(10, &edges, 4, .drag));
    try testing.expectEqual(@as(?usize, 0), s.at);
    try testing.expectEqual(@as(?usize, null), s.update(40, &edges, 4, .drag));
    // Over the edge by less than the band: still slot 0 (show `at`, so the
    // picture and the click change together).
    try testing.expectEqual(@as(?usize, null), s.update(53, &edges, 4, .drag));
    try testing.expectEqual(@as(?usize, 1), s.update(55, &edges, 4, .drag));
    // Back and forth over 50 within the 4-point band: quiet.
    for ([_]f32{ 49, 51, 47, 53, 46.5 }) |x| try testing.expectEqual(@as(?usize, null), s.update(x, &edges, 4, .drag));
    // Really back: slot 0 again.
    try testing.expectEqual(@as(?usize, 0), s.update(45, &edges, 4, .drag));
    // A fast move skipping a slot lands on where it ends up.
    try testing.expectEqual(@as(?usize, 3), s.update(300, &edges, 4, .drag));
    try testing.expectEqual(@as(?usize, null), s.update(400, &edges, 4, .drag));
}

test "steps: not a drag, or the drag's first value, never fires" {
    const edges = [_]f32{ 50, 150 };
    var s: d.Steps = .{};
    s.reset();
    try testing.expectEqual(@as(?usize, null), s.update(100, &edges, 4, .drag));
    try testing.expectEqual(@as(?usize, null), s.update(10, &edges, 4, .other));
    try testing.expectEqual(@as(?usize, null), s.update(200, &edges, 4, .other));
    try testing.expectEqual(@as(?usize, 2), s.at);
    try testing.expectEqual(@as(?usize, 1), s.update(100, &edges, 4, .drag));
    try testing.expectEqual(@as(?usize, null), s.update(std.math.nan(f32), &edges, 4, .drag));
    try testing.expectEqual(@as(?usize, 1), s.at);
}

test "zones: entering a drop target fires once; its edge holds by the hysteresis" {
    const zones = [_]d.Rect{
        .{ .x = 600, .y = 40, .w = 200, .h = 500 },
        .{ .x = 0, .y = 560, .w = 560, .h = 200 },
    };
    var z: d.Zones = .{};
    z.reset();
    try testing.expectEqual(@as(?usize, null), z.update(.{ .x = 300, .y = 300 }, &zones, 6, .drag));
    try testing.expectEqual(@as(?usize, 0), z.update(.{ .x = 601, .y = 300 }, &zones, 6, .drag));
    for ([_]f32{ 599, 602, 596, 650 }) |x| try testing.expectEqual(@as(?usize, null), z.update(.{ .x = x, .y = 300 }, &zones, 6, .drag));
    // Out past the band, then in again.
    try testing.expectEqual(@as(?usize, null), z.update(.{ .x = 590, .y = 300 }, &zones, 6, .drag));
    try testing.expectEqual(@as(?usize, null), z.at);
    try testing.expectEqual(@as(?usize, 0), z.update(.{ .x = 610, .y = 300 }, &zones, 6, .drag));
    // Straight across to the other target.
    try testing.expectEqual(@as(?usize, 1), z.update(.{ .x = 300, .y = 600 }, &zones, 6, .drag));
    // Not a drag: quiet, though it moves the zone.
    try testing.expectEqual(@as(?usize, null), z.update(.{ .x = 700, .y = 300 }, &zones, 6, .other));
    try testing.expectEqual(@as(?usize, 0), z.at);
}

test "detents: where targets overlap, the nearer one is entered; on a tie, the first" {
    // Radii overlapping between 0.125 and 0.375 (exact binary values).
    const pair = [_]f32{ 0, 0.5 };
    const o: d.Detents.Options = .{ .radius = 0.375, .hysteresis = 0.0625 };
    var det: d.Detents = .{};
    det.reset();
    _ = det.update(-1, &pair, o, .drag);
    try testing.expectEqual(@as(?usize, 1), det.update(0.375, &pair, o, .drag));
    det.reset();
    _ = det.update(-1, &pair, o, .drag);
    try testing.expectEqual(@as(?usize, 0), det.update(0.25, &pair, o, .drag));
}

test "detents: a reset forgets the last drag's target" {
    const close = [_]f32{ 0.0, 0.05 };
    const o: d.Detents.Options = .{ .radius = 0.03, .hysteresis = 0.01 };
    var det: d.Detents = .{};
    det.reset();
    _ = det.update(-1, &close, o, .drag);
    try testing.expectEqual(@as(?usize, 0), det.update(0, &close, o, .drag));
    det.reset();
    try testing.expectEqual(@as(?usize, null), det.at);
    // A new drag starting nearer the second target rests in it: moving on
    // within it is no landing.
    try testing.expectEqual(@as(?usize, null), det.update(0.026, &close, o, .drag));
    try testing.expectEqual(@as(?usize, null), det.update(0.04, &close, o, .drag));
}

test "steps: an edge belongs to the slot above it, and the band ends where it says" {
    const edges = [_]f32{ 50, 150 };
    var s: d.Steps = .{};
    s.reset();
    _ = s.update(50, &edges, 4, .drag);
    try testing.expectEqual(@as(?usize, 1), s.at);
    s.reset();
    _ = s.update(10, &edges, 4, .drag);
    // 54 is the band's end (50 + 4): out of slot 0.
    try testing.expectEqual(@as(?usize, null), s.update(53.5, &edges, 4, .drag));
    try testing.expectEqual(@as(?usize, 1), s.update(54, &edges, 4, .drag));
}

test "steps and zones: fewer edges or targets under the value are no out-of-range index" {
    const edges = [_]f32{ 50, 150, 250 };
    var s: d.Steps = .{};
    s.reset();
    _ = s.update(300, &edges, 4, .drag);
    try testing.expectEqual(@as(?usize, 3), s.at);
    try testing.expectEqual(@as(?usize, null), s.update(300, edges[0..2], 4, .other));
    try testing.expectEqual(@as(?usize, 2), s.at);
    const zones = [_]d.Rect{ .{ .x = 0, .y = 0, .w = 10, .h = 10 }, .{ .x = 20, .y = 0, .w = 10, .h = 10 } };
    var z: d.Zones = .{};
    z.reset();
    _ = z.update(.{ .x = 25, .y = 5 }, &zones, 2, .drag);
    try testing.expectEqual(@as(?usize, 1), z.at);
    try testing.expectEqual(@as(?usize, null), z.update(.{ .x = 25, .y = 5 }, zones[0..1], 2, .drag));
    try testing.expectEqual(@as(?usize, null), z.at);
}

test "zones: the hysteresis holds on every edge, not only the sides" {
    const zones = [_]d.Rect{.{ .x = 0, .y = 560, .w = 560, .h = 200 }};
    var z: d.Zones = .{};
    z.reset();
    _ = z.update(.{ .x = 300, .y = 300 }, &zones, 6, .drag);
    try testing.expectEqual(@as(?usize, 0), z.update(.{ .x = 300, .y = 561 }, &zones, 6, .drag));
    // Up over the top edge by less than the band, and down past the bottom.
    for ([_]f32{ 557, 562, 555, 762, 765 }) |y| try testing.expectEqual(@as(?usize, null), z.update(.{ .x = 300, .y = y }, &zones, 6, .drag));
    try testing.expectEqual(@as(?usize, 0), z.at);
}
