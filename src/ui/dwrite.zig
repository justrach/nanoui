//! DirectWrite glyph coverage at the layout's exact em size and subpixel
//! position. Load the SAME font bytes/collection face as nanoui: a glyph
//! index is meaningful only in the face that produced it. Work happens on
//! atlas misses, never per frame. Windows 10 1703+; older DirectWrite
//! versions fall back to the portable text path.
const std = @import("std");
const font = @import("tt/font.zig");
const blending = @import("text_blend.zig");
pub const enabled = @import("builtin").os.tag == .windows and !@import("build_options").portable;

pub const Guid = extern struct { a: u32, b: u16, c: u16, d: [8]u8 };
const factory5_iid: Guid = .{ .a = 0x958db99a, .b = 0xbe2a, .c = 0x4f09, .d = .{ 0xaf, 0x7d, 0x65, 0x18, 0x98, 0x03, 0xd1, 0xd3 } };
const face3_iid: Guid = .{ .a = 0xd37d7598, .b = 0x09be, .c = 0x4222, .d = .{ 0xa2, 0x36, 0x20, 0x81, 0x34, 0x1c, 0xc1, 0xf2 } };
const params1_iid: Guid = .{ .a = 0x94413cf4, .b = 0xa6fc, .c = 0x4248, .d = .{ 0x8b, 0x50, 0x66, 0x74, 0x34, 0x8f, 0xca, 0xd3 } };
pub const Com = extern struct {
    vtable: [*]const *const anyopaque,

    pub fn method(self: *Com, comptime index: usize, comptime F: type) F {
        return @ptrCast(@alignCast(self.vtable[index]));
    }

    pub fn release(self: *Com) void {
        if (enabled) _ = self.method(2, *const fn (*Com) callconv(.winapi) u32)(self);
    }
};
extern "dwrite" fn DWriteCreateFactory(u32, *const Guid, *?*Com) callconv(.winapi) i32;
extern "user32" fn SystemParametersInfoW(u32, u32, *anyopaque, u32) callconv(.winapi) i32;
pub const Rect = extern struct { left: i32, top: i32, right: i32, bottom: i32 };
pub const Offset = extern struct { advance: f32, ascender: f32 };
pub const GlyphRun = extern struct {
    face: *Com,
    em_size: f32,
    count: u32 = 1,
    indices: [*]const u16,
    advances: ?[*]const f32 = null,
    offsets: ?[*]const Offset = null,
    sideways: i32 = 0,
    bidi_level: u32 = 0,
};
const Key = struct { face: usize, simulations: u32 };
const AdvanceKey = struct { face: usize, simulations: u32, size_bits: u32, scale_bits: u32, glyph: u16 };
const GlyphMetrics = extern struct {
    left_side_bearing: i32,
    advance_width: u32,
    right_side_bearing: i32,
    top_side_bearing: i32,
    advance_height: u32,
    bottom_side_bearing: i32,
    vertical_origin_y: i32,
};
pub const Bitmap = struct { bytes: []const u8, rgb: []const u8, w: u32, h: u32, stride: u32, x: f32, y: f32 };

/// A non-null owner makes DirectWrite borrow the database's bytes instead of
/// copying the whole file. It owns nothing itself; TextSystem.deinit releases
/// this cache's faces before the database frees those bytes.
const Owner = extern struct {
    vtable: [*]const *const anyopaque,
    refs: u32 = 1,
};
var owner_vtable: [3]*const anyopaque = .{ @ptrCast(&ownerQuery), @ptrCast(&ownerAddRef), @ptrCast(&ownerRelease) };
var font_owner: Owner = .{ .vtable = &owner_vtable };

fn ownerQuery(self: *Owner, iid: *const Guid, out: *?*anyopaque) callconv(.winapi) i32 {
    const unknown: Guid = .{ .a = 0, .b = 0, .c = 0, .d = .{ 0xc0, 0, 0, 0, 0, 0, 0, 0x46 } };
    if (!std.meta.eql(iid.*, unknown)) {
        out.* = null;
        return @bitCast(@as(u32, 0x80004002)); // E_NOINTERFACE
    }
    out.* = @ptrCast(self);
    _ = ownerAddRef(self);
    return 0;
}
fn ownerAddRef(self: *Owner) callconv(.winapi) u32 {
    return @atomicRmw(u32, &self.refs, .Add, 1, .monotonic) + 1;
}
fn ownerRelease(self: *Owner) callconv(.winapi) u32 {
    return @atomicRmw(u32, &self.refs, .Sub, 1, .monotonic) - 1;
}

