//! Offscreen rendering must clear with the theme resolved by the view.
const std = @import("std");
const ui = @import("ui.zig");
const testing = std.testing;

const Scene = struct {
    transparent: bool = true,
    fn view(s: *Scene, c: *ui.Context) void {
        c.theme.background = if (s.transparent) .transparent else ui.Color.hex(0x224466);
        // Leave the root unpainted so the renderer's clear is observable.
        c.transparent_root = true;
    }
};

test "offscreen clear follows the view's live theme across transparency changes" {
    var s: Scene = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Scene.view), .{ .width = 8, .height = 8 });
    defer t.deinit();
    for ([_]bool{ true, false, true }) |transparent| {
        s.transparent = transparent;
        t.frame();
        const pixels = try t.render(testing.allocator);
        defer pixels.deinit(testing.allocator);
        try testing.expectEqual(@as(u8, if (transparent) 0 else 255), pixels.bytes[3]);
        if (!transparent) try testing.expectEqualSlices(u8, &.{ 0x66, 0x44, 0x22, 255 }, pixels.bytes[0..4]);
    }
}

const Painted = struct {
    explicit_root: bool = false,

    fn view(s: *Painted, c: *ui.Context) void {
        if (s.explicit_root) c.node(0).style.background = c.theme.background;
        // A view that picks its theme while it builds (an app's own light
        // or dark palette): the root, painted behind everything, follows.
        c.theme.background = ui.Color.hex(0x224466);
    }
};

test "the root is painted with the theme the view leaves" {
    var s: Painted = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Painted.view), .{ .width = 8, .height = 8 });
    defer t.deinit();
    t.frame();
    try testing.expectEqual(ui.Color.hex(0x224466), t.ctx.node(0).style.background.?);
    const pixels = try t.render(testing.allocator);
    defer pixels.deinit(testing.allocator);
    try testing.expectEqualSlices(u8, &.{ 0x66, 0x44, 0x22, 255 }, pixels.bytes[0..4]);
}

test "a root explicitly set to the starting palette keeps its color" {
    var s: Painted = .{ .explicit_root = true };
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Painted.view), .{ .width = 8, .height = 8 });
    defer t.deinit();
    t.frame();
    const pixels = try t.render(testing.allocator);
    defer pixels.deinit(testing.allocator);
    try testing.expectEqualSlices(u8, &.{ 0xf7, 0xf5, 0xf5, 255 }, pixels.bytes[0..4]);
}
