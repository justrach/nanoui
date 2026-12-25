//! Windows coverage/compositing regressions. Direct2D draws the same
//! glyph positions independently, with the actual face used to shape them.
const std = @import("std");
const ui = @import("ui.zig");
const dwrite = @import("dwrite.zig");
const tt_font = @import("tt/font.zig");
const atlas_mod = @import("atlas_tt.zig");
const gpa = std.testing.allocator;

const Sample = struct {
    const words = "Task Manager 1006.3 MB";
    style: ui.TextStyle = .{ .size = 13.5 },
    color: ui.Color = .white,
    fn view(self: *Sample, c: *ui.Context) void {
        ui.text(c, words, .{ .size = self.style.size, .weight = self.style.weight, .color = self.color });
    }
    fn empty(_: *Sample, _: *ui.Context) void {}
};

fn init(t: *ui.Tester, sample: *Sample, scale: f32, background: ui.Color) !void {
    var theme = ui.Theme.light;
    theme.font = "Segoe UI";
    theme.background = background;
    try t.init(gpa, .init(sample, Sample.view), .{ .width = 480, .height = 60, .scale = scale, .theme = theme });
}

fn compare(t: *ui.Tester, sample: Sample) !void {
    const layout = t.text.layout(Sample.words, sample.style);
    const f = t.text.font(sample.style);
    const rf = t.text.backend.truetype.run_fonts.items[f.id];
    const native = &t.text.atlas.native;
    try std.testing.expectEqual(@as(usize, 0), native.failures);
    const face = if (layout.glyphs[0].native)
        t.text.direct.?.faces.items[layout.glyphs[0].font].ptr
    else
        native.fonts.get(.{ .face = @intFromPtr(rf.font), .simulations = 0 }) orelse return error.MissingNativeFace;
    var indices: [Sample.words.len]u16 = undefined;
    var advances: [Sample.words.len]f32 = undefined;
    for (layout.glyphs, 0..) |glyph, i| {
        indices[i] = glyph.glyph;
        const positions: f32 = @floatFromInt(t.text.positions(glyph));
        const next = if (i + 1 < layout.glyphs.len) layout.glyphs[i + 1].x else layout.width;
        advances[i] = (@round(next * t.scale * positions) - @round(glyph.x * t.scale * positions)) / positions;
    }
    const run: Run = .{ .face = @ptrCast(face), .size = sample.style.size * t.scale, .count = @intCast(layout.glyphs.len), .indices = &indices, .advances = &advances };
    const pixels = try t.render(gpa);
    defer pixels.deinit(gpa);
    const bg = t.theme.background;
    const fg = sample.color;
    const m = native.mode(face, rf.size, t.scale);
    // The system's parameters say Natural; small ems are drawn GDI Classic
    // (`Cache.mode`), so Direct2D is given the same mode to draw them in.
    const params = try referenceParams(@ptrCast(native.params.?), m.rendering, m.grid);
    defer if (params.owned) params.com.release();
    const expected = try renderReference(run, pixels.width, pixels.height, @round((f.leading / 2 + f.ascent) * t.scale), .{ fg.r, fg.g, fg.b, fg.a }, .{ bg.r, bg.g, bg.b, bg.a }, if (native.aliased) 3 else if (native.cleartype) 1 else 2, params.com);
    defer gpa.free(expected);
    for (0..pixels.width * pixels.height) |i| for (0..3) |channel| {
        const at = i * 4 + channel;
        const delta = @abs(@as(i32, pixels.bytes[at]) - @as(i32, expected[at]));
        if (delta > 3) {
            std.debug.print("Direct2D mismatch: {d}px {s}, scale {d}, pixel {d}, channel {d}: {d} != {d}\n", .{ sample.style.size, @tagName(sample.style.weight), t.scale, i, channel, pixels.bytes[at], expected[at] });
            return error.FontPixelsDiffer;
        }
    };
}