/// The singleton's outstanding references, checked by the teardown test.
pub fn testOwnerReferences() u32 {
    return if (@import("builtin").is_test) @atomicLoad(u32, &font_owner.refs, .monotonic) else 0;
}

pub const Cache = struct {
    unavailable: bool = false,
    factory: ?*Com = null,
    loader: ?*Com = null,
    params: ?*Com = null,
    blending: blending.Params = .{},
    classic_blending: ?blending.Params = null,
    classic_grayscale_blending: ?blending.Params = null,
    classic_clear_level: f32 = 1,
    cleartype: bool = false,
    aliased: bool = false,
    bgr: bool = false,
    clear_level: f32 = 1,
    fonts: std.AutoHashMapUnmanaged(Key, *Com) = .empty,
    /// GDI-measured advances in device pixels (`gridAdvance`).
    grid_advances: std.AutoHashMapUnmanaged(AdvanceKey, f32) = .empty,
    bytes: std.ArrayList(u8) = .empty,
    rgb: std.ArrayList(u8) = .empty,
    scratch: std.ArrayList(u8) = .empty,
    /// Audits reject a silent fallback to the unhinted portable rasterizer.
    failures: usize = 0,
    /// Regression tests use the old null-owner copy to compare its pixels.
    force_copy: bool = false,

    pub fn deinit(self: *Cache, gpa: std.mem.Allocator) void {
        if (enabled) {
            var it = self.fonts.valueIterator();
            while (it.next()) |cached_face| cached_face.*.release();
            if (self.params) |params| params.release();
            if (self.loader) |loader| {
                if (self.factory) |factory| _ = factory.method(14, *const fn (*Com, *Com) callconv(.winapi) i32)(factory, loader);
                loader.release();
            }
            if (self.factory) |factory| factory.release();
        }
        self.fonts.deinit(gpa);
        self.grid_advances.deinit(gpa);
        self.bytes.deinit(gpa);
        self.rgb.deinit(gpa);
        self.scratch.deinit(gpa);
    }

    pub fn initialize(self: *Cache) !void {
        if (self.factory != null) return;
        if (self.unavailable) return error.DirectWriteUnavailable;
        errdefer self.unavailable = true;
        var factory: ?*Com = null;
        // An isolated factory gives the loader/cache the atlas's lifetime.
        if (DWriteCreateFactory(1, &factory5_iid, &factory) < 0) return error.DirectWriteFactory;
        const f = factory orelse return error.DirectWriteFactory;
        errdefer f.release();
        var loader: ?*Com = null;
        if (f.method(44, *const fn (*Com, *?*Com) callconv(.winapi) i32)(f, &loader) < 0) return error.DirectWriteLoader;
        const l = loader orelse return error.DirectWriteLoader;
        errdefer l.release();
        if (f.method(13, *const fn (*Com, *Com) callconv(.winapi) i32)(f, l) < 0) return error.DirectWriteLoader;
        errdefer _ = f.method(14, *const fn (*Com, *Com) callconv(.winapi) i32)(f, l);
        var params: ?*Com = null;
        if (f.method(10, *const fn (*Com, *?*Com) callconv(.winapi) i32)(f, &params) < 0) return error.DirectWriteParams;
        self.params = params orelse return error.DirectWriteParams;
        const p = self.params.?;
        const gamma = p.method(3, *const fn (*Com) callconv(.winapi) f32)(p);
        const contrast = p.method(4, *const fn (*Com) callconv(.winapi) f32)(p);
        self.blending = .{ .gamma = blending.gammaRatios(gamma), .contrast = contrast, .grayscale_contrast = contrast };
        var p1: ?*Com = null;
        if (p.method(0, *const fn (*Com, *const Guid, *?*Com) callconv(.winapi) i32)(p, &params1_iid, &p1) >= 0) {
            if (p1) |gray| {
                self.blending.grayscale_contrast = gray.method(8, *const fn (*Com) callconv(.winapi) f32)(gray);
                gray.release();
            }
        }
        self.clear_level = std.math.clamp(p.method(5, *const fn (*Com) callconv(.winapi) f32)(p), 0, 1);
        const geometry = p.method(6, *const fn (*Com) callconv(.winapi) u32)(p);
        self.bgr = geometry == 2;
        var smooth: i32 = 1;
        var kind: u32 = 0;
        _ = SystemParametersInfoW(0x004a, 0, &smooth, 0);
        _ = SystemParametersInfoW(0x200a, 0, &kind, 0);
        self.aliased = smooth == 0 or p.method(7, *const fn (*Com) callconv(.winapi) u32)(p) == 1;
        self.cleartype = !self.aliased and kind == 2 and geometry != 0;
        if (self.aliased) self.blending = .{};
        self.factory = f;
        self.loader = l;
    }

    /// The advance of `glyph`, in whole device pixels, as GDI measures it
    /// when its run font is drawn in a GDI mode (GDI Classic, GDI Natural or
    /// aliased); null in a Natural mode. A GDI mode grid-fits each glyph's
    /// stems and width and draws it at a whole pixel, so the pen has to move
    /// by these widths: moved by design advances instead, letters drift up to
    /// half a pixel apart ("ju mps", "m atters").
    pub fn gridAdvance(self: *Cache, gpa: std.mem.Allocator, rf: anytype, glyph: u16, scale: f32) !?f32 {
        if (!enabled) return null;
        const key: AdvanceKey = .{ .face = @intFromPtr(rf.font), .simulations = simulationsOf(rf), .size_bits = @bitCast(rf.size), .scale_bits = @bitCast(scale), .glyph = glyph };
        if (self.grid_advances.get(key)) |px| return px;
        const f = try self.face(gpa, rf);
        const m = self.mode(f, rf.size, scale);
        if (m.rendering > 3) return null;
        var metrics: GlyphMetrics = undefined;
        const indices = [1]u16{glyph};
        // IDWriteFontFace::GetGdiCompatibleGlyphMetrics: design units that
        // come to whole pixels at this size; GDI Natural (3) asks for its own.
        if (f.method(17, *const fn (*Com, f32, f32, ?*const anyopaque, i32, [*]const u16, u32, *GlyphMetrics, i32) callconv(.winapi) i32)(f, rf.size, scale, null, @intFromBool(m.rendering == 3), &indices, 1, &metrics, 0) < 0) return error.DirectWriteGlyphMetrics;
        const px = @round(@as(f32, @floatFromInt(metrics.advance_width)) * rf.size * scale / rf.font.units_per_em);
        try self.grid_advances.put(gpa, key, px);
        return px;
    }

    fn simulationsOf(rf: anytype) u32 {
        return @as(u32, if (rf.embolden > 0) 1 else 0) | @as(u32, if (rf.skew != 0) 2 else 0);
    }

    fn face(self: *Cache, gpa: std.mem.Allocator, rf: anytype) !*Com {
        const key: Key = .{
            .face = @intFromPtr(rf.font),
            .simulations = simulationsOf(rf),
        };
        if (self.fonts.get(key)) |f| return f;
        try self.initialize();
        const factory = self.factory.?;
        const loader = self.loader.?;
        var file: ?*Com = null;
        // Borrow the font database's bytes for the font file's lifetime. A
        // null owner is retained only as the old rendering path's test
        // control; it makes DirectWrite allocate its own whole-file copy.
        const owner: ?*Com = if (self.force_copy) null else @ptrCast(&font_owner);
        if (loader.method(4, *const fn (*Com, *Com, [*]const u8, u32, ?*Com, *?*Com) callconv(.winapi) i32)(loader, factory, rf.font.data.ptr, @intCast(rf.font.data.len), owner, &file) < 0) return error.DirectWriteFontFile;
        const ff = file orelse return error.DirectWriteFontFile;
        defer ff.release();
        var supported: i32 = 0;
        var file_type: u32 = 0;
        var face_type: u32 = 0;
        var count: u32 = 0;
        if (ff.method(5, *const fn (*Com, *i32, *u32, *u32, *u32) callconv(.winapi) i32)(ff, &supported, &file_type, &face_type, &count) < 0 or supported == 0) return error.DirectWriteFontFile;
        const index: u32 = for (0..font.faces(rf.font.data)) |i| {
            const tables = font.Tables.read(rf.font.data, i) catch continue;
            if (tables.head == rf.font.t.head) break @intCast(i);
        } else return error.DirectWriteFontFace;
        if (index >= count) return error.DirectWriteFontFace;
        var result: ?*Com = null;
        if (factory.method(9, *const fn (*Com, u32, u32, *const *Com, u32, u32, *?*Com) callconv(.winapi) i32)(factory, face_type, 1, &ff, index, key.simulations, &result) < 0) return error.DirectWriteFontFace;
        const base = result orelse return error.DirectWriteFontFace;
        defer base.release();
        const f = try face3(base);
        errdefer f.release();
        try self.fonts.put(gpa, key, f);
        return f;
    }

    pub fn face3(base: *Com) !*Com {
        var result: ?*Com = null;
        if (base.method(0, *const fn (*Com, *const Guid, *?*Com) callconv(.winapi) i32)(base, &face3_iid, &result) < 0) return error.DirectWriteFontFace;
        return result orelse return error.DirectWriteFontFace;
    }

    pub fn mode(self: *Cache, f: *Com, size: f32, scale: f32) struct { rendering: u32, grid: u32 } {
        if (self.aliased) return .{ .rendering = 1, .grid = 0 };
        var rendering: u32 = 5;
        var grid: u32 = 0;
        const hr = f.method(44, *const fn (*Com, f32, f32, f32, ?*const anyopaque, i32, u32, u32, ?*Com, *u32, *u32) callconv(.winapi) i32)(f, size, 96 * scale, 96 * scale, null, 0, 0, 0, self.params, &rendering, &grid);
        if (hr < 0 or rendering == 0 or rendering == 6) rendering = 5;
        // At small physical ems, Natural's fractional advances and horizontal
        // smoothing leave stems between pixels. GDI Classic keeps the same face
        // and RGB coverage but grid-fits the stems and pen positions. Larger
        // text keeps DirectWrite's recommended mode.
        if (size * scale <= 16 and rendering >= 4) {
            rendering = 2; // DWRITE_RENDERING_MODE_GDI_CLASSIC
        }
        return .{ .rendering = rendering, .grid = grid };
    }

    pub fn positions(self: *Cache, gpa: std.mem.Allocator, rf: anytype, scale: f32) !u8 {
        return self.facePositions(try self.face(gpa, rf), rf.size, scale);
    }

    pub fn facePositions(self: *Cache, f: *Com, size: f32, scale: f32) u8 {
        const m = self.mode(f, size, scale);
        if (m.rendering <= 3) return 1;
        if (self.cleartype) return 6;
        return switch (m.rendering) {
            4 => 8,
            7 => 2,
            else => 4,
        };
    }

    /// Analysis-specific parameters differ from system defaults in Classic.
    fn analysisBlend(self: *Cache, analysis: *Com) !struct { params: blending.Params, clear_level: f32 } {
        var gamma: f32 = 0;
        var contrast: f32 = 0;
        var level: f32 = 0;
        if (analysis.method(5, *const fn (*Com, *Com, *f32, *f32, *f32) callconv(.winapi) i32)(analysis, self.params.?, &gamma, &contrast, &level) < 0) return error.DirectWriteBlendParams;
        return .{ .params = .{ .gamma = blending.gammaRatios(gamma), .contrast = contrast, .grayscale_contrast = contrast }, .clear_level = std.math.clamp(level, 0, 1) };
    }

    pub fn analyze(self: *Cache, run: *const GlyphRun, phase: f32, y: f32, rendering: u32, grid: u32, clear: bool) !struct { analysis: *Com, bounds: Rect } {
        const factory = self.factory.?;
        var analysis: ?*Com = null;
        // Factory3 accepts the high-DPI downsampled rendering mode too.
        if (factory.method(31, *const fn (*Com, *const GlyphRun, ?*const anyopaque, u32, u32, u32, u32, f32, f32, *?*Com) callconv(.winapi) i32)(factory, run, null, rendering, 0, grid, if (clear) 0 else 1, phase, y, &analysis) < 0) return error.DirectWriteAnalysis;
        const a = analysis orelse return error.DirectWriteAnalysis;
        errdefer a.release();
        var bounds: Rect = undefined;
        if (a.method(3, *const fn (*Com, u32, *Rect) callconv(.winapi) i32)(a, @intFromBool(clear), &bounds) < 0) return error.DirectWriteBounds;
        return .{ .analysis = a, .bounds = bounds };
    }

    pub fn rasterize(self: *Cache, gpa: std.mem.Allocator, rf: anytype, glyph: u16, scale: f32, phase: f32) !?Bitmap {
        if (!enabled) return null;
        return self.rasterizeFace(gpa, try self.face(gpa, rf), rf.size, glyph, scale, phase);
    }

    pub fn rasterizeFace(self: *Cache, gpa: std.mem.Allocator, f: *Com, size: f32, glyph: u16, scale: f32, phase: f32) !?Bitmap {
        const run: GlyphRun = .{ .face = f, .em_size = size * scale, .indices = @ptrCast(&glyph) };
        const m = self.mode(f, size, scale);
        const gray = try self.analyze(&run, phase, 0, m.rendering, m.grid, false);
        defer gray.analysis.release();
        const clear = if (self.cleartype) try self.analyze(&run, phase, 0, m.rendering, m.grid, true) else null;
        defer if (clear) |c| c.analysis.release();
        if (m.rendering == 2) {
            if (self.classic_grayscale_blending == null)
                self.classic_grayscale_blending = (try self.analysisBlend(gray.analysis)).params;
            if (clear) |c| if (self.classic_blending == null) {
                const p = try self.analysisBlend(c.analysis);
                self.classic_blending = p.params;
                self.classic_clear_level = p.clear_level;
            };
        }
        const gb = gray.bounds;
        const cb = if (clear) |c| c.bounds else gb;
        const bounds: Rect = .{ .left = @min(gb.left, cb.left), .top = @min(gb.top, cb.top), .right = @max(gb.right, cb.right), .bottom = @max(gb.bottom, cb.bottom) };
        if (bounds.right <= bounds.left or bounds.bottom <= bounds.top) return null;
        const w: u32 = @intCast(bounds.right - bounds.left);
        const h: u32 = @intCast(bounds.bottom - bounds.top);
        const len = try std.math.mul(u32, w, h);
        try self.bytes.resize(gpa, len);
        if (gray.analysis.method(4, *const fn (*Com, u32, *const Rect, [*]u8, u32) callconv(.winapi) i32)(gray.analysis, 0, &bounds, self.bytes.items.ptr, len) < 0) return error.DirectWriteTexture;
        try self.rgb.resize(gpa, len * 4);
        @memset(self.rgb.items, 0);
        const clear_level = if (m.rendering == 2) self.classic_clear_level else self.clear_level;
        if (clear) |c| {
            try self.scratch.resize(gpa, len * 3);
            if (c.analysis.method(4, *const fn (*Com, u32, *const Rect, [*]u8, u32) callconv(.winapi) i32)(c.analysis, 1, &bounds, self.scratch.items.ptr, len * 3) < 0) return error.DirectWriteTexture;
            for (0..len) |i| {
                const v = self.scratch.items[i * 3 ..][0..3];
                const mean = (@as(f32, @floatFromInt(v[0])) + @as(f32, @floatFromInt(v[1])) + @as(f32, @floatFromInt(v[2]))) / 3;
                for (0..3) |ch| {
                    const value: f32 = @floatFromInt(v[if (self.bgr) 2 - ch else ch]);
                    self.rgb.items[i * 4 + ch] = @intFromFloat(@round(mean + (value - mean) * clear_level));
                }
                self.rgb.items[i * 4 + 3] = if (m.rendering == 2) 254 else 255;
            }
        } else {
            for (0..len) |i| self.rgb.items[i * 4 + 3] = if (m.rendering == 2) 127 else 128;
        }
        return .{ .bytes = self.bytes.items, .rgb = self.rgb.items, .w = w, .h = h, .stride = w, .x = @floatFromInt(bounds.left), .y = @floatFromInt(-bounds.top) };
    }
};
