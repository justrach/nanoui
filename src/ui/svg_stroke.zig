//! SVG polyline dashing and stroke-to-polygon expansion: miter/round/bevel
//! joins, butt/round/square caps, and a comptime unit-circle LUT for discs.
const std = @import("std");
const geom = @import("svg_geom.zig");
const raster = @import("svg_raster.zig");
const Point = geom.Point;

pub const Cap = enum { butt, round, square };
pub const Join = enum { miter, round, bevel };

pub const StrokeStyle = struct {
    /// Half the width, in pixels.
    half: f32,
    cap: Cap = .butt,
    join: Join = .miter,
    miter_limit: f32 = 4,
    /// Pixels a unit of these points: how fine a round join's circle is.
    detail: f32 = 1,
};

const disc_buckets = [_]usize{ 8, 12, 16, 24, 32, 48, 64 };

const DiscTable = struct {
    pts: [64]Point,
    len: usize,
};

const disc_luts: [disc_buckets.len]DiscTable = blk: {
    @setEvalBranchQuota(10_000);
    var out: [disc_buckets.len]DiscTable = undefined;
    for (disc_buckets, 0..) |bn, bi| {
        var t: DiscTable = .{ .pts = undefined, .len = bn };
        for (0..bn) |i| {
            const a = std.math.tau * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(bn));
            t.pts[i] = .{ @floatCast(@cos(a)), @floatCast(@sin(a)) };
        }
        out[bi] = t;
    }
    break :blk out;
};

/// `pts` cut by a dash pattern (lengths in the same units), each dash to
/// `sink.dash(points)`. A closed polyline is walked back to its start.
pub fn dash(gpa: std.mem.Allocator, pts: []const Point, closed: bool, pattern: []const f32, offset: f32, sink: anytype) !void {
    if (pts.len == 0) return;
    var total: f32 = 0;
    for (pattern) |d| total += d;
    if (total <= 0) return;
    // An odd count repeats to an even one.
    const n = if (pattern.len % 2 == 1) pattern.len * 2 else pattern.len;
    const whole = if (pattern.len % 2 == 1) total * 2 else total;
    var at = @mod(offset, whole);
    var i: usize = 0;
    while (at >= pattern[i % pattern.len]) {
        at -= pattern[i % pattern.len];
        i = (i + 1) % n;
        if (pattern[i % pattern.len] == 0 and at == 0) break;
    }
    var left = pattern[i % pattern.len] - at;
    var cur: std.ArrayList(Point) = .empty;
    defer cur.deinit(gpa);
    var on = i % 2 == 0;
    if (on) try cur.append(gpa, pts[0]);
    const count = if (closed) pts.len + 1 else pts.len;
    var budget: u32 = 200_000;
    var seg: usize = 1;
    var a = pts[0];
    while (seg < count) : (seg += 1) {
        const b = pts[seg % pts.len];
        var rest = dist(a, b);
        const d: Point = if (rest > 0) .{ (b[0] - a[0]) / rest, (b[1] - a[1]) / rest } else .{ 0, 0 };
        var p = a;
        while (rest >= left and budget > 0) : (budget -= 1) {
            p = .{ p[0] + d[0] * left, p[1] + d[1] * left };
            rest -= left;
            if (on) {
                try cur.append(gpa, p);
                try sink.dash(cur.items);
                cur.clearRetainingCapacity();
            } else try cur.append(gpa, p);
            on = !on;
            i = (i + 1) % n;
            left = pattern[i % pattern.len];
        }
        left -= rest;
        if (on) try cur.append(gpa, b);
        a = b;
    }
    if (on and cur.items.len > 0) try sink.dash(cur.items);
}

