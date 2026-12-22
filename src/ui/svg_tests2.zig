//! The SVG rasterizer's pixels: gradients, clips, masks, `use` and `symbol`,
//! group opacity, nested viewports and dashes, each small enough to reason
//! about by hand.
const std = @import("std");
const testing = std.testing;
const svg = @import("svg.zig");

const Px = struct {
    bytes: []u8,
    w: usize,

    fn at(p: Px, x: usize, y: usize) [4]u8 {
        return p.bytes[(y * p.w + x) * 4 ..][0..4].*;
    }

    fn deinit(p: Px) void {
        testing.allocator.free(p.bytes);
    }
};

fn draw(src: []const u8, w: u32, h: u32) !Px {
    return .{ .bytes = try svg.render(testing.allocator, src, .{ .width = w, .height = h, .current = .{ 0.5, 0.5, 0.5, 1 } }), .w = w };
}

fn near(a: u8, b: u8, by: u8) !void {
    if (@max(a, b) - @min(a, b) > by) {
        std.debug.print("{d} is not near {d}\n", .{ a, b });
        return error.TestFailed;
    }
}

test "a linear gradient in its bounding box, and one that inherits by href" {
    const p = try draw(
        \\<svg viewBox="0 0 100 10"><defs>
        \\<linearGradient id="a"><stop offset="0" stop-color="#f00"/><stop offset="1" stop-color="#00f"/></linearGradient>
        \\<linearGradient id="b" href="#a" x1="0" x2="0" y1="0" y2="1"/>
        \\</defs><rect width="100" height="5" fill="url(#a)"/><rect y="5" width="100" height="5" fill="url(#b)"/></svg>
    , 100, 10);
    defer p.deinit();
    const left = p.at(1, 2);
    try testing.expect(left[2] > 240 and left[0] < 15);
    const right = p.at(98, 2);
    try testing.expect(right[0] > 240 and right[2] < 15);
    // Inherited stops, down the box rather than across it: the same across.
    try near(p.at(10, 5)[2], p.at(90, 5)[2], 2);
    try testing.expect(p.at(50, 9)[0] > 100);
}

test "a gradient in user space, transformed; a radial one with stops by style" {
    const p = try draw(
        \\<svg viewBox="0 0 100 100"><defs>
        \\<linearGradient id="a" gradientUnits="userSpaceOnUse" x1="0" y1="0" x2="100" y2="0" gradientTransform="scale(.5)"><stop stop-color="#000"/><stop offset="1" stop-color="#fff"/></linearGradient>
        \\<radialGradient id="r" cx=".5" cy=".5" r=".5"><stop style="stop-color:#ff0000"/><stop offset="1" style="stop-color:#0000ff;stop-opacity:0"/></radialGradient>
        \\</defs><rect width="100" height="40" fill="url(#a)"/><circle cx="50" cy="70" r="30" fill="url(#r)"/></svg>
    , 100, 100);
    defer p.deinit();
    // Scaled by a half: it's white from the middle on.
    try testing.expect(p.at(60, 20)[0] > 250);
    try near(p.at(25, 20)[0], 128, 8);
    try testing.expect(p.at(50, 70)[2] > 240);
    try testing.expect(p.at(50, 41)[3] < 30);
}

test "a paint whose url names nothing is its fallback, or none" {
    const p = try draw(
        \\<svg viewBox="0 0 2 1"><rect width="1" height="1" fill="url(#gone) #0f0"/><rect x="1" width="1" height="1" fill="url(#gone)"/></svg>
    , 2, 1);
    defer p.deinit();
    try testing.expect(p.at(0, 0)[1] > 250);
    try testing.expectEqual(@as(u8, 0), p.at(1, 0)[3]);
}

test "currentColor is the color property's, and the caller's until one says" {
    const p = try draw(
        \\<svg viewBox="0 0 2 1"><rect width="1" height="1" fill="currentColor"/><g color="#ff0000"><rect x="1" width="1" height="1" fill="currentColor"/></g></svg>
    , 2, 1);
    defer p.deinit();
    try near(p.at(0, 0)[2], 128, 1);
    try testing.expect(p.at(1, 0)[2] > 250 and p.at(1, 0)[1] < 5);
}

