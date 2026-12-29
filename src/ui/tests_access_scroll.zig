//! What a screen reader asks of scroll boxes: a page on in a direction
//! (`Context.a11yScroll`) and an element scrolled into view
//! (`Context.reveal`), from the last frame's layout.
const std = @import("std");
const testing = std.testing;
const ui = @import("ui.zig");

const Scene = struct {
    box: u64 = 0,
    strip: u64 = 0,
    rows: [40]u64 = @splat(0),
    tiles: [10]u64 = @splat(0),
    inner: u64 = 0,
    deep: [12]u64 = @splat(0),

    fn view(s: *Scene, c: *ui.Context) void {
        _ = c.open(.{ .width = .fill, .height = .fill, .direction = .column }, "page");
        defer c.end();
        s.box = ui.scrollBox(c, .{ .width = .fill, .height = .{ .px = 200 } }, "thread");
        for (&s.rows, 0..) |*row, i| {
            row.* = c.node(c.open(.{ .width = .fill, .height = .{ .px = 20 } }, c.print("row{d}", .{i}))).id;
            c.end();
        }
        ui.end(c);
        // Padded: it scrolls to its content's end inside the padding.
        s.strip = c.node(c.open(.{ .width = .{ .px = 220 }, .height = .{ .px = 50 }, .padding = .{ .left = 10, .right = 10 }, .scroll_x = true, .direction = .row }, "strip")).id;
        for (&s.tiles, 0..) |*tile, i| {
            tile.* = c.node(c.open(.{ .width = .{ .px = 100 }, .height = .{ .px = 50 } }, c.print("tile{d}", .{i}))).id;
            c.end();
        }
        c.end();
    }

    fn nested(s: *Scene, c: *ui.Context) void {
        _ = c.open(.{ .width = .fill, .height = .fill, .direction = .column }, "page");
        defer c.end();
        s.box = ui.scrollBox(c, .{ .width = .fill, .height = .{ .px = 200 } }, "outer");
        for (s.rows[0..20], 0..) |*row, i| {
            row.* = c.node(c.open(.{ .width = .fill, .height = .{ .px = 20 } }, c.print("row{d}", .{i}))).id;
            c.end();
        }
        s.inner = ui.scrollBox(c, .{ .width = .fill, .height = .{ .px = 100 } }, "inner");
        for (&s.deep, 0..) |*row, i| {
            row.* = c.node(c.open(.{ .width = .fill, .height = .{ .px = 20 } }, c.print("deep{d}", .{i}))).id;
            c.end();
        }
        ui.end(c);
        ui.end(c);
    }

    fn crossed(s: *Scene, c: *ui.Context) void {
        s.box = ui.scrollBox(c, .{ .width = .fill, .height = .{ .px = 200 } }, "column");
        for (s.rows[0..20], 0..) |*row, i| {
            row.* = c.node(c.open(.{ .width = .fill, .height = .{ .px = 20 } }, c.print("row{d}", .{i}))).id;
            c.end();
        }
        s.strip = c.node(c.open(.{ .width = .{ .px = 200 }, .height = .{ .px = 50 }, .scroll_x = true, .direction = .row }, "strip")).id;
        for (&s.tiles, 0..) |*tile, i| {
            tile.* = c.node(c.open(.{ .width = .{ .px = 100 }, .height = .{ .px = 50 } }, c.print("tile{d}", .{i}))).id;
            c.end();
        }
        c.end();
        ui.end(c);
    }
    fn tall(s: *Scene, c: *ui.Context) void {
        s.box = ui.scrollBox(c, .{ .width = .fill, .height = .{ .px = 200 } }, "outer");
        for (s.rows[0..20], 0..) |*row, i| {
            row.* = c.node(c.open(.{ .width = .fill, .height = .{ .px = 20 } }, c.print("row{d}", .{i}))).id;
            c.end();
        }
        s.inner = ui.scrollBox(c, .{ .width = .fill, .height = .{ .px = 100 } }, "inner");
        s.deep[0] = c.node(c.open(.{ .width = .fill, .height = .{ .px = 300 } }, "tall")).id;
        c.end();
        ui.end(c);
        for (s.rows[20..30], 20..) |*row, i| {
            row.* = c.node(c.open(.{ .width = .fill, .height = .{ .px = 20 } }, c.print("row{d}", .{i}))).id;
            c.end();
        }
        ui.end(c);
    }
    fn following(s: *Scene, c: *ui.Context) void {
        s.box = ui.scrollBox(c, .{ .width = .fill, .height = .{ .px = 200 }, .follow_end = true }, "log");
        for (&s.rows, 0..) |*row, i| {
            row.* = c.node(c.open(.{ .width = .fill, .height = .{ .px = 20 } }, c.print("row{d}", .{i}))).id;
            c.end();
        }
        ui.end(c);
    }
};

