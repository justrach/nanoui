//! Count gates on the frame path (`Context.work`): what a frame did, counted
//! rather than timed, so a regression fails a test instead of hiding in a
//! benchmark's noise. A scroll the last scene can shift builds, lays out,
//! paints and indexes hits nothing; an idle window with nothing to scroll
//! copies no scene.
const std = @import("std");
const testing = std.testing;
const ui = @import("ui.zig");

const Rows = struct {
    n: usize = 200,
    scroll: bool = true,
    fade: f32 = 0,
    second: bool = false,
    clicked: ?usize = null,

    fn view(s: *Rows, c: *ui.Context) void {
        ui.column(c, .{ .width = .fill, .height = .fill });
        defer ui.end(c);
        if (s.second) {
            ui.scroll(c, .{ .width = .fill, .height = .{ .px = 40 }, .scroll_edge_fade = s.fade });
            for (0..4) |i| {
                ui.keyInt(c, i);
                ui.textf(c, .{}, "Side {d}", .{i});
            }
            ui.end(c);
        }
        const style: ui.Style = .{ .width = .fill, .height = .fill, .gap = 4, .scroll_edge_fade = if (s.second) 0 else s.fade };
        if (s.scroll) ui.scroll(c, style) else ui.column(c, style);
        defer ui.end(c);
        for (0..s.n) |i| {
            ui.keyInt(c, i);
            ui.row(c, .{ .width = .fill, .height = .{ .px = 24 }, .justify = .space_between, .align_items = .center });
            defer ui.end(c);
            ui.textf(c, .{}, "Item {d}", .{i});
            if (ui.button(c, "Go", .{}).clicked) s.clicked = i;
        }
    }
};

fn expectWork(before: ui.WorkCounts, after: ui.WorkCounts, frames: u64, stored: u64, retained: u64) !void {
    try testing.expectEqual(before.builds + frames, after.builds);
    try testing.expectEqual(before.layouts + frames, after.layouts);
    try testing.expectEqual(before.paints + frames, after.paints);
    try testing.expectEqual(before.hit_rebuilds + frames, after.hit_rebuilds);
    try testing.expectEqual(before.scenes_stored + stored, after.scenes_stored);
    try testing.expectEqual(before.retained + retained, after.retained);
}

test "a scroll the last scene can shift builds, lays out, paints and indexes hits nothing" {
    var s: Rows = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Rows.view), .{ .width = 240, .height = 160 });
    defer t.deinit();
    try testing.expect(t.ctx.retain.scroll_scene_ok);
    const before = t.ctx.work;
    for (0..5) |_| {
        t.scroll(100, 80, -20);
        try testing.expect(t.ctx.stats.retained);
    }
    try expectWork(before, t.ctx.work, 0, 0, 5);
    // The hit boxes moved with the scene: a click lands on the row now there.
    const y = t.findText("Item 9").?.y;
    t.click(235, y + 4);
    try testing.expectEqual(@as(?usize, 9), s.clicked);
}

test "an idle window with nothing to scroll copies no scene" {
    var s: Rows = .{ .scroll = false };
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Rows.view), .{ .width = 240, .height = 160 });
    defer t.deinit();
    try testing.expect(!t.ctx.retain.scroll_scene_ok);
    const before = t.ctx.work;
    for (0..3) |_| t.frame();
    try expectWork(before, t.ctx.work, 3, 0, 0);
    try testing.expect(!t.ctx.retain.scroll_scene_ok);
    try testing.expectEqual(@as(usize, 0), t.ctx.retain.scroll_scene.items.len);

    // A scroll box appearing later is stored on its first idle frame.
    s.scroll = true;
    const later = t.ctx.work;
    t.frame();
    try expectWork(later, t.ctx.work, 1, 1, 0);
    try testing.expect(t.ctx.retain.scroll_scene_ok);
    t.scroll(100, 80, -20);
    try testing.expect(t.ctx.stats.retained);
}

test "one scroll box that cannot be shifted keeps the whole window from storing a scene" {
    // Alone, and beside a scroll box that could be shifted: the store is
    // all or nothing, as the scene is one.
    for ([_]bool{ false, true }) |second| {
        var s: Rows = .{ .fade = 12, .second = second };
        var t: ui.Tester = undefined;
        try t.init(testing.allocator, .init(&s, Rows.view), .{ .width = 240, .height = 160 });
        defer t.deinit();
        const before = t.ctx.work;
        t.frame();
        try expectWork(before, t.ctx.work, 1, 0, 0);
        try testing.expect(!t.ctx.retain.scroll_scene_ok);
        t.scroll(100, 120, -20);
        try testing.expect(!t.ctx.stats.retained);
    }
}

test "a shifted scene draws what a rebuilt one would" {
    var a: Rows = .{ .n = 60 };
    var b: Rows = .{ .n = 60 };
    var shifted: ui.Tester = undefined;
    try shifted.init(testing.allocator, .init(&a, Rows.view), .{ .width = 240, .height = 160 });
    defer shifted.deinit();
    var rebuilt: ui.Tester = undefined;
    try rebuilt.init(testing.allocator, .init(&b, Rows.view), .{ .width = 240, .height = 160 });
    defer rebuilt.deinit();

    for (0..3) |_| {
        shifted.scroll(100, 80, -28);
        try testing.expect(shifted.ctx.stats.retained);
        // No stored scene: the same scroll builds the window at the new offset.
        rebuilt.ctx.retain.scroll_scene_ok = false;
        rebuilt.scroll(100, 80, -28);
        try testing.expect(!rebuilt.ctx.stats.retained);
    }
    for ([_][]const u8{ "Item 3", "Item 6", "Item 9" }) |label| {
        try testing.expectEqual(rebuilt.findText(label), shifted.findText(label));
    }
    const want = try rebuilt.render(testing.allocator);
    defer want.deinit(testing.allocator);
    const got = try shifted.render(testing.allocator);
    defer got.deinit(testing.allocator);
    try testing.expectEqualSlices(u8, want.bytes, got.bytes);
}
