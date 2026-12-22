//! SVG shape drawing: axis-aligned rect fast path, outlines, fills, strokes,
//! and gradient lookup. Split out of `svg_render.zig`.
const std = @import("std");
const geom = @import("svg_geom.zig");
const svg_path = @import("svg_path.zig");
const raster = @import("svg_raster.zig");
const style = @import("svg_style.zig");
const paint_mod = @import("svg_paint.zig");
const tags = @import("svg_tags.zig");
const render_mod = @import("svg_render.zig");

const Tag = tags.Tag;
const Style = style.Style;
const Flattener = geom.Flattener;
const Region = raster.Region;
const Renderer = render_mod.Renderer;

/// Shapes drawn at most: `use`s of `use`s can ask for very many.
const max_shapes = 400_000;

/// Draws one shape element; what isn't one draws nothing.
pub fn shape(r: *Renderer, tag: Tag, st: *const Style) anyerror!void {
    if (!st.visible and !st.wantsLayer()) return;
    r.shapes += 1;
    if (r.shapes > max_shapes) return;
    if (try tryFastRect(r, tag, st)) return;
    r.f.clear();
    r.f.t = st.t;
    if (!try outline(&r.f, tag, st.vp)) return;
    const fills = paints(st.fill);
    const strokes = paints(st.stroke) and st.stroke_width > 0;
    const both_group = fills and strokes and st.opacity < 0.999;
    if (st.clip != null or st.mask != null or both_group) {
        var bbox: ?[4]f32 = userBox(r, st);
        const prev = try r.pushLayer();
        var inner = st.*;
        inner.opacity = 1;
        inner.clip = null;
        inner.mask = null;
        paintShape(r, &inner, &bbox) catch |e| {
            r.layer = prev;
            return e;
        };
        try r.popLayer(prev, st, bbox.?);
        return;
    }
    if (!st.visible) return;
    if (try tryFastOutlined(r, tag, st, fills, strokes)) return;
    var bbox: ?[4]f32 = null;
    try paintShape(r, st, &bbox);
}

fn fillRectWithSrc(r: *Renderer, st: *const Style, px0: f32, py0: f32, px1: f32, py1: f32, src: paint_mod.Source, opacity: f32) void {
    var cx0 = px0;
    var cy0 = py0;
    var cx1 = px1;
    var cy1 = py1;
    if (st.clip_rect) |cr| {
        cx0 = @max(cx0, cr[0]);
        cy0 = @max(cy0, cr[1]);
        cx1 = @min(cx1, cr[2]);
        cy1 = @min(cy1, cr[3]);
        if (!(cx0 < cx1 and cy0 < cy1)) return;
    }
    const reg = paint_mod.fillRect(r.layer.px, r.w, r.h, cx0, cy0, cx1, cy1, src, opacity);
    if (!reg.isEmpty()) r.layer.dirty = r.layer.dirty.join(reg);
}

fn fillRectClipped(r: *Renderer, st: *const Style, px0: f32, py0: f32, px1: f32, py1: f32, p: style.Paint, opacity: f32, bbox: *?[4]f32) !void {
    const src = try sourceOf(r, p, st, bbox) orelse return;
    fillRectWithSrc(r, st, px0, py0, px1, py1, src, opacity);
}

fn strokeRectDisjoint(r: *Renderer, st: *const Style, rx0: f32, ry0: f32, rx1: f32, ry1: f32, hx: f32, hy: f32, bbox: *?[4]f32) !void {
    const src = try sourceOf(r, st.stroke, st, bbox) orelse return;
    const op = st.opacity * st.stroke_opacity;
    var outer = [4]f32{ rx0 - hx, ry0 - hy, rx1 + hx, ry1 + hy };
    var inner = [4]f32{ rx0 + hx, ry0 + hy, rx1 - hx, ry1 - hy };
    if (st.clip_rect) |cr| {
        outer = .{ @max(outer[0], cr[0]), @max(outer[1], cr[1]), @min(outer[2], cr[2]), @min(outer[3], cr[3]) };
        inner = .{ @max(inner[0], cr[0]), @max(inner[1], cr[1]), @min(inner[2], cr[2]), @min(inner[3], cr[3]) };
    }
    const reg = paint_mod.fillRectFrame(r.layer.px, r.w, r.h, outer, inner, src, op);
    if (!reg.isEmpty()) r.layer.dirty = r.layer.dirty.join(reg);
}

