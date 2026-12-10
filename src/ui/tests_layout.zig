//! Unit and Tester tests for flexbox layout (`layout.zig`).
const std = @import("std");
const types = @import("types.zig");
const ctx_mod = @import("context.zig");
const layout = @import("layout.zig");
const ui = @import("ui.zig");

const Context = ctx_mod.Context;

test "row with a growing child" {
    var ts: @import("text.zig").TextSystem = undefined;
    var c = Context.init(std.testing.allocator, &ts);
    defer c.deinit();
    c.size = .{ .w = 300, .h = 100 };
    c.begin();
    _ = c.open(.{ .direction = .row, .width = .fill, .height = .fill, .gap = 10, .padding = .all(10) }, null);
    const a = c.leaf(.{ .width = .{ .px = 50 }, .height = .{ .px = 20 } }, .none, null);
    const b = c.leaf(.{ .grow = 1, .height = .{ .px = 20 } }, .none, null);
    const d = c.leaf(.{ .width = .{ .px = 30 }, .height = .{ .px = 20 } }, .none, null);
    c.end();
    _ = layout.measure(&c, 0, 300);
    layout.arrange(&c, 0, .{ .w = 300, .h = 100 });
    try std.testing.expectEqual(@as(f32, 10), c.node(a).rect.x);
    try std.testing.expectEqual(@as(f32, 70), c.node(b).rect.x);
    try std.testing.expectEqual(@as(f32, 180), c.node(b).rect.w);
    try std.testing.expectEqual(@as(f32, 260), c.node(d).rect.x);
}

test "centered column" {
    var ts: @import("text.zig").TextSystem = undefined;
    var c = Context.init(std.testing.allocator, &ts);
    defer c.deinit();
    c.size = .{ .w = 200, .h = 200 };
    c.begin();
    _ = c.open(.{ .width = .fill, .height = .fill, .align_items = .center, .justify = .center, .gap = 10 }, null);
    const a = c.leaf(.{ .width = .{ .px = 40 }, .height = .{ .px = 40 } }, .none, null);
    const b = c.leaf(.{ .width = .{ .px = 80 }, .height = .{ .px = 40 } }, .none, null);
    c.end();
    _ = layout.measure(&c, 0, 200);
    layout.arrange(&c, 0, .{ .w = 200, .h = 200 });
    try std.testing.expectEqual(@as(f32, 80), c.node(a).rect.x);
    try std.testing.expectEqual(@as(f32, 55), c.node(a).rect.y);
    try std.testing.expectEqual(@as(f32, 60), c.node(b).rect.x);
    try std.testing.expectEqual(@as(f32, 105), c.node(b).rect.y);
}

test "truncate and max_lines share string and width without cache collision" {
    const View = struct {
        label_idx: u32 = 0,
        wrap_idx: u32 = 0,
        fn build(s: *@This(), c: *Context) void {
            ui.column(c, .{ .width = .{ .px = 120 } });
            defer ui.end(c);
            s.label_idx = @intCast(c.nodes.items.len);
            ui.text(c, "First line", .{ .size = 13, .truncate = .ellipsis });
            s.wrap_idx = @intCast(c.nodes.items.len);
            ui.text(c, "First line\nSecond line dropped", .{ .size = 13, .wrap = true, .max_lines = 1 });
        }
    };
    var v: View = .{};
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(&v, View.build), .{});
    defer t.deinit();
    t.frame();
    try std.testing.expectEqualStrings("First line", t.ctx.node(v.label_idx).content.text.str);
    try std.testing.expect(std.mem.endsWith(u8, t.ctx.node(v.wrap_idx).content.text.str, "…"));
}

test "wrapping row arranges each line on the first frame and after resize" {
    const Fixture = struct {
        fn view(_: *@This(), c: *ui.Context) void {
            const row = ui.div(c).row().wFull().gap(8).wrapRows(12);
            for ([_][]const u8{ "One", "Two", "Three" }) |label| {
                const child = ui.div(c).w(55).h(24);
                ui.text(c, label, .{});
                child.end();
            }
            row.end();
            ui.text(c, "After", .{});
        }
    };
    var scene: Fixture = .{};
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&scene, Fixture.view), .{
        .width = 130,
        .height = 160,
        .scale = 1,
    });
    defer tester.deinit();
    const first = tester.findText("One").?;
    const second = tester.findText("Two").?;
    const third = tester.findText("Three").?;
    const after = tester.findText("After").?;
    try std.testing.expectEqual(first.y, second.y);
    try std.testing.expectEqual(first.y + 36, third.y);
    try std.testing.expectEqual(first.x, third.x);
    try std.testing.expectEqual(first.y + 60, after.y);

    tester.resize(220, 160);
    try std.testing.expectEqual(first.y, tester.findText("Three").?.y);
    try std.testing.expectEqual(first.y + 24, tester.findText("After").?.y);
}

