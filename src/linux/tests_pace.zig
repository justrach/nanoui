//! `time_driven` frames on a GTK surface. Shown, a spinner keeps the tick
//! callback and a pulse asks again in 1/24 s (`next_frame.after`, tested
//! there). Hidden, as these windows are, neither builds anything: the tick
//! callback waits for the window to show, and GTK runs none till then.
const std = @import("std");
const testing = std.testing;
const ui = @import("../ui/ui.zig");
const gtk = @import("gtk.zig");
const App = @import("app.zig").App;
const loop = @import("loop.zig");

fn makeApp(gpa: std.mem.Allocator) !*App {
    if (!gtk.ready()) return error.SkipZigTest;
    const app = try gpa.create(App);
    app.* = .{
        .gpa = gpa,
        .io = testing.io,
        .options = .{ .quit_on_last_window_closed = false },
        .flags = .{ .hidden = true },
        .gui = true,
        .cpu_only = true,
    };
    return app;
}

const Spinner = struct {
    builds: usize = 0,
    fn view(p: *Spinner, c: *ui.Context) void {
        p.builds += 1;
        const d = ui.div(c).w(16).h(16).bg(c.theme.accent);
        c.node(d.index).style.spin = 8;
        d.end();
    }
};

test "a hidden spinning box builds nothing, and is owed a frame when shown" {
    const app = try makeApp(testing.allocator);
    defer app.destroy();
    var p: Spinner = .{};
    const w = try app.newWindow(.{ .title = "spin", .width = 200, .height = 120, .visible = false, .content = .{ .view = .init(&p, Spinner.view) } });
    const s = w.surface.?;
    s.size = .{ .w = 200, .h = 120 };
    s.frame();
    try testing.expect(s.ctx.time_driven == .fast);
    try testing.expect(!s.ctx.animating);
    try testing.expect(s.tick != 0);
    try testing.expectEqual(@as(c_uint, 0), s.later);
    const before = p.builds;
    loop.runFor(0.12);
    try testing.expectEqual(before, p.builds);
    try testing.expect(s.tick != 0);
}

test "a hidden pulse sets no timer, and is owed a frame when shown" {
    const Pulse = struct {
        builds: usize = 0,
        fn view(p: *@This(), c: *ui.Context) void {
            p.builds += 1;
            const d = ui.div(c).w(16).h(16).bg(c.theme.accent);
            c.node(d.index).style.pulse = .{ .period = 1.6, .scale_amp = 0, .alpha_low = 0.45 };
            d.end();
        }
    };
    const app = try makeApp(testing.allocator);
    defer app.destroy();
    var p: Pulse = .{};
    const w = try app.newWindow(.{ .title = "pulse", .width = 200, .height = 120, .visible = false, .content = .{ .view = .init(&p, Pulse.view) } });
    const s = w.surface.?;
    s.size = .{ .w = 200, .h = 120 };
    s.frame();
    try testing.expect(s.ctx.time_driven == .slow);
    try testing.expect(s.tick != 0);
    try testing.expectEqual(@as(c_uint, 0), s.later);
    const before = p.builds;
    loop.runFor(0.12);
    try testing.expectEqual(before, p.builds);
}