fn tryFastRect(r: *Renderer, tag: Tag, st: *const Style) !bool {
    if (!std.mem.eql(u8, tag.name, "rect")) return false;
    if (st.clip != null or st.mask != null) return false;
    if (st.t.m[1] != 0 or st.t.m[2] != 0) return false;
    if (!st.visible) return true;
    const rw = style.length(tag.attr("width") orelse "", st.vp[0]) orelse 0;
    const rh = style.length(tag.attr("height") orelse "", st.vp[1]) orelse 0;
    if (rw <= 0 or rh <= 0) return true;
    const rx_attr = if (tag.attr("rx")) |v| style.length(v, st.vp[0]) else null;
    const ry_attr = if (tag.attr("ry")) |v| style.length(v, st.vp[1]) else null;
    if ((rx_attr orelse 0) > 0 or (ry_attr orelse 0) > 0) return false;
    const fills = paints(st.fill);
    const strokes = paints(st.stroke) and st.stroke_width > 0;
    if (!fills and !strokes) return true;
    if (strokes and (st.dash_n > 0 or st.join != .miter or st.miter_limit < 1.4142136)) return false;
    if (fills and strokes and st.opacity < 0.999) return false;
    const hx = if (st.non_scaling_stroke) r.root_scale * st.stroke_width * 0.5 else @abs(st.t.m[0]) * st.stroke_width * 0.5;
    const hy = if (st.non_scaling_stroke) r.root_scale * st.stroke_width * 0.5 else @abs(st.t.m[3]) * st.stroke_width * 0.5;
    if (strokes and (hx <= 0 or hy <= 0)) return false;

    const ux = style.length(tag.attr("x") orelse "", st.vp[0]) orelse 0;
    const uy = style.length(tag.attr("y") orelse "", st.vp[1]) orelse 0;
    const p0 = st.t.apply(.{ ux, uy });
    const p1 = st.t.apply(.{ ux + rw, uy + rh });
    const rx0 = @min(p0[0], p1[0]);
    const rx1 = @max(p0[0], p1[0]);
    const ry0 = @min(p0[1], p1[1]);
    const ry1 = @max(p0[1], p1[1]);
    var bbox: ?[4]f32 = .{ ux, uy, rw, rh };
    if (st.stroke_first) {
        if (strokes) try strokeRectDisjoint(r, st, rx0, ry0, rx1, ry1, hx, hy, &bbox);
        if (fills) try fillRectClipped(r, st, rx0, ry0, rx1, ry1, st.fill, st.opacity * st.fill_opacity, &bbox);
    } else {
        if (fills) try fillRectClipped(r, st, rx0, ry0, rx1, ry1, st.fill, st.opacity * st.fill_opacity, &bbox);
        if (strokes) try strokeRectDisjoint(r, st, rx0, ry0, rx1, ry1, hx, hy, &bbox);
    }
    return true;
}

fn tryFastDashedAxisLine(r: *Renderer, st: *const Style, p0: geom.Point, p1: geom.Point, horiz: bool, hx: f32, hy: f32) !bool {
    const axis_scale = if (st.non_scaling_stroke) r.root_scale else if (horiz) @abs(st.t.m[0]) else @abs(st.t.m[3]);
    if (axis_scale <= 0) return false;
    const half_along = if (horiz) hx else hy;
    const cap_pad: f32 = if (st.cap == .square) half_along else 0;
    var scaled: [style.max_dashes]f32 = undefined;
    var total: f32 = 0;
    for (st.dash[0..st.dash_n], 0..) |d, idx| {
        const sd = d * axis_scale;
        if (sd < 0) return false;
        scaled[idx] = sd;
        total += sd;
    }
    if (total <= 0) return true;
    const pat = scaled[0..st.dash_n];
    const n = if (pat.len % 2 == 1) pat.len * 2 else pat.len;
    if (st.cap == .square) {
        for (0..n) |pi| {
            if (pi % 2 == 1 and pat[pi % pat.len] <= 2 * cap_pad + 1e-3) return false;
            if (pi % 2 == 0 and pat[pi % pat.len] <= 1e-3) return false;
        }
    }
    var bbox: ?[4]f32 = null;
    const src = try sourceOf(r, st.stroke, st, &bbox) orelse return true;
    const op = st.opacity * st.stroke_opacity;
    const whole = if (pat.len % 2 == 1) total * 2 else total;
    var at = @mod(st.dash_offset * axis_scale, whole);
    var pi: usize = 0;
    while (at >= pat[pi % pat.len]) {
        at -= pat[pi % pat.len];
        pi = (pi + 1) % n;
        if (pat[pi % pat.len] == 0 and at == 0) break;
    }
    var left = pat[pi % pat.len] - at;
    var on = pi % 2 == 0;
    const seg_len = if (horiz) @abs(p1[0] - p0[0]) else @abs(p1[1] - p0[1]);
    const start_coord = if (horiz) p0[0] else p0[1];
    const dir: f32 = if (horiz) (if (p1[0] >= p0[0]) 1 else -1) else (if (p1[1] >= p0[1]) 1 else -1);
    var pos: f32 = 0;
    var budget: u32 = 200_000;
    while (pos < seg_len and budget > 0) : (budget -= 1) {
        const rem = seg_len - pos;
        const step = @min(rem, left);
        if (on and step > 1e-4) {
            const a = start_coord + dir * pos;
            const b = start_coord + dir * (pos + step);
            const d0 = @min(a, b) - cap_pad;
            const d1 = @max(a, b) + cap_pad;
            if (horiz) {
                fillRectWithSrc(r, st, d0, p0[1] - hy, d1, p0[1] + hy, src, op);
            } else {
                fillRectWithSrc(r, st, p0[0] - hx, d0, p0[0] + hx, d1, src, op);
            }
        }
        if (left > rem) break;
        pos += step;
        on = !on;
        pi = (pi + 1) % n;
        left = pat[pi % pat.len];
    }
    return true;
}

