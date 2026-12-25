//! TextSystem owns frame resources and caches. Each host constructs
//! exactly one engine. Only desktop Linux needs runtime dispatch.
const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");
const text = @import("text.zig");
const truetype = @import("text_tt.zig");
const pango = @import("text_pango.zig");
const atlas_mod = @import("atlas_tt.zig");
const glyph_fallback = @import("glyph_fallback.zig");
const registry = @import("font_registry.zig");
const utf8 = @import("utf8.zig");
const native_windows = @import("dwrite.zig").enabled;
const desktop_linux = builtin.os.tag == .linux and !builtin.abi.isAndroid();
pub const supports_pango = desktop_linux and !@import("build_options").portable;

pub const rich = struct {
    const spans_mod = @import("spans.zig");
    pub const styled = spans_mod.styled;
    pub const spansHash = spans_mod.spansHash;
    pub const spanStyle = spans_mod.spanStyle;
    pub const mono_scale = spans_mod.mono_scale;

    pub fn layout(ts: *TextSystem, s: []const u8, base: types.TextStyle, spans: []const types.Span, offset: usize) Layout {
        return ts.layoutAttributed(s, base, spans, offset);
    }
};

pub const Atlas = atlas_mod.Atlas;
pub const Sprite = atlas_mod.Sprite;
pub const subpixel_bins = atlas_mod.subpixel_bins;

pub const SpriteKey = atlas_mod.Key;
pub const GeometryRanges = pango.Geometry.Ranges;

pub const Font = struct {
    ascent: f32,
    descent: f32,
    leading: f32,
    /// The run font of its face at its size.
    id: u16,
    weight: u16,
    /// The height of its lowercase and capitals, and the advance of `0`.
    x_height: f32 = 0,
    cap_height: f32 = 0,
    zero_width: f32 = 0,

    pub fn lineHeight(f: Font) f32 {
        return @ceil(f.ascent + f.descent + f.leading);
    }
};

/// A shaped glyph, as `text_mac.zig` has it. `host`: the byte length of a
/// grapheme cluster no font has, at `index`, drawn by
/// `TextSystem.fallback_glyphs` (0 for an ordinary glyph).
pub const Glyph = struct {
    font: u16,
    glyph: u16,
    x: f32,
    y: f32,
    index: u32 = 0,
    host: u16 = 0,
    color: bool = false,
};
pub const Layout = struct {
    width: f32,
    glyphs: []const Glyph,
    geometry: if (supports_pango) ?*const pango.Geometry else void = if (supports_pango) null else {},
    pub fn deinit(l: Layout, gpa: std.mem.Allocator) void {
        gpa.free(l.glyphs);
        if (supports_pango) if (l.geometry) |n| n.release(gpa);
    }
};
pub const Line = struct {
    start: usize,
    end: usize,
    width: f32,
    shaped: if (supports_pango) ?*const Layout else void = if (supports_pango) null else {},
    pub fn deinit(l: Line, gpa: std.mem.Allocator) void {
        if (supports_pango) if (l.shaped) |sh| sh.deinit(gpa);
    }
};

pub const FontKey = struct { size_bits: u32, weight: types.Weight, mono: bool, italic: bool, system: bool, serif: bool, family: u64, css_weight: u16, stretch: u16 };

pub fn fontKey(style: types.TextStyle) FontKey {
    return .{
        .size_bits = @bitCast(style.size),
        .weight = style.weight,
        .mono = style.mono,
        .italic = style.italic,
        .system = style.system_font,
        .serif = style.serif and !style.mono,
        .family = if (style.family) |f| std.hash.Wyhash.hash(0x66, f) else 0,
        .css_weight = style.css_weight,
        .stretch = style.stretch,
    };
}

