//! The last appearance queued for the current Android window.
const testing = @import("std").testing;

pub const Appearance = struct {
    light_background: ?bool = null,

    pub fn update(self: *Appearance, light_background: bool, queue: fn (bool) bool) void {
        if (self.light_background == light_background) return;
        if (queue(light_background)) self.light_background = light_background;
    }

    pub fn reset(self: *Appearance) void {
        self.light_background = null;
    }
};

test "Android bars retry a missed request and reapply the same theme to a new window" {
    const Queue = struct {
        var calls: usize = 0;
        var accept: bool = false;

        fn send(light_background: bool) bool {
            testing.expect(light_background) catch unreachable;
            calls += 1;
            return accept;
        }
    };
    var appearance: Appearance = .{};
    appearance.update(true, Queue.send);
    Queue.accept = true;
    appearance.update(true, Queue.send);
    appearance.update(true, Queue.send);
    try testing.expectEqual(@as(usize, 2), Queue.calls);
    appearance.reset();
    appearance.update(true, Queue.send);
    try testing.expectEqual(@as(usize, 3), Queue.calls);
}