fn start(s: *Scene, t: *ui.Tester) !void {
    try startWith(s, t, Scene.view);
}

fn startWith(s: *Scene, t: *ui.Tester, comptime view: fn (*Scene, *ui.Context) void) !void {
    try t.init(testing.allocator, .init(s, view), .{ .width = 300, .height = 400, .scale = 1 });
    t.settle(0.1);
}

test "access scroll: a page down and up moves by the box less an overlap, and stops at the ends" {
    var s: Scene = .{};
    var t: ui.Tester = undefined;
    try start(&s, &t);
    defer t.deinit();
    // 40 rows of 20 in 200: 600 to scroll, 175 a page.
    try testing.expect(!t.ctx.a11yScroll(s.box, .up));
    try testing.expect(t.ctx.a11yScroll(s.box, .down));
    t.frame();
    try testing.expectEqual(@as(f32, 175), ui.scrollOffset(&t.ctx, s.box, .y));
    for (0..3) |_| {
        _ = t.ctx.a11yScroll(s.box, .down);
        t.frame();
    }
    try testing.expectEqual(@as(f32, 600), ui.scrollOffset(&t.ctx, s.box, .y));
    try testing.expect(!t.ctx.a11yScroll(s.box, .down));
    try testing.expect(t.ctx.a11yScroll(s.box, .up));
    t.frame();
    try testing.expectEqual(@as(f32, 425), ui.scrollOffset(&t.ctx, s.box, .y));
    // A box that does not scroll that way, and one that is not there.
    try testing.expect(!t.ctx.a11yScroll(s.box, .right));
    try testing.expect(!t.ctx.a11yScroll(s.rows[0], .down));
    try testing.expect(!t.ctx.a11yScroll(12345, .down));
}

test "access scroll: a horizontal strip pages right and left within its content" {
    var s: Scene = .{};
    var t: ui.Tester = undefined;
    try start(&s, &t);
    defer t.deinit();
    // 10 tiles of 100 in 200 between the padding: 800 to scroll.
    try testing.expect(!t.ctx.a11yScroll(s.strip, .left));
    try testing.expect(!t.ctx.a11yScroll(s.strip, .down));
    try testing.expect(t.ctx.a11yScroll(s.strip, .right));
    t.frame();
    try testing.expectEqual(@as(f32, 175), ui.scrollOffset(&t.ctx, s.strip, .x));
    for (0..5) |_| {
        _ = t.ctx.a11yScroll(s.strip, .right);
        t.frame();
    }
    try testing.expectEqual(@as(f32, 800), ui.scrollOffset(&t.ctx, s.strip, .x));
    try testing.expect(!t.ctx.a11yScroll(s.strip, .right));
}