pub const TextSystem = struct {
    gpa: std.mem.Allocator,
    backend: Backend,
    atlas: Atlas,
    /// The pictures shown (`ui.image`).
    images: @import("images.zig").Images,
    scale: f32 = 2,
    fonts: std.AutoHashMapUnmanaged(FontKey, Font) = .empty,
    /// Draws characters no font has (`glyph_fallback.zig`): the browser on
    /// the web. Set before the first layout.
    fallback_glyphs: ?glyph_fallback.Hooks = null,
    fallback_cache: glyph_fallback.Cache = .{},
    /// Last registration change processed, including failed app font imports.
    fonts_seen: u64 = 0,
    registered_count: usize = 0,
    layouts: types.IdMap(Layout) = .empty,
    previous: types.IdMap(Layout) = .empty,
    wraps: @import("wrap_cache.zig").WrapCache(Line) = .{},
    family: ?[]const u8 = null,
    mono_family: ?[]const u8 = null,
    /// Every size times this (`Context.setZoom`).
    zoom: f32 = 1,
    /// The portable typesetter currently uses its own line breaks for both.
    wrap_rule: types.WrapRule = .typesetter,
    /// What is centered in a line given its own height.
    baseline_rule: types.BaselineRule = .font_line,
    /// How glyph origins land on device pixels.
    glyph_snap: types.GlyphSnap = .nearest,

    /// What the host requests. A portable build or a failed Pango startup
    /// can make the running backend TrueType instead.
    pub const Engine = if (desktop_linux) union(enum) {
        truetype,
        pango: pango.Widget,
    } else enum { truetype };

    const Backend = if (supports_pango) union(enum) {
        truetype: truetype.Engine,
        pango: pango.Engine,
    } else union(enum) { truetype: truetype.Engine };

    pub fn init(gpa: std.mem.Allocator, engine: Engine) TextSystem {
        return .{
            .gpa = gpa,
            .backend = start(gpa, engine),
            .atlas = .init(gpa),
            .images = .{ .gpa = gpa },
            .fonts_seen = registry.generation(),
            .registered_count = registry.registered().len,
        };
    }

    fn start(gpa: std.mem.Allocator, engine: Engine) Backend {
        if (supports_pango and engine == .pango) {
            if (pango.Engine.init(gpa, engine.pango)) |e| {
                return .{ .pango = e };
            } else |err| {
                std.log.warn("nanoui: Pango initialization failed ({s}), using TrueType", .{@errorName(err)});
            }
        }
        return .{ .truetype = truetype.Engine.init(gpa) };
    }

    pub fn refresh(self: *TextSystem) !void {
        self.dropCaches();
        if (supports_pango and self.backend == .pango) try self.backend.pango.refresh();
    }

    pub fn enablePersistence(self: *TextSystem, app_name: []const u8) void {
        if (self.backend == .truetype) self.backend.truetype.enablePersistence(app_name);
    }

    pub fn deinit(self: *TextSystem) void {
        self.fallback_cache.deinit(self.gpa);
        self.images.deinit();
        @import("font_registry.zig").clearDecodedCache();
        self.fonts.deinit(self.gpa);
        freeLayouts(self.gpa, &self.layouts);
        freeLayouts(self.gpa, &self.previous);
        self.layouts.deinit(self.gpa);
        self.previous.deinit(self.gpa);
        self.wraps.deinit(self.gpa);
        self.atlas.deinit();
        switch (self.backend) {
            inline else => |*e| e.deinit(),
        }
    }

    pub fn setScale(self: *TextSystem, scale: f32) void {
        const changed = scale != self.scale;
        self.scale = scale;
        self.atlas.setScale(scale);
        // Grid-fitted advances are whole device pixels at one scale.
        if (native_windows and changed) {
            freeLayouts(self.gpa, &self.layouts);
            freeLayouts(self.gpa, &self.previous);
            self.wraps.clear(self.gpa);
        }
    }

    pub fn setFamilies(self: *TextSystem, family: ?[]const u8, mono_family: ?[]const u8) void {
        const same = struct {
            fn f(a: ?[]const u8, b: ?[]const u8) bool {
                if (a == null or b == null) return a == null and b == null;
                return std.mem.eql(u8, a.?, b.?);
            }
        }.f;
        if (same(self.family, family) and same(self.mono_family, mono_family)) return;
        self.family = family;
        self.mono_family = mono_family;
        self.dropCaches();
    }

    pub fn dropCaches(self: *TextSystem) void {
        self.fonts.clearRetainingCapacity();
        freeLayouts(self.gpa, &self.layouts);
        freeLayouts(self.gpa, &self.previous);
        self.wraps.clear(self.gpa);
        self.atlas.reset();
        switch (self.backend) {
            inline else => |*e| e.reset(),
        }
    }

    pub fn syncFonts(self: *TextSystem) void {
        if (self.fontsCurrent()) return;
        self.dropCaches();
        switch (self.backend) {
            inline else => |*e| e.syncFonts(),
        }
        self.fonts_seen = registry.generation();
        self.registered_count = registry.registered().len;
    }

    pub fn fontsCurrent(self: *const TextSystem) bool {
        return self.fonts_seen == registry.generation() and self.registered_count == registry.registered().len;
    }

    /// A local() face name need not be a family usable in TextStyle.family.
    pub fn hasFamily(self: *TextSystem, name: []const u8) bool {
        if (registry.hasFamily(name)) return true;
        const eq = std.ascii.eqlIgnoreCase;
        if (eq(name, "system-ui") or eq(name, "ui-monospace") or eq(name, "ui-rounded")) return true;
        return switch (self.backend) {
            inline else => |*e| e.hasFamily(name),
        };
    }

    pub fn listFamilies(self: *TextSystem, arena: std.mem.Allocator, names: *std.ArrayList([]const u8)) !void {
        switch (self.backend) {
            inline else => |*e| try e.listFamilies(arena, names),
        }
    }

    pub fn hasLocalFont(self: *TextSystem, name: []const u8) bool {
        return switch (self.backend) {
            inline else => |*e| e.hasLocalFont(name),
        };
    }

    pub fn familyHasChar(self: *TextSystem, name: []const u8, cp: u21) bool {
        return switch (self.backend) {
            inline else => |*e| e.hasChar(self, name, cp),
        };
    }

    pub fn familyName(self: *TextSystem, style: types.TextStyle, buf: []u8) []const u8 {
        return switch (self.backend) {
            inline else => |*e| e.familyName(self, style, buf),
        };
    }

    /// Scales every text by `z`: a change drops every cached font, shaping and wrap.
    pub fn setZoom(self: *TextSystem, z: f32) void {
        if (z == self.zoom) return;
        self.zoom = z;
        self.dropCaches();
    }

    pub fn lineHeight(self: *TextSystem, style: types.TextStyle) f32 {
        if (style.line_height > 0) return style.line_height * self.zoom;
        const lh = self.font(style).lineHeight();
        return if (style.leading == 1) lh else @ceil(lh * style.leading);
    }

    pub fn beginFrame(self: *TextSystem) void {
        self.atlas.reset_during_frame = false;
        self.syncFonts();
        if (self.layouts.count() >= 4096) {
            freeLayouts(self.gpa, &self.previous);
            std.mem.swap(@TypeOf(self.layouts), &self.layouts, &self.previous);
        }
        self.wraps.beginFrame(self.gpa);
    }

    fn freeLayouts(gpa: std.mem.Allocator, map: *types.IdMap(Layout)) void {
        var it = map.valueIterator();
        while (it.next()) |l| l.deinit(gpa);
        map.clearRetainingCapacity();
    }

    pub fn font(self: *TextSystem, style: types.TextStyle) Font {
        const fk = fontKey(style);
        if (self.fonts.get(fk)) |f| return f;
        const f = switch (self.backend) {
            inline else => |*e| e.font(self, style),
        };
        self.fonts.put(self.gpa, fk, f) catch {};
        return f;
    }

    pub fn key(s: []const u8, style: types.TextStyle, extra: u64) u64 {
        var h = std.hash.Wyhash.init(extra);
        h.update(s);
        h.update(std.mem.asBytes(&style.size));
        h.update(std.mem.asBytes(&style.mono_scale));
        h.update(&.{
            @backingInt(style.weight),
            @intFromBool(style.mono),
            @intFromBool(style.italic),
            @intFromBool(style.system_font),
            @intFromBool(style.serif and !style.mono),
            @intFromBool(style.tabular),
            @intFromBool(style.ligatures),
        });
        h.update(std.mem.asBytes(&style.tracking));
        if (style.family) |f| h.update(f);
        h.update(std.mem.asBytes(&style.css_weight));
        h.update(std.mem.asBytes(&style.stretch));
        return h.final();
    }

    pub fn layout(self: *TextSystem, s: []const u8, style: types.TextStyle) Layout {
        return self.layoutAttributed(s, style, &.{}, 0);
    }

    fn layoutAttributed(self: *TextSystem, s: []const u8, style: types.TextStyle, spans: []const types.Span, offset: usize) Layout {
        if (s.len == 0) return .{ .width = 0, .glyphs = &.{} };
        const k = key(s, style, if (spans.len == 0) 1 else 3 ^ rich.spansHash(spans, offset, offset + s.len));
        if (self.cached(k)) |l| return l;
        return switch (self.backend) {
            inline else => |*e| e.single(self, k, s, style, spans, offset),
        };
    }

    pub fn cached(self: *TextSystem, k: u64) ?Layout {
        if (self.layouts.get(k)) |l| return l;
        if (self.previous.fetchRemove(k)) |kv| {
            return self.keep(k, kv.value);
        }
        return null;
    }

    pub fn keep(self: *TextSystem, k: u64, l: Layout) Layout {
        self.layouts.put(self.gpa, k, l) catch {
            l.deinit(self.gpa);
            return .{ .width = l.width, .glyphs = &.{} };
        };
        return l;
    }

    pub fn glyph(self: *TextSystem, g: Glyph, bin: u8, dilation: u8) ?Sprite {
        _ = dilation;
        return switch (self.backend) {
            inline else => |*e| e.glyph(self, g, bin),
        };
    }

    pub fn colorGlyph(self: *TextSystem, g: Glyph, bin: u8) ?Sprite {
        if (supports_pango and g.color and self.backend == .pango) return self.backend.pango.colorGlyph(self, g, bin);
        return null;
    }

    pub fn positions(self: *TextSystem, g: Glyph) u8 {
        if (!native_windows or self.backend != .truetype) return subpixel_bins;
        return self.backend.truetype.positions(self, g);
    }

    pub fn dilationFor(r: f32, g: f32, b: f32) u8 {
        _ = .{ r, g, b };
        return 0;
    }

    pub fn width(self: *TextSystem, s: []const u8, style: types.TextStyle) f32 {
        return self.layout(s, style).width;
    }

    pub fn wrap(self: *TextSystem, s: []const u8, style: types.TextStyle, max_width: f32) []const Line {
        return self.wrapAttributed(s, style, &.{}, max_width);
    }

    pub fn wrapAttributed(self: *TextSystem, s: []const u8, style: types.TextStyle, spans: []const types.Span, max_width: f32) []const Line {
        return switch (self.backend) {
            inline else => |*e| e.wrap(self, s, style, spans, max_width),
        };
    }

    pub fn caretX(self: *TextSystem, s: []const u8, style: types.TextStyle, index: usize) f32 {
        return text.xAt(self.layout(s, style), utf8.floorBoundary(s, index));
    }

    pub fn indexAt(self: *TextSystem, s: []const u8, style: types.TextStyle, x: f32) usize {
        return text.indexAt(self.layout(s, style), x, s.len);
    }
};
