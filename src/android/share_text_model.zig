//! Platform-free state machine for window-owned Android text sharing.
const std = @import("std");

pub const Result = enum { selected, dismissed, failed, owner_closed };
pub const Done = *const fn (?*anyopaque, Result) void;

pub const Completion = struct {
    ctx: ?*anyopaque,
    callback: Done,
    result: Result,

    pub fn call(self: Completion) void {
        self.callback(self.ctx, self.result);
    }
};

pub fn State(comptime Owner: type) type {
    return struct {
        const Self = @This();

        pub const Share = struct {
            owner: Owner,
            serial: u32,
            ctx: ?*anyopaque,
            done: Done,
        };

        pub const Closed = struct {
            serial: u32,
            completion: Completion,
        };

        next_serial: u32 = 0,
        pending: ?Share = null,
        /// Upper bits identify the one request Java may answer. The low two bits
        /// are zero until that request's first result is ready.
        answer: std.atomic.Value(u64) = .init(0),

        pub fn begin(self: *Self, owner: Owner, ctx: ?*anyopaque, done: Done) error{ ShareAlreadyPresented, ShareIdsExhausted }!u32 {
            if (self.pending != null) return error.ShareAlreadyPresented;
            const serial = std.math.add(u32, self.next_serial, 1) catch return error.ShareIdsExhausted;
            self.next_serial = serial;
            self.answer.store(@as(u64, serial) << 2, .release);
            self.pending = .{ .owner = owner, .serial = serial, .ctx = ctx, .done = done };
            return serial;
        }

        pub fn cancelStart(self: *Self) void {
            self.pending = null;
            self.answer.store(0, .release);
        }

        pub fn ownerClosed(self: *Self, owner: Owner) ?Closed {
            const share = self.pending orelse return null;
            if (share.owner != owner) return null;
            self.pending = null;
            self.answer.store(0, .release);
            return .{
                .serial = share.serial,
                .completion = .{ .ctx = share.ctx, .callback = share.done, .result = .owner_closed },
            };
        }

        /// Records Java's first valid answer for `serial`; returns true when callers
        /// should wake the app looper to drain it.
        pub fn answered(self: *Self, serial: i32, status: i32) bool {
            if (status < 0 or status > 2) return false;
            const id: u32 = @bitCast(serial);
            if (id == 0) return false;
            const waiting = @as(u64, id) << 2;
            const ready = waiting | @as(u64, @intCast(status + 1));
            return self.answer.cmpxchgStrong(waiting, ready, .release, .monotonic) == null;
        }

        pub fn takeReady(self: *Self) ?Completion {
            const value = self.answer.load(.acquire);
            const status = value & 3;
            if (status == 0) return null;
            const share = self.pending orelse return null;
            if (share.serial != value >> 2) return null;
            self.answer.store(0, .release);
            self.pending = null;
            const result: Result = switch (status) {
                1 => .dismissed,
                2 => .selected,
                else => .failed,
            };
            return .{ .ctx = share.ctx, .callback = share.done, .result = result };
        }

        pub fn drain(self: *Self) void {
            if (self.takeReady()) |completion| completion.call();
        }

        /// Clears pending share state on Activity retirement while keeping serial
        /// numbers monotonic so late answers from the old Activity are ignored.
        pub fn reset(self: *Self) void {
            self.pending = null;
            self.answer.store(0, .release);
        }
    };
}

const Probe = struct {
    count: usize = 0,
    last: ?Result = null,

    fn onDone(ctx: ?*anyopaque, result: Result) void {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        self.count += 1;
        self.last = result;
    }
};

test "android share text state machine handles outcomes, duplicate answers, stale serials, close, and reset" {
    var state: State(usize) = .{};
    var probe: Probe = .{};

    // Happy paths: dismissed (0), selected (1), failed (2), with duplicate answers ignored.
    const outcomes = [_]struct { raw: i32, expected: Result }{
        .{ .raw = 1, .expected = .selected },
        .{ .raw = 0, .expected = .dismissed },
        .{ .raw = 2, .expected = .failed },
    };
    for (outcomes, 0..) |case, idx| {
        const s = try state.begin(10, &probe, Probe.onDone);
        try std.testing.expectError(error.ShareAlreadyPresented, state.begin(10, &probe, Probe.onDone));
        try std.testing.expect(!state.answered(@bitCast(s), -1));
        try std.testing.expect(!state.answered(@bitCast(s), 3));
        try std.testing.expect(!state.answered(0, case.raw));
        try std.testing.expect(state.answered(@bitCast(s), case.raw));
        try std.testing.expect(!state.answered(@bitCast(s), 0));
        state.drain();
        try std.testing.expectEqual(idx + 1, probe.count);
        try std.testing.expectEqual(case.expected, probe.last.?);
    }

    // Owner close cancels active share and ignores late answer for closed/previous serial.
    const closing = try state.begin(20, &probe, Probe.onDone);
    const other_closed = state.ownerClosed(99);
    try std.testing.expect(other_closed == null);
    const closed = state.ownerClosed(20).?;
    try std.testing.expectEqual(closing, closed.serial);
    try std.testing.expect(!state.answered(@bitCast(closing), 1));
    closed.completion.call();
    try std.testing.expectEqual(Result.owner_closed, probe.last.?);

    // Activity reset drops active share + stale answer while keeping serials unique.
    const before_reset = try state.begin(30, &probe, Probe.onDone);
    try std.testing.expect(state.answered(@bitCast(before_reset), 1));
    state.reset();
    state.drain();
    try std.testing.expectEqual(@as(usize, 4), probe.count);
    const after_reset = try state.begin(30, &probe, Probe.onDone);
    try std.testing.expect(after_reset > before_reset);
    try std.testing.expect(!state.answered(@bitCast(before_reset), 0));
    state.cancelStart();
    try std.testing.expect(state.takeReady() == null);
}