/// A polyline's stroke as polygons, all wound positive: a quad per segment,
/// a join at each corner, a cap at each open end.
pub fn stroke(p: *raster.Polygons, pts_in: []const Point, closed: bool, s: StrokeStyle) !void {
    // Repeated points carry no direction: dropped.
    const pts = &p.pts;
    pts.clearRetainingCapacity();
    for (pts_in) |q| if (pts.items.len == 0 or dist(pts.items[pts.items.len - 1], q) > 1e-4) try pts.append(p.gpa, q);
    if (closed and pts.items.len > 1 and dist(pts.items[0], pts.items[pts.items.len - 1]) <= 1e-4) _ = pts.pop();
    const v = pts.items;
    if (v.len == 0) return;
    if (v.len == 1) {
        // A dot: only caps that have a shape draw it.
        switch (s.cap) {
            .round => try disc(p, v[0], s.half, s.detail),
            .square => try p.positive(&.{
                .{ v[0][0] - s.half, v[0][1] - s.half },
                .{ v[0][0] + s.half, v[0][1] - s.half },
                .{ v[0][0] + s.half, v[0][1] + s.half },
                .{ v[0][0] - s.half, v[0][1] + s.half },
            }),
            .butt => {},
        }
        return;
    }
    const n = v.len;
    const segs = if (closed) n else n - 1;
    for (0..segs) |i| {
        var a = v[i];
        var b = v[(i + 1) % n];
        const d = unit(a, b);
        if (!closed and s.cap == .square) {
            if (i == 0) a = .{ a[0] - d[0] * s.half, a[1] - d[1] * s.half };
            if (i == segs - 1) b = .{ b[0] + d[0] * s.half, b[1] + d[1] * s.half };
        }
        const nx = -d[1] * s.half;
        const ny = d[0] * s.half;
        try p.positive(&.{
            .{ a[0] + nx, a[1] + ny },
            .{ b[0] + nx, b[1] + ny },
            .{ b[0] - nx, b[1] - ny },
            .{ a[0] - nx, a[1] - ny },
        });
    }
    const first_join: usize = if (closed) 0 else 1;
    const last_join: usize = if (closed) n else n - 1;
    for (first_join..last_join) |i| try join(p, v[(i + n - 1) % n], v[i], v[(i + 1) % n], s);
    if (!closed and s.cap == .round) {
        try disc(p, v[0], s.half, s.detail);
        try disc(p, v[n - 1], s.half, s.detail);
    }
}

fn join(p: *raster.Polygons, a: Point, b: Point, c: Point, s: StrokeStyle) !void {
    const d1 = unit(a, b);
    const d2 = unit(b, c);
    const cross = d1[0] * d2[1] - d1[1] * d2[0];
    const dot = d1[0] * d2[0] + d1[1] * d2[1];
    if (@abs(cross) < 1e-5 and dot > 0) return; // straight on
    if (s.join == .round) return disc(p, b, s.half, s.detail);
    // The outer side: away from the turn.
    const side: f32 = if (cross > 0) -1 else 1;
    const o1: Point = .{ b[0] - d1[1] * s.half * side, b[1] + d1[0] * s.half * side };
    const o2: Point = .{ b[0] - d2[1] * s.half * side, b[1] + d2[0] * s.half * side };
    if (s.join == .miter) {
        // The miter's length over the width is 1 / sin(theta/2).
        const cos_theta = std.math.clamp(-dot, -1, 1);
        const sin_half = @sqrt(@max(0, (1 - cos_theta) / 2));
        if (sin_half > 1e-4 and 1 / sin_half <= s.miter_limit) {
            const mx = (o1[0] + o2[0]) / 2 - b[0];
            const my = (o1[1] + o2[1]) / 2 - b[1];
            const ml = @sqrt(mx * mx + my * my);
            if (ml > 1e-6) {
                const reach = s.half / sin_half;
                const tip: Point = .{ b[0] + mx / ml * reach, b[1] + my / ml * reach };
                return p.positive(&.{ b, o1, tip, o2 });
            }
        }
    }
    try p.positive(&.{ b, o1, o2 });
}

fn disc(p: *raster.Polygons, c: Point, r: f32, detail: f32) !void {
    const raw_n: usize = @intFromFloat(std.math.clamp(@ceil(r * detail * 4), 8, 64));
    const bi: usize = for (disc_buckets, 0..) |bn, idx| {
        if (raw_n <= bn) break idx;
    } else disc_buckets.len - 1;
    const tab = &disc_luts[bi];
    var pts: [64]Point = undefined;
    for (tab.pts[0..tab.len], 0..) |q, i| {
        pts[i] = .{ c[0] + r * q[0], c[1] + r * q[1] };
    }
    try p.positive(pts[0..tab.len]);
}

fn dist(a: Point, b: Point) f32 {
    return @sqrt((b[0] - a[0]) * (b[0] - a[0]) + (b[1] - a[1]) * (b[1] - a[1]));
}

fn unit(a: Point, b: Point) Point {
    const l = @max(dist(a, b), 1e-6);
    return .{ (b[0] - a[0]) / l, (b[1] - a[1]) / l };
}
