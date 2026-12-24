//! Emoji drawn by Pango and cairo, which GTK 3 and 4 both bring: Noto
//! Color Emoji's bitmaps or COLRv1 paints, which nanoui's TrueType reader
//! can't draw, and what is shaped from several characters (flags, skin
//! tones, joined people). Any other character nanoui finds no font for
//! comes here too, as Pango may. Used from GTK's thread only, where frames
//! are laid out.
const std = @import("std");
const glyph_fallback = @import("../ui/glyph_fallback.zig");
const Raster = glyph_fallback.Raster;

const Rect = extern struct { x: c_int, y: c_int, width: c_int, height: c_int };

/// Pango's functions, and what of cairo and GObject it links, each looked
/// up by its field's name.
const Api = struct {
    g_object_unref: *const fn (obj: *anyopaque) callconv(.c) void,
    pango_cairo_font_map_get_default: *const fn () callconv(.c) ?*anyopaque,
    pango_font_map_create_context: *const fn (map: *anyopaque) callconv(.c) ?*anyopaque,
    pango_font_description_from_string: *const fn (text: [*:0]const u8) callconv(.c) ?*anyopaque,
    pango_font_description_set_absolute_size: *const fn (desc: *anyopaque, size: f64) callconv(.c) void,
    pango_layout_new: *const fn (context: *anyopaque) callconv(.c) ?*anyopaque,
    pango_layout_set_font_description: *const fn (layout: *anyopaque, desc: *anyopaque) callconv(.c) void,
    pango_layout_set_text: *const fn (layout: *anyopaque, text: [*]const u8, len: c_int) callconv(.c) void,
    pango_layout_get_unknown_glyphs_count: *const fn (layout: *anyopaque) callconv(.c) c_int,
    pango_layout_get_line_readonly: *const fn (layout: *anyopaque, line: c_int) callconv(.c) ?*anyopaque,
    pango_layout_line_get_extents: *const fn (line: *anyopaque, ink: ?*Rect, logical: ?*Rect) callconv(.c) void,
    pango_cairo_show_layout_line: *const fn (cr: *anyopaque, line: *anyopaque) callconv(.c) void,
    cairo_image_surface_create: *const fn (format: c_int, width: c_int, height: c_int) callconv(.c) *anyopaque,
    cairo_image_surface_get_data: *const fn (surface: *anyopaque) callconv(.c) ?[*]const u8,
    cairo_image_surface_get_stride: *const fn (surface: *anyopaque) callconv(.c) c_int,
    cairo_surface_flush: *const fn (surface: *anyopaque) callconv(.c) void,
    cairo_surface_destroy: *const fn (surface: *anyopaque) callconv(.c) void,
    cairo_create: *const fn (surface: *anyopaque) callconv(.c) *anyopaque,
    cairo_destroy: *const fn (cr: *anyopaque) callconv(.c) void,
    cairo_status: *const fn (cr: *anyopaque) callconv(.c) c_int,
    cairo_set_source_rgb: *const fn (cr: *anyopaque, r: f64, g: f64, b: f64) callconv(.c) void,
    cairo_move_to: *const fn (cr: *anyopaque, x: f64, y: f64) callconv(.c) void,
};

const units = 1024; // PANGO_SCALE
const argb32 = 0; // CAIRO_FORMAT_ARGB32

var api: Api = undefined;
/// One layout for all text, kept while the process runs, and its font.
var layout: ?*anyopaque = null;
var font: *anyopaque = undefined;
var tried = false;

/// For each window's text (`TextSystem.fallback_glyphs`); null without
/// Pango. The library is the one GTK has loaded.
pub fn hooks() ?glyph_fallback.Hooks {
    if (!tried) {
        tried = true;
        layout = open();
    }
    if (layout == null) return null;
    return .{ .measure = measure, .box = box, .draw = draw, .premultiplied = true };
}

/// Before the first layout.
pub fn install(text: *@import("../ui/text_tt.zig").TextSystem) void {
    text.fallback_glyphs = hooks();
    text.db.system_draws_color = text.fallback_glyphs != null;
}

fn open() ?*anyopaque {
    const lib = std.c.dlopen("libpangocairo-1.0.so.0", .{ .LAZY = true }) orelse return null;
    inline for (@typeInfo(Api).@"struct".field_names) |name| {
        @field(api, name) = @ptrCast(@alignCast(std.c.dlsym(lib, name) orelse return null));
    }
    const map = api.pango_cairo_font_map_get_default() orelse return null;
    const context = api.pango_font_map_create_context(map) orelse return null;
    defer api.g_object_unref(context);
    font = api.pango_font_description_from_string("Sans") orelse return null;
    return api.pango_layout_new(context);
}

/// `text` shaped at `px` pixels; null when no font has all of it, where
/// Pango would draw boxes with the characters' numbers.
fn shape(text: []const u8, px: f32) ?*anyopaque {
    const l = layout orelse return null;
    const len = std.math.cast(c_int, text.len) orelse return null;
    api.pango_font_description_set_absolute_size(font, @as(f64, px) * units);
    api.pango_layout_set_font_description(l, font);
    api.pango_layout_set_text(l, text.ptr, len);
    if (api.pango_layout_get_unknown_glyphs_count(l) != 0) return null;
    return api.pango_layout_get_line_readonly(l, 0);
}

fn measure(_: ?*anyopaque, text: []const u8, size: f32) f32 {
    const line = shape(text, size) orelse return 0;
    var logical: Rect = undefined;
    api.pango_layout_line_get_extents(line, null, &logical);
    return @as(f32, @floatFromInt(logical.width)) / units;
}

fn box(_: ?*anyopaque, text: []const u8, px: f32) ?Raster {
    const line = shape(text, px) orelse return null;
    var ink: Rect = undefined;
    api.pango_layout_line_get_extents(line, &ink, null);
    return glyph_fallback.around(
        @divFloor(ink.x, units),
        @divFloor(ink.y, units),
        -@divFloor(-(ink.x +| ink.width), units),
        -@divFloor(-(ink.y +| ink.height), units),
    );
}

fn draw(_: ?*anyopaque, text: []const u8, px: f32, r: Raster, rgba: []u8) bool {
    const line = shape(text, px) orelse return false;
    const surface = api.cairo_image_surface_create(argb32, @intCast(r.width), @intCast(r.height));
    defer api.cairo_surface_destroy(surface);
    const cr = api.cairo_create(surface);
    defer api.cairo_destroy(cr);
    // White, so text that isn't an emoji is its coverage.
    api.cairo_set_source_rgb(cr, 1, 1, 1);
    api.cairo_move_to(cr, r.left, r.ascent);
    api.pango_cairo_show_layout_line(cr, line);
    if (api.cairo_status(cr) != 0) return false;
    api.cairo_surface_flush(surface);
    const data = api.cairo_image_surface_get_data(surface) orelse return false;
    const stride: usize = @intCast(api.cairo_image_surface_get_stride(surface));
    // cairo keeps a pixel as one native-endian 0xAARRGGBB, premultiplied.
    for (0..r.height) |y| for (0..r.width) |x| {
        const pixel = std.mem.readInt(u32, data[y * stride + x * 4 ..][0..4], @import("builtin").cpu.arch.endian());
        const out = rgba[(y * r.width + x) * 4 ..][0..4];
        out.* = .{ @truncate(pixel >> 16), @truncate(pixel >> 8), @truncate(pixel), @truncate(pixel >> 24) };
    };
    return true;
}