test "Windows Natural and Classic final color pixels match Direct2D at six sizes and five DPI scales" {
    for ([_]f32{ 1, 1.25, 1.5, 1.75, 2 }) |scale| for ([_]bool{ false, true }) |dark| {
        var sample: Sample = .{ .color = if (dark) .hex(0xf0f0f0) else .hex(0x1a1a1a) };
        var t: ui.Tester = undefined;
        try init(&t, &sample, scale, if (dark) .hex(0x202020) else .white);
        defer t.deinit();
        for ([_]f32{ 12, 13.5, 14, 16, 20, 26 }) |size| for ([_]ui.Weight{ .regular, .semibold }) |weight| {
            sample.style = .{ .size = size, .weight = weight };
            for (0..3) |_| t.frame();
            try compare(&t, sample);
        };
    };
}

test "Windows small physical ems use GDI Classic and integer positions, large ems stay Natural" {
    var sample: Sample = .{};
    var t: ui.Tester = undefined;
    try init(&t, &sample, 1, .white);
    defer t.deinit();
    const native = &t.text.atlas.native;
    if (native.aliased) return error.SkipZigTest;

    // Exactly 16 physical ems still grid-fits; positions() creates the face.
    const small = t.text.font(.{ .size = 16 });
    const small_rf = t.text.backend.truetype.run_fonts.items[small.id];
    try std.testing.expectEqual(@as(u8, 1), try native.positions(gpa, small_rf, t.scale));
    const small_face = native.fonts.get(.{ .face = @intFromPtr(small_rf.font), .simulations = 0 }) orelse return error.MissingNativeFace;
    try std.testing.expectEqual(@as(u32, 2), native.mode(small_face, small_rf.size, t.scale).rendering);

    // The cutoff must not change DirectWrite's recommended Natural mode above
    // the small-em range.
    const large = t.text.font(.{ .size = 20 });
    const large_rf = t.text.backend.truetype.run_fonts.items[large.id];
    _ = try native.positions(gpa, large_rf, t.scale);
    const large_face = native.fonts.get(.{ .face = @intFromPtr(large_rf.font), .simulations = 0 }) orelse return error.MissingNativeFace;
    try std.testing.expect(native.mode(large_face, large_rf.size, t.scale).rendering >= 4);
}

extern "gdi32" fn CreateFontW(height: i32, width: i32, escapement: i32, orientation: i32, weight: i32, italic: u32, underline: u32, strike_out: u32, charset: u32, out_precision: u32, clip_precision: u32, quality: u32, pitch_and_family: u32, face: [*:0]const u16) callconv(.winapi) ?*anyopaque;
extern "gdi32" fn GetCharWidth32W(dc: *anyopaque, first: u32, last: u32, widths: [*]i32) callconv(.winapi) i32;

test "Windows GDI Classic text moves by the widths GDI measures, not design advances" {
    var sample: Sample = .{};
    var t: ui.Tester = undefined;
    try init(&t, &sample, 1, .white);
    defer t.deinit();
    if (t.text.atlas.native.aliased) return error.SkipZigTest;
    const words = "jumps matters internationalization";
    const style: ui.TextStyle = .{ .size = 15 };
    const f = t.text.font(style);
    const rf = t.text.backend.truetype.run_fonts.items[f.id];
    if (t.text.atlas.positions(f.id, rf) != 1) return error.SkipZigTest;
    const layout = t.text.layout(words, style);

    // GDI's own widths for the same face at the same em, in pixels.
    const dc = CreateCompatibleDC(null) orelse return error.SkipZigTest;
    defer _ = DeleteDC(dc);
    const segoe = std.unicode.utf8ToUtf16LeStringLiteral("Segoe UI");
    const gdi_font = CreateFontW(-15, 0, 0, 0, 400, 0, 0, 0, 1, 0, 0, 5, 0, segoe) orelse return error.SkipZigTest;
    defer _ = DeleteObject(gdi_font);
    const old = SelectObject(dc, gdi_font) orelse return error.SkipZigTest;
    defer _ = SelectObject(dc, old);

    // Grid-fitted glyphs are drawn at whole pixels; each must advance by
    // GDI's width plus its kerning rounded to a pixel, or letters drift
    // apart unevenly ("ju mps", "m atters").
    const k = 15 / rf.font.units_per_em;
    var design_drift = false;
    for (layout.glyphs[0 .. layout.glyphs.len - 1], layout.glyphs[1..]) |glyph, next| {
        const char = words[glyph.index];
        var width: [1]i32 = undefined;
        if (GetCharWidth32W(dc, char, char, &width) == 0) return error.GdiWidth;
        const kern = @round(rf.font.kerning(glyph.glyph, next.glyph) * k);
        const step = next.x - glyph.x;
        try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(width[0])) + kern, step, 0.001);
        if (@abs(rf.font.advance(glyph.glyph) * k - @as(f32, @floatFromInt(width[0]))) > 0.05) design_drift = true;
    }
    // The sample is one where design advances differ from GDI's widths.
    try std.testing.expect(design_drift);
}

