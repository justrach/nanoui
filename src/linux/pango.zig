//! Public Pango structures (only the prefixes we read) and C entry points.
//! PangoCairo brings in Pango, Cairo, GLib and the Fontconfig backend.
//! No GTK initialization is needed for the offscreen Tester.
const std = @import("std");
const gtk = @import("gtk.zig");
pub const P = *anyopaque;
pub const Str = [*:0]const u8;
pub const Rect = extern struct { x: i32, y: i32, w: i32, h: i32 };
pub const Attribute = extern struct { class: P, start: u32, end: u32 };
const GlyphInfo = extern struct { id: u32, width: i32, dx: i32, dy: i32, flags: u32 };
const GlyphString = extern struct { n: i32, info: [*]GlyphInfo, clusters: [*]i32 };
const Item = extern struct { start: i32, len: i32, count: i32, shape: ?P, lang: ?P, font: P, level: u8, gravity: u8, flags: u8 };
pub const analysis_flag_is_ellipsis = 1 << 1;
const Run = extern struct {
    item: *Item,
    glyphs: *GlyphString,

    // Older PangoGlyphItems end after the two pointers.
    const Offsets = extern struct { y: i32 = 0, start: i32 = 0, end: i32 = 0 };
    pub fn offsets(run: *const Run, modern: bool) Offsets {
        if (!modern) return .{};
        const full: *const extern struct { base: Run, extra: Offsets } = @ptrCast(run);
        return full.extra;
    }
};
const Link = extern struct { run: *Run, next: ?*Link };
pub const Line = extern struct { layout: P, start: i32, len: i32, runs: ?*Link };
pub const CairoGlyph = extern struct { id: c_ulong, x: f64, y: f64 };
pub const Extents = extern struct { x: f64, y: f64, w: f64, h: f64, dx: f64, dy: f64 };
pub const FontSet = extern struct { n: c_int, size: c_int, fonts: [*]P };

// Initialized on the UI thread. GLib types retain code pointers for the
// process lifetime, and layouts can outlive the address of their engine.
var cached: ?Api = null;

// These functions arrived in Pango 1.42 through 1.46. The required symbols
// still use the same loader as GTK.
const Optional = struct {
    pango_font_description_set_variations: ?*const fn (P, Str) callconv(.c) void,
    pango_context_set_round_glyph_positions: ?*const fn (P, i32) callconv(.c) void,
    pango_font_map_get_family: ?*const fn (P, Str) callconv(.c) ?P,
    pango_font_has_char: ?*const fn (P, u32) callconv(.c) i32,
    pango_font_metrics_get_height: ?*const fn (P) callconv(.c) i32,
};
pub var optional: Optional = undefined;

pub fn load() !*const Api {
    if (cached == null) cached = try open("libpangocairo-1.0.so.0");
    return &cached.?;
}

fn open(name: Str) !Api {
    const lib = std.c.dlopen(name, .{ .LAZY = true, .NODELETE = true }) orelse return error.PangoMissing;
    defer _ = std.c.dlclose(lib);
    var api: Api = undefined;
    if (!gtk.table(Api, lib, &api)) return error.PangoMissing;
    inline for (@typeInfo(Optional).@"struct".field_names) |field| {
        @field(optional, field) = @ptrCast(@alignCast(std.c.dlsym(lib, field)));
    }
    return api;
}

test "Pango loader reports a missing library without poisoning the cache" {
    try std.testing.expectError(error.PangoMissing, open("libnanoui-does-not-exist.so.0"));
    try std.testing.expect(try load() == try load());
}

