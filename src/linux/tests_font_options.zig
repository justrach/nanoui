//! Compare with what GTK actually chose. Its automatic mode and scale
//! can override the individual Xft preferences.
const std = @import("std");
const t = std.testing;
const gtk = @import("gtk.zig");
const p = @import("pango.zig");
const Surface = @import("surface.zig").Surface;
const ui = @import("../ui/ui.zig");
const text = @import("../ui/text_system.zig");

const Page = struct {
    fn view(_: *Page, c: *ui.Context) void {
        ui.text(c, "Hinting 中文", .{});
    }
};

const Get = *const fn (*anyopaque) callconv(.c) c_int;

// Hidden windows don't receive the normal resize callback.
fn sizeSurface(s: *Surface) void {
    s.size = .{ .w = 200, .h = 120 };
    s.scale = @floatFromInt(@max(1, gtk.api.gtk_widget_get_scale_factor(s.area)));
    s.text.setScale(s.scale);
}

test "GTK font options refresh with the desktop and leave the Tester fractional" {
    if (!text.supports_pango) return error.SkipZigTest;
    const app = try @import("tests_window.zig").makeApp(t.allocator);
    defer app.destroy();
    const g = &gtk.api;
    const settings = g.gtk_settings_get_default().?;
    const hint: Get = @ptrCast(@alignCast(std.c.dlsym(null, "cairo_font_options_get_hint_style").?));
    const metrics: Get = @ptrCast(@alignCast(std.c.dlsym(null, "cairo_font_options_get_hint_metrics").?));
    const round: ?Get = @ptrCast(@alignCast(std.c.dlsym(null, "pango_context_get_round_glyph_positions")));

    var page: Page = .{};
    const win = try app.newWindow(.{ .visible = false, .content = .{ .view = .init(&page, Page.view) } });
    const surface = win.surface.?;
    sizeSurface(surface);
    const ts = &surface.text;
    try t.expect(ts.backend == .pango);
    const a = ts.backend.pango.api;
    const end: ?*anyopaque = null;
    defer {
        for ([_][*:0]const u8{ "gtk-xft-antialias", "gtk-xft-hinting", "gtk-xft-rgba" }) |name|
            g.gtk_settings_reset_property(settings, name);
        if (gtk.atLeast4(6)) g.gtk_settings_reset_property(settings, "gtk-hint-font-metrics");
        if (gtk.atLeast4(16)) g.gtk_settings_reset_property(settings, "gtk-font-rendering");
    }
    if (gtk.atLeast4(16)) {
        g.g_object_set(settings, "gtk-font-rendering", @as(c_int, 1), end); // manual
        try t.expect(surface.fonts_changed);
        surface.frame();
    }
    g.g_object_set(settings, "gtk-xft-rgba", @as([*:0]const u8, "rgb"), end);
    for ([_]c_int{ 0, 1 }) |enabled| {
        g.g_object_set(settings, "gtk-xft-antialias", enabled, end);
        g.g_object_set(settings, "gtk-xft-hinting", enabled, end);
        if (gtk.atLeast4(6)) g.g_object_set(settings, "gtk-hint-font-metrics", enabled, end);
        try t.expect(surface.fonts_changed);
        surface.frame();
        try t.expect(!surface.fonts_changed);
        const ctx = ts.backend.pango.ctx;
        const ref = g.gtk_widget_create_pango_context(surface.area).?;
        defer a.g_object_unref(ref);
        const expected = a.pango_cairo_context_get_font_options(ref).?;
        const actual = a.pango_cairo_context_get_font_options(ctx).?;
        const aa = a.cairo_font_options_get_antialias(actual);
        const lcd = a.cairo_font_options_get_antialias(expected) == 3;
        try t.expectEqual(lcd, ts.backend.pango.lcd_options != null);
        try t.expectEqual(lcd, ts.atlas.native_pixels.len != 0);
        if (lcd) try t.expect(hasSubpixels(ts.atlas.native_pixels));
        try t.expectEqual(@as(i32, if (a.cairo_font_options_get_antialias(expected) == 1) 1 else 2), aa);
        try t.expectEqual(hint(expected), hint(actual));
        try t.expectEqual(metrics(expected), metrics(actual));
        if (round) |get| try t.expectEqual(get(ref), get(ctx));
        try t.expect(std.mem.findNone(u8, ts.atlas.pixels, &.{0}) != null);
        if (aa == 1) try t.expect(std.mem.findNone(u8, ts.atlas.pixels, &.{ 0, 255 }) == null);
    }
    const rgb = try t.allocator.dupe(u8, ts.atlas.native_pixels);
    defer t.allocator.free(rgb);
    g.g_object_set(settings, "gtk-xft-rgba", @as([*:0]const u8, "bgr"), end);
    try t.expect(surface.fonts_changed);
    surface.frame();
    if (rgb.len != 0) {
        const bgr = ts.atlas.native_pixels;
        try t.expectEqual(rgb.len, bgr.len);
        var i: usize = 0;
        while (i < rgb.len) : (i += 4) {
            try t.expectEqual(rgb[i], bgr[i + 2]);
            try t.expectEqual(rgb[i + 2], bgr[i]);
        }
    }
    g.g_object_set(settings, "gtk-xft-rgba", @as([*:0]const u8, "none"), end);
    surface.frame();
    try t.expectEqual(0, ts.atlas.native_pixels.len);
    if (gtk.atLeast4(6)) {
        g.g_object_notify(settings, "gtk-hint-font-metrics");
        try t.expect(surface.fonts_changed);
    }

    var standalone = text.TextSystem.init(t.allocator, .{ .pango = null });
    defer standalone.deinit();
    const ctx = standalone.backend.pango.ctx;
    const options = a.pango_cairo_context_get_font_options(ctx).?;
    try t.expectEqual(2, a.cairo_font_options_get_antialias(options));
    try t.expectEqual(1, metrics(options));
    if (round) |get| try t.expectEqual(0, get(ctx));
    try t.expect(standalone.backend.pango.lcd_options == null);
}