test "Windows grayscale and aliased coverage match native rendering" {
    for ([_]f32{ 12, 20 }) |size| for ([_]bool{ false, true }) |aliased| {
        // Exercise both Classic and Natural with ClearType disabled locally.
        var sample: Sample = .{ .style = .{ .size = size }, .color = .hex(0x2378bb) };
        var t: ui.Tester = undefined;
        try init(&t, &sample, 1.25, .white);
        defer t.deinit();
        if (t.text.atlas.native.aliased and !aliased) continue;
        t.text.atlas.native.cleartype = false;
        t.text.atlas.native.aliased = aliased;
        if (aliased) t.text.atlas.native.blending = .{};
        t.text.atlas.phase_counts.clearRetainingCapacity();
        t.text.atlas.reset();
        t.frame();
        try compare(&t, sample);
    };
}

fn hashGlyphs(t: *ui.Tester, weight: ui.Weight, bin: u8) !u64 {
    const layout = t.text.layout("mMeEgGSs0123456789", .{ .size = 13.5, .weight = weight });
    var hash = std.hash.Wyhash.init(0);
    for (layout.glyphs) |glyph| {
        const sp = t.text.glyph(glyph, bin, 0) orelse return error.MissingBitmap;
        const a = &t.text.atlas;
        const side: f32 = @floatFromInt(a.size);
        const x: usize = @intFromFloat(@round(sp.uv[0] * side));
        const y: usize = @intFromFloat(@round(sp.uv[1] * side));
        const w: usize = @intFromFloat(@round((sp.uv[2] - sp.uv[0]) * side));
        const h: usize = @intFromFloat(@round((sp.uv[3] - sp.uv[1]) * side));
        for (0..h) |row| hash.update(a.pixels[(y + row) * a.size + x ..][0..w]);
    }
    try std.testing.expectEqual(@as(usize, 0), t.text.atlas.native.failures);
    return hash.final();
}

test "Windows glyph cache retains phases, weights and DPI transitions" {
    var sample: Sample = .{};
    var t: ui.Tester = undefined;
    try init(&t, &sample, 1, .black);
    defer t.deinit();
    const regular = try hashGlyphs(&t, .regular, 0);
    if (!t.text.atlas.native.aliased) {
        const font = t.text.font(.{ .size = 13.5 });
        const run_font = t.text.backend.truetype.run_fonts.items[font.id];
        if (t.text.atlas.positions(font.id, run_font) > 1) {
            for ([_]u8{ 6, 12, 18 }) |bin| try std.testing.expect(regular != try hashGlyphs(&t, .regular, bin));
        } else {
            for ([_]u8{ 6, 12, 18 }) |bin| try std.testing.expectEqual(regular, try hashGlyphs(&t, .regular, bin));
        }
    }
    try std.testing.expect(regular != try hashGlyphs(&t, .semibold, 0));
    t.text.setScale(1.5);
    _ = try hashGlyphs(&t, .regular, 0);
    t.text.setScale(1);
    try std.testing.expectEqual(regular, try hashGlyphs(&t, .regular, 0));
    const generation = t.text.atlas.generation;
    try std.testing.expectEqual(regular, try hashGlyphs(&t, .regular, 0));
    const space = t.text.layout(" ", .{ .size = 13.5 });
    try std.testing.expect(t.text.glyph(space.glyphs[0], 0, 0) == null);
    try std.testing.expectEqual(generation, t.text.atlas.generation);
}