fn tryFastOutlined(r: *Renderer, tag: Tag, st: *const Style, fills: bool, strokes: bool) !bool {
    if (r.f.subpaths.items.len != 1) return false;
    const sp = r.f.subpaths.items[0];
    const pts = r.f.of(sp);
    if ((fills or strokes) and sp.closed) {
        if (!std.mem.eql(u8, tag.name, "path") and !std.mem.eql(u8, tag.name, "polygon")) return false;
        const n: usize = if (pts.len == 5 and @abs(pts[4][0] - pts[0][0]) < 1e-4 and @abs(pts[4][1] - pts[0][1]) < 1e-4) 4 else if (pts.len == 4) 4 else return false;
        const hv = @abs(pts[0][1] - pts[1][1]) < 1e-4 and @abs(pts[1][0] - pts[2][0]) < 1e-4 and @abs(pts[2][1] - pts[3][1]) < 1e-4 and @abs(pts[3][0] - pts[0][0]) < 1e-4;
        const vh = @abs(pts[0][0] - pts[1][0]) < 1e-4 and @abs(pts[1][1] - pts[2][1]) < 1e-4 and @abs(pts[2][0] - pts[3][0]) < 1e-4 and @abs(pts[3][1] - pts[0][1]) < 1e-4;
        if (n != 4 or (!hv and !vh)) return false;
        const x0 = @min(@min(pts[0][0], pts[1][0]), @min(pts[2][0], pts[3][0]));
        const x1 = @max(@max(pts[0][0], pts[1][0]), @max(pts[2][0], pts[3][0]));
        const y0 = @min(@min(pts[0][1], pts[1][1]), @min(pts[2][1], pts[3][1]));
        const y1 = @max(@max(pts[0][1], pts[1][1]), @max(pts[2][1], pts[3][1]));
        if (!(x1 > x0 and y1 > y0)) return !strokes;
        if (strokes) {
            if (st.t.m[1] != 0 or st.t.m[2] != 0 or st.dash_n > 0 or st.join != .miter or st.miter_limit < 1.4142136) return false;
        }
        const hx = if (st.non_scaling_stroke) r.root_scale * st.stroke_width * 0.5 else @abs(st.t.m[0]) * st.stroke_width * 0.5;
        const hy = if (st.non_scaling_stroke) r.root_scale * st.stroke_width * 0.5 else @abs(st.t.m[3]) * st.stroke_width * 0.5;
        if (strokes and (hx <= 0 or hy <= 0)) return false;
        var bbox: ?[4]f32 = null;
        if (st.stroke_first) {
            if (strokes) try strokeRectDisjoint(r, st, x0, y0, x1, y1, hx, hy, &bbox);
            if (fills) try fillRectClipped(r, st, x0, y0, x1, y1, st.fill, st.opacity * st.fill_opacity, &bbox);
        } else {
            if (fills) try fillRectClipped(r, st, x0, y0, x1, y1, st.fill, st.opacity * st.fill_opacity, &bbox);
            if (strokes) try strokeRectDisjoint(r, st, x0, y0, x1, y1, hx, hy, &bbox);
        }
        return true;
    }
    if (!fills and strokes and !sp.closed and pts.len == 2 and st.cap != .round) {
        if (!std.mem.eql(u8, tag.name, "line") and !std.mem.eql(u8, tag.name, "path") and !std.mem.eql(u8, tag.name, "polyline")) return false;
        if (st.t.m[1] != 0 or st.t.m[2] != 0) return false;
        const horiz = @abs(pts[0][1] - pts[1][1]) < 1e-5 and @abs(pts[0][0] - pts[1][0]) > 1e-5;
        const vert = @abs(pts[0][0] - pts[1][0]) < 1e-5 and @abs(pts[0][1] - pts[1][1]) > 1e-5;
        if (!horiz and !vert) return false;
        const hx = if (st.non_scaling_stroke) r.root_scale * st.stroke_width * 0.5 else @abs(st.t.m[0]) * st.stroke_width * 0.5;
        const hy = if (st.non_scaling_stroke) r.root_scale * st.stroke_width * 0.5 else @abs(st.t.m[3]) * st.stroke_width * 0.5;
        if (hx <= 0 or hy <= 0) return false;
        if (st.dash_n > 0) return tryFastDashedAxisLine(r, st, pts[0], pts[1], horiz, hx, hy);
        const x0 = if (horiz) @min(pts[0][0], pts[1][0]) - (if (st.cap == .square) hx else 0) else pts[0][0] - hx;
        const x1 = if (horiz) @max(pts[0][0], pts[1][0]) + (if (st.cap == .square) hx else 0) else pts[0][0] + hx;
        const y0 = if (horiz) pts[0][1] - hy else @min(pts[0][1], pts[1][1]) - (if (st.cap == .square) hy else 0);
        const y1 = if (horiz) pts[0][1] + hy else @max(pts[0][1], pts[1][1]) + (if (st.cap == .square) hy else 0);
        var bbox: ?[4]f32 = null;
        try fillRectClipped(r, st, x0, y0, x1, y1, st.stroke, st.opacity * st.stroke_opacity, &bbox);
        return true;
    }
    return false;
}

