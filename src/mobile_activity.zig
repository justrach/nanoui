//! Foreground and background transitions of a mobile app.
const std = @import("std");

pub const State = enum { foreground, background };
pub const SceneState = enum { foreground_active, foreground_inactive, background };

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

/// Multi-scene foreground/background tracker modeling iOS UIScene activation states.
pub const SceneTracker = struct {
    const Slot = struct { id: usize, state: SceneState };

    slots: [16]?Slot = @splat(null),
    running: bool = false,
    closed: bool = false,
    delivery: Delivery = .{},

    pub fn start(self: *SceneTracker, callback: ?Callback) void {
        if (self.closed) return;
        self.running = true;
        if (self.hasScenes()) self.sync(callback, null);
    }

    pub fn teardown(self: *SceneTracker) void {
        self.running = false;
        self.closed = true;
    }

    pub fn connect(self: *SceneTracker, id: usize, state: SceneState, callback: ?Callback) void {
        self.put(id, state);
        if (state == .background or self.anyForeground(null)) self.sync(callback, null);
    }

    pub fn setState(self: *SceneTracker, id: usize, state: SceneState, callback: ?Callback) void {
        self.put(id, state);
        self.sync(callback, if (state == .background) id else null);
    }

    pub fn activate(self: *SceneTracker, id: usize, callback: ?Callback) void {
        self.setState(id, .foreground_active, callback);
    }

    pub fn background(self: *SceneTracker, leaving_id: ?usize, callback: ?Callback) void {
        if (leaving_id) |id| self.put(id, .background);
        self.sync(callback, leaving_id);
    }

    pub fn disconnect(self: *SceneTracker, id: usize, callback: ?Callback) void {
        for (&self.slots) |*slot| {
            if (slot.*) |entry| if (entry.id == id) {
                slot.* = null;
                break;
            };
        }
        self.sync(callback, id);
    }

    pub fn anyForeground(self: *const SceneTracker, leaving_id: ?usize) bool {
        for (self.slots) |slot| {
            const entry = slot orelse continue;
            if (leaving_id) |id| if (entry.id == id) continue;
            if (entry.state == .foreground_active or entry.state == .foreground_inactive) return true;
        }
        return false;
    }

    fn hasScenes(self: *const SceneTracker) bool {
        for (self.slots) |slot| if (slot != null) return true;
        return false;
    }

    fn sync(self: *SceneTracker, callback: ?Callback, leaving_id: ?usize) void {
        if (!self.running or self.closed) return;
        self.delivery.report(callback, self.anyForeground(leaving_id));
    }

    fn put(self: *SceneTracker, id: usize, state: SceneState) void {
        for (&self.slots) |*slot| {
            if (slot.*) |*entry| if (entry.id == id) {
                entry.state = state;
                return;
            };
        }
        for (&self.slots) |*slot| {
            if (slot.* == null) {
                slot.* = .{ .id = id, .state = state };
                return;
            }
        }
    }
};

const TestProbe = struct {
    events: [8]State = undefined,
    count: usize = 0,

    fn receive(ctx: ?*anyopaque, state: State) void {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        self.events[self.count] = state;
        self.count += 1;
    }

    fn cb(self: *@This()) Callback {
        return .{ .ctx = self, .func = receive };
    }
};

test "mobile activity reports the first state and each transition once" {
    var probe: TestProbe = .{};
    var delivery: Delivery = .{};
    for ([_]bool{ false, false, true, true, false }) |foreground|
        delivery.report(probe.cb(), foreground);
    try std.testing.expectEqual(@as(usize, 3), probe.count);
    try std.testing.expectEqualSlices(State, &.{ .background, .foreground, .background }, probe.events[0..probe.count]);
}

test "scene tracker keeps foreground across multiple active/inactive scenes and blocks post-teardown callbacks" {
    var probe: TestProbe = .{};
    var tracker: SceneTracker = .{};
    const cb = probe.cb();

    tracker.start(cb);
    tracker.connect(1, .foreground_active, cb);
    tracker.connect(2, .foreground_inactive, cb);
    tracker.background(1, cb);
    try std.testing.expectEqual(@as(usize, 1), probe.count);

    tracker.background(2, cb);
    tracker.activate(1, cb);
    try std.testing.expectEqual(@as(usize, 3), probe.count);
    try std.testing.expectEqualSlices(State, &.{ .foreground, .background, .foreground }, probe.events[0..probe.count]);

    // Disconnect one of two foreground scenes: stays foreground; disconnect last: goes background.
    tracker.connect(2, .foreground_active, cb);
    tracker.disconnect(1, cb);
    try std.testing.expectEqual(@as(usize, 3), probe.count);
    tracker.disconnect(2, cb);
    try std.testing.expectEqual(@as(usize, 4), probe.count);
    try std.testing.expectEqual(State.background, probe.events[3]);

    // Teardown suppresses all subsequent callbacks.
    tracker.teardown();
    tracker.activate(1, cb);
    tracker.background(1, cb);
    try std.testing.expectEqual(@as(usize, 4), probe.count);
}

test "scene tracker handles background launch then activation" {
    var probe: TestProbe = .{};
    var tracker: SceneTracker = .{};
    const cb = probe.cb();

    tracker.start(cb);
    tracker.connect(1, .background, cb);
    tracker.background(1, cb);
    tracker.activate(1, cb);
    try std.testing.expectEqual(@as(usize, 2), probe.count);
    try std.testing.expectEqualSlices(State, &.{ .background, .foreground }, probe.events[0..probe.count]);
}
