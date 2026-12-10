//! Platform-free lifecycle notification model for Android's Activity commands.
//! Suppresses bogus initial `.background` reports before `onStart` arrives and
//! handles abrupt replacement or destruction without post-destroy callbacks.
const std = @import("std");
const mobile_activity = @import("../mobile_activity.zig");

pub const Event = enum { start, resume_, pause, stop, destroy };

pub const Model = struct {
    running: bool = false,
    started: bool = false,
    known: bool = false,
    delivery: mobile_activity.Delivery = .{},

    pub fn beginRun(self: *Model, already_started: bool, callback: ?mobile_activity.Callback) void {
        self.running = true;
        if (already_started) {
            self.started = true;
            self.known = true;
            self.delivery.report(callback, true);
        }
    }

    pub fn endRun(self: *Model) void {
        self.running = false;
    }

    pub fn handle(self: *Model, event: Event, callback: ?mobile_activity.Callback) void {
        switch (event) {
            .start, .resume_ => {
                self.started = true;
                self.known = true;
                if (self.running) self.delivery.report(callback, true);
            },
            .pause => {},
            .stop => {
                self.started = false;
                self.known = true;
                if (self.running) self.delivery.report(callback, false);
            },
            .destroy => {
                if (self.running and self.known and self.started) {
                    self.started = false;
                    self.delivery.report(callback, false);
                }
                self.running = false;
            },
        }
    }
};

const TestProbe = struct {
    events: [8]mobile_activity.State = undefined,
    count: usize = 0,

    fn receive(ctx: ?*anyopaque, state: mobile_activity.State) void {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        self.events[self.count] = state;
        self.count += 1;
    }

    fn cb(self: *@This()) mobile_activity.Callback {
        return .{ .ctx = self, .func = receive };
    }
};

test "android lifecycle model suppresses pre-start background and deduplicates pause/resume" {
    var probe: TestProbe = .{};
    var model: Model = .{};
    const cb = probe.cb();

    model.beginRun(false, cb);
    try std.testing.expectEqual(@as(usize, 0), probe.count);

    for ([_]Event{ .start, .resume_, .pause, .stop, .start, .stop, .destroy }) |ev| {
        model.handle(ev, cb);
    }
    try std.testing.expectEqual(@as(usize, 4), probe.count);
    try std.testing.expectEqualSlices(
        mobile_activity.State,
        &.{ .foreground, .background, .foreground, .background },
        probe.events[0..probe.count],
    );
}

test "android lifecycle model handles pre-started run, abrupt replacement, and post-endRun silence" {
    var probe: TestProbe = .{};
    var first: Model = .{};
    const cb = probe.cb();

    first.beginRun(true, cb);
    first.handle(.resume_, cb);
    first.handle(.destroy, cb);
    first.handle(.stop, cb);
    first.endRun();
    first.handle(.start, cb);

    try std.testing.expectEqual(@as(usize, 2), probe.count);
    try std.testing.expectEqualSlices(
        mobile_activity.State,
        &.{ .foreground, .background },
        probe.events[0..probe.count],
    );

    // Replacement Activity gets a fresh lifecycle model and emits its own transitions cleanly.
    var replacement_probe: TestProbe = .{};
    var second: Model = .{};
    const rcb = replacement_probe.cb();
    second.handle(.start, rcb);
    try std.testing.expectEqual(@as(usize, 0), replacement_probe.count);
    second.beginRun(true, rcb);
    second.handle(.stop, rcb);
    try std.testing.expectEqual(@as(usize, 2), replacement_probe.count);
    try std.testing.expectEqualSlices(
        mobile_activity.State,
        &.{ .foreground, .background },
        replacement_probe.events[0..replacement_probe.count],
    );
}
