//! Icons an app brings (`ui.registerIcons`), drawn by `ui.icon` by name on
//! every platform: line icons on `icons.zig`'s 24-unit grid, or SVG
//! documents drawn in the icon's one color.
const std = @import("std");
const icons = @import("icons.zig");
const text = @import("text.zig");
const svg = @import("svg.zig");
const Raster = @import("tt/raster.zig").Raster;
const Context = @import("context.zig").Context;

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

/// A context's app icons and the unknown names it has logged.
pub const Registry = struct {
    icons: []const IconSource = &.{},
    override_symbols: bool = false,
    logged: [max_logged]u64 = undefined,
    logged_len: u8 = 0,

    pub fn find(r: *const Registry, name: []const u8) ?*const IconSource {
        for (r.icons) |*i| if (std.mem.eql(u8, i.name, name)) return i;
        return null;
    }

    /// True the first time `name` is missed, for the first `max_logged` names.
    pub fn firstMiss(r: *Registry, name: []const u8) bool {
        const h = std.hash.Wyhash.hash(0, name);
        if (std.mem.findScalar(u64, r.logged[0..r.logged_len], h) != null) return false;
        if (r.logged_len == max_logged) return false;
        r.logged[r.logged_len] = h;
        r.logged_len += 1;
        return true;
    }
};

/// Adds icons `ui.icon` draws by name in this context's window on every
/// platform, ahead of the built-in set, which names not here fall back to
/// (found by a linear search). The context borrows `set`, unchanged, until
/// the next call replaces it: a constant array, given each frame or once.
pub fn register(c: *Context, set: []const IconSource, opts: Options) void {
    c.icon_set.icons = set;
    c.icon_set.override_symbols = opts.override_symbols;
}

/// The sprite `ui.icon` draws for `name`, or null for none (named once in
/// a debug log).
pub fn sprite(c: *Context, name: []const u8, size: f32, weight: u8) ?text.Sprite {
    const atlas = &c.text.atlas;
    if (c.icon_set.find(name)) |src| {
        // Where there are no SF Symbols, `symbol` is nanoui's line icon.
        if (!text.portable and !c.icon_set.override_symbols)
            if (atlas.symbol(name, size, weight)) |sp| return sp;
        return atlas.appIcon(key(src), src.art, size, weight);
    }
    if (atlas.symbol(name, size, weight)) |sp| return sp;
    if (c.icon_set.firstMiss(name)) std.log.debug("nanoui: no icon named \"{s}\"", .{name});
    return null;
}

/// What an app icon is cached by in the atlas, which windows share: its
/// name and where its art is, so another set's icon of that name is drawn
/// for itself.
fn key(src: *const IconSource) u64 {
    var h = std.hash.Wyhash.init(0x1c0);
    h.update(src.name);
    const bytes: []const u8 = switch (src.art) {
        .ops => |ops| std.mem.sliceAsBytes(ops),
        .svg => |doc| doc,
    };
    h.update(std.mem.asBytes(&[2]usize{ @intFromPtr(bytes.ptr), bytes.len }));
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
