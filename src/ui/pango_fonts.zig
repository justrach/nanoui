//! Fontconfig needs filenames. Cairo can cache a face by path after the
//! map is gone, so reusing /proc/self/fd/N can draw an earlier font.
//! Give each file a private temporary name for the life of the map.
//! Only contexts with app fonts need a private FcConfig. Never change the
//! process default (GTK widgets and WebKit use it too).
const std = @import("std");
const linux = std.os.linux;
const p = @import("../linux/pango.zig");
const registry = @import("font_registry.zig");
const types = @import("types.zig");
const utf8 = @import("utf8.zig");
const text = @import("text_system.zig");
const pango = @import("text_pango.zig");
const Engine = pango.Engine;

fn named(a: *const p.Api, pat: p.P, name: []const u8) bool {
    var value: p.Str = undefined;
    for ([_]p.Str{ "fullname", "postscriptname" }) |key| {
        var i: c_int = 0;
        while (a.FcPatternGetString(pat, key, i, &value) == 0) : (i += 1) {
            if (std.ascii.eqlIgnoreCase(name, std.mem.span(value))) return true;
        }
    }
    return false;
}

// Fontconfig's normal matching always offers a substitute. CSS local()
// must match a face's own name, even when its family has many weights.
fn localFace(a: *const p.Api, cfg: ?p.P, name: []const u8) ?p.P {
    const set = a.FcConfigGetFonts(cfg, 0) orelse return null;
    for (set.fonts[0..@intCast(set.n)]) |pat| if (named(a, pat, name)) return pat;
    return null;
}

pub fn hasLocalFont(e: *Engine, name: []const u8) bool {
    return installed(e, name) or localFace(e.api, null, name) != null;
}