test "access scroll: showing an element scrolls the boxes around it just enough" {
    var s: Scene = .{};
    var t: ui.Tester = undefined;
    try start(&s, &t);
    defer t.deinit();
    // In view already: nothing moves.
    try testing.expect(!t.ctx.reveal(s.rows[2]));
    try testing.expect(t.ctx.reveal(s.rows[30]));
    t.frame();
    // Just enough: the row's bottom (620) and the margin (8) at the box's end (200).
    try testing.expectEqual(@as(f32, 428), ui.scrollOffset(&t.ctx, s.box, .y));
    const row = t.ctx.rects.get(s.rows[30]) orelse return error.NoRow;
    const box = t.ctx.rects.get(s.box) orelse return error.NoBox;
    try testing.expect(row.y >= box.y and row.y + row.h <= box.y + box.h);
    try testing.expect(!t.ctx.reveal(s.rows[30]));
    try testing.expect(t.ctx.reveal(s.rows[0]));
    t.frame();
    try testing.expectEqual(@as(f32, 0), ui.scrollOffset(&t.ctx, s.box, .y));
    try testing.expect(t.ctx.reveal(s.tiles[9]));
    t.frame();
    try testing.expectEqual(@as(f32, 798), ui.scrollOffset(&t.ctx, s.strip, .x));
    const tile = t.ctx.rects.get(s.tiles[9]) orelse return error.NoTile;
    const strip = t.ctx.rects.get(s.strip) orelse return error.NoStrip;
    try testing.expect(tile.x >= strip.x and tile.x + tile.w <= strip.x + strip.w);
    try testing.expect(!t.ctx.reveal(12345));
    // The last row wants 608, past the end: as far as the box goes.
    try testing.expect(t.ctx.reveal(s.rows[39]));
    t.frame();
    try testing.expectEqual(@as(f32, 600), ui.scrollOffset(&t.ctx, s.box, .y));
}

test "access scroll: a page up stops a following box following its end" {
    var s: Scene = .{};
    var t: ui.Tester = undefined;
    try startWith(&s, &t, Scene.following);
    defer t.deinit();
    try testing.expectEqual(@as(f32, 600), ui.scrollOffset(&t.ctx, s.box, .y));
    try testing.expect(t.ctx.a11yScroll(s.box, .up));
    t.frame();
    try testing.expectEqual(@as(f32, 425), ui.scrollOffset(&t.ctx, s.box, .y));
    t.frame();
    try testing.expectEqual(@as(f32, 425), ui.scrollOffset(&t.ctx, s.box, .y));
}

test "access scroll: revealing a row in a box inside a box scrolls both" {
    var s: Scene = .{};
    var t: ui.Tester = undefined;
    try startWith(&s, &t, Scene.nested);
    defer t.deinit();
    try testing.expect(t.ctx.reveal(s.deep[11]));
    t.frame();
    const row = t.ctx.rects.get(s.deep[11]) orelse return error.NoRow;
    for ([_]u64{ s.inner, s.box }) |id| {
        const box = t.ctx.rects.get(id) orelse return error.NoBox;
        try testing.expect(row.y >= box.y and row.y + row.h <= box.y + box.h);
    }
    try testing.expect(!t.ctx.reveal(s.deep[11]));
}

test "access scroll: revealing a tile below the fold at a strip's end moves across and down" {
    var s: Scene = .{};
    var t: ui.Tester = undefined;
    try startWith(&s, &t, Scene.crossed);
    defer t.deinit();
    try testing.expect(t.ctx.reveal(s.tiles[9]));
    t.frame();
    try testing.expect(ui.scrollOffset(&t.ctx, s.box, .y) > 0);
    try testing.expect(ui.scrollOffset(&t.ctx, s.strip, .x) > 0);
    const tile = t.ctx.rects.get(s.tiles[9]) orelse return error.NoTile;
    for ([_]u64{ s.strip, s.box }) |id| {
        const box = t.ctx.rects.get(id) orelse return error.NoBox;
        try testing.expect(tile.x >= box.x and tile.x + tile.w <= box.x + box.w);
        try testing.expect(tile.y >= box.y and tile.y + tile.h <= box.y + box.h);
    }
}

test "access scroll: an element taller than its box brings that box into view, not past it" {
    var s: Scene = .{};
    var t: ui.Tester = undefined;
    try startWith(&s, &t, Scene.tall);
    defer t.deinit();
    try testing.expect(t.ctx.reveal(s.deep[0]));
    t.frame();
    // The inner box shows only its 100 points: the outer box stops with its
    // bottom (400 + 100) and the margin (8) at the view's end (200).
    try testing.expectEqual(@as(f32, 308), ui.scrollOffset(&t.ctx, s.box, .y));
}
