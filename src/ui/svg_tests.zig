//! Documents rendered whole: icons as icon sets write them.
const std = @import("std");
const svg = @import("svg.zig");
const raster = @import("svg_raster.zig");
const Point = [2]f32;
const testing = std.testing;

fn alphaAt(px: []const u8, w: usize, x: usize, y: usize) u8 {
    return px[(y * w + x) * 4 + 3];
}

fn ink(px: []const u8) usize {
    var n: usize = 0;
    var i: usize = 3;
    while (i < px.len) : (i += 4) n += @intFromBool(px[i] > 128);
    return n;
}

test "a stroked chevron in currentColor, fitted to the picture" {
    // Solar's alt-arrow-down: a 1.5-unit stroke with round caps and joins.
    const src =
        \\<svg xmlns="http://www.w3.org/2000/svg" width="1em" height="1em" viewBox="0 0 24 24"><path fill="none"
        \\ stroke="currentColor" stroke-linecap="round" stroke-linejoin="round" stroke-width="1.5" d="m19 9l-7 6l-7-6"/></svg>
    ;
    try testing.expectEqual([2]f32{ 24, 24 }, svg.size(src).?);
    const px = try svg.render(testing.allocator, src, .{ .width = 48, .height = 48, .current = .{ 1, 0, 0, 1 } });
    defer testing.allocator.free(px);
    // The tip at (12, 15) units: (24, 30) pixels. Red, premultiplied BGRA.
    try testing.expect(alphaAt(px, 48, 24, 29) > 200);
    try testing.expectEqual(@as(u8, 0), px[(29 * 48 + 24) * 4 + 0]);
    try testing.expect(px[(29 * 48 + 24) * 4 + 2] > 200);
    // Nothing filled inside the V, nothing far off.
    try testing.expectEqual(@as(u8, 0), alphaAt(px, 48, 24, 22));
    try testing.expectEqual(@as(u8, 0), alphaAt(px, 48, 2, 2));
    // About the stroke's area: two legs of √85 units, 1.5 wide, at 2 px a unit.
    const area = 2 * @sqrt(85.0) * 1.5 * 4;
    try testing.expectApproxEqAbs(@as(f32, area), @as(f32, @floatFromInt(ink(px))), area * 0.15);
}

test "groups pass their style down; evenodd cuts holes; shapes and transforms" {
    const src =
        \\<svg viewBox="0 0 20 20"><g fill="#00ff00" fill-rule="evenodd">
        \\ <path d="M2 2h16v16H2zM6 6h8v8H6z"/>
        \\ </g><circle cx="10" cy="10" r="2" fill="var(--icon-bg, #111)"/>
        \\ <rect x="0" y="0" width="2" height="2" fill="blue" transform="translate(18 18)"/></svg>
    ;
    const px = try svg.render(testing.allocator, src, .{ .width = 20, .height = 20 });
    defer testing.allocator.free(px);
    try testing.expectEqual(@as(u8, 255), px[(3 * 20 + 3) * 4 + 1]); // green ring
    try testing.expectEqual(@as(u8, 0), alphaAt(px, 20, 7, 7)); // the hole
    try testing.expectEqual(@as(u8, 0x11), px[(10 * 20 + 10) * 4 + 2]); // the fallback's #111
    try testing.expectEqual(@as(u8, 255), px[(19 * 20 + 19) * 4 + 0]); // blue, moved
}

test "a wide viewBox is centered in a square picture, and what can't be drawn isn't" {
    const src =
        \\<svg viewBox="0 0 20 10"><defs><linearGradient id="g"/></defs>
        \\<rect width="20" height="10" fill="url(#g)"/><rect width="20" height="10" fill="#fff" opacity=".5"/></svg>
    ;
    const px = try svg.render(testing.allocator, src, .{ .width = 20, .height = 20 });
    defer testing.allocator.free(px);
    try testing.expectEqual(@as(u8, 0), alphaAt(px, 20, 10, 2));
    try testing.expectEqual(@as(u8, 128), alphaAt(px, 20, 10, 10));
    try testing.expectEqual(@as(u8, 0), alphaAt(px, 20, 10, 17));
}

