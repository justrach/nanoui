//! `ui.registerIcons`: an app's line and SVG icons drawn by `ui.icon` at
//! its size and color, other names falling back to the built-in set, and
//! SF Symbols replaced only when asked.
const std = @import("std");
const testing = std.testing;
const ui = @import("ui.zig");
const Misses = @import("icon_set.zig").Misses;
const sprite = @import("icon_set.zig").sprite;

/// Ink over the whole grid: any pixel of the icon's box shows its color.
const solid = [_]ui.icons.Op{.{ .solid = .{ 0, 0, 24, 24, 0 } }};
const square_svg =
    \\<svg viewBox="0 0 24 24"><rect width="24" height="24" fill="currentColor"/></svg>
;
const app_icons = [_]ui.IconSource{
    .{ .name = "app.box", .art = .{ .ops = &solid } },
    .{ .name = "app.mark", .art = .{ .svg = square_svg } },
    // An SF Symbol's name, and one of nanoui's line icons.
    .{ .name = "star.fill", .art = .{ .ops = &solid } },
};

const red: ui.Color = .hex(0xff0000);
const green: ui.Color = .hex(0x00ff00);

const Icons = struct {
    set: []const ui.IconSource = &app_icons,
    override: bool = false,
    text: ui.Color = .hex(0),
    measured: ui.Size = .{},
    fn view(s: *Icons, c: *ui.Context) void {
        ui.registerIcons(s.set, .{ .override_symbols = s.override });
        s.measured = ui.measureIcon(c, "app.box", 20, .regular);
        s.text = c.theme.text;
        ui.row(c, .{ .padding = .all(10), .gap = 10 });
        defer ui.end(c);
        ui.icon(c, "app.box", .{ .size = 20 });
        ui.icon(c, "app.mark", .{ .size = 20, .color = red });
        ui.icon(c, "plus", .{ .size = 20 });
        ui.icon(c, "star.fill", .{ .size = 20, .color = green });
        ui.icon(c, "app.unknown", .{ .size = 20 });
    }
};

fn iconRects(t: *ui.Tester) [5]ui.Rect {
    var rects: [5]ui.Rect = undefined;
    var k: usize = 0;
    for (t.ctx.nodes.items) |n| if (n.content == .icon) {
        rects[k] = n.rect;
        k += 1;
    };
    std.debug.assert(k == 5);
    return rects;
}

/// The pixel (BGRA) at a point, at the Tester's 2x.
fn at(px: @import("gpu.zig").Pixels, x: f32, y: f32) [4]u8 {
    const i: usize = @intFromFloat(@floor(y * 2));
    const j: usize = @intFromFloat(@floor(x * 2));
    return px.bytes[(i * px.width + j) * 4 ..][0..4].*;
}

fn near(p: [4]u8, c: ui.Color) bool {
    const want = [3]f32{ c.b, c.g, c.r };
    for (want, 0..) |w, i| if (@abs(@as(f32, @floatFromInt(p[i])) - w * 255) > 6) return false;
    return true;
}

fn middle(px: @import("gpu.zig").Pixels, r: ui.Rect) [4]u8 {
    return at(px, r.x + r.w / 2, r.y + r.h / 2);
}

/// Just inside the box's top left corner: the solid square's, not a star's.
fn corner(px: @import("gpu.zig").Pixels, r: ui.Rect) [4]u8 {
    return at(px, r.x + 1.5, r.y + 1.5);
}

test "a registered line icon and SVG icon draw at the icon's size in its color" {
    var s: Icons = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Icons.view), .{ .width = 200, .height = 60 });
    defer t.deinit();
    defer ui.registerIcons(&.{}, .{});
    t.settle(1);
    const rects = iconRects(&t);
    // The 24-unit grid at 20 points, as nanoui's line icons are drawn.
    try testing.expectEqual(@as(f32, 24), rects[0].w);
    try testing.expectEqual(@as(f32, 24), rects[0].h);
    try testing.expectEqual(@as(f32, 24), rects[1].w);
    // `measureIcon` finds the app's icons too.
    try testing.expectEqual(ui.Size{ .w = 24, .h = 24 }, s.measured);
    const px = try t.render(testing.allocator);
    defer px.deinit(testing.allocator);
    try testing.expect(near(middle(px, rects[0]), s.text));
    try testing.expect(near(corner(px, rects[0]), s.text));
    try testing.expect(near(middle(px, rects[1]), red));
    try testing.expect(near(corner(px, rects[1]), red));
}