fn paints(p: style.Paint) bool {
    return p != .none;
}

/// The flattened shape's box in user units.
fn userBox(r: *const Renderer, st: *const Style) [4]f32 {
    const inv = st.t.inverse() orelse return .{ 0, 0, 0, 0 };
    var x0: f32 = std.math.inf(f32);
    var y0: f32 = std.math.inf(f32);
    var x1: f32 = -std.math.inf(f32);
    var y1: f32 = -std.math.inf(f32);
    for (r.f.points.items) |p| {
        const q = inv.apply(p);
        x0 = @min(x0, q[0]);
        y0 = @min(y0, q[1]);
        x1 = @max(x1, q[0]);
        y1 = @max(y1, q[1]);
    }
    if (x1 < x0) return .{ 0, 0, 0, 0 };
    return .{ x0, y0, x1 - x0, y1 - y0 };
}

fn paintShape(r: *Renderer, st: *const Style, bbox: *?[4]f32) !void {
    if (st.stroke_first) try strokeOf(r, st, bbox);
    if (paints(st.fill)) if (try sourceOf(r, st.fill, st, bbox)) |src| {
        r.polys.clear();
        r.polys.xf = null;
        for (r.f.subpaths.items) |s| try r.polys.polygon(r.f.of(s));
        const reg = try r.polys.fillRegionSpans(st.rule, r.w, r.h, r.cov, st.clip_rect);
        put(r, reg, src, st.opacity * st.fill_opacity);
    };
    if (!st.stroke_first) try strokeOf(r, st, bbox);
}

fn strokeOf(r: *Renderer, st: *const Style, bbox: *?[4]f32) !void {
    if (!paints(st.stroke) or st.stroke_width <= 0) return;
    const src = try sourceOf(r, st.stroke, st, bbox) orelse return;
    r.polys.clear();
    const scale = st.t.lengthScale();
    // A shape's stroke scales as it does; where that isn't the same both
    // ways, it's made in user space and carried over.
    const in_user = !st.non_scaling_stroke and !st.t.uniform();
    const inv = if (in_user) st.t.inverse() else null;
    const k: f32 = if (inv != null) 1 else if (st.non_scaling_stroke) r.root_scale else scale;
    const opts: raster.StrokeStyle = .{
        .half = st.stroke_width * k / 2,
        .cap = st.cap,
        .join = st.join,
        .miter_limit = st.miter_limit,
        .detail = if (inv != null) scale else 1,
    };
    r.polys.xf = if (inv != null) st.t else null;
    defer r.polys.xf = null;
    var user: std.ArrayList(geom.Point) = .empty;
    defer user.deinit(r.gpa);
    for (r.f.subpaths.items) |s| {
        var pts = r.f.of(s);
        if (inv) |iv| {
            user.clearRetainingCapacity();
            for (pts) |p| try user.append(r.gpa, iv.apply(p));
            pts = user.items;
        }
        if (st.dash_n > 0) {
            var scaled: [style.max_dashes]f32 = undefined;
            for (st.dash[0..st.dash_n], 0..) |d, i| scaled[i] = d * k;
            var sink: DashSink = .{ .polys = &r.polys, .opts = opts };
            try raster.dash(r.gpa, pts, s.closed, scaled[0..st.dash_n], st.dash_offset * k, &sink);
        } else {
            try raster.stroke(&r.polys, pts, s.closed, opts);
        }
    }
    const reg = try r.polys.fillRegionSpans(.nonzero, r.w, r.h, r.cov, st.clip_rect);
    put(r, reg, src, st.opacity * st.stroke_opacity);
}