test "each path starts at the origin: a first relative moveto is absolute" {
    // graff's mark: a filled ring, then brackets stroked from `m12 12`.
    const src =
        \\<svg viewBox="0 0 32 32" fill="none"><path fill="currentColor" d="M2 2h4v4H2z"/>
        \\<path stroke="currentColor" stroke-width="2" d="m12 12-4 4 4 4"/></svg>
    ;
    const px = try svg.render(testing.allocator, src, .{ .width = 32, .height = 32 });
    defer testing.allocator.free(px);
    // The bracket's tip at (8, 16).
    try testing.expect(alphaAt(px, 32, 8, 16) > 200);
}

fn dist(a: Point, b: Point) f32 {
    const dx = b[0] - a[0];
    const dy = b[1] - a[1];
    return @sqrt(dx * dx + dy * dy);
}

test "a square half a pixel off: exact across, and the rules differ on holes" {
    var p: raster.Polygons = .{ .gpa = testing.allocator };
    defer p.deinit();
    try p.polygon(&.{ .{ 2, 2 }, .{ 6.5, 2 }, .{ 6.5, 6 }, .{ 2, 6 } });
    var out: [64]f32 = undefined;
    try p.fill(.nonzero, 8, 8, &out);
    try testing.expectApproxEqAbs(@as(f32, 1), out[3 * 8 + 3], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.5), out[3 * 8 + 6], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0), out[1 * 8 + 3], 1e-4);
    // A hole wound the same way: filled under nonzero, empty under evenodd.
    try p.polygon(&.{ .{ 3, 3 }, .{ 5, 3 }, .{ 5, 5 }, .{ 3, 5 } });
    try p.fill(.nonzero, 8, 8, &out);
    try testing.expectApproxEqAbs(@as(f32, 1), out[4 * 8 + 4], 1e-4);
    try p.fill(.evenodd, 8, 8, &out);
    try testing.expectApproxEqAbs(@as(f32, 0), out[4 * 8 + 4], 1e-4);
}

test "a stroke is the union of its pieces: no seams, no doubled ink" {
    var p: raster.Polygons = .{ .gpa = testing.allocator };
    defer p.deinit();
    // An L with a round join and round caps, 2 pixels wide.
    try raster.stroke(&p, &.{ .{ 4, 4 }, .{ 4, 16 }, .{ 16, 16 } }, false, .{ .half = 1, .cap = .round, .join = .round });
    var out: [20 * 20]f32 = undefined;
    try p.fill(.nonzero, 20, 20, &out);
    for (out) |v| try testing.expect(v <= 1);
    try testing.expectApproxEqAbs(@as(f32, 1), out[10 * 20 + 3], 0.07); // on the vertical
    try testing.expectApproxEqAbs(@as(f32, 1), out[16 * 20 + 10], 0.07); // on the horizontal
    try testing.expect(out[16 * 20 + 4] > 0.9); // the corner
    try testing.expect(out[10 * 20 + 8] < 0.01); // inside the L
    // Ink about the stroke's area: 2 wide × 24 long, plus the round ends.
    var ink_sum: f32 = 0;
    for (out) |v| ink_sum += v;
    try testing.expectApproxEqAbs(@as(f32, 2 * 24 + std.math.pi), ink_sum, 1.5);
}

test "dashes cut a line, and a closed line walks back to its start" {
    const Sink = struct {
        lens: std.ArrayList(f32) = .empty,
        pub fn dash(s: *@This(), pts: []const Point) !void {
            var l: f32 = 0;
            for (pts[1..], 0..) |q, i| l += dist(pts[i], q);
            try s.lens.append(testing.allocator, l);
        }
    };
    var s: Sink = .{};
    defer s.lens.deinit(testing.allocator);
    try raster.dash(testing.allocator, &.{ .{ 0, 0 }, .{ 10, 0 } }, false, &.{ 2, 1 }, 0, &s);
    try testing.expectEqual(@as(usize, 4), s.lens.items.len);
    try testing.expectApproxEqAbs(@as(f32, 2), s.lens.items[0], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 1), s.lens.items[3], 1e-4);
    // An offset starts inside the pattern.
    s.lens.clearRetainingCapacity();
    try raster.dash(testing.allocator, &.{ .{ 0, 0 }, .{ 10, 0 } }, false, &.{ 2, 1 }, 1, &s);
    try testing.expectApproxEqAbs(@as(f32, 1), s.lens.items[0], 1e-4);
    // Round the square: all its edge is walked.
    s.lens.clearRetainingCapacity();
    try raster.dash(testing.allocator, &.{ .{ 0, 0 }, .{ 4, 0 }, .{ 4, 4 }, .{ 0, 4 } }, true, &.{ 2, 2 }, 0, &s);
    var total_len: f32 = 0;
    for (s.lens.items) |l| total_len += l;
    try testing.expectApproxEqAbs(@as(f32, 8), total_len, 1e-3);
}

