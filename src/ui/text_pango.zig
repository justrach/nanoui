//! GTK's Pango context, or an independent PangoCairo context for the Tester.
//! Keep the paragraph alive while paint or hit testing borrows any of its lines.
const std = @import("std");
const gtk = @import("../linux/gtk.zig");
const p = @import("../linux/pango.zig");
const text = @import("text_system.zig");
const Cut = @import("text.zig").Cut;
const types = @import("types.zig");
const utf8 = @import("utf8.zig");
const fonts = @import("pango_fonts.zig");
const points = fonts.points;
const Style = types.TextStyle;
const System = text.TextSystem;
const empty: text.Layout = .{ .width = 0, .glyphs = &.{} };

fn units(x: f32) i32 {
    const scaled = @round(@as(f64, x) * 1024);
    return @intFromFloat(std.math.clamp(scaled, std.math.minInt(i32), std.math.maxInt(i32)));
}

pub const Geometry = struct {
    // A wrapped line borrows this stable address until its wrap is released.
    layout: text.Layout,
    api: *const p.Api,
    line: *p.Line,
    // Pango reports selection ranges relative to the layout, including
    // right alignment for automatically directed paragraphs.
    origin: i32,
    tracking: f32,
    wrapped: bool,

    pub fn release(n: *const Geometry, gpa: std.mem.Allocator) void {
        n.api.g_object_unref(n.line.layout);
        gpa.destroy(n);
    }

    /// When the cached line supplies the cut, no second paragraph is needed.
    pub fn quickCut(n: *const Geometry, s: []const u8, room: f32, dots: f32, middle: bool) ?Cut {
        const width = n.layout.width;
        const len: u32 = @intCast(s.len);
        // max_lines needs dots even when the last row fits on its own.
        // A visual hit gives the logical prefix only on a left-to-right row.
        if (width <= room and !middle) {
            if (width + dots <= room) return .{ .head = len, .tail = len };
            var link = n.line.runs;
            while (link) |node| : (link = node.next) {
                if (node.run.item.level != 0) return null;
            }
            return .{ .head = @intCast(n.hit(@max(0, room - dots))), .tail = len };
        }

        // Grow the gap from Pango's integer midpoint or the last cluster.
        // Only use glyph origins when they are also the cluster boundaries.
        const g = n.layout.glyphs;
        const link = n.line.runs orelse return null;
        if (n.tracking != 0 or g.len == 0 or link.next != null or link.run.item.level != 0) return null;
        for (s) |b| if (!std.ascii.isPrint(b)) return null;
        for (link.run.glyphs.info[0..@intCast(link.run.glyphs.n)]) |glyph| {
            if (glyph.dx != 0 or glyph.width <= 0) return null;
        }
        const center = if (middle) points(@divFloor(units(width), 2)) else width;
        var lo = g.len - 1;
        while (lo > 0 and g[lo].x > center) lo -= 1;
        var hi = lo + 1;
        var end = if (hi < g.len) g[hi].x else width;
        while (g[lo].x + dots + (width - end) > room) {
            if (lo == 0 and hi == g.len) break;
            const next = if (hi + 1 < g.len) g[hi + 1].x else width;
            if (hi == g.len or (lo > 0 and center - g[lo - 1].x < next - center)) {
                lo -= 1;
            } else {
                hi += 1;
                end = next;
            }
        }
        return .{ .head = g[lo].index, .tail = if (hi < g.len) g[hi].index else len };
    }

    /// The ellipsis run covers the omitted bytes in the original string,
    /// even when a bidi line puts that run first in visual order.
    pub fn ellipsize(n: *const Geometry, room: f32, middle: bool) ?Cut {
        if (n.layout.width <= room) return null;
        const a = n.api;
        // Changing the width of the cached paragraph would invalidate its lines.
        const copy = a.pango_layout_copy(n.line.layout);
        defer a.g_object_unref(copy);
        a.pango_layout_set_width(copy, @max(1, units(room) -| units(n.tracking)));
        a.pango_layout_set_ellipsize(copy, if (middle) 2 else 3); // MIDDLE or END
        var link = a.pango_layout_get_line_readonly(copy, 0).runs;
        while (link) |node| : (link = node.next) {
            const item = node.run.item;
            if (item.flags & p.analysis_flag_is_ellipsis != 0) {
                return .{ .head = @intCast(item.start), .tail = @intCast(item.start + item.len) };
            }
        }
        return null;
    }

    pub fn caret(n: *const Geometry, index: usize) f32 {
        const i: i32 = @intCast(@min(index, @as(usize, @intCast(n.line.len))));
        const a = n.api;
        var x: i32 = 0;
        if (i == n.line.len and n.line.len != 0 and a.pango_layout_get_text(n.line.layout)[@intCast(n.line.start + i)] != 0) {
            // The next wrapped line can start at this very byte.
            var last: usize = @intCast(n.line.start + i - 1);
            const s = a.pango_layout_get_text(n.line.layout);
            while (last > 0 and s[last] & 0xc0 == 0x80) last -= 1;
            a.pango_layout_line_index_to_x(n.line, @intCast(last), 1, &x);
        } else {
            var r: p.Rect = undefined;
            a.pango_layout_get_cursor_pos(n.line.layout, n.line.start + i, &r, null);
            x = r.x -| n.origin;
        }
        return points(x) + if (i == n.line.len and x > 0) n.tracking else 0;
    }

    pub fn hit(n: *const Geometry, x: f32) usize {
        var i: i32 = 0;
        var trailing: i32 = 0;
        _ = n.api.pango_layout_line_x_to_index(n.line, units(x), &i, &trailing);
        const s = n.api.pango_layout_get_text(n.line.layout);
        while (trailing > 0 and i < n.line.start + n.line.len) : (trailing -= 1) i += @intCast(utf8.seqLen(s[@intCast(i)]));
        const at: usize = @intCast(i - n.line.start);
        // Pango prefers the preceding cluster at a soft wrap. A text area
        // can keep the caret on this row even at the next row's first byte.
        const end: usize = @intCast(n.line.len);
        if (n.wrapped and at < end and s[@intCast(n.line.start + n.line.len)] != 0) {
            const edge = n.caret(end);
            const before = n.caret(at);
            if (@abs(x - edge) < @abs(x - before)) return end;
            // A collapsed trailing space shares its x with the end.
            if (edge == before and (if (edge == 0) x <= edge else x >= edge)) return end;
        }
        return at;
    }

    pub fn ranges(n: *const Geometry, lo: usize, hi: usize) Ranges {
        var raw: ?[*]i32 = null;
        var count: i32 = 0;
        n.api.pango_layout_line_get_x_ranges(n.line, n.line.start + @as(i32, @intCast(lo)), n.line.start + @as(i32, @intCast(hi)), &raw, &count);
        return .{ .n = n, .data = raw, .count = @intCast(count) };
    }
    pub const Ranges = struct {
        n: *const Geometry,
        data: ?[*]i32,
        count: usize,
        pub fn deinit(r: Ranges) void {
            if (r.data) |d| r.n.api.g_free(@ptrCast(d));
        }
        pub fn get(r: Ranges, i: usize) [2]f32 {
            const pair = r.data.?[2 * i ..][0..2];
            return .{ points(@as(i64, pair[0]) - r.n.origin), points(@as(i64, pair[1]) - r.n.origin) };
        }
    };
};

