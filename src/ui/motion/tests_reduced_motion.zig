//! Regressions runnable against main's existing APIs, without catalog helpers.
const std = @import("std");
const ui = @import("../ui.zig");
const motion = @import("motion.zig");
const testing = std.testing;

test "instant retarget cancels a moving channel even at the same destination" {
    var ch: motion.Channel = .at(0);
    ch.retarget(1, .{ .tween = .{ .duration = 0.5 } }, 0, 0);
    ch.sample(0.1);
    try testing.expect(ch.moving and ch.value < 1);
    ch.retarget(1, .instant, 0, 0.1);
    try testing.expectEqual(@as(f64, 1), ch.value);
    try testing.expect(!ch.moving);
}

const Delayed = struct {
    legacy_flag: bool = false,
    last: motion.Frame = .{},
    fn view(s: *Delayed, c: *ui.Context) void {
        c.reduced_motion = !s.legacy_flag;
        c.reduce_motion = s.legacy_flag;
        s.last = motion.frame(c, .{
            .initial = .{ .opacity = 0, .y = 8 },
            .target = .{ .opacity = 1, .y = 0 },
            .delay = 2,
            .transition = .{ .tween = .{ .duration = 0.3 } },
        });
        const box = ui.div(c).size(40, 20).motion(s.last);
        box.end();
    }
};

test "either reduced motion flag skips a declarative entrance delay immediately" {
    for ([_]bool{ false, true }) |legacy| {
        var s: Delayed = .{ .legacy_flag = legacy };
        var t: ui.Tester = undefined;
        try t.init(testing.allocator, .init(&s, Delayed.view), .{});
        defer t.deinit();
        try testing.expectEqual(@as(f32, 1), s.last.opacity);
        try testing.expectEqual(@as(f32, 0), s.last.y);
        try testing.expect(!s.last.animating and !t.ctx.animating);
    }
}

test "reduced motion settles drawer position and opacity mid-flight" {
    const Drawer = struct {
        open: bool = false,
        reduce: bool = false,
        last: motion.Frame = .{},

        fn view(s: *@This(), c: *ui.Context) void {
            c.reduced_motion = s.reduce;
            s.last = motion.frame(c, .{
                .target = .{ .x = if (s.open) 0 else -80, .opacity = if (s.open) 1 else 0 },
                .transition = .{ .tween = .{ .duration = 0.4 } },
            });
            const panel = ui.div(c).size(80, 48).motion(s.last);
            panel.end();
        }
    };
    var drawer: Drawer = .{};
    var tester: ui.Tester = undefined;
    try tester.init(testing.allocator, .init(&drawer, Drawer.view), .{});
    defer tester.deinit();

    drawer.open = true;
    tester.frame();
    tester.advance(0.1);
    try testing.expect(drawer.last.animating);
    try testing.expect(drawer.last.x > -80 and drawer.last.x < 0);
    try testing.expect(drawer.last.opacity > 0 and drawer.last.opacity < 1);

    drawer.reduce = true;
    tester.frame();
    try testing.expectEqual(@as(f32, 0), drawer.last.x);
    try testing.expectEqual(@as(f32, 1), drawer.last.opacity);
    try testing.expect(!drawer.last.animating);

    drawer.reduce = false;
    tester.advance(0.1);
    try testing.expectEqual(@as(f32, 0), drawer.last.x);
    try testing.expectEqual(@as(f32, 1), drawer.last.opacity);
    try testing.expect(!drawer.last.animating);
}

const Fade = struct {
    on: bool = false,
    reduce: bool = false,
    legacy_flag: bool = false,
    value: f32 = 0,
    fn view(s: *Fade, c: *ui.Context) void {
        c.reduced_motion = s.reduce and !s.legacy_flag;
        c.reduce_motion = s.reduce and s.legacy_flag;
        s.value = c.animate(1, 0, if (s.on) 1 else 0, 12);
    }
};

test "either reduced motion flag makes Context.animate its target at once" {
    var eased: Fade = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&eased, Fade.view), .{});
    eased.on = true;
    t.advance(0.05);
    const moving = eased.value > 0 and eased.value < 1 and t.ctx.animating;
    t.deinit();
    try testing.expect(moving);

    for ([_]bool{ false, true }) |legacy| {
        var s: Fade = .{ .reduce = true, .legacy_flag = legacy };
        try t.init(testing.allocator, .init(&s, Fade.view), .{});
        defer t.deinit();
        s.on = true;
        t.advance(0.05);
        try testing.expectEqual(@as(f32, 1), s.value);
        try testing.expect(!t.ctx.animating);
        // Turned off again, the value starts from where it was shown.
        s.reduce = false;
        t.advance(0.05);
        try testing.expectEqual(@as(f32, 1), s.value);
        try testing.expect(!t.ctx.animating);
    }
}