pub const Api = struct {
    g_object_ref: *const fn (P) callconv(.c) P,
    g_object_unref: *const fn (P) callconv(.c) void,
    g_free: *const fn (P) callconv(.c) void,
    g_file_open_tmp: *const fn (Str, *[*:0]u8, ?*P) callconv(.c) c_int,
    pango_version: *const fn () callconv(.c) i32,
    pango_cairo_font_map_new: *const fn () callconv(.c) ?P,
    pango_font_map_create_context: *const fn (P) callconv(.c) ?P,
    pango_context_set_font_map: *const fn (P, P) callconv(.c) void,
    pango_context_get_font_map: *const fn (P) callconv(.c) P,
    pango_context_get_font_description: *const fn (P) callconv(.c) P,
    pango_cairo_context_set_font_options: *const fn (P, P) callconv(.c) void,
    pango_cairo_context_get_font_options: *const fn (P) callconv(.c) ?P,
    pango_font_map_list_families: *const fn (P, *?[*]P, *i32) callconv(.c) void,
    pango_font_family_get_name: *const fn (P) callconv(.c) Str,
    pango_context_load_font: *const fn (P, P) callconv(.c) ?P,
    pango_language_get_default: *const fn () callconv(.c) P,
    pango_font_get_coverage: *const fn (P, P) callconv(.c) P,
    pango_coverage_get: *const fn (P, i32) callconv(.c) i32,
    pango_coverage_unref: *const fn (P) callconv(.c) void,
    pango_font_get_metrics: *const fn (P, ?P) callconv(.c) P,
    pango_font_metrics_get_ascent: *const fn (P) callconv(.c) i32,
    pango_font_metrics_get_descent: *const fn (P) callconv(.c) i32,
    pango_font_metrics_unref: *const fn (P) callconv(.c) void,
    pango_font_describe: *const fn (P) callconv(.c) P,
    pango_font_description_new: *const fn () callconv(.c) P,
    pango_font_description_set_family: *const fn (P, Str) callconv(.c) void,
    pango_font_description_set_absolute_size: *const fn (P, f64) callconv(.c) void,
    pango_font_description_set_weight: *const fn (P, i32) callconv(.c) void,
    pango_font_description_set_style: *const fn (P, i32) callconv(.c) void,
    pango_font_description_set_stretch: *const fn (P, i32) callconv(.c) void,
    pango_font_description_free: *const fn (P) callconv(.c) void,
    pango_font_description_get_family: *const fn (P) callconv(.c) ?Str,
    pango_layout_new: *const fn (P) callconv(.c) P,
    pango_layout_copy: *const fn (P) callconv(.c) P,
    pango_layout_set_width: *const fn (P, i32) callconv(.c) void,
    pango_layout_set_wrap: *const fn (P, i32) callconv(.c) void,
    pango_layout_set_ellipsize: *const fn (P, i32) callconv(.c) void,
    pango_layout_set_single_paragraph_mode: *const fn (P, i32) callconv(.c) void,
    pango_layout_set_text: *const fn (P, [*]const u8, i32) callconv(.c) void,
    pango_layout_set_font_description: *const fn (P, P) callconv(.c) void,
    pango_layout_set_attributes: *const fn (P, P) callconv(.c) void,
    pango_layout_get_line_count: *const fn (P) callconv(.c) i32,
    pango_layout_get_line_readonly: *const fn (P, i32) callconv(.c) *Line,
    pango_layout_get_iter: *const fn (P) callconv(.c) P,
    pango_layout_iter_get_line_readonly: *const fn (P) callconv(.c) *Line,
    pango_layout_iter_get_line_extents: *const fn (P, ?*Rect, ?*Rect) callconv(.c) void,
    pango_layout_iter_next_line: *const fn (P) callconv(.c) i32,
    pango_layout_iter_free: *const fn (P) callconv(.c) void,
    pango_layout_line_index_to_x: *const fn (*Line, i32, i32, *i32) callconv(.c) void,
    pango_layout_line_x_to_index: *const fn (*Line, i32, *i32, *i32) callconv(.c) i32,
    pango_layout_line_get_x_ranges: *const fn (*Line, i32, i32, *?[*]i32, *i32) callconv(.c) void,
    pango_layout_get_cursor_pos: *const fn (P, i32, *Rect, ?*Rect) callconv(.c) void,
    pango_layout_get_text: *const fn (P) callconv(.c) Str,
    pango_layout_set_tabs: *const fn (P, P) callconv(.c) void,
    pango_tab_array_new: *const fn (i32, i32) callconv(.c) P,
    pango_tab_array_set_tab: *const fn (P, i32, i32, i32) callconv(.c) void,
    pango_tab_array_free: *const fn (P) callconv(.c) void,
    pango_attr_list_new: *const fn () callconv(.c) P,
    pango_attr_list_unref: *const fn (P) callconv(.c) void,
    pango_attr_list_insert: *const fn (P, *Attribute) callconv(.c) void,
    pango_attr_font_desc_new: *const fn (P) callconv(.c) *Attribute,
    pango_attr_font_features_new: *const fn (Str) callconv(.c) *Attribute,
    pango_attr_letter_spacing_new: *const fn (i32) callconv(.c) *Attribute,
    pango_cairo_font_get_scaled_font: *const fn (P) callconv(.c) ?P,
    cairo_font_options_create: *const fn () callconv(.c) P,
    cairo_font_options_copy: *const fn (P) callconv(.c) P,
    cairo_font_options_get_antialias: *const fn (P) callconv(.c) i32,
    cairo_font_options_set_antialias: *const fn (P, i32) callconv(.c) void,
    cairo_font_options_set_hint_metrics: *const fn (P, i32) callconv(.c) void,
    cairo_font_options_destroy: *const fn (P) callconv(.c) void,
    cairo_scaled_font_text_extents: *const fn (P, Str, *Extents) callconv(.c) void,
    cairo_scaled_font_glyph_extents: *const fn (P, *const CairoGlyph, i32, *Extents) callconv(.c) void,
    cairo_glyph_extents: *const fn (P, *const CairoGlyph, i32, *Extents) callconv(.c) void,
    cairo_image_surface_create: *const fn (i32, i32, i32) callconv(.c) P,
    cairo_image_surface_create_for_data: *const fn ([*]u8, i32, i32, i32, i32) callconv(.c) P,
    cairo_create: *const fn (P) callconv(.c) P,
    cairo_scale: *const fn (P, f64, f64) callconv(.c) void,
    cairo_set_scaled_font: *const fn (P, P) callconv(.c) void,
    cairo_set_font_options: *const fn (P, P) callconv(.c) void,
    cairo_status: *const fn (P) callconv(.c) i32,
    cairo_set_source_rgba: *const fn (P, f64, f64, f64, f64) callconv(.c) void,
    cairo_show_glyphs: *const fn (P, *const CairoGlyph, i32) callconv(.c) void,
    cairo_destroy: *const fn (P) callconv(.c) void,
    cairo_surface_flush: *const fn (P) callconv(.c) void,
    cairo_surface_destroy: *const fn (P) callconv(.c) void,
    pango_fc_font_map_set_config: *const fn (P, P) callconv(.c) void,
    FcInitLoadConfigAndFonts: *const fn () callconv(.c) ?P,
    FcConfigDestroy: *const fn (P) callconv(.c) void,
    FcConfigAppFontAddFile: *const fn (P, Str) callconv(.c) c_int,
    FcConfigGetFonts: *const fn (?P, c_int) callconv(.c) ?*FontSet,
    FcPatternGetString: *const fn (P, Str, c_int, *Str) callconv(.c) c_int,
    FcPatternDel: *const fn (P, Str) callconv(.c) c_int,
    FcPatternAddString: *const fn (P, Str, Str) callconv(.c) c_int,
};