/// Borrowed from the surface. Offscreen text has no widget.
pub const Widget = ?*gtk.Widget;

pub const Engine = struct {
    widget: Widget,
    api: *const p.Api,
    ctx: p.P,
    lcd_options: ?p.P = null,
    measure: ?struct { cr: p.P, scale: f64 } = null,
    system_map: p.P,
    gpa: std.mem.Allocator,
    files: fonts.Files = .{},
    runs: std.ArrayList(p.P) = .empty,
    generation: u64 = 0,

    pub fn init(gpa: std.mem.Allocator, widget: Widget) !Engine {
        const a = try p.load();
        const ctx = if (widget) |w| gtk.api.gtk_widget_create_pango_context(w) orelse return error.PangoContext else blk: {
            const map = a.pango_cairo_font_map_new() orelse return error.PangoFontMap;
            defer a.g_object_unref(map);
            break :blk a.pango_font_map_create_context(map) orelse return error.PangoContext;
        };
        const options = if (a.pango_cairo_context_get_font_options(ctx)) |o| a.cairo_font_options_copy(o) else a.cairo_font_options_create();
        defer a.cairo_font_options_destroy(options);
        // Keep GTK's subpixel order for the separate LCD pass. The base
        // mask must still be genuine grayscale for compositing and transforms.
        const lcd = if (widget != null and a.cairo_font_options_get_antialias(options) == 3)
            a.cairo_font_options_copy(options)
        else
            null;
        if (widget == null or a.cairo_font_options_get_antialias(options) != 1)
            a.cairo_font_options_set_antialias(options, 2);
        if (widget == null) {
            // The offscreen Tester always measures fractional advances.
            a.cairo_font_options_set_hint_metrics(options, 1); // OFF
            if (p.optional.pango_context_set_round_glyph_positions) |set| set(ctx, 0);
        }
        a.pango_cairo_context_set_font_options(ctx, options);
        var e: Engine = .{ .widget = widget, .api = a, .ctx = ctx, .lcd_options = lcd, .gpa = gpa, .system_map = a.g_object_ref(a.pango_context_get_font_map(ctx)) };
        e.syncFonts();
        return e;
    }

    pub fn refresh(e: *Engine) !void {
        var next = try init(e.gpa, e.widget);
        next.generation = e.generation;
        e.deinit();
        e.* = next;
    }

    pub fn deinit(e: *Engine) void {
        e.reset();
        e.runs.deinit(e.gpa);
        e.files.clear(e);
        if (e.lcd_options) |options| e.api.cairo_font_options_destroy(options);
        e.api.g_object_unref(e.ctx);
        e.api.g_object_unref(e.system_map);
    }

    pub fn syncFonts(e: *Engine) void {
        // Keep using the system map until the next registry change.
        e.files.sync(e) catch |err| {
            std.log.warn("nanoui: app font import failed ({s}), using system fonts", .{@errorName(err)});
        };
    }

    pub const listFamilies = fonts.listFamilies;
    pub const hasFamily = fonts.installed;
    pub const hasLocalFont = fonts.hasLocalFont;

    pub fn font(e: *Engine, ts: *System, st: Style) text.Font {
        return fonts.metrics(e, ts, st, null).font;
    }

    pub fn familyName(e: *Engine, ts: *System, st: Style, buf: []u8) []const u8 {
        return fonts.metrics(e, ts, st, buf).name;
    }

    pub fn glyph(e: *Engine, ts: *System, g: text.Glyph, bin: u8) ?text.Sprite {
        const a = &ts.atlas;
        const key: text.SpriteKey = .{ .font = g.font, .glyph = g.glyph, .bin = bin };
        if (a.sprites.get(key)) |sp| return sp;
        const sp = render(e, ts, g, bin, null);
        a.sprites.put(a.gpa, key, sp) catch {};
        return sp;
    }

    pub fn colorGlyph(e: *Engine, ts: *System, g: text.Glyph, bin: u8) ?text.Sprite {
        const k = std.hash.Wyhash.hash(0x50414e474f, std.mem.asBytes(&[_]u64{
            @intFromPtr(e), e.generation, g.font, g.glyph, bin, @as(u32, @bitCast(ts.scale)),
        }));
        return render(e, ts, g, bin, k);
    }

    pub fn reset(e: *Engine) void {
        if (e.measure) |m| e.api.cairo_destroy(m.cr);
        e.measure = null;
        for (e.runs.items) |f| e.api.g_object_unref(f);
        e.runs.clearRetainingCapacity();
        e.generation +%= 1;
    }

    // Hinting at device scale can change the ink bounds by more than a
    // pixel. Measure with drawGlyph's transform without changing layout.
    fn inkBounds(e: *Engine, sf: p.P, g: *const p.CairoGlyph, scale: f64) ?p.Extents {
        const a = e.api;
        var ext: p.Extents = undefined;
        if (scale == 1 or e.widget == null) {
            a.cairo_scaled_font_glyph_extents(sf, g, 1, &ext);
            return ext;
        }
        if (e.measure == null or e.measure.?.scale != scale) {
            if (e.measure) |m| a.cairo_destroy(m.cr);
            const surf = a.cairo_image_surface_create(0, 0, 0); // ARGB32, no pixels needed
            defer a.cairo_surface_destroy(surf);
            const cr = a.cairo_create(surf);
            a.cairo_scale(cr, scale, scale);
            e.measure = .{ .cr = cr, .scale = scale };
        }
        const cr = e.measure.?.cr;
        a.cairo_set_scaled_font(cr, sf);
        a.cairo_glyph_extents(cr, g, 1, &ext);
        if (a.cairo_status(cr) != 0) {
            a.cairo_destroy(cr);
            e.measure = null;
            return null;
        }
        return ext;
    }

    pub fn fontId(e: *Engine, f: p.P) !u16 {
        for (e.runs.items, 0..) |known, i| if (f == known) return @intCast(i);
        if (e.runs.items.len >= 0xffff) return error.TooManyFonts;
        try e.runs.append(e.gpa, f);
        _ = e.api.g_object_ref(f);
        return @intCast(e.runs.items.len - 1);
    }

    pub fn hasChar(e: *Engine, ts: *System, name: []const u8, cp: u21) bool {
        if (!ts.hasFamily(name)) return false;
        if (!fonts.matches(e, name, cp)) return false;
        const d = fonts.description(e, ts, .{ .size = 16, .family = name, .system_font = true }, cp, null, null);
        defer e.api.pango_font_description_free(d);
        const f = e.api.pango_context_load_font(e.ctx, d) orelse return false;
        defer e.api.g_object_unref(f);
        const a = e.api;
        if (p.optional.pango_font_has_char) |has| return has(f, cp) != 0;
        const coverage = a.pango_font_get_coverage(f, a.pango_language_get_default());
        defer a.pango_coverage_unref(coverage);
        return a.pango_coverage_get(coverage, cp) != 0;
    }

    fn attr(e: *Engine, list: p.P, v: *p.Attribute, start: usize, end: usize) void {
        v.start = @intCast(start);
        v.end = @intCast(end);
        e.api.pango_attr_list_insert(list, v);
    }
    fn paragraph(e: *Engine, ts: *System, raw: []const u8, base: Style, spans: []const types.Span, offset: usize, width: ?i32) !p.P {
        if (raw.len > std.math.maxInt(i32)) return error.TextTooLong;
        const a = e.api;
        const l = a.pango_layout_new(e.ctx);
        errdefer a.g_object_unref(l);
        // In single-paragraph mode Pango paints separators as missing
        // glyphs. Use one space per CR or LF to preserve all byte indices.
        const single_line = width == null;
        const special = if (single_line) "\x00\r\n" else "\x00";
        const fixed = if (std.unicode.utf8ValidateSlice(raw) and std.mem.indexOfAny(u8, raw, special) == null) null else try clean(e.gpa, raw, single_line);
        defer if (fixed) |b| e.gpa.free(b);
        const s = fixed orelse raw;
        a.pango_layout_set_text(l, if (s.len == 0) "" else s.ptr, @intCast(s.len));
        if (width) |w| {
            a.pango_layout_set_width(l, @max(1, w -| units(base.tracking)));
            a.pango_layout_set_wrap(l, 2); // WORD_CHAR
        } else a.pango_layout_set_single_paragraph_mode(l, 1);
        const desc = fonts.description(e, ts, base, ' ', null, null);
        defer a.pango_font_description_free(desc);
        a.pango_layout_set_font_description(l, desc);
        if (std.mem.indexOfScalar(u8, s, '\t') != null) {
            const tabs = a.pango_tab_array_new(1, 0);
            defer a.pango_tab_array_free(tabs);
            a.pango_tab_array_set_tab(tabs, 0, 0, @max(1, units(ts.width(" ", base) * 4)));
            a.pango_layout_set_tabs(l, tabs);
        }
        const styled = text.rich.styled(spans);
        if (!styled and !fonts.ranged(ts, base) and base.tracking == 0 and !base.tabular and base.ligatures) return l;
        const list = a.pango_attr_list_new();
        defer a.pango_attr_list_unref(list);
        var i: usize = 0;
        while (i < s.len) {
            const span = @import("spans.zig").runAt(base, spans, offset, i, s.len);
            const st = span.style;
            var end = span.end;
            while (end < s.len and s[end] & 0xc0 == 0x80) end += 1;
            if (styled or fonts.ranged(ts, st)) {
                var run = s[i..end];
                const d = fonts.description(e, ts, st, decode(s, i), null, &run);
                end = i + run.len;
                defer a.pango_font_description_free(d);
                e.attr(list, a.pango_attr_font_desc_new(d), i, end);
            }
            if (st.tracking != 0) e.attr(list, a.pango_attr_letter_spacing_new(units(st.tracking)), i, end);
            if (st.tabular or !st.ligatures or st.tracking != 0) {
                const feats: p.Str = if (st.ligatures and st.tracking == 0) "tnum=1" else if (st.tabular) "tnum=1,liga=0,clig=0" else "liga=0,clig=0";
                e.attr(list, a.pango_attr_font_features_new(feats), i, end);
            }
            i = end;
        }
        a.pango_layout_set_attributes(l, list);
        return l;
    }
    fn shape(e: *Engine, line: *p.Line, origin: i32, tracking: f32, wrapped: bool) !text.Layout {
        var glyphs: std.ArrayList(text.Glyph) = .empty;
        errdefer glyphs.deinit(e.gpa);
        // Pango 1.50 added run offsets and the is_color bit.
        const modern = e.api.pango_version() >= 15000;
        var pen: i64 = 0;
        var link = line.runs;
        while (link) |node| : (link = node.next) {
            const run = node.run;
            const item = run.item;
            const id = try e.fontId(item.font);
            const offsets = run.offsets(modern);
            const start = glyphs.items.len;
            pen += offsets.start;
            for (run.glyphs.info[0..@intCast(run.glyphs.n)], 0..) |g, i| {
                // PANGO_GLYPH_EMPTY has an advance but no ink. Unknown
                // characters carry a codepoint in their ID, draw .notdef.
                try glyphs.append(e.gpa, .{
                    .font = if (g.id == 0x0fffffff) text.Glyph.no_font else id,
                    .advance = points(g.width),
                    .glyph = if (g.id > 0xffff) 0 else @intCast(g.id),
                    .index = @intCast(item.start + run.glyphs.clusters[i] - line.start),
                    .x = points(pen + g.dx),
                    .y = points(@as(i64, offsets.y) - g.dy),
                    .color = modern and g.flags & 2 != 0,
                });
                pen += g.width;
            }
            const part = glyphs.items[start..];
            @import("text_layout.zig").finishRun(part, @intCast(item.start + item.len - line.start), item.level & 1 != 0);
            if (part.len > 0) {
                part[0].advance += points(offsets.start);
                part[part.len - 1].advance += points(offsets.end);
            }
            pen += offsets.end;
        }
        // Pango spaces between clusters. nanoui also gives the last
        // character its trailing spacing.
        const extra = if (line.len == 0) 0 else tracking;
        if (glyphs.items.len > 0) glyphs.items[glyphs.items.len - 1].advance += extra;
        const owned = try glyphs.toOwnedSlice(e.gpa);
        errdefer e.gpa.free(owned);
        const width = points(pen) + extra;
        // Outside Pango's signed coordinate range, use the same glyph-based
        // caret and hit testing as other lines without native geometry.
        if (!wrapped and pen > std.math.maxInt(i32)) return .{ .width = width, .glyphs = owned };
        const n = try e.gpa.create(Geometry);
        n.* = .{
            .layout = .{ .width = width, .glyphs = owned, .geometry = n },
            .api = e.api,
            .line = line,
            .origin = origin,
            .tracking = extra,
            .wrapped = wrapped,
        };
        _ = e.api.g_object_ref(line.layout);
        return n.layout;
    }
    pub fn single(e: *Engine, ts: *System, k: u64, s: []const u8, st: Style, spans: []const types.Span, offset: usize) text.Layout {
        const l = e.paragraph(ts, s, st, spans, offset, null) catch return empty;
        defer e.api.g_object_unref(l);
        const sh = e.shape(e.api.pango_layout_get_line_readonly(l, 0), 0, st.tracking, false) catch return empty;
        return ts.keep(k, sh);
    }
    pub fn wrap(e: *Engine, ts: *System, s: []const u8, st: Style, spans: []const types.Span, max: f32) []const text.Line {
        const w = units(@max(1, max));
        const k = System.key(s, st, @as(u64, @intCast(w)) ^ text.rich.spansHash(spans, 0, s.len));
        if (ts.wraps.get(e.gpa, k)) |cached| return cached;
        const a = e.api;
        const l = e.paragraph(ts, s, st, spans, 0, w) catch return &.{};
        defer a.g_object_unref(l);
        const it = a.pango_layout_get_iter(l);
        defer a.pango_layout_iter_free(it);
        const rows = e.gpa.alloc(text.Line, @intCast(a.pango_layout_get_line_count(l))) catch return &.{};
        for (rows, 0..) |*row, i| {
            const line = a.pango_layout_iter_get_line_readonly(it);
            var r: p.Rect = undefined;
            a.pango_layout_iter_get_line_extents(it, null, &r);
            const sh = e.shape(line, r.x, st.tracking, true) catch {
                for (rows[0..i]) |prev| prev.deinit(e.gpa);
                e.gpa.free(rows);
                return &.{};
            };
            row.* = .{ .start = @intCast(line.start), .end = @intCast(line.start + line.len), .width = sh.width, .shaped = &sh.geometry.?.layout };
            _ = a.pango_layout_iter_next_line(it);
        }
        return ts.wraps.put(e.gpa, k, rows);
    }
};