fn hasSubpixels(pixels: []const u8) bool {
    var i: usize = 0;
    while (i < pixels.len) : (i += 4) {
        if (pixels[i + 3] == 255 and pixels[i] != pixels[i + 2]) return true;
    }
    return false;
}

test "GTK font options keep hinted glyphs inside the atlas at device scale" {
    if (!text.supports_pango) return error.SkipZigTest;
    const app = try @import("tests_window.zig").makeApp(t.allocator);
    defer app.destroy();
    const g = &gtk.api;
    const settings = g.gtk_settings_get_default().?;
    const end: ?*anyopaque = null;
    defer {
        for ([_][*:0]const u8{ "gtk-xft-antialias", "gtk-xft-hinting", "gtk-xft-hintstyle", "gtk-xft-rgba" }) |name|
            g.gtk_settings_reset_property(settings, name);
        if (gtk.atLeast4(6)) g.gtk_settings_reset_property(settings, "gtk-hint-font-metrics");
        if (gtk.atLeast4(16)) g.gtk_settings_reset_property(settings, "gtk-font-rendering");
    }
    if (gtk.atLeast4(16)) g.g_object_set(settings, "gtk-font-rendering", @as(c_int, 1), end);
    if (gtk.atLeast4(6)) g.g_object_set(settings, "gtk-hint-font-metrics", @as(c_int, 1), end);
    g.g_object_set(settings, "gtk-xft-antialias", @as(c_int, 1), end);
    g.g_object_set(settings, "gtk-xft-hinting", @as(c_int, 1), end);
    g.g_object_set(settings, "gtk-xft-hintstyle", @as([*:0]const u8, "hintfull"), end);
    g.g_object_set(settings, "gtk-xft-rgba", @as([*:0]const u8, "none"), end);
    var page: Page = .{};
    const win = try app.newWindow(.{ .visible = false, .content = .{ .view = .init(&page, Page.view) } });
    const ts = &win.surface.?.text;
    try t.expect(ts.backend == .pango);
    for ([_]f32{ 1, 2, 3, 2 }) |scale| {
        ts.setScale(scale);
        try expectWholeGlyph(ts, "H", "Noto Sans", 15);
        try expectWholeGlyph(ts, "!", "Noto Sans", 15);
        if (ts.hasLocalFont("Noto Sans CJK SC")) {
            try expectWholeGlyph(ts, "口", "Noto Sans CJK SC", 13);
            try expectWholeGlyph(ts, "人", "Noto Sans CJK SC", 12);
        }
    }
}