pub const Files = struct {
    paths: std.ArrayList([*:0]u8) = .empty,
    map: ?p.P = null,
    // Only successful imports. Names belong to the registry or the private
    // FcConfig kept alive by the map, never to a temporary formatting buffer.
    faces: types.IdMap(struct { name: []const u8, original: ?[]const u8 = null }) = .empty,

    fn discard(e: *Engine, path: [*:0]u8) void {
        _ = linux.unlink(path);
        e.api.g_free(@ptrCast(path));
    }

    pub fn clear(self: *Files, e: *Engine) void {
        self.faces.deinit(e.gpa);
        if (self.map) |m| {
            e.api.pango_context_set_font_map(e.ctx, e.system_map);
            e.api.g_object_unref(m);
        }
        for (self.paths.items) |path| discard(e, path);
        self.paths.deinit(e.gpa);
        self.* = .{};
    }

    pub fn sync(self: *Files, e: *Engine) !void {
        self.clear(e);
        errdefer self.clear(e);
        var need_map = registry.registered().len > 0;
        for (registry.registeredFaces()) |face| {
            if (face.local) |name| {
                // A full face name can also be the family name. Prefer that
                // exact face over letting Pango choose a different weight.
                if (installed(e, name) and localFace(e.api, null, name) == null) {
                    try self.faces.put(e.gpa, face.serial, .{ .name = name });
                    continue;
                }
                need_map = true;
            } else if (face.bytes.len > 0) need_map = true;
        }
        if (!need_map) return;
        const a = e.api;
        const cfg = a.FcInitLoadConfigAndFonts() orelse return error.FontConfig;
        defer a.FcConfigDestroy(cfg);
        for (registry.registered()) |bytes| try self.add(e, cfg, bytes, null);
        for (registry.registeredFaces()) |face| {
            if (face.local) |name| {
                if (self.faces.contains(face.serial)) continue;
                const pat = localFace(a, cfg, name) orelse continue;
                var path: p.Str = undefined;
                var family: p.Str = undefined;
                if (a.FcPatternGetString(pat, "file", 0, &path) != 0 or a.FcPatternGetString(pat, "family", 0, &family) != 0) continue;
                _ = try self.importFile(e, cfg, path, face, std.mem.span(family));
            } else if (face.bytes.len > 0) try self.add(e, cfg, face.bytes, face);
        }
        if ((a.FcConfigGetFonts(cfg, 1) orelse return).n == 0) return;
        const map = a.pango_cairo_font_map_new() orelse return error.FontMap;
        a.pango_fc_font_map_set_config(map, cfg);
        a.pango_context_set_font_map(e.ctx, map);
        self.map = map;
    }

    fn add(self: *Files, e: *Engine, cfg: p.P, bytes: []const u8, face: ?*const registry.Face) !void {
        const a = e.api;
        try self.paths.ensureUnusedCapacity(e.gpa, 1);
        var filename: [*:0]u8 = undefined;
        const fd = a.g_file_open_tmp("nanoui-font-XXXXXX", &filename, null);
        if (fd < 0) return error.FontFile;
        defer _ = linux.close(fd);
        self.paths.appendAssumeCapacity(filename);
        var pos: usize = 0;
        while (pos < bytes.len) {
            const n = linux.write(fd, bytes[pos..].ptr, bytes.len - pos);
            if (linux.errno(n) == .INTR) continue;
            if (n == 0 or n > bytes.len - pos) return error.FontWrite;
            pos += n;
        }
        // Fontconfig can reject an individual file even after its sfnt
        // directory passed validation. Keep the other faces in this map.
        if (!try self.importFile(e, cfg, filename, face, null)) {
            discard(e, self.paths.pop().?);
            std.log.warn("nanoui: skipping a font rejected by Fontconfig", .{});
        }
    }

    fn importFile(self: *Files, e: *Engine, cfg: p.P, path: p.Str, face: ?*const registry.Face, original: ?[]const u8) !bool {
        const a = e.api;
        const base = if (a.FcConfigGetFonts(cfg, 1)) |set| set.n else 0;
        if (a.FcConfigAppFontAddFile(cfg, path) == 0) return false;
        const f = face orelse return true;
        const set = a.FcConfigGetFonts(cfg, 1) orelse return false;
        var buf: [48]u8 = undefined;
        const alias = std.fmt.bufPrintSentinel(&buf, "nanoui-face-{d}", .{f.serial}, 0) catch unreachable;
        for (set.fonts[@intCast(base)..@intCast(set.n)]) |pat| {
            // A collection can contain several faces. Only the named face
            // gets this alias, regardless of the weight requested by CSS.
            if (f.local) |name| if (!named(a, pat, name)) continue;
            _ = a.FcPatternDel(pat, "family");
            _ = a.FcPatternDel(pat, "familylang");
            if (a.FcPatternAddString(pat, "family", alias) == 0) return error.FontAlias;
            var stored: p.Str = undefined;
            if (a.FcPatternGetString(pat, "family", 0, &stored) != 0) return error.FontAlias;
            try self.faces.put(e.gpa, f.serial, .{ .name = std.mem.span(stored), .original = original });
        }
        return self.faces.contains(f.serial);
    }
};

fn generic(name: []const u8, desktop: []const u8) []const u8 {
    const eq = std.ascii.eqlIgnoreCase;
    if (eq(name, "system-ui") or eq(name, "ui-rounded")) return desktop;
    // Pango's map looks up these family names with exact case.
    if (eq(name, "ui-serif") or eq(name, "serif")) return "Serif";
    if (eq(name, "ui-monospace") or eq(name, "monospace")) return "Monospace";
    if (eq(name, "sans-serif") or eq(name, "sans")) return "Sans";
    return name;
}

fn familyList(e: *Engine, map: p.P) ?[]p.P {
    var list: ?[*]p.P = null;
    var count: i32 = 0;
    e.api.pango_font_map_list_families(map, &list, &count);
    return (list orelse return null)[0..@intCast(count)];
}

pub fn listFamilies(e: *Engine, arena: std.mem.Allocator, names: *std.ArrayList([]const u8)) !void {
    // The active context can also contain private aliases for app fonts.
    const items = familyList(e, e.system_map) orelse return;
    defer e.api.g_free(@ptrCast(items.ptr));
    for (items) |family| {
        const name = std.mem.span(e.api.pango_font_family_get_name(family));
        try names.append(arena, try arena.dupe(u8, name));
    }
}

