//! When a drag has landed somewhere, so a haptic (`haptics.perform`) plays
//! once as it lands and not on every frame it rests there. Three shapes of
//! landing, all fed the dragged value every frame:
//!
//! - `Detents`: a value near one of a list of snap targets (a divider's
//!   thirds and half, a slider's ends, a guide).
//! - `Steps`: a value crossing into slot N of a row split at edges (a tab
//!   reordered across its neighbours, a stepped slider).
//! - `Zones`: a point inside one of a list of drop targets.
//!
//! Each answers "fire now" exactly once per entry: not while resting, not
//! again until the value has left by `hysteresis` more than it took to
//! enter (so a pointer jittering on an edge stays quiet), and never when
//! the frame's input is not a drag (a programmatic move, a key, a spring
//! settling). The first value after `reset` is where the drag starts, not
//! a landing. Platform-free: tested on every host.
const std = @import("std");
const types = @import("../ui/types.zig");

pub const Point = types.Point;
pub const Rect = types.Rect;

/// What the value is doing this frame. Only a drag lands.
pub const Input = enum { drag, other };

/// Snap targets on one axis: target `i` holds values within `radius` of
/// `targets[i]`.
pub const Detents = struct {
    /// The target the value is in, or null.
    at: ?usize = null,
    /// A value has been seen since `reset`: the first is never a landing.
    seen: bool = false,

    pub const Options = struct {
        /// How near a target counts as on it.
        radius: f32,
        /// How much farther than `radius` the value must go to leave.
        hysteresis: f32 = 0,
    };

    /// A new drag (or new targets): forget where the value was.
    pub fn reset(d: *Detents) void {
        d.* = .{};
    }

    /// This frame's value. Answers the target just landed on, if any.
    pub fn update(d: *Detents, value: f32, targets: []const f32, opts: Options, input: Input) ?usize {
        const was = d.at;
        d.at = inside(d.at, value, targets, opts);
        return landed(&d.seen, was, d.at, input);
    }

    fn inside(at: ?usize, v: f32, targets: []const f32, o: Options) ?usize {
        if (at) |i| if (i < targets.len) {
            const di = @abs(v - targets[i]);
            // Still within the release band: kept, unless a neighbour the
            // value has entered is clearly nearer (by the hysteresis, or by
            // half their distance where they are closer than that).
            if (di <= o.radius + o.hysteresis) {
                if (nearest(v, targets, o.radius)) |j| if (j != i) {
                    const margin = @min(o.hysteresis, @abs(targets[i] - targets[j]) / 2);
                    if (@abs(v - targets[j]) + margin < di) return j;
                };
                return i;
            }
        };
        return nearest(v, targets, o.radius);
    }

    fn nearest(v: f32, targets: []const f32, radius: f32) ?usize {
        var best: ?usize = null;
        var best_d: f32 = 0;
        for (targets, 0..) |t, j| {
            const dj = @abs(v - t);
            if (!(dj <= radius)) continue;
            if (best == null or dj < best_d) {
                best = j;
                best_d = dj;
            }
        }
        return best;
    }
};

/// Slots along one axis split at ascending `edges`: slot 0 lies below
/// `edges[0]`, slot `k` between `edges[k-1]` and `edges[k]`, and slot
/// `edges.len` above the last.
pub const Steps = struct {
    /// The slot the value is in, or null before the first value.
    at: ?usize = null,
    seen: bool = false,

    pub fn reset(s: *Steps) void {
        s.* = .{};
    }

    /// This frame's value. Answers the slot just crossed into, if any.
    pub fn update(s: *Steps, value: f32, edges: []const f32, hysteresis: f32, input: Input) ?usize {
        const was = s.at;
        s.at = slotOf(s.at, value, edges, hysteresis);
        return landed(&s.seen, was, s.at, input);
    }

    fn slotOf(at: ?usize, v: f32, edges: []const f32, h: f32) ?usize {
        if (std.math.isNan(v)) return at;
        if (at) |k| if (k <= edges.len) {
            const lo = if (k == 0) -std.math.inf(f32) else edges[k - 1] - h;
            const hi = if (k == edges.len) std.math.inf(f32) else edges[k] + h;
            if (v >= lo and v < hi) return k;
        };
        var k: usize = 0;
        while (k < edges.len and v >= edges[k]) k += 1;
        return k;
    }
};

/// Drop targets: zone `i` holds points inside `rects[i]`; the zone a point
/// is in holds it until it is `hysteresis` outside.
pub const Zones = struct {
    at: ?usize = null,
    seen: bool = false,

    pub fn reset(z: *Zones) void {
        z.* = .{};
    }

    /// This frame's point. Answers the zone just entered, if any.
    pub fn update(z: *Zones, p: Point, rects: []const Rect, hysteresis: f32, input: Input) ?usize {
        const was = z.at;
        z.at = zoneOf(z.at, p, rects, hysteresis);
        return landed(&z.seen, was, z.at, input);
    }

    fn zoneOf(at: ?usize, p: Point, rects: []const Rect, h: f32) ?usize {
        if (at) |i| if (i < rects.len) {
            const r = rects[i];
            const grown: Rect = .{ .x = r.x - h, .y = r.y - h, .w = r.w + 2 * h, .h = r.h + 2 * h };
            if (grown.contains(p)) return i;
        };
        for (rects, 0..) |r, i| if (r.contains(p)) return i;
        return null;
    }
};

/// Fire when a drag frame finds the value somewhere it wasn't, the first
/// value after a reset aside.
fn landed(seen: *bool, was: ?usize, now: ?usize, input: Input) ?usize {
    const first = !seen.*;
    seen.* = true;
    if (first or input != .drag) return null;
    const j = now orelse return null;
    if (was) |i| if (i == j) return null;
    return j;
}

test {
    _ = @import("tests_detents.zig");
}