// Cairo draws one shaped glyph on a cache miss. Positions are device
// pixels until we return a sprite relative to the baseline in points.
fn render(e: *Engine, ts: *System, g: text.Glyph, bin: u8, key: ?u64) ?text.Sprite {
    if (g.font >= e.runs.items.len) return null;
    const a = e.api;
    const sf = a.pango_cairo_font_get_scaled_font(e.runs.items[g.font]) orelse return null;
    var glyph: p.CairoGlyph = .{ .id = g.glyph, .x = 0, .y = 0 };
    const scale: f64 = ts.scale;
    const ext = e.inkBounds(sf, &glyph, scale) orelse return null;
    if (ext.w <= 0 or ext.h <= 0) return null;
    const phase = @as(f64, @floatFromInt(bin)) / text.subpixel_bins;
    const lcd = key == null and e.lcd_options != null;
    const pad: f64 = if (lcd) 2 else 1; // LCD filters reach one pixel further.
    const x = @floor(ext.x * scale + phase) - pad;
    const y = @floor(ext.y * scale) - pad;
    const width = @ceil((ext.x + ext.w) * scale + phase) - x + pad;
    const height = @ceil((ext.y + ext.h) * scale) - y + pad;
    if (!(width > 0 and width <= 4096 and height > 0 and height <= 4096)) return null;
    const w: u32 = @intFromFloat(width);
    const h: u32 = @intFromFloat(height);
    var sp: text.Sprite = .{ .x = @floatCast(x / scale), .y = @floatCast(y / scale), .w = @floatCast(width / scale), .h = @floatCast(height / scale), .uv = undefined };
    if (key) |k| if (ts.images.lookup(k, @max(w, h))) |entry| {
        sp.uv = entry.uv;
        return sp;
    };
    const atlas = &ts.atlas;
    atlas.scratch.resize(e.gpa, 4 * w * h) catch return null;
    const bytes = atlas.scratch.items;
    glyph.x = (phase - x) / scale;
    glyph.y = -y / scale;
    if (!drawGlyph(a, sf, &glyph, scale, bytes, w, h, null)) return null;
    if (key) |k| {
        const entry = ts.images.get(k, .{ .pixels = .{ .bgra = bytes, .width = w, .height = h } }, @max(w, h)) orelse return null;
        sp.uv = entry.uv;
    } else {
        for (0..w * h) |i| bytes[i] = bytes[4 * i + 3];
        const at = atlas.place(w, h) orelse return null;
        atlas.blit(at, w, h, bytes[0 .. w * h]);
        if (lcd and atlas.ensureLcd() and drawGlyph(a, sf, &glyph, scale, bytes, w, h, e.lcd_options)) {
            // Cairo has applied the panel order. Convert BGRA to RGB + tag.
            for (0..h) |row| {
                const dst = ((at[1] + row) * atlas.size + at[0]) * 4;
                for (0..w) |col| {
                    const src = bytes[(row * w + col) * 4 ..][0..4];
                    atlas.native_pixels[dst + col * 4 ..][0..4].* = .{ src[2], src[1], src[0], 255 };
                }
            }
        }
        sp.uv = atlas.uv(at, w, h);
    }
    return sp;
}