test "a region is all that's touched" {
    var p: raster.Polygons = .{ .gpa = testing.allocator };
    defer p.deinit();
    try p.polygon(&.{ .{ 2, 2 }, .{ 4, 2 }, .{ 4, 4 }, .{ 2, 4 } });
    var out: [64]f32 = @splat(7);
    const r = try p.fillRegion(.nonzero, 8, 8, &out, null);
    try testing.expectEqual(raster.Region{ .x0 = 2, .y0 = 2, .x1 = 4, .y1 = 4 }, r);
    try testing.expectEqual(@as(f32, 7), out[0]);
    try testing.expectEqual(@as(f32, 1), out[2 * 8 + 2]);
    // A limit cuts it, on whole pixels.
    p.clear();
    try p.polygon(&.{ .{ 0, 0 }, .{ 8, 0 }, .{ 8, 8 }, .{ 0, 8 } });
    const c = try p.fillRegion(.nonzero, 8, 8, &out, .{ 6, 6, 7, 7 });
    try testing.expectEqual(raster.Region{ .x0 = 6, .y0 = 6, .x1 = 7, .y1 = 7 }, c);
    try testing.expectEqual(@as(f32, 1), out[6 * 8 + 6]);
    try testing.expectEqual(@as(f32, 7), out[5 * 8 + 5]);
}

test "a miter reaches its tip; past the limit it's a bevel" {
    var p: raster.Polygons = .{ .gpa = testing.allocator };
    defer p.deinit();
    try raster.stroke(&p, &.{ .{ 2, 2 }, .{ 10, 2 }, .{ 10, 10 } }, false, .{ .half = 1.5 });
    var out: [14 * 14]f32 = undefined;
    try p.fill(.nonzero, 14, 14, &out);
    try testing.expect(out[0 * 14 + 11] > 0.2); // the miter's corner at (11.5, 0.5)
    p.clear();
    try raster.stroke(&p, &.{ .{ 2, 2 }, .{ 10, 2 }, .{ 10, 10 } }, false, .{ .half = 1.5, .join = .bevel });
    try p.fill(.nonzero, 14, 14, &out);
    try testing.expect(out[0 * 14 + 11] < 0.2);
}

test "slanted multi-edge polygon covers interior accurately across sort sizes" {
    var p: raster.Polygons = .{ .gpa = testing.allocator };
    defer p.deinit();
    var pts: [32]Point = undefined;
    for (&pts, 0..) |*pt, idx| {
        const ang = @as(f32, @floatFromInt(idx)) * (2.0 * std.math.pi / 32.0);
        const rad: f32 = if ((idx & 1) == 0) 10.0 else 5.0;
        pt.* = .{ 16.0 + rad * @cos(ang), 16.0 + rad * @sin(ang) };
    }
    try p.polygon(&pts);
    var out: [32 * 32]f32 = undefined;
    try p.fill(.nonzero, 32, 32, &out);
    try testing.expectApproxEqAbs(@as(f32, 1.0), out[16 * 32 + 16], 1e-4);
    try testing.expectEqual(@as(f32, 0.0), out[0]);
}