pub fn installed(e: *Engine, name: []const u8) bool {
    var buf: [512]u8 = undefined;
    const n = std.fmt.bufPrintSentinel(&buf, "{s}", .{generic(name, "Sans")}, 0) catch return false;
    const a = e.api;
    const map = a.pango_context_get_font_map(e.ctx);
    if (p.optional.pango_font_map_get_family) |get| return get(map, n) != null;
    const items = familyList(e, map) orelse return false;
    defer a.g_free(@ptrCast(items.ptr));
    for (items) |family| {
        if (std.ascii.eqlIgnoreCase(n, std.mem.span(a.pango_font_family_get_name(family)))) return true;
    }
    return false;
}

fn defaultFamilies(ts: *const text.TextSystem, s: types.TextStyle) ?[]const u8 {
    if (s.mono) return ts.mono_family;
    if (s.serif) return "ui-serif";
    return if (s.system_font) null else ts.family;
}

pub fn matches(e: *Engine, name: []const u8, cp: u21) bool {
    var faces: [64]*const registry.Face = undefined;
    const n = registry.best(name, 400, false, 100, &faces);
    for (faces[0..n]) |f| if (f.covers(cp) and e.files.faces.contains(f.serial)) return true;
    return n == 0;
}

/// A missing explicit family can fall through to a theme family with
/// different faces for different characters, even within the same run.
pub fn ranged(ts: *const text.TextSystem, s: types.TextStyle) bool {
    return hasFaces(s.family) or hasFaces(defaultFamilies(ts, s));
}

fn hasFaces(list: ?[]const u8) bool {
    var it = std.mem.splitScalar(u8, list orelse return false, ',');
    while (it.next()) |raw| if (registry.hasFamily(std.mem.trim(u8, raw, " \t"))) return true;
    return false;
}

const Names = struct {
    data: [4096]u8 = undefined,
    len: usize = 0,
    first: ?*const registry.Face = null,
    run: ?*[]const u8 = null,
    fn append(self: *Names, n: []const u8) void {
        if (n.len == 0 or self.len + n.len + 2 > self.data.len or std.mem.indexOfScalar(u8, n, 0) != null) return;
        if (self.len > 0) {
            self.data[self.len] = ',';
            self.len += 1;
        }
        @memcpy(self.data[self.len..][0..n.len], n);
        self.len += n.len;
    }

    fn list(self: *Names, e: *Engine, names: []const u8, s: types.TextStyle, cp: u21, desktop: []const u8) void {
        var it = std.mem.splitScalar(u8, names, ',');
        while (it.next()) |raw| {
            const name = std.mem.trim(u8, raw, " \t");
            if (name.len == 0) continue;
            var faces: [64]*const registry.Face = undefined;
            const n = registry.best(name, s.weightValue(), s.italic, s.stretch, &faces);
            if (n == 0) {
                const f = generic(name, desktop);
                if (installed(e, f)) self.append(f);
                continue;
            }
            for (faces[0..n]) |f| {
                const resolved = e.files.faces.get(f.serial) orelse continue;
                const covers = f.covers(cp);
                // Only faces matching this family, weight, style and stretch
                // can change the font list within this run.
                if (self.run) |run| if (f.ranges.len > 0) {
                    const str = run.*;
                    var i = utf8.seqLen(str[0]);
                    while (i < str.len) : (i += utf8.seqLen(str[i])) {
                        if (f.covers(pango.decode(str, i)) != covers) break;
                    }
                    run.* = str[0..i];
                };
                if (!covers) continue;
                if (self.len == 0) self.first = f;
                self.append(resolved.name);
            }
        }
    }
};

pub fn description(e: *Engine, ts: *const text.TextSystem, s: types.TextStyle, cp: u21, first: ?*?*const registry.Face, run: ?*[]const u8) p.P {
    const a = e.api;
    const desktop = if (a.pango_font_description_get_family(a.pango_context_get_font_description(e.ctx))) |n| std.mem.span(n) else "Sans";
    var names: Names = .{ .run = run };
    if (s.family) |list| names.list(e, list, s, cp, desktop);
    if (names.len == 0) if (defaultFamilies(ts, s)) |list| names.list(e, list, s, cp, desktop);
    if (names.len == 0) names.append(if (s.mono) "Monospace" else desktop);
    if (first) |f| f.* = names.first;
    names.data[names.len] = 0;
    const d = a.pango_font_description_new();
    a.pango_font_description_set_family(d, names.data[0..names.len :0]);
    a.pango_font_description_set_absolute_size(d, @as(f64, s.size * ts.zoom) * 1024);
    a.pango_font_description_set_weight(d, s.weightValue());
    a.pango_font_description_set_style(d, if (s.italic) 2 else 0);
    const widths = [_]u16{ 50, 63, 75, 88, 100, 113, 125, 150, 200 };
    var w: usize = 0;
    while (w + 1 < widths.len and @as(u32, s.stretch) * 2 > widths[w] + widths[w + 1]) w += 1;
    a.pango_font_description_set_stretch(d, @intCast(w));
    // Stretch selects a static face. Variable fonts can also take the
    // exact percentage, even between two of Pango's stretch classes.
    if (s.stretch != 100) if (p.optional.pango_font_description_set_variations) |set| {
        var buf: [16]u8 = undefined;
        const axis = std.fmt.bufPrintSentinel(&buf, "wdth={d}", .{s.stretch}, 0) catch unreachable;
        set(d, axis);
    };
    return d;
}

