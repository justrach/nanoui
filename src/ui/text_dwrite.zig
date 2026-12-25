//! DirectWrite paragraph layout. The TrueType database resolves explicit
//! family lists; the renderer always draws the actual face from DirectWrite.
const std = @import("std");
const dw = @import("dwrite.zig");
const geo = @import("dwrite_geometry.zig");
const text = @import("text_system.zig");
const types = @import("types.zig");
const formats = @import("dwrite_format.zig");
const System = text.TextSystem;
const Style = types.TextStyle;
const Com = dw.Com;
const Guid = dw.Guid;
const Allocator = std.mem.Allocator;
pub const Geometry = geo.Geometry;

const Metrics = extern struct {
    length: u32,
    trailing: u32,
    newline: u32,
    height: f32,
    baseline: f32,
    trimmed: i32,
};
const Row = struct {
    geometry: *Geometry,
    glyphs: std.ArrayList(text.Glyph) = .empty,

    // A tab may advance the layout without a DrawGlyphRun callback.
    // Use the native cell, including for a final tab or a tab-only row.
    fn tabs(row: *Row, wide: []const u16) !void {
        const n = row.geometry;
        const bytes = n.paragraph.bytes;
        var hint: usize = 0;
        for (wide[n.start..n.end], n.start..) |ch, at| {
            if (ch != '\t') continue;
            const pos = n.position(@intCast(at), false) orelse return error.Tab;
            const box = pos.box;
            if (hint > 0 and row.glyphs.items[hint - 1].x > box.left) hint = 0;
            while (hint < row.glyphs.items.len and row.glyphs.items[hint].x < box.left) hint += 1;
            try row.glyphs.insert(n.gpa, hint, .{
                .font = text.Glyph.no_font,
                .glyph = 0,
                .index = bytes[at] - bytes[n.start],
                .cluster_end = bytes[at + 1] - bytes[n.start],
                .x = box.left,
                .y = 0,
                .rtl = box.level & 1 != 0,
                .advance = box.width,
                .native = true,
            });
            hint += 1;
            n.layout.width = @max(n.layout.width, box.left + box.width);
        }
    }
};
const Face = struct {
    ptr: *Com,
    size: f32,
    color: bool,
    scale: f32 = 0,
    bins: u8 = 0,
};

