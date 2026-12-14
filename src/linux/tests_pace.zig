//! `time_driven` frames on a GTK surface: a spinner keeps the tick
//! callback (or a 16 ms timeout while the window is hidden), and a pulse
//! asks again in 1/24 s. Hidden windows, as `tests_window.zig` uses.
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

test "a spinning box keeps asking for frames with nothing else moving" {
    const app = try makeApp(testing.allocator);
    defer app.destroy();
    var p: Spinner = .{};
    const w = try app.newWindow(.{ .title = "spin", .width = 200, .height = 120, .visible = false, .content = .{ .view = .init(&p, Spinner.view) } });
    const s = w.surface.?;
    s.size = .{ .w = 200, .h = 120 };
    s.frame();
    try testing.expect(s.ctx.time_driven == .fast);
    try testing.expect(!s.ctx.animating);
    try testing.expect(s.tick != 0 or s.later != 0);
    const before = p.builds;
    loop.runFor(0.12);
    try testing.expect(p.builds > before);
    try testing.expect(s.tick != 0 or s.later != 0);
}

test "a pulse asks for another frame in 1/24 s" {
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
    try testing.expectEqual(@as(c_uint, 0), s.tick);
    try testing.expect(s.later != 0);
    const before = p.builds;
    loop.runFor(0.12);
    try testing.expect(p.builds > before);
}