test "Windows transparent text retains grayscale premultiplied alpha" {
    var sample: Sample = .{};
    var t: ui.Tester = undefined;
    try init(&t, &sample, 1, .{ .r = 0, .g = 0, .b = 0, .a = 0 });
    defer t.deinit();
    const pixels = try t.render(gpa);
    defer pixels.deinit(gpa);
    var partial = false;
    for (0..pixels.width * pixels.height) |i| {
        const p = pixels.bytes[i * 4 ..][0..4];
        try std.testing.expect(p[0] == p[1] and p[1] == p[2] and p[2] == p[3]);
        partial = partial or (p[3] > 0 and p[3] < 255);
    }
    try std.testing.expect(partial);
}

test "Windows falls back to portable coverage when DirectWrite is unavailable" {
    var sample: Sample = .{};
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&sample, Sample.empty), .{ .scale = 1 });
    defer t.deinit();
    t.text.atlas.native.unavailable = true;
    t.view = .init(&sample, Sample.view);
    t.frame();
    const pixels = try t.render(gpa);
    defer pixels.deinit(gpa);
    try std.testing.expect(t.text.atlas.native.factory == null and t.text.atlas.native.failures > 0);
    var ink: usize = 0;
    for (t.text.atlas.pixels) |p| ink += @intFromBool(p > 0);
    try std.testing.expect(ink > 0);
}

fn readTestFont() ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, "C:\\Windows\\Fonts\\segoeui.ttf", gpa, .limited(64 << 20));
}

test "DirectWrite borrowed font bytes match the legacy copied path" {
    const data = try readTestFont();
    defer gpa.free(data);
    const borrowed_font = try tt_font.Font.init(data, 0);
    const copied_font = try tt_font.Font.init(data, 0);
    const glyph = borrowed_font.glyphIndex('A');
    const borrowed_run: atlas_mod.RunFont = .{ .font = &borrowed_font, .size = 26 };
    const copied_run: atlas_mod.RunFont = .{ .font = &copied_font, .size = 26 };

    var borrowed: dwrite.Cache = .{};
    defer borrowed.deinit(gpa);
    var copied: dwrite.Cache = .{ .force_copy = true };
    defer copied.deinit(gpa);
    const actual = (try borrowed.rasterize(gpa, borrowed_run, glyph, 1, 0.25)) orelse return error.MissingBitmap;
    const expected = (try copied.rasterize(gpa, copied_run, glyph, 1, 0.25)) orelse return error.MissingBitmap;
    try std.testing.expectEqual(expected.w, actual.w);
    try std.testing.expectEqual(expected.h, actual.h);
    try std.testing.expectEqual(expected.stride, actual.stride);
    try std.testing.expectEqual(expected.x, actual.x);
    try std.testing.expectEqual(expected.y, actual.y);
    try std.testing.expectEqualSlices(u8, expected.bytes, actual.bytes);
    try std.testing.expectEqualSlices(u8, expected.rgb, actual.rgb);
}