fn drawGlyph(a: *const p.Api, sf: p.P, glyph: *const p.CairoGlyph, scale: f64, bytes: []u8, w: u32, h: u32, options: ?p.P) bool {
    @memset(bytes, 0);
    const surf = a.cairo_image_surface_create_for_data(bytes.ptr, 0, @intCast(w), @intCast(h), @intCast(w * 4));
    defer a.cairo_surface_destroy(surf);
    const cr = a.cairo_create(surf);
    defer a.cairo_destroy(cr);
    a.cairo_scale(cr, scale, scale);
    a.cairo_set_scaled_font(cr, sf);
    if (options) |o| a.cairo_set_font_options(cr, o);
    a.cairo_set_source_rgba(cr, 1, 1, 1, 1);
    a.cairo_show_glyphs(cr, glyph, 1);
    a.cairo_surface_flush(surf);
    return a.cairo_status(cr) == 0;
}

pub fn decode(s: []const u8, i: usize) u21 {
    return std.unicode.utf8Decode(s[i..][0..utf8.seqLen(s[i])]) catch unreachable;
}

fn clean(gpa: std.mem.Allocator, s: []const u8, single_line: bool) ![]u8 {
    const b = try gpa.dupe(u8, s);
    var i: usize = 0;
    while (i < b.len) {
        if (single_line and (b[i] == '\r' or b[i] == '\n')) b[i] = ' ';
        const n = utf8.seqLen(b[i]);
        if (b[i] == 0 or i + n > b.len or !std.unicode.utf8ValidateSlice(b[i..][0..n])) {
            b[i] = '?';
            i += 1;
        } else i += n;
    }
    return b;
}
