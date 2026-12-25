//! DirectWrite's COLR layers, composed in palette order into one
//! premultiplied BGRA sprite. Missing layers leave the original face and
//! glyph available to the regular monochrome atlas.
const std = @import("std");
const dw = @import("dwrite.zig");
const text = @import("text_system.zig");
const Com = dw.Com;

const ColorRun = extern struct {
    run: dw.GlyphRun,
    description: ?*anyopaque,
    x: f32,
    y: f32,
    rgba: [4]f32,
    palette: u16,
};

pub fn emoji(units: []const u16) bool {
    for (units) |c| switch (c) {
        0xfe0e => return false,
        0xfe0f, 0x20e3 => return true,
        else => {},
    };
    if (units.len == 0) return false;
    // Supplementary emoji and symbols that default to emoji presentation.
    const c = units[0];
    return (c >= 0xd83c and c <= 0xd83e) or switch (c) {
        0x231a, 0x231b, 0x23e9...0x23ec, 0x23f0, 0x23f3, 0x25fd, 0x25fe, 0x2614, 0x2615, 0x2648...0x2653, 0x267f, 0x2693, 0x26a1, 0x26aa, 0x26ab, 0x26bd, 0x26be, 0x26c4, 0x26c5, 0x26ce, 0x26d4, 0x26ea, 0x26f2, 0x26f3, 0x26f5, 0x26fa, 0x26fd, 0x2705, 0x270a, 0x270b, 0x2728, 0x274c, 0x274e, 0x2753...0x2755, 0x2757, 0x2795...0x2797, 0x27b0, 0x27bf, 0x2b1b, 0x2b1c, 0x2b50, 0x2b55 => true,
        else => false,
    };
}

const Layer = struct {
    bounds: dw.Rect,
    alpha: []u8,
    rgba: [4]f32,
};
const Placement = struct { sprite: text.Sprite, side: u32 };

pub const Cache = struct {
    generation: u64 = 0,
    placements: std.AutoHashMapUnmanaged(u64, ?Placement) = .empty,

    pub fn deinit(cache: *Cache, gpa: std.mem.Allocator) void {
        cache.placements.deinit(gpa);
    }

    pub fn sprite(cache: *Cache, ts: *text.TextSystem, face: *Com, size: f32, g: text.Glyph, bin: u8) ?text.Sprite {
        const k = std.hash.Wyhash.hash(0x434f4c52, std.mem.asBytes(&[_]u64{ cache.generation, g.font, g.glyph, bin, @as(u32, @bitCast(ts.scale)) }));
        if (cache.placements.get(k)) |saved| {
            const placement = saved orelse return null;
            if (ts.images.lookup(k, placement.side)) |entry| {
                var sp = placement.sprite;
                sp.uv = entry.uv;
                return sp;
            }
        }
        const result = draw(ts, face, size, g.glyph, bin, k) catch return null;
        cache.placements.put(ts.gpa, k, result) catch {};
        return if (result) |p| p.sprite else null;
    }
};

fn draw(ts: *text.TextSystem, face: *Com, size: f32, glyph: u16, bin: u8, key: u64) !?Placement {
    const native = &ts.atlas.native;
    const f = native.factory.?;
    const run: dw.GlyphRun = .{ .face = face, .indices = @ptrCast(&glyph), .em_size = size * ts.scale };
    const phase = @as(f32, @floatFromInt(bin)) / text.subpixel_bins;
    var enumerator: ?*Com = null;
    const translate = f.method(28, *const fn (*Com, f32, f32, *const dw.GlyphRun, ?*const anyopaque, u32, ?*const anyopaque, u32, *?*Com) callconv(.winapi) i32);
    if (translate(f, phase, 0, &run, null, 0, null, 0, &enumerator) < 0) return null;
    const it = enumerator orelse return null;
    defer it.release();
    var arena = std.heap.ArenaAllocator.init(ts.gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    var layers: std.ArrayList(Layer) = .empty;
    var bounds: dw.Rect = undefined;
    while (true) {
        var more: i32 = 0;
        if (it.method(3, *const fn (*Com, *i32) callconv(.winapi) i32)(it, &more) < 0) return null;
        if (more == 0) break;
        var current: ?*const ColorRun = null;
        if (it.method(4, *const fn (*Com, *?*const ColorRun) callconv(.winapi) i32)(it, &current) < 0) return null;
        const layer = current orelse return null;
        const mask = try native.analyze(&layer.run, layer.x, layer.y, if (native.aliased) 1 else 5, 0, false);
        defer mask.analysis.release();
        const r = mask.bounds;
        if (r.right <= r.left or r.bottom <= r.top) continue;
        if (layers.items.len == 0) bounds = r else {
            bounds.left = @min(bounds.left, r.left);
            bounds.right = @max(bounds.right, r.right);
            bounds.top = @min(bounds.top, r.top);
            bounds.bottom = @max(bounds.bottom, r.bottom);
        }
        if (bounds.right - bounds.left > 4094 or bounds.bottom - bounds.top > 4094) return null;
        const alpha = try alloc.alloc(u8, @intCast((r.right - r.left) * (r.bottom - r.top)));
        const a = mask.analysis;
        if (a.method(4, *const fn (*Com, u32, *const dw.Rect, [*]u8, u32) callconv(.winapi) i32)(a, 0, &r, alpha.ptr, @intCast(alpha.len)) < 0) return null;
        try layers.append(alloc, .{ .bounds = r, .alpha = alpha, .rgba = if (layer.palette == 0xffff) .{ 0, 0, 0, 1 } else layer.rgba });
    }
    if (layers.items.len == 0) return null;
    const w: u32 = @intCast(bounds.right - bounds.left + 2);
    const h: u32 = @intCast(bounds.bottom - bounds.top + 2);
    const bgra = try alloc.alloc(u8, w * h * 4);
    @memset(bgra, 0);
    for (layers.items) |layer| {
        const r = layer.bounds;
        const stride: usize = @intCast(r.right - r.left);
        const start: usize = @intCast(r.left - bounds.left + 1);
        const top: usize = @intCast(r.top - bounds.top + 1);
        for (layer.alpha, 0..) |mask, i| {
            if (mask == 0) continue;
            const dst = bgra[4 * ((top + i / stride) * w + start + i % stride) ..][0..4];
            const alpha = @as(f32, @floatFromInt(mask)) * layer.rgba[3] / 255;
            for (0..4) |ch| {
                const src = if (ch == 3) 1 else layer.rgba[2 - ch];
                dst[ch] = @intFromFloat(@round(std.math.clamp(src * alpha * 255 + @as(f32, @floatFromInt(dst[ch])) * (1 - alpha), 0, 255)));
            }
        }
    }
    // Exhausting this paint's decode budget is temporary. Only cache null
    // for glyphs without color layers, so the next paint can retry packing.
    const entry = ts.images.get(key, .{ .pixels = .{ .bgra = bgra, .width = w, .height = h } }, @max(w, h)) orelse return error.AtlasNotReady;
    return .{ .side = @max(w, h), .sprite = .{
        .uv = entry.uv,
        .x = @as(f32, @floatFromInt(bounds.left - 1)) / ts.scale,
        .y = @as(f32, @floatFromInt(bounds.top - 1)) / ts.scale,
        .w = @as(f32, @floatFromInt(w)) / ts.scale,
        .h = @as(f32, @floatFromInt(h)) / ts.scale,
    } };
}
