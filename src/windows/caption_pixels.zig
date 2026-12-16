//! A caption's small premultiplied BGRA bitmap. Use the same line icons
//! and button dimensions as kit.captionButtons, without a second UI tree.
const std = @import("std");
const icons = @import("../ui/icons.zig");
const Raster = @import("../ui/tt/raster.zig").Raster;
const kit = @import("../kit/caption.zig");
const glyph = @import("../kit/caption_glyph.zig");
const Color = @import("../ui/types.zig").Color;
const unit = @import("../ui/raster.zig").unit;

pub const Button = enum { minimize, maximize, close };
pub const width = kit.width;
pub const height = kit.height;

pub fn buttons(maximizable: bool) []const Button {
    return if (maximizable) &.{ .minimize, .maximize, .close } else &.{ .minimize, .close };
}

pub const State = struct {
    button_px: usize,
    height_px: usize,
    zoomed: bool = false,
    maximizable: bool = true,
    hot: ?Button = null,
    down: ?Button = null,

    pub fn stride(s: State) usize {
        return buttons(s.maximizable).len * s.button_px;
    }

    pub fn at(s: State, x: i32, y: i32) ?Button {
        if (x < 0 or y < 0 or y >= s.height_px or x >= s.stride()) return null;
        return buttons(s.maximizable)[@as(usize, @intCast(x)) / s.button_px];
    }
};

const Pixel = [4]u8;

/// Alpha 1 keeps even the clear area around the glyphs hit-testable in
/// a layered window. A completely transparent pixel passes clicks through.
pub fn draw(gpa: std.mem.Allocator, s: State, text: Color) ![]Pixel {
    const stride = s.stride();
    const pixels = try gpa.alloc(Pixel, stride * s.height_px);
    errdefer gpa.free(pixels);
    const scale = @as(f32, @floatFromInt(s.button_px)) / width;
    const side: usize = @intFromFloat(@ceil(24 * scale));
    var raster = try Raster.init(gpa, side, side);
    defer raster.deinit(gpa);
    var part = try Raster.init(gpa, side, side);
    defer part.deinit(gpa);
    const mask = try gpa.alloc(u8, side * side);
    defer gpa.free(mask);

    for (buttons(s.maximizable), 0..) |button, i| {
        const hot = s.hot == button and (s.down == null or s.down == button);
        const pressed = hot and s.down == button;
        const g: glyph.Glyph = switch (button) {
            .minimize => .minimize,
            .maximize => if (s.zoomed) .restore else .maximize,
            .close => .close,
        };
        const colors = g.colors(text, if (hot) 1 else 0, if (pressed) 1 else 0);
        const b = colors.background;
        const bg: Pixel = .{ unit(b.b * b.a), unit(b.g * b.a), unit(b.r * b.a), @max(1, unit(b.a)) };
        const f = colors.foreground;
        const fg: Pixel = .{ unit(f.b), unit(f.g), unit(f.r), 255 };
        const alpha = unit(f.a);
        const left = i * s.button_px;
        for (0..s.height_px) |y| @memset(pixels[y * stride + left ..][0..s.button_px], bg);

        const k = glyph.glyph_points * scale / g.units();
        const off = @as(f32, @floatFromInt(side)) / 2 - 12 * k;
        icons.draw(icons.find(g.icon()).?, &raster, &part, k, off, 1.1 * scale / k);
        raster.coverage(mask);
        const rows = @min(side, s.height_px);
        for (0..rows) |row| {
            const y = row + (s.height_px - rows) / 2;
            const start = y * stride + left + (s.button_px - side) / 2;
            const src = (row + (side - rows) / 2) * side;
            for (pixels[start..][0..side], mask[src..][0..side]) |*p, a| {
                const ink = @as(u32, a) * alpha / 255;
                for (0..4) |j| {
                    p[j] = @intCast((ink * fg[j] + (255 - ink) * bg[j] + 127) / 255);
                }
            }
        }
    }
    return pixels;
}

test "caption overlay covers all buttons, clips short bars and changes the zoom glyph" {
    const gpa = std.testing.allocator;
    var s = State{ .button_px = 69, .height_px = 24, .hot = .close };
    try std.testing.expectEqual(Button.minimize, s.at(68, 0).?);
    try std.testing.expectEqual(Button.maximize, s.at(69, 23).?);
    try std.testing.expectEqual(Button.close, s.at(206, 0).?);
    try std.testing.expect(s.at(-1, 0) == null and s.at(207, 1) == null and s.at(1, 24) == null);
    const pixels = try draw(gpa, s, .black);
    defer gpa.free(pixels);
    try std.testing.expectEqual(Pixel{ 28, 43, 196, 255 }, pixels[138]);
    for (pixels) |p| try std.testing.expect(p[3] != 0 and @max(p[0], p[1], p[2]) <= p[3]);
    s.zoomed = true;
    const restored = try draw(gpa, s, .black);
    defer gpa.free(restored);
    try std.testing.expect(!std.mem.eql(u8, std.mem.sliceAsBytes(pixels), std.mem.sliceAsBytes(restored)));
    s.maximizable = false;
    try std.testing.expectEqual(Button.close, s.at(75, 12).?);
    try std.testing.expect(s.at(138, 12) == null);
    const fixed = try draw(gpa, s, .hex(0x00ff00));
    defer gpa.free(fixed);
    try std.testing.expectEqual(138 * 24, fixed.len);
    var green: u8 = 0;
    for (fixed) |pixel| green = @max(green, pixel[1]);
    try std.testing.expect(green > 128);
    try std.testing.expectEqual(Pixel{ 28, 43, 196, 255 }, fixed[69]);
}