const DashSink = struct {
    polys: *raster.Polygons,
    opts: raster.StrokeStyle,
    pub fn dash(s: *DashSink, pts: []const geom.Point) !void {
        try raster.stroke(s.polys, pts, false, s.opts);
    }
};

fn put(r: *Renderer, reg: Region, src: paint_mod.Source, opacity: f32) void {
    if (reg.isEmpty()) return;
    paint_mod.compositeSpans(r.layer.px, r.cov, r.w, r.polys.spans.items, src, opacity);
    r.layer.dirty = r.layer.dirty.join(reg);
}

fn sourceOf(r: *Renderer, p: style.Paint, st: *const Style, bbox: *?[4]f32) !?paint_mod.Source {
    return switch (p) {
        .none => null,
        .current => .{ .color = st.color },
        .color => |c| .{ .color = c },
        .url => |u| blk: {
            if (try gradient(r, u.id, st)) |g| {
                if (g.stops == 0) break :blk null;
                if (g.solid) |c| break :blk .{ .color = c };
                if (bbox.* == null) bbox.* = userBox(r, st);
                const placed = paint_mod.place(g, st.t, bbox.*.?, st.vp) orelse break :blk null;
                break :blk .{ .gradient = placed };
            }
            break :blk switch (u.fallback) {
                .none => null,
                .current => .{ .color = st.color },
                .color => |c| .{ .color = c },
            };
        },
    };
}

fn gradient(r: *Renderer, id: []const u8, st: *const Style) !?*const paint_mod.Gradient {
    if (r.gradients.get(id)) |g| return g;
    const at = r.ids.get(id);
    var made: ?*paint_mod.Gradient = null;
    if (at) |offset| if (try paint_mod.load(r.gpa, r.src, &r.ids, offset, r.sheetOf(), st.color)) |g| {
        const p = try r.gpa.create(paint_mod.Gradient);
        p.* = g;
        made = p;
    };
    try r.gradients.put(r.gpa, id, made);
    return made;
}

/// Builds the element's outline; false if it isn't a shape.
pub fn outline(f: *Flattener, tag: Tag, vp: [2]f32) !bool {
    const n = tag.name;
    const eq = std.mem.eql;
    const num = struct {
        fn of(t: Tag, k: []const u8, ref: f32) f32 {
            return style.length(t.attr(k) orelse "", ref) orelse 0;
        }
    }.of;
    if (eq(u8, n, "path")) {
        try svg_path.path(f, tag.attr("d") orelse return false);
    } else if (eq(u8, n, "rect")) {
        const rx = if (tag.attr("rx")) |v| style.length(v, vp[0]) else null;
        const ry = if (tag.attr("ry")) |v| style.length(v, vp[1]) else null;
        try svg_path.rect(f, num(tag, "x", vp[0]), num(tag, "y", vp[1]), num(tag, "width", vp[0]), num(tag, "height", vp[1]), rx, ry);
    } else if (eq(u8, n, "circle")) {
        const diag = @sqrt((vp[0] * vp[0] + vp[1] * vp[1]) / 2);
        const c = num(tag, "r", diag);
        try svg_path.ellipse(f, num(tag, "cx", vp[0]), num(tag, "cy", vp[1]), c, c);
    } else if (eq(u8, n, "ellipse")) {
        try svg_path.ellipse(f, num(tag, "cx", vp[0]), num(tag, "cy", vp[1]), num(tag, "rx", vp[0]), num(tag, "ry", vp[1]));
    } else if (eq(u8, n, "line")) {
        try f.moveTo(.{ num(tag, "x1", vp[0]), num(tag, "y1", vp[1]) });
        try f.lineTo(.{ num(tag, "x2", vp[0]), num(tag, "y2", vp[1]) });
    } else if (eq(u8, n, "polyline") or eq(u8, n, "polygon")) {
        try svg_path.poly(f, tag.attr("points") orelse return false, n[4] == 'g');
    } else return false;
    return f.subpaths.items.len > 0;
}
