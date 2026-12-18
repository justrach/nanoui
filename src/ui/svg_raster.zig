//! Polygons to coverage, for SVG: each pixel row sampled on 16 lines, each
//! line's crossings walked with the fill rule (nonzero or evenodd), and the
//! spans inside added with their ends' fractions, so edges are exact across
//! and 16 steps deep down. Overlapping shapes join exactly, which is what
//! strokes need: a stroke is drawn as the union of its segments, joins and
//! caps, every piece wound the same way.
const std = @import("std");
const geom = @import("svg_geom.zig");
const stroke_mod = @import("svg_stroke.zig");
const Point = geom.Point;

pub const Rule = enum { nonzero, evenodd };
pub const Cap = stroke_mod.Cap;
pub const Join = stroke_mod.Join;
pub const StrokeStyle = stroke_mod.StrokeStyle;
pub const dash = stroke_mod.dash;
pub const stroke = stroke_mod.stroke;

const Edge = struct { x0: f32, y0: f32, x1: f32, y1: f32, dx_dy: f32, dir: i8 };

fn sortSmall(comptime T: type, items: []T, comptime lt: fn (void, T, T) bool) void {
    if (items.len <= 64) {
        var i: usize = 1;
        while (i < items.len) : (i += 1) {
            const x = items[i];
            var j = i;
            while (j > 0 and lt({}, x, items[j - 1])) : (j -= 1) items[j] = items[j - 1];
            items[j] = x;
        }
        return;
    }
    std.mem.sort(T, items, {}, lt);
}

const samples = 16;

/// Part of a buffer of pixels: columns `x0` to `x1`, rows `y0` to `y1`.
pub const Region = struct {
    x0: usize = 0,
    y0: usize = 0,
    x1: usize = 0,
    y1: usize = 0,

    pub fn isEmpty(r: Region) bool {
        return r.x1 <= r.x0 or r.y1 <= r.y0;
    }

    pub fn join(a: Region, b: Region) Region {
        if (a.isEmpty()) return b;
        if (b.isEmpty()) return a;
        return .{ .x0 = @min(a.x0, b.x0), .y0 = @min(a.y0, b.y0), .x1 = @max(a.x1, b.x1), .y1 = @max(a.y1, b.y1) };
    }
};

pub const Span = struct {
    y: usize,
    x0: usize,
    x1: usize,
};

