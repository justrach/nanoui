//! Walk clusters in drawing order. An insertion point can belong to the
//! preceding or following logical cluster, at opposite ends of an RTL run.
const Glyph = @import("text_layout.zig").Glyph;
const selection = @import("text_selection.zig");

pub fn hasRtl(gs: []const Glyph) bool {
    for (gs) |g| if (g.rtl) return true;
    return false;
}

const Cluster = struct {
    start: usize,
    end: usize,
    before: f32,
    after: f32,
};

const Clusters = struct {
    gs: []const Glyph,
    // Long lines can exceed Pango’s coordinate range. Accumulate in f64
    // to avoid losing fractional advances before the final conversion.
    pen: f64 = 0,

    fn next(it: *Clusters) ?Cluster {
        if (it.gs.len == 0) return null;
        const g = it.gs[0];
        const left = it.pen;
        while (it.gs.len > 0 and it.gs[0].index == g.index and it.gs[0].cluster_end == g.cluster_end) {
            it.pen += it.gs[0].advance;
            it.gs = it.gs[1..];
        }
        return .{
            .start = g.index,
            .end = g.cluster_end,
            .before = @floatCast(if (g.rtl) it.pen else left),
            .after = @floatCast(if (g.rtl) left else it.pen),
        };
    }
};

pub const Edges = struct {
    previous: ?f32 = null,
    following: ?f32 = null,

    pub fn x(e: Edges, upstream: bool) ?f32 {
        return if (upstream) e.previous orelse e.following else e.following orelse e.previous;
    }
};

pub fn edges(gs: []const Glyph, at: usize) Edges {
    var e: Edges = .{};
    var it: Clusters = .{ .gs = gs };
    while (it.next()) |k| {
        if (k.start == at) e.following = k.before;
        if (k.end == at) e.previous = k.after;
    }
    return e;
}

pub const Segments = struct {
    it: Clusters,
    lo: usize,
    hi: usize,
    // Native caret coordinates for endpoints inside a ligature.
    from: ?f32 = null,
    to: ?f32 = null,

    pub fn init(gs: []const Glyph, lo: usize, hi: usize) Segments {
        return .{ .it = .{ .gs = gs }, .lo = lo, .hi = hi };
    }

    pub fn next(r: *Segments) ?[2]f32 {
        var span: ?[2]f32 = null;
        while (r.it.next()) |k| {
            if (k.end <= r.lo or k.start >= r.hi) {
                if (span != null) break;
                continue;
            }
            const a = if (k.start < r.lo) r.from orelse k.before else k.before;
            const b = if (k.end > r.hi) r.to orelse k.after else k.after;
            if (span) |*s| {
                s[0] = @min(s[0], a, b);
                s[1] = @max(s[1], a, b);
            } else span = .{ @min(a, b), @max(a, b) };
        }
        return span;
    }
};

pub const Stop = struct {
    at: usize,
    x: f32,
    upstream: bool,

    fn consider(best: *?Stop, stop: Stop, origin: f32, right: bool, arrival: bool) void {
        const delta = if (right) stop.x - origin else origin - stop.x;
        if (delta <= 0.001) return;
        if (best.*) |old| {
            const d = @abs(old.x - origin);
            if (delta > d or (delta == d and !arrival)) return;
        }
        best.* = stop;
    }
};

/// At coincident edges, prefer the cluster the caret just traversed.
/// Only query the shaper inside a ligature, where advances cannot tell
/// how the font distributes the component characters.
pub fn move(line: anytype, origin: f32, right: bool) ?Stop {
    const s = line.bytes;
    var it: Clusters = .{ .gs = line.lay.glyphs };
    var best: ?Stop = null;
    while (it.next()) |k| {
        if (k.start >= k.end or k.end > s.len) continue;
        const rtl = k.before > k.after;
        if (selection.graphemeRange(s, k.start)[0] == k.start) {
            Stop.consider(&best, .{ .at = k.start, .x = k.before, .upstream = false }, origin, right, right == rtl);
            var at = selection.graphemeEnd(s, k.start);
            while (at < k.end) : (at = selection.graphemeEnd(s, at)) {
                Stop.consider(&best, .{ .at = at, .x = line.caret(at), .upstream = false }, origin, right, true);
            }
        }
        if (selection.graphemeRange(s, k.end)[0] == k.end)
            Stop.consider(&best, .{ .at = k.end, .x = k.after, .upstream = true }, origin, right, right != rtl);
    }
    return best;
}

pub fn nearest(gs: []const Glyph, x: f32) usize {
    var it: Clusters = .{ .gs = gs };
    var best: usize = 0;
    var d: f32 = @import("std").math.inf(f32);
    while (it.next()) |k| {
        if (@abs(k.before - x) < d) {
            best = k.start;
            d = @abs(k.before - x);
        }
        if (@abs(k.after - x) < d) {
            best = k.end;
            d = @abs(k.after - x);
        }
    }
    return best;
}