test "wrapping row isolates fill and oversized children without changing tab order" {
    const Fixture = struct {
        focused: ?usize = null,
        fn view(s: *@This(), c: *ui.Context) void {
            const row = ui.div(c).row().wFull().gap(8).wrapRows(5);
            defer row.end();
            const sizes: []const types.Length = &.{ .{ .px = 30 }, .fill, .{ .px = 160 }, .{ .px = 30 } };
            for (sizes, [_][]const u8{ "Top", "Fill", "Wide", "Last" }, 0..) |size, label, i| {
                ui.key(c, label);
                const item = c.open(.{ .width = size, .height = .{ .px = 20 } }, null);
                if (c.interact(item, .{ .focusable = true }).focused) s.focused = i;
                ui.text(c, label, .{});
                c.end();
            }
        }
    };
    var scene: Fixture = .{};
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&scene, Fixture.view), .{
        .width = 130,
        .height = 160,
        .scale = 1,
    });
    defer tester.deinit();
    const top = tester.findText("Top").?;
    const labels = [_][]const u8{ "Top", "Fill", "Wide", "Last" };
    for (labels, 0..) |label, i| {
        const rect = tester.findText(label).?;
        try std.testing.expectEqual(top.x, rect.x);
        try std.testing.expectEqual(top.y + 25 * @as(f32, @floatFromInt(i)), rect.y);
        tester.key(.tab);
        try std.testing.expectEqual(@as(?usize, i), scene.focused);
    }
}

test "wrapping row inside a horizontal scroller keeps finite geometry" {
    var ts: @import("text.zig").TextSystem = undefined;
    var c = Context.init(std.testing.allocator, &ts);
    defer c.deinit();
    c.size = .{ .w = 300, .h = 100 };
    c.begin();
    _ = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = 80 }, .scroll_x = true }, null);
    _ = c.open(.{ .direction = .row, .wrap_rows = 5 }, null);
    const fill = c.leaf(.{ .width = .fill, .height = .{ .px = 10 } }, .none, null);
    _ = c.leaf(.{ .width = .{ .px = 50 }, .height = .{ .px = 10 } }, .none, null);
    c.end();
    const after = c.leaf(.{ .width = .{ .px = 50 }, .height = .{ .px = 10 } }, .none, null);
    c.end();
    _ = layout.measure(&c, 0, 300);
    layout.arrange(&c, 0, .{ .w = 300, .h = 100 });
    try std.testing.expect(std.math.isFinite(c.node(fill).rect.w));
    try std.testing.expect(std.math.isFinite(c.node(after).rect.x));
}

test "wrapping row measures height at its clamped fixed width" {
    var ts: @import("text.zig").TextSystem = undefined;
    var c = Context.init(std.testing.allocator, &ts);
    defer c.deinit();
    c.size = .{ .w = 130, .h = 100 };
    c.begin();
    const row = c.open(.{ .direction = .row, .width = .{ .px = 50 }, .min_width = 100, .wrap_rows = 5 }, null);
    const first = c.leaf(.{ .width = .{ .px = 40 }, .height = .{ .px = 20 } }, .none, null);
    const second = c.leaf(.{ .width = .{ .px = 40 }, .height = .{ .px = 20 } }, .none, null);
    c.end();
    const after = c.leaf(.{ .width = .{ .px = 50 }, .height = .{ .px = 10 } }, .none, null);
    _ = layout.measure(&c, 0, 130);
    layout.arrange(&c, 0, .{ .w = 130, .h = 100 });
    try std.testing.expectEqual(@as(f32, 100), c.node(row).rect.w);
    try std.testing.expectEqual(c.node(first).rect.y, c.node(second).rect.y);
    try std.testing.expectEqual(@as(f32, 20), c.node(after).rect.y);
}

test "wrapping row paints a scrollbar for the tallest item on its last line" {
    const Scene = struct {
        id: u64 = 0,
        fn view(s: *@This(), c: *ui.Context) void {
            const row = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = 50 }, .scroll = true, .scroll_bar = true, .clip = true, .wrap_rows = 5 }, "wrapping");
            s.id = c.node(row).id;
            _ = c.leaf(.{ .width = .{ .px = 30 }, .height = .{ .px = 90 } }, .none, null);
            _ = c.leaf(.{ .width = .{ .px = 30 }, .height = .{ .px = 20 } }, .none, null);
            c.end();
        }
    };
    var scene: Scene = .{};
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&scene, Scene.view), .{ .width = 130, .height = 100, .scale = 1 });
    defer tester.deinit();
    try std.testing.expectEqual(@as(?f32, 40), tester.ctx.scroll_max.get(scene.id));
    try std.testing.expect(tester.ctx.scrollbars.contains(scene.id));
    tester.drag(126, 6, 126, 60);
    try std.testing.expectEqual(@as(?f32, 40), tester.ctx.scroll.get(scene.id));
}