/// Edges of closed polygons, in pixels.
pub const Polygons = struct {
    gpa: std.mem.Allocator,
    edges: std.ArrayList(Edge) = .empty,
    active: std.ArrayList(Edge) = .empty,
    xs: std.ArrayList(Cross) = .empty,
    pts: std.ArrayList(Point) = .empty,
    spans: std.ArrayList(Span) = .empty,
    /// Applied to what's given: a stroke made in user space, where a circle
    /// wouldn't stay one in pixels.
    xf: ?geom.Transform = null,

    pub fn deinit(p: *Polygons) void {
        p.edges.deinit(p.gpa);
        p.active.deinit(p.gpa);
        p.xs.deinit(p.gpa);
        p.pts.deinit(p.gpa);
        p.spans.deinit(p.gpa);
    }

    pub fn clear(p: *Polygons) void {
        p.edges.clearRetainingCapacity();
    }

    pub fn line(p: *Polygons, a_in: Point, b_in: Point) !void {
        const a = if (p.xf) |t| t.apply(a_in) else a_in;
        const b = if (p.xf) |t| t.apply(b_in) else b_in;
        if (a[1] == b[1]) return;
        try p.edges.append(p.gpa, if (a[1] < b[1])
            .{ .x0 = a[0], .y0 = a[1], .x1 = b[0], .y1 = b[1], .dx_dy = (b[0] - a[0]) / (b[1] - a[1]), .dir = 1 }
        else
            .{ .x0 = b[0], .y0 = b[1], .x1 = a[0], .y1 = a[1], .dx_dy = (a[0] - b[0]) / (a[1] - b[1]), .dir = -1 });
    }

    /// A closed polygon as given.
    pub fn polygon(p: *Polygons, pts: []const Point) !void {
        if (pts.len < 2) return;
        for (pts, 0..) |a, i| try p.line(a, pts[(i + 1) % pts.len]);
    }

    /// A closed polygon wound positive (for unions under nonzero).
    pub fn positive(p: *Polygons, pts: []const Point) !void {
        if (pts.len < 3) return;
        var area: f32 = 0;
        for (pts, 0..) |a, i| {
            const b = pts[(i + 1) % pts.len];
            area += a[0] * b[1] - b[0] * a[1];
        }
        if (area >= 0) return p.polygon(pts);
        var i = pts.len;
        while (i > 0) {
            i -= 1;
            try p.line(pts[i], pts[if (i == 0) pts.len - 1 else i - 1]);
        }
    }

    /// Coverage of each pixel, 0 to 1, into `out` (w × h), by `rule`.
    pub fn fill(p: *Polygons, rule: Rule, w: usize, h: usize, out: []f32) !void {
        @memset(out[0 .. w * h], 0);
        _ = try p.fillRegion(rule, w, h, out, null);
    }

    /// Where the edges reach within the picture and `limit` (pixels).
    fn reach(p: *const Polygons, w: usize, h: usize, limit: ?[4]f32) Region {
        if (p.edges.items.len == 0) return .{};
        var x0: f32 = std.math.inf(f32);
        var y0: f32 = std.math.inf(f32);
        var x1: f32 = -std.math.inf(f32);
        var y1: f32 = -std.math.inf(f32);
        for (p.edges.items) |e| {
            x0 = @min(x0, @min(e.x0, e.x1));
            x1 = @max(x1, @max(e.x0, e.x1));
            y0 = @min(y0, e.y0);
            y1 = @max(y1, e.y1);
        }
        if (limit) |l| {
            x0 = @max(x0, l[0]);
            y0 = @max(y0, l[1]);
            x1 = @min(x1, l[2]);
            y1 = @min(y1, l[3]);
        }
        const wf: f32 = @floatFromInt(w);
        const hf: f32 = @floatFromInt(h);
        if (!(x0 < wf and y0 < hf and x1 > 0 and y1 > 0 and x1 > x0 and y1 > y0)) return .{};
        return .{
            .x0 = @intFromFloat(@floor(@max(x0, 0))),
            .y0 = @intFromFloat(@floor(@max(y0, 0))),
            .x1 = @intFromFloat(@ceil(@min(x1, wf))),
            .y1 = @intFromFloat(@ceil(@min(y1, hf))),
        };
    }

    /// Coverage where the polygons reach, within `limit` (pixels), which is
    /// all of `out` that's written: the rest is left as it was. Gives that
    /// part, so a small shape in a large picture costs what it covers.
    pub fn fillRegion(p: *Polygons, rule: Rule, w: usize, h: usize, out: []f32, limit: ?[4]f32) !Region {
        return p.fillImpl(rule, w, h, out, limit, false);
    }

    /// As `fillRegion`, assuming `out` is already zeroed and recording disjoint
    /// covered pixel spans in `p.spans` so compositing touches only covered pixels.
    pub fn fillRegionSpans(p: *Polygons, rule: Rule, w: usize, h: usize, out: []f32, limit: ?[4]f32) !Region {
        return p.fillImpl(rule, w, h, out, limit, true);
    }

    fn fillImpl(p: *Polygons, rule: Rule, w: usize, h: usize, out: []f32, limit: ?[4]f32, comptime emit_spans: bool) !Region {
        if (emit_spans) p.spans.clearRetainingCapacity();
        const r = p.reach(w, h, limit);
        if (r.isEmpty()) return .{};
        // The left of each row counts windings from off the picture, so every
        // edge stays; those above or below drop out as the rows pass them.
        sortSmall(Edge, p.edges.items, struct {
            fn lt(_: void, a: Edge, b: Edge) bool {
                return a.y0 < b.y0;
            }
        }.lt);
        const active = &p.active;
        active.clearRetainingCapacity();
        const xs = &p.xs;
        const left: f32 = @floatFromInt(r.x0);
        const right: f32 = @floatFromInt(r.x1);
        const inv_samples: f32 = 1.0 / @as(f32, samples);
        var next: usize = 0;
        for (r.y0..r.y1) |y| {
            const yf: f32 = @floatFromInt(y);
            const row = out[y * w ..][0..w];
            if (!emit_spans) @memset(row[r.x0..r.x1], 0);
            var keep: usize = 0;
            for (active.items) |e| if (e.y1 > yf) {
                active.items[keep] = e;
                keep += 1;
            };
            active.shrinkRetainingCapacity(keep);
            while (next < p.edges.items.len and p.edges.items[next].y0 < yf + 1) : (next += 1) {
                const e = p.edges.items[next];
                if (e.y1 > yf) try active.append(p.gpa, e);
            }
            if (active.items.len == 0) continue;
            if (active.items.len == 2) {
                const e0 = active.items[0];
                const e1 = active.items[1];
                if (e0.dir + e1.dir == 0) {
                    if (e0.x0 == e0.x1 and e1.x0 == e1.x1 and e0.y0 == e1.y0 and e0.y1 == e1.y1) {
                        const cov_y = @min(e0.y1, yf + 1) - @max(e0.y0, yf);
                        if (cov_y > 0) {
                            const ca = std.math.clamp(@min(e0.x0, e1.x0), left, right);
                            const cb = std.math.clamp(@max(e0.x0, e1.x0), left, right);
                            if (cb > ca) {
                                span(row, ca, cb, cov_y);
                                if (emit_spans) {
                                    const sx0 = @max(r.x0, @as(usize, @intFromFloat(@floor(ca))));
                                    const sx1 = @min(r.x1, @as(usize, @intFromFloat(@floor(cb))) + 1);
                                    if (sx0 < sx1) try p.spans.append(p.gpa, .{ .y = y, .x0 = sx0, .x1 = sx1 });
                                }
                            }
                        }
                        continue;
                    }
                    if (e0.y0 <= yf and e0.y1 >= yf + 1 and e1.y0 <= yf and e1.y1 >= yf + 1) {
                        const sy0 = yf + 0.5 * inv_samples;
                        var x0 = e0.x0 + (sy0 - e0.y0) * e0.dx_dy;
                        var x1 = e1.x0 + (sy0 - e1.y0) * e1.dx_dy;
                        const dx0 = e0.dx_dy * inv_samples;
                        const dx1 = e1.dx_dy * inv_samples;
                        var min_ca: f32 = right;
                        var max_cb: f32 = left;
                        for (0..samples) |_| {
                            const lo = @min(x0, x1);
                            const hi = @max(x0, x1);
                            const ca = std.math.clamp(lo, left, right);
                            const cb = std.math.clamp(hi, left, right);
                            if (cb > ca) {
                                span(row, ca, cb, inv_samples);
                                min_ca = @min(min_ca, ca);
                                max_cb = @max(max_cb, cb);
                            }
                            x0 += dx0;
                            x1 += dx1;
                        }
                        if (max_cb > min_ca) {
                            const sx0 = @max(r.x0, @as(usize, @intFromFloat(@floor(min_ca))));
                            const sx1 = @min(r.x1, @as(usize, @intFromFloat(@floor(max_cb))) + 1);
                            if (sx0 < sx1) {
                                if (!emit_spans) {
                                    for (row[sx0..sx1]) |*v| v.* = @min(v.*, 1);
                                } else {
                                    try p.spans.append(p.gpa, .{ .y = y, .x0 = sx0, .x1 = sx1 });
                                }
                            }
                        }
                        continue;
                    }
                }
            }
            if (active.items.len >= 2 and active.items.len <= 256) {
                const top0 = @max(active.items[0].y0, yf);
                const bot0 = @min(active.items[0].y1, yf + 1);
                var all_vert = active.items[0].x0 == active.items[0].x1 and bot0 > top0;
                if (all_vert) {
                    for (active.items[1..]) |e| {
                        if (e.x0 != e.x1 or @max(e.y0, yf) != top0 or @min(e.y1, yf + 1) != bot0) {
                            all_vert = false;
                            break;
                        }
                    }
                }
                if (all_vert) {
                    const cov_y = bot0 - top0;
                    try xs.ensureTotalCapacity(p.gpa, active.items.len);
                    xs.clearRetainingCapacity();
                    for (active.items) |e| xs.appendAssumeCapacity(.{ .x = e.x0, .dir = e.dir });
                    sortSmall(Cross, xs.items, Cross.lt);
                    var open_span = false;
                    var cur_sx0: usize = 0;
                    var cur_sx1: usize = 0;
                    var wind: i32 = 0;
                    for (xs.items, 0..) |c, i| {
                        wind += c.dir;
                        const inside = switch (rule) {
                            .nonzero => wind != 0,
                            .evenodd => @mod(wind, 2) != 0,
                        };
                        if (inside and i + 1 < xs.items.len) {
                            const ca = std.math.clamp(c.x, left, right);
                            const cb = std.math.clamp(xs.items[i + 1].x, left, right);
                            if (cb > ca) {
                                span(row, ca, cb, cov_y);
                                if (emit_spans) {
                                    const sx0 = @max(r.x0, @as(usize, @intFromFloat(@floor(ca))));
                                    const sx1 = @min(r.x1, @as(usize, @intFromFloat(@floor(cb))) + 1);
                                    if (sx0 < sx1) {
                                        if (open_span and sx0 <= cur_sx1) {
                                            cur_sx1 = @max(cur_sx1, sx1);
                                        } else {
                                            if (open_span) try p.spans.append(p.gpa, .{ .y = y, .x0 = cur_sx0, .x1 = cur_sx1 });
                                            open_span = true;
                                            cur_sx0 = sx0;
                                            cur_sx1 = sx1;
                                        }
                                    }
                                }
                            }
                        }
                    }
                    if (emit_spans and open_span) {
                        try p.spans.append(p.gpa, .{ .y = y, .x0 = cur_sx0, .x1 = cur_sx1 });
                    }
                    continue;
                }
            }
            var xbuf: [32]Cross = undefined;
            const use_stack = active.items.len <= xbuf.len;
            if (!use_stack) try xs.ensureTotalCapacity(p.gpa, active.items.len);
            var row_x0: usize = r.x1;
            var row_x1: usize = r.x0;
            for (0..samples) |k| {
                const sy = yf + (@as(f32, @floatFromInt(k)) + 0.5) * inv_samples;
                var xlist: []Cross = undefined;
                if (use_stack) {
                    var n: usize = 0;
                    for (active.items) |e| if (sy >= e.y0 and sy < e.y1) {
                        xbuf[n] = .{ .x = e.x0 + (sy - e.y0) * e.dx_dy, .dir = e.dir };
                        n += 1;
                    };
                    xlist = xbuf[0..n];
                } else {
                    xs.clearRetainingCapacity();
                    for (active.items) |e| if (sy >= e.y0 and sy < e.y1) {
                        xs.appendAssumeCapacity(.{ .x = e.x0 + (sy - e.y0) * e.dx_dy, .dir = e.dir });
                    };
                    xlist = xs.items;
                }
                if (xlist.len < 2) continue;
                if (xlist.len == 2) {
                    if (xlist[1].x < xlist[0].x) std.mem.swap(Cross, &xlist[0], &xlist[1]);
                } else {
                    sortSmall(Cross, xlist, Cross.lt);
                }
                var wind: i32 = 0;
                for (xlist, 0..) |c, i| {
                    wind += c.dir;
                    const inside = switch (rule) {
                        .nonzero => wind != 0,
                        .evenodd => @mod(wind, 2) != 0,
                    };
                    if (inside and i + 1 < xlist.len) {
                        const ca = std.math.clamp(c.x, left, right);
                        const cb = std.math.clamp(xlist[i + 1].x, left, right);
                        if (cb > ca) {
                            span(row, ca, cb, inv_samples);
                            const px0 = @max(r.x0, @as(usize, @intFromFloat(@floor(ca))));
                            const px1 = @min(r.x1, @as(usize, @intFromFloat(@floor(cb))) + 1);
                            if (px0 < px1) {
                                row_x0 = @min(row_x0, px0);
                                row_x1 = @max(row_x1, px1);
                            }
                        }
                    }
                }
            }
            if (row_x0 < row_x1) {
                if (!emit_spans) {
                    for (row[row_x0..row_x1]) |*v| v.* = @min(v.*, 1);
                } else {
                    var x = row_x0;
                    while (x < row_x1) {
                        while (x < row_x1 and row[x] <= 0) : (x += 1) {}
                        if (x >= row_x1) break;
                        const sx0 = x;
                        while (x < row_x1 and row[x] > 0) : (x += 1) {}
                        try p.spans.append(p.gpa, .{ .y = y, .x0 = sx0, .x1 = x });
                    }
                }
            }
        }
        return r;
    }
};

const Cross = struct {
    x: f32,
    dir: i8,

    fn lt(_: void, a: Cross, b: Cross) bool {
        return a.x < b.x;
    }
};

/// Adds `k` × how much of each pixel [a, b) covers.
fn span(row: []f32, a: f32, b: f32, k: f32) void {
    if (b <= a) return;
    const ia: usize = @intFromFloat(@floor(a));
    const ib: usize = @intFromFloat(@floor(b));
    if (ia == ib) {
        if (ia < row.len) row[ia] += (b - a) * k;
        return;
    }
    row[ia] += (@as(f32, @floatFromInt(ia + 1)) - a) * k;
    for (ia + 1..ib) |x| row[x] += k;
    if (ib < row.len) row[ib] += (b - @as(f32, @floatFromInt(ib))) * k;
}
