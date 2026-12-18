//! The Mac's display link with a spin or a pulse on screen: a later frame
//! asked for meanwhile (a caret's blink) doesn't pause it, or the spinner
//! would stand still until that frame. A hidden window, its pacing asked
//! for directly: a hidden one's frames never reach it.
const std = @import("std");
const testing = std.testing;
const objc = @import("objc.zig");
const ui = @import("ui/ui.zig");
const cf = @import("ui/cf.zig");
const App = @import("app.zig").App;

const Spinner = struct {
    fn view(_: *Spinner, c: *ui.Context) void {
        const d = ui.div(c).w(16).h(16).bg(c.theme.accent);
        c.node(d.index).style.spin = 8;
        d.end();
    }
};

test "a spin keeps the Mac's display link running while a later frame waits" {
    const pool = objc.Pool.push();
    defer pool.pop();
    const app = try testing.allocator.create(App);
    app.* = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .options = .{ .quit_on_last_window_closed = false },
        .nsapp = objc.msg(objc.Object, objc.class("NSApplication"), "sharedApplication", .{}),
        .delegate = objc.msg(objc.Object, objc.class("NSObject"), "new", .{}),
        .flags = .{ .hidden = true },
    };
    defer {
        app.running = false;
        while (app.windows.items.len > 0) app.windows.items[app.windows.items.len - 1].close();
        @import("platform.zig").runFor(0.06);
        @import("ui/surface_wake.zig").sweep();
        app.windows.deinit(app.gpa);
        objc.release(app.delegate);
        app.gpa.destroy(app);
    }
    var p: Spinner = .{};
    const window = try app.newWindow(.{ .title = "spin", .width = 120, .height = 80, .visible = false, .content = .{ .view = .init(&p, Spinner.view) } });
    const s = window.surface.?;
    if (s.display_link == null) return error.SkipZigTest;
    // This test is the link's pace with a live spin. CI's Macs often have
    // Reduce Motion on, which would rest the spinner and skip the rest.
    s.reduce_motion = false;
    s.frame();
    try testing.expect(s.ctx.time_driven == .fast);
    // A caret's blink half a second away.
    const now = cf.CACurrentMediaTime();
    s.ctx.frame_in = 0.5;
    s.frame_in_due = now + 0.5;
    s.updatePacing(now, false);
    try testing.expect(s.paced);
    try testing.expectEqual(@as(f32, 0), s.link_fps);
    // A pulse: 24 frames a second meanwhile.
    s.ctx.time_driven = .slow;
    s.updatePacing(now, false);
    try testing.expect(s.paced);
    try testing.expectApproxEqAbs(@as(f32, 24), s.link_fps, 0.01);
    s.ctx.time_driven = .none;
    s.ctx.frame_in = null;
    s.updatePacing(now, false);
    try testing.expect(!s.paced);
}