test "a clip path cuts a group; another's rule and transform are its own" {
    const p = try draw(
        \\<svg viewBox="0 0 20 20"><defs><clipPath id="c"><rect width="10" height="20"/></clipPath>
        \\<clipPath id="d" clipPathUnits="objectBoundingBox"><rect width=".5" height="1"/></clipPath></defs>
        \\<g clip-path="url(#c)"><rect width="20" height="10" fill="#f00"/></g>
        \\<rect y="10" width="20" height="10" fill="#00f" clip-path="url(#d)"/></svg>
    , 20, 20);
    defer p.deinit();
    try testing.expect(p.at(5, 5)[2] > 250);
    try testing.expectEqual(@as(u8, 0), p.at(15, 5)[3]);
    try testing.expect(p.at(5, 15)[0] > 250);
    try testing.expectEqual(@as(u8, 0), p.at(15, 15)[3]);
}

test "a mask by luminance and by alpha" {
    const p = try draw(
        \\<svg viewBox="0 0 20 20"><defs><mask id="m"><rect width="10" height="20" fill="#fff"/><rect x="10" width="10" height="20" fill="#808080"/></mask>
        \\<mask id="a" style="mask-type:alpha"><rect width="10" height="20" fill="#000"/></mask></defs>
        \\<rect width="20" height="10" fill="#f00" mask="url(#m)"/><rect y="10" width="20" height="10" fill="#00f" mask="url(#a)"/></svg>
    , 20, 20);
    defer p.deinit();
    try testing.expectEqual(@as(u8, 255), p.at(5, 5)[3]);
    try near(p.at(15, 5)[3], 128, 3);
    try testing.expectEqual(@as(u8, 255), p.at(5, 15)[3]);
    try testing.expectEqual(@as(u8, 0), p.at(15, 15)[3]);
}

test "group opacity is the group's: what overlaps inside it doesn't show through" {
    const p = try draw(
        \\<svg viewBox="0 0 10 10"><g opacity=".5"><rect width="10" height="10" fill="#f00"/><rect width="10" height="10" fill="#00f"/></g></svg>
    , 10, 10);
    defer p.deinit();
    const c = p.at(5, 5);
    try near(c[3], 128, 1);
    try near(c[0], 128, 1); // all blue, at half
    try testing.expectEqual(@as(u8, 0), c[2]);
    // A fill and stroke with opacity likewise.
    const q = try draw(
        \\<svg viewBox="0 0 10 10"><rect x="2" y="2" width="6" height="6" fill="#f00" stroke="#00f" stroke-width="4" opacity=".5"/></svg>
    , 10, 10);
    defer q.deinit();
    try testing.expectEqual(@as(u8, 0), q.at(3, 3)[2]);
}

test "use of a shape moves it and it inherits from the use" {
    const p = try draw(
        \\<svg viewBox="0 0 20 10"><defs><rect id="r" width="10" height="10"/></defs>
        \\<use href="#r" fill="#f00"/><use xlink:href="#r" x="10" fill="#00f"/></svg>
    , 20, 10);
    defer p.deinit();
    try testing.expect(p.at(5, 5)[2] > 250);
    try testing.expect(p.at(15, 5)[0] > 250);
}

test "use of a symbol fits its viewBox and clips to its viewport; a loop ends" {
    const p = try draw(
        \\<svg viewBox="0 0 20 20"><symbol id="s" viewBox="0 0 10 10"><rect x="-10" width="30" height="5" fill="#0f0"/></symbol>
        \\<use href="#s" width="10" height="10"/><g id="loop"><use href="#loop"/></g></svg>
    , 20, 20);
    defer p.deinit();
    try testing.expect(p.at(5, 2)[1] > 250);
    // Clipped at the symbol's viewport, though the rect goes on.
    try testing.expectEqual(@as(u8, 0), p.at(15, 2)[3]);
    try testing.expectEqual(@as(u8, 0), p.at(5, 7)[3]);
}

