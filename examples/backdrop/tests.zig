const std = @import("std");
const testing = std.testing;
const os = @import("builtin").os.tag;
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const Demo = @import("main.zig").Demo;

test "the desktop preview offers common choices and only this platform's materials" {
    var demo: Demo = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&demo, Demo.view), .{ .width = 640, .height = 540 });
    defer t.deinit();
    for ([_]f32{ 640, 440 }) |width| {
        t.resize(width, if (width == 440) 390 else 540);
        t.settle(2);
        try testing.expect(!t.ctx.animating and t.ctx.frame_in == null);
        for ([_][]const u8{ "None", "Auto", "Blur", "Open WebView", "Title bar", "System", "Custom", "Theme", "Light", "Dark" }) |label| {
            const r = t.findText(label) orelse return error.MissingControl;
            try testing.expect(r.x >= 0 and r.x + r.w <= width and r.y >= t.ctx.title_bar_height and r.y + r.h <= t.size.h);
        }
        const first = t.findText("Theme").?;
        const last = t.findText("Tint opacity").?;
        try testing.expectApproxEqAbs(first.y - t.ctx.title_bar_height, t.size.h - last.y - last.h, 1);
    }
    const Choice = struct { label: []const u8, mode: nanoui.Backdrop, host: std.Target.Os.Tag };
    for ([_]Choice{
        .{ .label = "Mica", .mode = .mica, .host = .windows },
        .{ .label = "Acrylic", .mode = .acrylic, .host = .windows },
        .{ .label = "Mica Alt", .mode = .mica_alt, .host = .windows },
        .{ .label = "Vibrancy", .mode = .vibrancy, .host = .macos },
        .{ .label = "Liquid Glass", .mode = .liquid_glass, .host = .macos },
        .{ .label = "Background Effect", .mode = .background_effect, .host = .linux },
    }) |opt| {
        try testing.expectEqual(opt.host == os, t.hasText(opt.label));
        if (opt.host != os) continue;
        try t.clickText(opt.label);
        try testing.expectEqual(opt.mode, demo.backdrop);
        var buf: [32]u8 = undefined;
        const name = t.findText(try std.fmt.bufPrint(&buf, ".{t}", .{opt.mode})) orelse return error.MissingMaterial;
        try testing.expect(name.x + name.w < t.findText("Open WebView").?.x);
    }
}

test "title bar and theme share a separate panel and keep the selected material" {
    var demo: Demo = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&demo, Demo.view), .{ .width = 440, .height = 390 });
    defer t.deinit();
    t.settle(2);
    try testing.expect(t.hasText("Backdrop") and t.ctx.title_bar_height > 0);
    try testing.expect(t.ctx.theme.surface.a < 1 and t.ctx.theme.track.a < 1);
    for (t.ctx.nodes.items) |n| {
        if (n.content != .text or !std.mem.eql(u8, n.content.text.str, "Backdrop")) continue;
        try testing.expectEqual(ui.Color.black, n.content.text.color);
        break;
    } else return error.MissingTitle;
    const web = t.findText("Open WebView").?;
    const bar = t.findText("Title bar").?;
    const theme = t.findText("Theme").?;
    try testing.expect(theme.y < bar.y and web.y - bar.y > bar.y - theme.y);
    try t.clickText("Dark");
    try t.clickText("Blur");
    // The first System belongs to Theme. Click the one beside Custom.
    const custom = t.findText("Custom").?;
    for (t.ctx.nodes.items) |n| {
        if (n.content != .text or !std.mem.eql(u8, n.content.text.str, "System")) continue;
        if (@abs(n.rect.y - custom.y) > 1) continue;
        t.click(n.rect.x + n.rect.w / 2, n.rect.y + n.rect.h / 2);
        break;
    } else return error.MissingTitleBarChoice;
    try testing.expect(!demo.custom and !t.hasText("Backdrop") and t.ctx.title_bar_height == 0);
    try testing.expect(t.ctx.theme.dark and demo.backdrop == .blur);
    try t.clickText("Custom");
    try testing.expect(demo.custom and t.hasText("Backdrop") and t.ctx.title_bar_height > 0);
    try testing.expect(t.ctx.theme.dark and demo.backdrop == .blur);
    try t.clickText("None");
    try testing.expectEqual(@as(f32, 1), t.ctx.theme.surface.a);
}

test "tint and theme survive switching the material off and back on" {
    var demo: Demo = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&demo, Demo.view), .{ .width = 440, .height = 390 });
    defer t.deinit();
    t.settle(2);
    try testing.expectEqual(nanoui.Backdrop.auto, demo.backdrop);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var tree: std.ArrayList(ui.access.Element) = .empty;
    try ui.access.tree(&t.ctx, arena.allocator(), &tree);
    for (tree.items) |el| {
        if (!el.adjustable) continue;
        try testing.expectEqualStrings("Tint opacity", el.label);
        t.ctx.a11yStep(el.id, 1);
        t.frame();
        break;
    } else return error.MissingSlider;
    try testing.expect(t.hasText("30%"));
    try t.clickText("Dark");
    try t.clickText("None");
    try testing.expectEqual(nanoui.Backdrop.none, demo.backdrop);
    try testing.expect(t.hasText("No material"));
    try t.clickText("Blur");
    try testing.expectEqual(nanoui.Backdrop.blur, demo.backdrop);
    try testing.expect(t.hasText("30%") and t.ctx.theme.dark);
    try t.clickText("Auto");
    try t.clickText("Light");
    t.settle(2);
    try testing.expectEqual(nanoui.Backdrop.auto, demo.backdrop);
    try testing.expect(!t.ctx.theme.dark and !t.ctx.animating and t.ctx.frame_in == null);
}
