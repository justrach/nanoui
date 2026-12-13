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

/// A keyboard asked for before the activity is resumed and its window
/// focused does not come up (`showSoftInput` does nothing then), so the
/// request waits until both are true and then runs once. A request for
/// another field replaces it; `drop` forgets it.
pub const KeyboardGate = struct {
    resumed: bool = false,
    focused: bool = false,
    /// The field whose request waits (0: none).
    held: u64 = 0,

    pub fn handle(self: *KeyboardGate, event: Event) void {
        switch (event) {
            .resume_ => self.resumed = true,
            .pause => self.resumed = false,
            .start, .stop, .destroy => {},
        }
    }

    pub fn focus(self: *KeyboardGate, has: bool) void {
        self.focused = has;
    }

    /// Whether `field`'s keyboard may come up now; if not, it waits.
    pub fn request(self: *KeyboardGate, field: u64) bool {
        if (self.ready()) {
            self.held = 0;
            return true;
        }
        self.held = field;
        return false;
    }

    /// A request waits and may run now: the field syncs again.
    pub fn due(self: *const KeyboardGate) bool {
        return self.held != 0 and self.ready();
    }

    fn ready(self: *const KeyboardGate) bool {
        return self.resumed and self.focused;
    }

    /// The field changed or went: its waiting request goes too.
    pub fn drop(self: *KeyboardGate) void {
        self.held = 0;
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

test "android keyboard gate holds a request until resumed and focused, then runs it once" {
    var gate: KeyboardGate = .{};
    try std.testing.expect(!gate.request(7));
    gate.handle(.start);
    gate.handle(.resume_);
    try std.testing.expect(!gate.due());
    gate.focus(true);
    try std.testing.expect(gate.due());
    try std.testing.expect(gate.request(7));
    try std.testing.expect(!gate.due());
}

test "android keyboard gate runs a request at once when resumed and focused" {
    var gate: KeyboardGate = .{};
    gate.focus(true);
    gate.handle(.resume_);
    try std.testing.expect(!gate.due());
    try std.testing.expect(gate.request(7));
    try std.testing.expect(!gate.due());
}

test "android keyboard gate drops a held request when the field changes" {
    var gate: KeyboardGate = .{};
    try std.testing.expect(!gate.request(7));
    gate.drop();
    gate.handle(.resume_);
    gate.focus(true);
    try std.testing.expect(!gate.due());

    // Another field's request replaces the first one's.
    var other: KeyboardGate = .{};
    try std.testing.expect(!other.request(7));
    try std.testing.expect(!other.request(8));
    other.handle(.resume_);
    other.focus(true);
    try std.testing.expect(other.due());
    try std.testing.expectEqual(@as(u64, 8), other.held);
}

test "android keyboard gate does not run a released request again after pause or blur" {
    var gate: KeyboardGate = .{};
    try std.testing.expect(!gate.request(7));
    gate.handle(.resume_);
    gate.focus(true);
    try std.testing.expect(gate.request(7));
    gate.focus(false);
    gate.handle(.pause);
    try std.testing.expect(!gate.due());
    gate.handle(.resume_);
    gate.focus(true);
    try std.testing.expect(!gate.due());
    // A request while paused or blurred waits again.
    gate.handle(.pause);
    try std.testing.expect(!gate.request(7));
}