test "wrapping row recomputes its height when a fixed basis grows" {
    for ([_]?f32{ null, 5 }) |wrap_rows| {
        var ts: @import("text.zig").TextSystem = undefined;
        var c = Context.init(std.testing.allocator, &ts);
        defer c.deinit();
        c.size = .{ .w = 130, .h = 100 };
        c.begin();
        _ = c.open(.{ .direction = .row, .width = .fill, .wrap_rows = wrap_rows }, null);
        const row = c.open(.{ .direction = .row, .width = .{ .px = 50 }, .grow = 1, .wrap_rows = 5 }, null);
        _ = c.leaf(.{ .width = .{ .px = 40 }, .height = .{ .px = 20 } }, .none, null);
        _ = c.leaf(.{ .width = .{ .px = 40 }, .height = .{ .px = 20 } }, .none, null);
        c.end();
        c.end();
        const after = c.leaf(.{ .width = .{ .px = 50 }, .height = .{ .px = 10 } }, .none, null);
        _ = layout.measure(&c, 0, 130);
        layout.arrange(&c, 0, .{ .w = 130, .h = 100 });
        try std.testing.expectEqual(@as(f32, 130), c.node(row).rect.w);
        try std.testing.expectEqual(@as(f32, 20), c.node(after).rect.y);
    }
}

test "fill child respects min_width in a constrained row (free <= 0)" {
    var ts: @import("text.zig").TextSystem = undefined;
    var c = Context.init(std.testing.allocator, &ts);
    defer c.deinit();
    c.size = .{ .w = 140, .h = 100 };
    c.begin();
    _ = c.open(.{ .direction = .row, .width = .fill, .height = .fill, .gap = 10 }, null);
    const fill = c.leaf(.{ .width = .fill, .min_width = 60, .height = .{ .px = 20 } }, .none, null);
    const sibling = c.leaf(.{ .width = .{ .px = 140 }, .height = .{ .px = 20 } }, .none, null);
    c.end();
    _ = layout.measure(&c, 0, 140);
    layout.arrange(&c, 0, .{ .w = 140, .h = 100 });
    try std.testing.expectEqual(@as(f32, 60), c.node(fill).rect.w);
    try std.testing.expectEqual(@as(f32, 70), c.node(sibling).rect.x);
}

test "trailing Cancel and Remove buttons keep equal heights and unstretched widths in constrained wrapping rows" {
    const Actions = struct {
        cancel: ?ui.Rect = null,
        remove: ?ui.Rect = null,
        row_idx: u32 = 0,

        fn view(a: *@This(), c: *ui.Context) void {
            const row = ui.div(c).row().wFull().justifyEnd().gap(8).wrapRows(8).p(8);
            a.row_idx = row.index;
            defer row.end();
            a.cancel = ui.button(c, "Cancel", .{}).rect;
            a.remove = ui.button(c, "Remove", .{ .variant = .primary }).rect;
        }
    };
    var wide: Actions = .{};
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(&wide, Actions.view), .{ .width = 360, .height = 160, .scale = 1 });
    defer t.deinit();
    t.frame();
    const wide_row = t.ctx.node(wide.row_idx).rect;
    const wc = wide.cancel.?;
    const wr = wide.remove.?;
    try std.testing.expectApproxEqAbs(wc.h, wr.h, 0.01);
    try std.testing.expectApproxEqAbs(wc.y, wr.y, 0.01);
    try std.testing.expectApproxEqAbs(wide_row.x + wide_row.w - 8, wr.x + wr.w, 0.01);

    var tight: Actions = .{};
    var t2: ui.Tester = undefined;
    try t2.init(std.testing.allocator, .init(&tight, Actions.view), .{ .width = 140, .height = 200, .scale = 1 });
    defer t2.deinit();
    t2.frame();
    const tight_row = t2.ctx.node(tight.row_idx).rect;
    const tc = tight.cancel.?;
    const tr = tight.remove.?;
    try std.testing.expect(tc.w + 8 + tr.w > tight_row.w - 16);
    try std.testing.expectApproxEqAbs(wc.w, tc.w, 0.01);
    try std.testing.expectApproxEqAbs(wr.w, tr.w, 0.01);
    try std.testing.expectApproxEqAbs(wc.h, tc.h, 0.01);
    try std.testing.expectApproxEqAbs(wr.h, tr.h, 0.01);
    try std.testing.expect(tr.y > tc.y);
    try std.testing.expectApproxEqAbs(tight_row.x + tight_row.w - 8, tc.x + tc.w, 0.01);
    try std.testing.expectApproxEqAbs(tight_row.x + tight_row.w - 8, tr.x + tr.w, 0.01);
}