pub const Engine = struct {
    collections: @import("dwrite_fonts.zig").Collections = .{},
    languages: @import("dwrite_language.zig").Languages = .{},
    colors: @import("dwrite_color.zig").Cache = .{},
    faces: std.ArrayList(Face) = .empty,

    pub fn reset(e: *Engine, gpa: Allocator) void {
        for (e.faces.items) |f| f.ptr.release();
        e.faces.deinit(gpa);
        e.collections.deinit(gpa);
        e.colors.deinit(gpa);
        e.* = .{ .colors = .{ .generation = e.colors.generation +% 1 } };
    }

    fn faceId(e: *Engine, gpa: Allocator, run: *const dw.GlyphRun) !u16 {
        // QueryInterface owns a reference independent of the Draw callback.
        const face = try dw.Cache.face3(run.face);
        errdefer face.release();
        for (e.faces.items, 0..) |f, i| {
            if (f.ptr == face and f.size == run.em_size) {
                face.release();
                return @intCast(i);
            }
        }
        if (e.faces.items.len >= text.Glyph.no_font) return error.TooManyFaces;
        try e.faces.append(gpa, .{ .ptr = face, .size = run.em_size, .color = face.method(30, *const fn (*Com) callconv(.winapi) i32)(face) != 0 });
        return @intCast(e.faces.items.len - 1);
    }

    pub fn positions(e: *Engine, ts: *System, g: text.Glyph) u8 {
        const f = &e.faces.items[g.font];
        if (f.scale != ts.scale) {
            f.scale = ts.scale;
            f.bins = ts.atlas.native.facePositions(f.ptr, f.size, ts.scale);
        }
        return f.bins;
    }

    pub fn glyph(e: *Engine, ts: *System, g: text.Glyph, bin: u8) ?text.Sprite {
        const f = e.faces.items[g.font];
        const a = &ts.atlas;
        const key: text.SpriteKey = .{ .font = g.font, .glyph = g.glyph, .bin = bin, .native = true };
        if (a.sprites.get(key)) |sp| return sp;
        const phase = @as(f32, @floatFromInt(bin)) / text.subpixel_bins;
        const bitmap = a.native.rasterizeFace(ts.gpa, f.ptr, f.size, g.glyph, ts.scale, phase) catch {
            a.native.failures += 1;
            return null;
        };
        const sp = if (bitmap) |b| a.placeNative(b) else null;
        a.sprites.put(ts.gpa, key, sp) catch {};
        return sp;
    }

    pub fn single(e: *Engine, ts: *System, s: []const u8, st: Style, spans: []const types.Span, offset: usize) !text.Layout {
        const rows = try e.shape(ts, s, st, spans, offset, null);
        defer ts.gpa.free(rows);
        return rows[0].shaped.?.*;
    }

    pub fn wrap(e: *Engine, ts: *System, s: []const u8, st: Style, spans: []const types.Span, width: f32) ![]const text.Line {
        const w = @max(1, width);
        const k = System.key(s, st, 0x647772697465 ^ @as(u64, @as(u32, @bitCast(w))) ^ text.rich.spansHash(spans, 0, s.len));
        if (ts.wraps.get(ts.gpa, k)) |cached| return cached;
        return ts.wraps.put(ts.gpa, k, try e.shape(ts, s, st, spans, 0, w));
    }

    fn shape(e: *Engine, ts: *System, s: []const u8, st: Style, spans: []const types.Span, offset: usize, width: ?f32) ![]text.Line {
        const gpa = ts.gpa;
        // Share the loader with glyph coverage. Lazily open it so a
        // surface with no text does not need DirectWrite at all.
        try ts.atlas.native.initialize();
        const wide = try std.unicode.utf8ToUtf16LeAlloc(gpa, s);
        defer gpa.free(wide);
        if (width == null) for (wide) |*c| {
            if (c.* == '\r' or c.* == '\n' or c.* == 0x2028 or c.* == 0x2029) c.* = ' ';
        };
        const p = try formats.create(ts, wide, s, st, spans, offset, width);
        defer p.release(gpa);
        const l = p.native;
        const metrics = l.method(59, *const fn (*Com, ?[*]Metrics, u32, *u32) callconv(.winapi) i32);
        var count: u32 = 0;
        _ = metrics(l, null, 0, &count);
        if (count == 0 or (width == null and count != 1)) return error.InvalidLines;
        const lines = try gpa.alloc(Metrics, count);
        defer gpa.free(lines);
        if (metrics(l, lines.ptr, count, &count) < 0 or count != lines.len) return error.LineMetrics;
        const rows = try gpa.alloc(Row, count);
        defer gpa.free(rows);
        var initialized: usize = 0;
        errdefer for (rows[0..initialized]) |*row| {
            row.glyphs.deinit(gpa);
            row.geometry.layout.deinit(gpa);
        };
        var at: u32 = 0;
        var top: f32 = 0;
        for (rows, lines) |*row, m| {
            const n = try gpa.create(Geometry);
            n.* = .{
                .gpa = gpa,
                .paragraph = p,
                .start = at,
                .end = at + m.length - m.newline,
                .y = top + m.height / 2,
                .layout = .{ .width = 0, .glyphs = &.{}, .geometry = n },
            };
            p.refs += 1;
            initialized += 1;
            row.* = .{ .geometry = n };
            top += m.height;
            at += m.length;
        }
        if (at != wide.len) return error.InvalidLines;
        var context: Context = .{ .engine = e, .rows = rows, .wide = wide, .scale = ts.scale };
        const draw = l.method(58, *const fn (*Com, *Context, *Com, f32, f32) callconv(.winapi) i32);
        if (draw(l, &context, &renderer, 0, 0) < 0 or context.failed) return error.DrawLayout;
        const out = try gpa.alloc(text.Line, count);
        errdefer gpa.free(out);
        for (rows, lines, out) |*row, m, *line| {
            const n = row.geometry;
            try row.tabs(wide);
            const gs = try row.glyphs.toOwnedSlice(gpa);
            n.layout.glyphs = gs;
            // DirectWrite can place trailing spaces past the wrap width.
            // Exclude them from measurement and alignment, but keep their
            // glyphs and native positions for selection and hit testing.
            if (width != null and m.trailing > m.newline) {
                const end = p.bytes[n.start + m.length - m.trailing] - p.bytes[n.start];
                n.layout.width = 0;
                for (gs) |g| {
                    if (g.index < end) n.layout.width += g.advance;
                }
            }
            line.* = .{ .start = p.bytes[n.start], .end = p.bytes[n.end], .width = n.layout.width, .shaped = &n.layout };
        }
        return out;
    }
};

const Description = extern struct {
    locale: ?[*:0]const u16,
    string: ?[*]const u16,
    len: u32,
    clusters: ?[*]const u16,
    pos: u32,
};