test "axis-aligned and near-axis-aligned scanline parity and reusable svg.Scratch" {
    // Axis-aligned multi-rect polygon hits fillImpl's all_vert fast path;
    // adding a 1e-4 dx slant routes through the general edge-crossing path.
    var fast_p: raster.Polygons = .{ .gpa = testing.allocator };
    defer fast_p.deinit();
    try fast_p.polygon(&.{ .{ 2, 2 }, .{ 6, 2 }, .{ 6, 8 }, .{ 2, 8 } });
    try fast_p.polygon(&.{ .{ 10, 2 }, .{ 14, 2 }, .{ 14, 8 }, .{ 10, 8 } });

    var gen_p: raster.Polygons = .{ .gpa = testing.allocator };
    defer gen_p.deinit();
    const eps: f32 = 1e-4;
    try gen_p.polygon(&.{ .{ 2, 2 }, .{ 6 + eps, 2 }, .{ 6, 8 }, .{ 2 + eps, 8 } });
    try gen_p.polygon(&.{ .{ 10, 2 }, .{ 14 + eps, 2 }, .{ 14, 8 }, .{ 10 + eps, 8 } });

    var fast_buf: [16 * 10]f32 = @splat(0);
    var gen_buf: [16 * 10]f32 = @splat(0);
    var span_buf: [16 * 10]f32 = @splat(0);
    _ = try fast_p.fillRegion(.nonzero, 16, 10, &fast_buf, null);
    _ = try gen_p.fillRegion(.nonzero, 16, 10, &gen_buf, null);
    _ = try fast_p.fillRegionSpans(.nonzero, 16, 10, &span_buf, null);
    for (fast_buf, gen_buf, span_buf) |f, g, s| {
        try testing.expectApproxEqAbs(g, f, 1e-2);
        try testing.expectEqual(f, s);
    }
    try testing.expect(fast_p.spans.items.len > 0);

    var scratch: svg.Scratch = .{};
    defer scratch.deinit(testing.allocator);
    const docs = [_]struct { w: u32, h: u32, src: []const u8 }{
        .{ .w = 24, .h = 24, .src = "<svg viewBox='0 0 24 24'><rect x='2' y='2' width='14' height='14' fill='#ff0000'/></svg>" },
        .{ .w = 18, .h = 18, .src = "<svg viewBox='0 0 18 18'><circle cx='12' cy='12' r='5' fill='#00ff00'/></svg>" },
        .{ .w = 24, .h = 24, .src = "<svg viewBox='0 0 24 24'><rect x='14' y='14' width='8' height='8' fill='#0000ff'/></svg>" },
    };
    for (docs) |d| {
        const ref = try svg.render(testing.allocator, d.src, .{ .width = d.w, .height = d.h });
        defer testing.allocator.free(ref);
        const got = try svg.renderWithScratch(testing.allocator, &scratch, d.src, .{ .width = d.w, .height = d.h });
        defer testing.allocator.free(got);
        try testing.expectEqualSlices(u8, ref, got);
    }
}

test "images.Images lets go of an evicted SVG's atlas entry and pixels" {
    const img_mod = @import("images.zig");
    var im: img_mod.Images = .{ .gpa = testing.allocator };
    defer im.deinit();
    const svg_doc = "<svg viewBox='0 0 16 16'><rect width='16' height='16' fill='#2563eb'/></svg>";
    im.beginPaint();
    const k_svg = std.hash.Wyhash.hash(0x5c6, "w27:evict");
    _ = im.infoSvg(k_svg, svg_doc, .{ .width = 16, .height = 16, .current = .{ 0, 0, 0, 1 }, .base_hash = k_svg }).?;
    _ = im.get(k_svg, .{ .encoded = svg_doc }, 16).?;
    const sk: img_mod.SizedKey = .{ .key = k_svg, .side = 0 };
    try testing.expect(im.entries.contains(sk));
    im.evictSvgKey("w27:evict");
    try testing.expect(!im.entries.contains(sk));
    try testing.expect(!im.decoded.contains(sk));
    try testing.expectEqual(@as(usize, 0), im.kept_bytes);
    // Drawn again, it is decoded and packed anew.
    im.beginPaint();
    _ = im.infoSvg(k_svg, svg_doc, .{ .width = 16, .height = 16, .current = .{ 0, 0, 0, 1 }, .base_hash = k_svg }).?;
    try testing.expect(im.get(k_svg, .{ .encoded = svg_doc }, 16) != null);
    try testing.expect(im.entries.contains(sk));
}