// Draw the same glyph with a wide margin. Every ink pixel should be in the
// sprite, even if grid fitting changed its bearings at this scale.
fn expectWholeGlyph(ts: *text.TextSystem, str: []const u8, family: []const u8, size: f32) !void {
    const g = ts.layout(str, .{ .family = family, .size = size }).glyphs[0];
    const sp = ts.glyph(g, 0, 0) orelse return error.MissingGlyph;
    const e = &ts.backend.pango;
    const a = e.api;
    const sf = a.pango_cairo_font_get_scaled_font(e.runs.items[g.font]).?;
    const scale = ts.scale;
    const w: usize = @intFromFloat(@round(sp.w * scale));
    const h: usize = @intFromFloat(@round(sp.h * scale));
    const margin = 8;
    const stride = (w + 2 * margin) * 4;
    const bytes = try t.allocator.alloc(u8, stride * (h + 2 * margin));
    defer t.allocator.free(bytes);
    @memset(bytes, 0);
    const surf = a.cairo_image_surface_create_for_data(bytes.ptr, 0, @intCast(w + 2 * margin), @intCast(h + 2 * margin), @intCast(stride));
    defer a.cairo_surface_destroy(surf);
    const cr = a.cairo_create(surf);
    defer a.cairo_destroy(cr);
    a.cairo_scale(cr, scale, scale);
    a.cairo_set_scaled_font(cr, sf);
    a.cairo_set_source_rgba(cr, 1, 1, 1, 1);
    const glyph: p.CairoGlyph = .{ .id = g.glyph, .x = margin / @as(f64, scale) - sp.x, .y = margin / @as(f64, scale) - sp.y };
    a.cairo_show_glyphs(cr, &glyph, 1);
    a.cairo_surface_flush(surf);
    try t.expectEqual(0, a.cairo_status(cr));
    const side: f32 = @floatFromInt(ts.atlas.size);
    const x0: usize = @intFromFloat(sp.uv[0] * side);
    const y0: usize = @intFromFloat(sp.uv[1] * side);
    for (0..h + 2 * margin) |y| for (0..w + 2 * margin) |x| {
        const inside = x >= margin and x < w + margin and y >= margin and y < h + margin;
        const actual = if (inside) ts.atlas.pixels[(y0 + y - margin) * ts.atlas.size + x0 + x - margin] else 0;
        try t.expectEqual(bytes[y * stride + x * 4 + 3], actual);
    };
}

test "GTK font options invalidate a retained scroll scene before its next frame" {
    if (!text.supports_pango) return error.SkipZigTest;
    const List = struct {
        fn view(_: *@This(), c: *ui.Context) void {
            ui.scroll(c, .{ .width = .fill, .height = .fill, .gap = 4 });
            defer ui.end(c);
            for (0..30) |i| {
                ui.keyInt(c, i);
                ui.textf(c, .{}, "Item {d}", .{i});
            }
        }
    };
    const app = try @import("tests_window.zig").makeApp(t.allocator);
    defer app.destroy();
    var list: List = .{};
    const win = try app.newWindow(.{ .visible = false, .content = .{ .view = .init(&list, List.view) } });
    const s = win.surface.?;
    sizeSurface(s);
    s.ctx.input.mouse = .{ .x = 100, .y = 60 };
    s.frame();
    s.frame();
    try t.expect(s.ctx.retain.scroll_scene_ok);
    gtk.api.g_object_notify(gtk.api.gtk_settings_get_default().?, "gtk-xft-rgba");
    try t.expect(s.fonts_changed);
    @import("surface.zig").scrolled(s, -24);
    try t.expect(!s.fonts_changed);
    try t.expect(!s.ctx.stats.retained);
    try t.expect(std.mem.findNone(u8, s.text.atlas.pixels, &.{0}) != null);
    @import("surface.zig").scrolled(s, -24);
    try t.expect(s.ctx.stats.retained);
}