test "twenty DirectWrite open and close cycles balance font owner references" {
    const data = try readTestFont();
    defer gpa.free(data);
    const f = try tt_font.Font.init(data, 0);
    const run: atlas_mod.RunFont = .{ .font = &f, .size = 18 };
    const baseline = dwrite.testOwnerReferences();
    for (0..20) |_| {
        {
            var cache: dwrite.Cache = .{};
            defer cache.deinit(gpa);
            _ = (try cache.rasterize(gpa, run, f.glyphIndex('A'), 1, 0)) orelse return error.MissingBitmap;
            try std.testing.expect(dwrite.testOwnerReferences() > baseline);
        }
        try std.testing.expectEqual(baseline, dwrite.testOwnerReferences());
    }
}

// Independent Direct2D software renderer. No window, atlas sampling or
// copy of the implementation's gamma/contrast equations is used here.
const Com = extern struct {
    vtable: [*]const *const anyopaque,
    fn method(self: *Com, comptime i: usize, comptime F: type) F {
        return @ptrCast(@alignCast(self.vtable[i]));
    }
    fn release(self: *Com) void {
        _ = self.method(2, *const fn (*Com) callconv(.winapi) u32)(self);
    }
};
const Guid = extern struct { a: u32, b: u16, c: u16, d: [8]u8 };
const factory_iid: Guid = .{ .a = 0x06152247, .b = 0x6f50, .c = 0x465a, .d = .{ 0x92, 0x45, 0x11, 0x8b, 0xfd, 0x3b, 0x60, 0x07 } };
extern "dwrite" fn DWriteCreateFactory(u32, *const Guid, *?*Com) callconv(.winapi) i32;
extern "d2d1" fn D2D1CreateFactory(u32, *const Guid, ?*const anyopaque, *?*Com) callconv(.winapi) i32;
extern "gdi32" fn CreateCompatibleDC(?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "gdi32" fn DeleteDC(*anyopaque) callconv(.winapi) i32;
extern "gdi32" fn CreateDIBSection(?*anyopaque, *const Header, u32, *?[*]u8, ?*anyopaque, u32) callconv(.winapi) ?*anyopaque;
extern "gdi32" fn SelectObject(*anyopaque, *anyopaque) callconv(.winapi) ?*anyopaque;
extern "gdi32" fn DeleteObject(*anyopaque) callconv(.winapi) i32;
const Header = extern struct {
    size: u32 = 40,
    width: i32,
    height: i32,
    planes: u16 = 1,
    bpp: u16 = 32,
    compression: u32 = 0,
    bytes: u32 = 0,
    xppm: i32 = 0,
    yppm: i32 = 0,
    used: u32 = 0,
    important: u32 = 0,
};
const Props = extern struct { kind: u32 = 1, format: u32 = 87, alpha: u32 = 3, dpi_x: f32 = 96, dpi_y: f32 = 96, usage: u32 = 0, feature: u32 = 0 };
const Rect = extern struct { left: i32 = 0, top: i32 = 0, right: i32, bottom: i32 };
const Point = extern struct { x: f32, y: f32 };
pub const Run = extern struct {
    face: *Com,
    size: f32,
    count: u32,
    indices: [*]const u16,
    advances: [*]const f32,
    offsets: ?*const anyopaque = null,
    sideways: i32 = 0,
    bidi: u32 = 0,
};

/// The system's rendering parameters, or for a GDI rendering mode (1-3) a
/// copy of them in that mode (IDWriteFactory2::CreateCustomRenderingParams).
fn referenceParams(system: *Com, rendering: u32, grid: u32) !struct { com: *Com, owned: bool } {
    if (rendering > 3) return .{ .com = system, .owned = false };
    const factory2_iid: Guid = .{ .a = 0x0439fc60, .b = 0xca44, .c = 0x4994, .d = .{ 0x8d, 0xee, 0x3a, 0x9a, 0xf7, 0xb7, 0x32, 0xec } };
    const params1_iid: Guid = .{ .a = 0x94413cf4, .b = 0xa6fc, .c = 0x4248, .d = .{ 0x8b, 0x50, 0x66, 0x74, 0x34, 0x8f, 0xca, 0xd3 } };
    var factory: ?*Com = null;
    if (DWriteCreateFactory(1, &factory2_iid, &factory) < 0) return error.ReferenceWriteFactory;
    const f = factory orelse return error.ReferenceWriteFactory;
    defer f.release();
    var params1: ?*Com = null;
    if (system.method(0, *const fn (*Com, *const Guid, *?*Com) callconv(.winapi) i32)(system, &params1_iid, &params1) < 0) return error.ReferenceParams;
    const p = params1 orelse return error.ReferenceParams;
    defer p.release();
    const gamma = p.method(3, *const fn (*Com) callconv(.winapi) f32)(p);
    const contrast = p.method(4, *const fn (*Com) callconv(.winapi) f32)(p);
    const gray_contrast = p.method(8, *const fn (*Com) callconv(.winapi) f32)(p);
    const level = p.method(5, *const fn (*Com) callconv(.winapi) f32)(p);
    const geometry = p.method(6, *const fn (*Com) callconv(.winapi) u32)(p);
    var custom: ?*Com = null;
    if (f.method(29, *const fn (*Com, f32, f32, f32, f32, u32, u32, u32, *?*Com) callconv(.winapi) i32)(f, gamma, contrast, gray_contrast, level, geometry, rendering, grid, &custom) < 0) return error.ReferenceParams;
    return .{ .com = custom orelse return error.ReferenceParams, .owned = true };
}

fn renderReference(run: Run, width: usize, height: usize, baseline: f32, fg: [4]f32, bg: [4]f32, antialias: u32, params: *Com) ![]u8 {
    const dc = CreateCompatibleDC(null) orelse return error.ReferenceDC;
    defer _ = DeleteDC(dc);
    var bits: ?[*]u8 = null;
    const bm = CreateDIBSection(dc, &.{ .width = @intCast(width), .height = -@as(i32, @intCast(height)) }, 0, &bits, null, 0) orelse return error.ReferenceBitmap;
    defer _ = DeleteObject(bm);
    const old = SelectObject(dc, bm) orelse return error.ReferenceSelect;
    defer _ = SelectObject(dc, old);
    var factory: ?*Com = null;
    if (D2D1CreateFactory(0, &factory_iid, null, &factory) < 0) return error.ReferenceFactory;
    const f = factory orelse return error.ReferenceFactory;
    defer f.release();
    var target: ?*Com = null;
    if (f.method(16, *const fn (*Com, *const Props, *?*Com) callconv(.winapi) i32)(f, &.{}, &target) < 0) return error.ReferenceTarget;
    const t = target orelse return error.ReferenceTarget;
    defer t.release();
    if (t.method(57, *const fn (*Com, *anyopaque, *const Rect) callconv(.winapi) i32)(t, dc, &.{ .right = @intCast(width), .bottom = @intCast(height) }) < 0) return error.ReferenceBind;
    var brush: ?*Com = null;
    if (t.method(8, *const fn (*Com, *const [4]f32, ?*const anyopaque, *?*Com) callconv(.winapi) i32)(t, &fg, null, &brush) < 0) return error.ReferenceBrush;
    const b = brush orelse return error.ReferenceBrush;
    defer b.release();
    t.method(34, *const fn (*Com, u32) callconv(.winapi) void)(t, antialias);
    t.method(36, *const fn (*Com, *Com) callconv(.winapi) void)(t, params);
    t.method(48, *const fn (*Com) callconv(.winapi) void)(t);
    t.method(47, *const fn (*Com, *const [4]f32) callconv(.winapi) void)(t, &bg);
    t.method(29, *const fn (*Com, Point, *const Run, *Com, u32) callconv(.winapi) void)(t, .{ .x = 0, .y = baseline }, &run, b, 0);
    if (t.method(49, *const fn (*Com, ?*u64, ?*u64) callconv(.winapi) i32)(t, null, null) < 0) return error.ReferenceDraw;
    return gpa.dupe(u8, (bits orelse return error.ReferenceBitmap)[0 .. width * height * 4]);
}
