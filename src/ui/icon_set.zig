//! Icons an app brings (`ui.registerIcons`), drawn by `ui.icon` by name on
//! every platform: line icons on `icons.zig`'s 24-unit grid, or SVG
//! documents drawn in the icon's one color.
const std = @import("std");
const icons = @import("icons.zig");
const text = @import("text.zig");
const svg = @import("svg.zig");
const Raster = @import("tt/raster.zig").Raster;

/// An icon `ui.icon` draws by `name`.
pub const IconSource = struct {
    name: []const u8,
    art: Art,

    pub const Art = union(enum) {
        /// Line-icon ops on the 24-unit grid, stroked by `ui.icon`'s weight.
        ops: []const icons.Op,
        /// An SVG document, its viewBox fitted to the icon: its shape is
        /// drawn in the icon's color, whatever colors it names.
        svg: []const u8,
    };
};

pub const Options = struct {
    /// On Apple platforms an app icon named as an SF Symbol replaces it;
    /// without this the symbol is drawn there. Elsewhere the app's icon
    /// always replaces nanoui's line icon of that name.
    override_symbols: bool = false,
};

/// Unknown names logged, at most; later ones are not.
const max_logged = 16;

/// Names already logged as unknown, by hash.
pub const Misses = struct {
    logged: [max_logged]u64 = undefined,
    len: u8 = 0,

    /// True the first time `name` is missed, for the first `max_logged` names.
    pub fn first(m: *Misses, name: []const u8) bool {
        const h = std.hash.Wyhash.hash(0, name);
        if (std.mem.findScalar(u64, m.logged[0..m.len], h) != null) return false;
        if (m.len == max_logged) return false;
        m.logged[m.len] = h;
        m.len += 1;
        return true;
    }
};

/// The app's icons (`register`) and the unknown names logged. Like the
/// fonts an app registers, they serve every window.
var registered: []const IconSource = &.{};
var override_symbols = false;
var misses: Misses = .{};

/// Adds icons `ui.icon` draws by name on every platform, ahead of the
/// built-in set, which names not here fall back to (found by a linear
/// search). `set`, its names and its art are borrowed until the next call
/// replaces them, and every window draws from them: register a constant
/// array before the windows. A set made again as it changes must outlive
/// each window's frames, so not from one window's frame arena (`c.alloc()`),
/// which goes when that window closes; give `&.{}` before freeing a set.
pub fn register(set: []const IconSource, opts: Options) void {
    registered = set;
    override_symbols = opts.override_symbols;
    // The runtime library (`rt.zig`) keeps its own copy, and the windows it
    // lays out and paints read that one.
    if (comptime @import("../rt.zig").enabled) {
        const Ext = struct {
            extern fn nanoui_rt_register_icons(set: *const []const IconSource, opts: *const Options) callconv(.c) void;
        };
        Ext.nanoui_rt_register_icons(&set, &opts);
    }
}

fn find(name: []const u8) ?*const IconSource {
    for (registered) |*i| if (std.mem.eql(u8, i.name, name)) return i;
    return null;
}

/// The sprite `ui.icon` draws for `name`, or null for none (named once in
/// a debug log) and at no size (an icon growing from 0).
pub fn sprite(atlas: *text.Atlas, name: []const u8, size: f32, weight: u8) ?text.Sprite {
    if (!(size > 0)) return null;
    if (find(name)) |src| {
        // Where there are no SF Symbols, `symbol` is nanoui's line icon.
        if (!text.portable and !override_symbols)
            if (atlas.symbol(name, size, weight)) |sp| return sp;
        return atlas.appIcon(key(src), src.art, size, weight);
    }
    if (atlas.symbol(name, size, weight)) |sp| return sp;
    if (misses.first(name)) std.log.debug("nanoui: no icon named \"{s}\"", .{name});
    return null;
}

/// What an app icon is cached by in the atlas: its name and art, so a set
/// rebuilt in new memory finds what it drew, and art changed under a name
/// is drawn again. Seeded apart from `symbol`'s keys, which hash the name.
fn key(src: *const IconSource) u64 {
    var h = std.hash.Wyhash.init(0x1c0);
    h.update(src.name);
    switch (src.art) {
        // Each op's kind and numbers: not the op's bytes, which hold
        // where its points are and padding.
        .ops => |ops| for (ops) |op| {
            h.update(&[_]u8{@backingInt(op)});
            switch (op) {
                .line, .loop, .fill, .cut => |pts| h.update(std.mem.sliceAsBytes(pts)),
                inline else => |v| h.update(std.mem.asBytes(&v)),
            }
        },
        .svg => |doc| h.update(doc),
    }
    return h.final();
}

/// An icon's side in pixels at `point_size`: the 24-unit grid a little
/// larger than the text beside it, as SF Symbols are.
pub fn side(point_size: f32, scale: f32) u32 {
    return @intFromFloat(@ceil(point_size * 1.2 * scale));
}

/// `art`'s coverage, `dw` pixels square with `pad` clear on each side,
/// into `out`; ops' strokes by `weight` (0 regular ... 3 bold).
pub fn coverage(gpa: std.mem.Allocator, art: IconSource.Art, dw: u32, pad: u32, weight: u8, out: []u8) !void {
    std.debug.assert(dw > 2 * pad and out.len == dw * dw);
    const inner = dw - 2 * pad;
    switch (art) {
        .ops => |ops| {
            var r = try Raster.init(gpa, dw, dw);
            defer r.deinit(gpa);
            var part = try Raster.init(gpa, dw, dw);
            defer part.deinit(gpa);
            const k = @as(f32, @floatFromInt(inner)) / 24;
            const sw = 1.6 + 0.35 * @as(f32, @floatFromInt(weight));
            icons.draw(&.{ .name = "", .ops = ops }, &r, &part, k, @floatFromInt(pad), sw);
            r.coverage(out);
        },
        .svg => |doc| {
            // Drawn white: each pixel's alpha is its coverage.
            const px = try svg.render(gpa, doc, .{ .width = inner, .height = inner, .current = .{ 1, 1, 1, 1 } });
            defer gpa.free(px);
            @memset(out, 0);
            for (0..inner) |y| for (0..inner) |x| {
                out[(y + pad) * dw + x + pad] = px[(y * inner + x) * 4 + 3];
            };
        },
    }
}
