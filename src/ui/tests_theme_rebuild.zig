//! Tests that every build of a frame starts from the window's theme: a
//! view built again in the same frame (a build set `c.changed`) doesn't
//! start from the theme its last build left.
const std = @import("std");
const testing = std.testing;
const ui = @import("ui.zig");

const State = struct {
    /// Asks for the frame to be built again, once.
    again: bool = false,
    /// The shadow's alpha as each build found it, and as the last left it.
    found: [4]f32 = @splat(0),
    builds: usize = 0,
    left: f32 = 0,

    fn view(s: *State, c: *ui.Context) void {
        if (s.builds < s.found.len) s.found[s.builds] = c.theme.shadow.a;
        s.builds += 1;
        c.theme.shadow = c.theme.shadow.alpha(0.5);
        c.theme.border = c.theme.border.mix(c.theme.text, 0.5);
        s.left = c.theme.shadow.a;
        if (s.again) {
            s.again = false;
            c.changed = true;
        }
    }
};

test "a view built again in the same frame starts from the window's theme, not from its last build's" {
    var s: State = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, State.view), .{ .width = 100, .height = 100 });
    defer t.deinit();
    t.frame();
    const given = s.found[0];
    try testing.expect(given > 0);
    const once = s.left;
    const border = t.ctx.theme.border;

    s.builds = 0;
    s.again = true;
    t.frame();
    try testing.expectEqual(@as(u32, 2), t.ctx.stats.passes);
    try testing.expectEqual(@as(usize, 2), s.builds);
    try testing.expectEqual(given, s.found[0]);
    try testing.expectEqual(given, s.found[1]);
    try testing.expectEqual(once, s.left);
    try testing.expectEqual(border, t.ctx.theme.border);
}

test "a frame built once keeps what its build made of the theme until the next frame" {
    var s: State = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, State.view), .{ .width = 100, .height = 100 });
    defer t.deinit();
    t.frame();
    try testing.expectEqual(@as(u32, 1), t.ctx.stats.passes);
    try testing.expectApproxEqAbs(s.found[0] * 0.5, t.ctx.theme.shadow.a, 1e-6);
}
