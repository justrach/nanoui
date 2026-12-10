//! Foreground and background transitions of a mobile app.
const std = @import("std");

pub const State = enum { foreground, background };

pub const Callback = struct {
    ctx: ?*anyopaque = null,
    func: *const fn (?*anyopaque, State) void,
};

pub const Delivery = struct {
    last: ?State = null,

    pub fn report(self: *Delivery, callback: ?Callback, foreground: bool) void {
        const cb = callback orelse return;
        const state: State = if (foreground) .foreground else .background;
        if (self.last == state) return;
        self.last = state;
        cb.func(cb.ctx, state);
    }
};

test "mobile activity reports the first state and each transition once" {
    const Probe = struct {
        events: [3]State = undefined,
        count: usize = 0,

        fn receive(ctx: ?*anyopaque, state: State) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.events[self.count] = state;
            self.count += 1;
        }
    };
    var probe: Probe = .{};
    var delivery: Delivery = .{};
    const callback: Callback = .{ .ctx = &probe, .func = Probe.receive };
    for ([_]bool{ false, false, true, true, false }) |foreground|
        delivery.report(callback, foreground);
    try std.testing.expectEqual(@as(usize, 3), probe.count);
    try std.testing.expectEqualSlices(State, &.{ .background, .foreground, .background }, &probe.events);
}