test "names not registered fall back to the built-in icons, unknown ones to nothing" {
    var s: Icons = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Icons.view), .{ .width = 200, .height = 60 });
    defer t.deinit();
    defer ui.registerIcons(&.{}, .{});
    t.settle(1);
    const rects = iconRects(&t);
    const px = try t.render(testing.allocator);
    defer px.deinit(testing.allocator);
    const ground = at(px, 1, 1);
    // "plus" crosses its middle.
    try testing.expect(!std.mem.eql(u8, &ground, &middle(px, rects[2])));
    // Nothing drawn for an unknown name, in a box of its size.
    try testing.expectEqual(@as(f32, 20), rects[4].w);
    try testing.expectEqualSlices(u8, &ground, &middle(px, rects[4]));
}

test "an app icon replaces an SF Symbol only when asked, nanoui's line icon always" {
    var s: Icons = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Icons.view), .{ .width = 200, .height = 60 });
    defer t.deinit();
    defer ui.registerIcons(&.{}, .{});
    t.settle(1);
    {
        const px = try t.render(testing.allocator);
        defer px.deinit(testing.allocator);
        const star = corner(px, iconRects(&t)[3]);
        // Apple keeps its symbol, a star with no ink in the corner.
        try testing.expectEqual(ui.portable, near(star, green));
    }
    s.override = true;
    t.frame();
    {
        const px = try t.render(testing.allocator);
        defer px.deinit(testing.allocator);
        try testing.expect(near(corner(px, iconRects(&t)[3]), green));
    }
    // Registered no more: the built-in star again, not the square drawn before.
    s.set = &.{};
    t.frame();
    {
        const px = try t.render(testing.allocator);
        defer px.deinit(testing.allocator);
        try testing.expect(!near(corner(px, iconRects(&t)[3]), green));
    }
}

test "an unknown icon is named once, and only so many names are kept" {
    var m: Misses = .{};
    try testing.expect(m.first("nope"));
    try testing.expect(!m.first("nope"));
    try testing.expect(m.first("other"));
    var buf: [8]u8 = undefined;
    for (0..64) |i| _ = m.first(std.fmt.bufPrint(&buf, "n{d}", .{i}) catch unreachable);
    try testing.expect(!m.first("n63"));
    try testing.expect(!m.first("nope"));
}

/// The app's icons copied each frame into new memory, as from a frame arena.
const Rebuilt = struct {
    arena: std.heap.ArenaAllocator,
    fn view(s: *Rebuilt, c: *ui.Context) void {
        _ = s.arena.reset(.free_all);
        const a = s.arena.allocator();
        const pts = a.dupe([2]f32, &.{ .{ 4, 4 }, .{ 20, 20 } }) catch unreachable;
        const ops = a.dupe(ui.icons.Op, &.{.{ .line = pts }}) catch unreachable;
        const doc = a.dupe(u8, square_svg) catch unreachable;
        const set = a.dupe(ui.IconSource, &.{
            .{ .name = "app.line", .art = .{ .ops = ops } },
            .{ .name = "app.mark", .art = .{ .svg = doc } },
        }) catch unreachable;
        ui.registerIcons(set, .{});
        ui.row(c, .{});
        defer ui.end(c);
        ui.icon(c, "app.line", .{ .size = 20 });
        ui.icon(c, "app.mark", .{ .size = 20 });
    }
};

test "a set rebuilt in new memory each frame reuses the icons it drew" {
    var s: Rebuilt = .{ .arena = .init(testing.allocator) };
    defer s.arena.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Rebuilt.view), .{ .width = 100, .height = 40 });
    defer t.deinit();
    defer ui.registerIcons(&.{}, .{});
    t.frame();
    const kept = t.ctx.text.atlas.symbols.count();
    for (0..5) |_| t.frame();
    try testing.expectEqual(kept, t.ctx.text.atlas.symbols.count());
}

/// Icons at no size: the app's, nanoui's (or an SF Symbol) and an unknown one.
const Sizeless = struct {
    fn view(_: *Sizeless, c: *ui.Context) void {
        ui.row(c, .{});
        defer ui.end(c);
        for ([_][]const u8{ "app.box", "app.mark", "plus", "app.unknown" }) |name| ui.icon(c, name, .{ .size = 0 });
    }
};

test "an icon of size 0 draws nothing and takes no room" {
    ui.registerIcons(&app_icons, .{ .override_symbols = true });
    defer ui.registerIcons(&.{}, .{});
    var s: Sizeless = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Sizeless.view), .{ .width = 100, .height = 40 });
    defer t.deinit();
    t.frame();
    var icons: usize = 0;
    for (t.ctx.nodes.items) |n| if (n.content == .icon) {
        icons += 1;
        try testing.expectEqual(@as(f32, 0), n.rect.w);
        try testing.expect(sprite(&t.ctx.text.atlas, n.content.icon.name, 0, 0) == null);
    };
    try testing.expectEqual(@as(usize, 4), icons);
    // The atlas itself, asked past `sprite`.
    try testing.expect(t.ctx.text.atlas.appIcon(1, .{ .ops = &solid }, 0, 0) == null);
}