test "preserveAspectRatio: none stretches, xMin puts it first, slice covers" {
    const stretch = try draw(
        \\<svg viewBox="0 0 10 10" preserveAspectRatio="none"><rect width="10" height="10" fill="#f00"/></svg>
    , 40, 10);
    defer stretch.deinit();
    try testing.expect(stretch.at(35, 5)[3] == 255);
    const first = try draw(
        \\<svg viewBox="0 0 10 10" preserveAspectRatio="xMinYMid"><rect width="10" height="10" fill="#f00"/></svg>
    , 40, 10);
    defer first.deinit();
    try testing.expect(first.at(5, 5)[3] == 255);
    try testing.expectEqual(@as(u8, 0), first.at(35, 5)[3]);
    const middle = try draw(
        \\<svg viewBox="0 0 10 10"><rect width="10" height="10" fill="#f00"/></svg>
    , 40, 10);
    defer middle.deinit();
    try testing.expectEqual(@as(u8, 0), middle.at(5, 5)[3]);
    try testing.expect(middle.at(20, 5)[3] == 255);
    const slice = try draw(
        \\<svg viewBox="0 0 10 10" preserveAspectRatio="xMidYMid slice"><rect width="10" height="5" fill="#f00"/></svg>
    , 40, 10);
    defer slice.deinit();
    // Scaled by four, its middle in view: the top half's edge is at the middle.
    try testing.expect(slice.at(20, 2)[3] == 255);
    try testing.expectEqual(@as(u8, 0), slice.at(20, 8)[3]);
}

test "a nested svg is its own viewport, and percentages are of it" {
    const p = try draw(
        \\<svg viewBox="0 0 40 20"><svg x="20" width="20" height="20" viewBox="0 0 10 10"><rect width="100%" height="50%" fill="#00f"/></svg></svg>
    , 40, 20);
    defer p.deinit();
    try testing.expect(p.at(30, 5)[0] > 250);
    try testing.expectEqual(@as(u8, 0), p.at(30, 15)[3]);
    try testing.expectEqual(@as(u8, 0), p.at(10, 5)[3]);
}

test "dashes leave gaps; a stretched viewBox stretches the stroke" {
    const p = try draw(
        \\<svg viewBox="0 0 20 4"><line x1="0" y1="2" x2="20" y2="2" stroke="#000" stroke-width="4" stroke-dasharray="4 4"/></svg>
    , 20, 4);
    defer p.deinit();
    try testing.expectEqual(@as(u8, 255), p.at(2, 2)[3]);
    try testing.expectEqual(@as(u8, 0), p.at(6, 2)[3]);
    try testing.expectEqual(@as(u8, 255), p.at(10, 2)[3]);
    const q = try draw(
        \\<svg viewBox="0 0 10 10" preserveAspectRatio="none"><line x1="5" y1="0" x2="5" y2="10" stroke="#000" stroke-width="2"/></svg>
    , 40, 10);
    defer q.deinit();
    // Two units wide is eight pixels here, not the average of the two scales.
    try testing.expectEqual(@as(u8, 255), q.at(17, 5)[3]);
    try testing.expectEqual(@as(u8, 0), q.at(15, 5)[3]);
}