// IDWriteTextRenderer is stateless. Draw supplies the context of this
// paragraph to every callback; no pointer to borrowed arrays escapes it.
const Context = struct {
    engine: *Engine,
    rows: []Row,
    wide: []const u16,
    scale: f32,
    failed: bool = false,

    fn collect(c: *Context, x: f32, run: *const dw.GlyphRun, desc: *const Description) !void {
        if (run.count == 0) return;
        const clusters = desc.clusters orelse return error.MissingClusters;
        const advances = run.advances orelse return error.MissingAdvances;
        var lo: usize = 0;
        var hi = c.rows.len;
        while (lo + 1 < hi) {
            const mid = (lo + hi) / 2;
            if (c.rows[mid].geometry.start <= desc.pos) lo = mid else hi = mid;
        }
        const row = &c.rows[lo];
        const n = row.geometry;
        if (desc.pos + desc.len > n.end) return error.CrossLine;
        const id = try c.engine.faceId(n.gpa, run);
        const bytes = n.paragraph.bytes;
        const rtl = run.bidi_level & 1 != 0;
        const mark = row.glyphs.items.len;
        try row.glyphs.ensureUnusedCapacity(n.gpa, run.count);
        var pen = x;
        var i: u32 = 0;
        while (i < desc.len) {
            const first = clusters[i];
            var j = i + 1;
            while (j < desc.len and clusters[j] == first) j += 1;
            const last = if (j < desc.len) clusters[j] else run.count;
            if (first >= last or last > run.count) return error.InvalidCluster;
            const start = desc.pos + i;
            const end = desc.pos + j;
            for (first..last) |k| {
                const off: dw.Offset = if (run.offsets) |o| o[k] else .{ .advance = 0, .ascender = 0 };
                const advance = advances[k];
                if (c.wide[start] == '\t') {
                    const pos = n.position(start, true) orelse return error.Tab;
                    pen = pos.x;
                    continue;
                }
                if (rtl) pen -= advance;
                row.glyphs.appendAssumeCapacity(.{
                    .font = id,
                    .glyph = run.indices[k],
                    .x = if (rtl) pen - off.advance else pen + off.advance,
                    .y = off.ascender,
                    .index = bytes[start] - bytes[n.start],
                    .cluster_end = bytes[end] - bytes[n.start],
                    .advance = advance,
                    .rtl = rtl,
                    .native = true,
                    .color = c.engine.faces.items[id].color and @import("dwrite_color.zig").emoji(c.wide[start..end]),
                });
                if (!rtl) pen += advance;
            }
            i = j;
        }
        const part = row.glyphs.items[mark..];
        if (rtl) std.mem.reverse(text.Glyph, part);
        n.layout.width = @max(n.layout.width, x, pen);
    }
};

const E_FAIL: i32 = @bitCast(@as(u32, 0x80004005));
fn drawRun(_: *Com, c: *Context, x: f32, _: f32, _: u32, run: *const dw.GlyphRun, desc: ?*const Description, _: ?*Com) callconv(.winapi) i32 {
    c.collect(x, run, desc orelse return E_FAIL) catch {
        c.failed = true;
        return E_FAIL;
    };
    return 0;
}

fn query(self: *Com, iid: *const Guid, out: *?*Com) callconv(.winapi) i32 {
    const supported = [_]Guid{
        .{ .a = 0, .b = 0, .c = 0, .d = .{ 0xc0, 0, 0, 0, 0, 0, 0, 0x46 } },
        .{ .a = 0xeaf3a2da, .b = 0xecf4, .c = 0x4d24, .d = .{ 0xb6, 0x44, 0xb3, 0x4f, 0x68, 0x42, 0x02, 0x4b } },
        .{ .a = 0xef8a8135, .b = 0x5cc6, .c = 0x45fe, .d = .{ 0x88, 0x25, 0xc5, 0xa0, 0x72, 0x4e, 0xb8, 0x19 } },
    };
    for (supported) |id| if (std.meta.eql(id, iid.*)) {
        out.* = self;
        return 0;
    };
    out.* = null;
    return @bitCast(@as(u32, 0x80004002));
}
fn retain(_: *Com) callconv(.winapi) u32 {
    return 1;
}
fn disabled(_: *Com, _: *Context, out: *i32) callconv(.winapi) i32 {
    out.* = 1;
    return 0;
}
fn transform(_: *Com, _: *Context, out: *[6]f32) callconv(.winapi) i32 {
    out.* = .{ 1, 0, 0, 1, 0, 0 };
    return 0;
}
fn pixels(_: *Com, c: *Context, out: *f32) callconv(.winapi) i32 {
    out.* = c.scale;
    return 0;
}
fn decoration(_: *Com, _: *Context, _: f32, _: f32, _: *anyopaque, _: ?*Com) callconv(.winapi) i32 {
    return 0;
}
fn object(_: *Com, _: *Context, _: f32, _: f32, _: *Com, _: i32, _: i32, _: ?*Com) callconv(.winapi) i32 {
    return E_FAIL;
}

const vtable = [_]*const anyopaque{ @ptrCast(&query), @ptrCast(&retain), @ptrCast(&retain), @ptrCast(&disabled), @ptrCast(&transform), @ptrCast(&pixels), @ptrCast(&drawRun), @ptrCast(&decoration), @ptrCast(&decoration), @ptrCast(&object) };
var renderer: Com = .{ .vtable = &vtable };