const Metrics = struct { font: text.Font, name: []const u8 = "" };

fn designMetrics(face: *const registry.Face, size: f32, out: *text.Font, buf: ?[]u8) ?usize {
    const file = @import("tt/font.zig").Font.init(face.bytes, 0) catch return null;
    const k = size / file.units_per_em;
    out.ascent = file.ascent * k;
    out.descent = file.descent * k;
    out.leading = file.line_gap * k;
    out.x_height = file.xHeight() * k;
    out.cap_height = file.capHeight() * k;
    out.zero_width = file.advance(file.glyphIndex('0')) * k;
    return if (buf) |b| copyName(b, file.style.name()) else 0;
}

pub fn metrics(e: *Engine, ts: *const text.TextSystem, s: types.TextStyle, buf: ?[]u8) Metrics {
    const a = e.api;
    const size = s.size * ts.zoom;
    var f: text.Font = .{ .id = 0xffff, .weight = s.weightValue(), .ascent = size * 0.8, .descent = size * 0.2, .leading = 0 };
    var first: ?*const registry.Face = null;
    const d = description(e, ts, s, ' ', &first, null);
    defer a.pango_font_description_free(d);
    const font = a.pango_context_load_font(e.ctx, d) orelse return .{ .font = f };
    defer a.g_object_unref(font);
    f.id = e.fontId(font) catch return .{ .font = f };
    // Preserve the app file's design metrics and original name even if
    // Fontconfig inserted an alias or synthesized a name for an unnamed font.
    if (first) |face| {
        if (face.local == null) {
            if (designMetrics(face, size, &f, buf)) |len|
                return .{ .font = f, .name = if (buf) |b| b[0..len] else "" };
        } else if (buf) |b| {
            if (e.files.faces.get(face.serial).?.original) |name|
                return .{ .font = f, .name = b[0..copyName(b, name)] };
        }
    }
    if (buf) |b| {
        const desc = a.pango_font_describe(font);
        defer a.pango_font_description_free(desc);
        const len = if (a.pango_font_description_get_family(desc)) |n| copyName(b, std.mem.span(n)) else 0;
        return .{ .font = f, .name = b[0..len] };
    }
    const m = a.pango_font_get_metrics(font, null);
    defer a.pango_font_metrics_unref(m);
    f.ascent = points(a.pango_font_metrics_get_ascent(m));
    f.descent = points(a.pango_font_metrics_get_descent(m));
    if (p.optional.pango_font_metrics_get_height) |height| f.leading = @max(0, points(height(m)) - f.ascent - f.descent);
    if (a.pango_cairo_font_get_scaled_font(font)) |sf| {
        var ext: p.Extents = undefined;
        a.cairo_scaled_font_text_extents(sf, "x", &ext);
        f.x_height = @floatCast(ext.h);
        a.cairo_scaled_font_text_extents(sf, "H", &ext);
        f.cap_height = @floatCast(ext.h);
        a.cairo_scaled_font_text_extents(sf, "0", &ext);
        f.zero_width = @floatCast(ext.dx);
    }
    return .{ .font = f };
}

fn copyName(buf: []u8, name: []const u8) usize {
    const n = utf8.floorBoundary(name, buf.len);
    @memcpy(buf[0..n], name[0..n]);
    return n;
}
pub fn points(v: i64) f32 {
    return @as(f32, @floatFromInt(v)) / 1024;
}