test "a document's own style sheet" {
    const p = try draw(
        \\<svg viewBox="0 0 2 1"><style><![CDATA[.a{fill:#f00}]]></style><style>rect.b{fill:#00f}</style><rect class="a" width="1" height="1"/><rect class="b" x="1" width="1" height="1"/></svg>
    , 2, 1);
    defer p.deinit();
    try testing.expect(p.at(0, 0)[2] > 250);
    try testing.expect(p.at(1, 0)[0] > 250);
}

test "hidden things don't draw, and one shown under a hidden group does" {
    const p = try draw(
        \\<svg viewBox="0 0 3 1"><rect display="none" width="1" height="1"/><g visibility="hidden"><rect x="1" width="1" height="1"/><rect x="2" width="1" height="1" visibility="visible"/></g></svg>
    , 3, 1);
    defer p.deinit();
    try testing.expectEqual(@as(u8, 0), p.at(0, 0)[3]);
    try testing.expectEqual(@as(u8, 0), p.at(1, 0)[3]);
    try testing.expectEqual(@as(u8, 255), p.at(2, 0)[3]);
}

test "a big picture with many small shapes costs what they cover" {
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(testing.allocator);
    try src.appendSlice(testing.allocator, "<svg viewBox='0 0 2000 2000'>");
    for (0..2000) |i| try src.print(testing.allocator, "<circle cx='{d}' cy='{d}' r='3'/>", .{ i, i });
    try src.appendSlice(testing.allocator, "</svg>");
    const p = try draw(src.items, 2000, 2000);
    defer p.deinit();
    try testing.expectEqual(@as(u8, 255), p.at(1000, 1000)[3]);
    try testing.expectEqual(@as(u8, 0), p.at(10, 1000)[3]);
}

test "fillRegionSpans + compositeSpans match fillRegion + composite and clean cov" {
    const raster = @import("svg_raster.zig");
    const paint_mod = @import("svg_paint.zig");

    const w: usize = 32;
    const h: usize = 32;
    const lim: [4]f32 = .{ 2, 3, 29, 28 };

    var p: raster.Polygons = .{ .gpa = testing.allocator };
    defer p.deinit();
    // Self-overlapping concave contour + overlapping rect to test evenodd & spans.
    try p.polygon(&.{ .{ 4, 4 }, .{ 26, 8 }, .{ 14, 16 }, .{ 24, 25 }, .{ 6, 22 }, .{ 12, 12 } });
    try p.polygon(&.{ .{ 1, 10 }, .{ 18, 10 }, .{ 18, 20 }, .{ 1, 20 } });

    var cov_ref: [w * h]f32 = @splat(0);
    var cov_sp: [w * h]f32 = @splat(0);
    var acc_ref: [w * h * 4]f32 = undefined;
    var acc_sp: [w * h * 4]f32 = undefined;
    for (0..w * h) |i| {
        const bg = [4]f32{ 0.1, 0.2, 0.3, 0.8 };
        acc_ref[i * 4 ..][0..4].* = bg;
        acc_sp[i * 4 ..][0..4].* = bg;
    }

    const r_ref = try p.fillRegion(.evenodd, w, h, &cov_ref, lim);
    const r_sp = try p.fillRegionSpans(.evenodd, w, h, &cov_sp, lim);
    try testing.expectEqual(r_ref, r_sp);

    const src_col: paint_mod.Source = .{ .color = .{ 0.9, 0.3, 0.1, 0.7 } };
    paint_mod.composite(&acc_ref, &cov_ref, w, r_ref, src_col, 0.6);
    paint_mod.compositeSpans(&acc_sp, &cov_sp, w, p.spans.items, src_col, 0.6);

    for (acc_ref, acc_sp) |a, b| try testing.expectApproxEqAbs(a, b, 1e-5);
    for (cov_sp) |c| try testing.expectEqual(@as(f32, 0), c);

    // Zero-opacity compositeSpans leaves acc untouched and still clears cov.
    const r_zero = try p.fillRegionSpans(.nonzero, w, h, &cov_sp, null);
    try testing.expect(!r_zero.isEmpty());
    paint_mod.compositeSpans(&acc_sp, &cov_sp, w, p.spans.items, src_col, 0);
    for (acc_ref, acc_sp) |a, b| try testing.expectApproxEqAbs(a, b, 1e-5);
    for (cov_sp) |c| try testing.expectEqual(@as(f32, 0), c);

    // End-to-end: zero-opacity shape before gradient + clipped path (lazy userBox).
    const rendered = try draw(
        \\<svg viewBox="0 0 20 20"><defs>
        \\<linearGradient id="g"><stop offset="0" stop-color="#f00"/><stop offset="1" stop-color="#00f"/></linearGradient>
        \\<clipPath id="cp"><rect x="4" y="4" width="12" height="12"/></clipPath>
        \\</defs>
        \\<rect width="20" height="20" fill="#0f0" opacity="0"/>
        \\<rect x="2" y="2" width="16" height="16" fill="url(#g)" clip-path="url(#cp)"/>
        \\</svg>
    , 20, 20);
    defer rendered.deinit();
    try testing.expectEqual(@as(u8, 0), rendered.at(2, 2)[3]);
    try testing.expect(rendered.at(5, 10)[2] > rendered.at(5, 10)[0]);
    try testing.expect(rendered.at(14, 10)[0] > rendered.at(14, 10)[2]);
}

test "w26 fast rect matches polygon rasterizer across fractional, opaque, and rotated transforms" {
    const gpa = testing.allocator;
    var sc: svg.Scratch = .{};
    defer sc.deinit(gpa);

    const rect_frac = "<svg viewBox='0 0 24 24'><rect x='1.2' y='1.4' width='10.6' height='8.3' fill='rgba(40, 120, 220, 0.7)'/></svg>";
    const path_frac = "<svg viewBox='0 0 24 24'><path d='M1.2 1.4 H11.8 V9.7 H1.2 Z' fill='rgba(40, 120, 220, 0.7)'/></svg>";
    const a_frac = try svg.renderWithScratch(gpa, &sc, rect_frac, .{ .width = 24, .height = 24 });
    defer gpa.free(a_frac);
    const b_frac = try svg.render(gpa, path_frac, .{ .width = 24, .height = 24 });
    defer gpa.free(b_frac);
    try testing.expectEqualSlices(u8, b_frac, a_frac);

    const rect_neg = "<svg viewBox='0 0 20 20'><g transform='translate(20, 20) scale(-1, -1)'><rect x='2.5' y='3.25' width='7.5' height='5.5' fill='#118833'/></g></svg>";
    const path_neg = "<svg viewBox='0 0 20 20'><g transform='translate(20, 20) scale(-1, -1)'><path d='M2.5 3.25 H10 V8.75 H2.5 Z' fill='#118833'/></g></svg>";
    const a_neg = try svg.renderWithScratch(gpa, &sc, rect_neg, .{ .width = 40, .height = 40 });
    defer gpa.free(a_neg);
    const b_neg = try svg.render(gpa, path_neg, .{ .width = 40, .height = 40 });
    defer gpa.free(b_neg);
    try testing.expectEqualSlices(u8, b_neg, a_neg);

    // Rotated rect falls back cleanly to polygon rasterizer and matches equivalent polygon.
    const rect_rot = "<svg viewBox='0 0 32 32'><rect x='10' y='10' width='12' height='12' transform='rotate(30 16 16)' fill='#3366cc'/></svg>";
    const path_rot = "<svg viewBox='0 0 32 32'><path d='M10 10 H22 V22 H10 Z' transform='rotate(30 16 16)' fill='#3366cc'/></svg>";
    const a_rot = try svg.renderWithScratch(gpa, &sc, rect_rot, .{ .width = 32, .height = 32 });
    defer gpa.free(a_rot);
    const b_rot = try svg.render(gpa, path_rot, .{ .width = 32, .height = 32 });
    defer gpa.free(b_rot);
    try testing.expectEqualSlices(u8, b_rot, a_rot);
}

test "w28 fast filled+stroked rect, dashed h/v line, and 2-edge tilted stroke parity" {
    const gpa = testing.allocator;
    var sc: svg.Scratch = .{};
    defer sc.deinit(gpa);

    // Filled + translucent stroke rect matches 5-vertex colinear path (forces general Polygons path).
    const rect_fs =
        \\<svg viewBox="0 0 24 24"><rect x="3.5" y="4.25" width="14" height="11.5" fill="#22aa55" stroke="rgba(220, 40, 30, 0.5)" stroke-width="3"/></svg>
    ;
    const path_fs =
        \\<svg viewBox="0 0 24 24"><path d="M3.5 4.25 H10.5 H17.5 V15.75 H3.5 Z" fill="#22aa55" stroke="rgba(220, 40, 30, 0.5)" stroke-width="3"/></svg>
    ;
    const a_fs = try svg.renderWithScratch(gpa, &sc, rect_fs, .{ .width = 24, .height = 24 });
    defer gpa.free(a_fs);
    const b_fs = try svg.render(gpa, path_fs, .{ .width = 24, .height = 24 });
    defer gpa.free(b_fs);
    for (a_fs, b_fs) |ca, cb| try testing.expect(@abs(@as(i16, ca) - @as(i16, cb)) <= 2);

    // Paint-order stroke before fill also matches general path.
    const rect_po =
        \\<svg viewBox="0 0 24 24"><rect x="4" y="4" width="12" height="12" paint-order="stroke" fill="#1144cc" stroke="#ee2211" stroke-width="4"/></svg>
    ;
    const path_po =
        \\<svg viewBox="0 0 24 24"><path d="M4 4 H10 H16 V16 H4 Z" paint-order="stroke" fill="#1144cc" stroke="#ee2211" stroke-width="4"/></svg>
    ;
    const a_po = try svg.renderWithScratch(gpa, &sc, rect_po, .{ .width = 24, .height = 24 });
    defer gpa.free(a_po);
    const b_po = try svg.render(gpa, path_po, .{ .width = 24, .height = 24 });
    defer gpa.free(b_po);
    for (a_po, b_po) |ca, cb| try testing.expect(@abs(@as(i16, ca) - @as(i16, cb)) <= 2);

    // Dashed horizontal & vertical lines match colinear 3-point polyline (forces general dash+stroke).
    const dash_hv =
        \\<svg viewBox="0 0 32 32"><line x1="2.5" y1="8.5" x2="29.5" y2="8.5" stroke="#123456" stroke-width="2" stroke-dasharray="4 2" stroke-dashoffset="1"/><line x1="16" y1="28" x2="16" y2="3" stroke="#654321" stroke-width="1.5" stroke-dasharray="3 2 1"/></svg>
    ;
    const dash_ref =
        \\<svg viewBox="0 0 32 32"><polyline fill="none" points="2.5,8.5 16,8.5 29.5,8.5" stroke="#123456" stroke-width="2" stroke-dasharray="4 2" stroke-dashoffset="1"/><polyline fill="none" points="16,28 16,15 16,3" stroke="#654321" stroke-width="1.5" stroke-dasharray="3 2 1"/></svg>
    ;
    const a_dh = try svg.renderWithScratch(gpa, &sc, dash_hv, .{ .width = 32, .height = 32 });
    defer gpa.free(a_dh);
    const b_dh = try svg.render(gpa, dash_ref, .{ .width = 32, .height = 32 });
    defer gpa.free(b_dh);
    for (a_dh, b_dh) |ca, cb| try testing.expect(@abs(@as(i16, ca) - @as(i16, cb)) <= 2);

    // 2-edge tilted stroke fast path matches fillRegion.
    const raster = @import("svg_raster.zig");
    var p: raster.Polygons = .{ .gpa = gpa };
    defer p.deinit();
    try raster.stroke(&p, &.{ .{ 3, 2 }, .{ 21, 22 } }, false, .{ .half = 1.5, .cap = .butt });
    var cov_ref: [24 * 24]f32 = @splat(0);
    var cov_sp: [24 * 24]f32 = @splat(0);
    _ = try p.fillRegion(.nonzero, 24, 24, &cov_ref, null);
    _ = try p.fillRegionSpans(.nonzero, 24, 24, &cov_sp, null);
    for (cov_ref, cov_sp) |ra, rb| try testing.expectApproxEqAbs(ra, rb, 1e-5);
}
