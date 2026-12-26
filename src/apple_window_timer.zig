//! One-shot callbacks owned by a macOS or iOS window. Each timer uses a
//! main-queue GCD timer source so cancellation tears down the native timer
//! immediately without retaining app state.
const std = @import("std");
const builtin = @import("builtin");
const objc = @import("objc.zig");

const Callback = *const fn (?*anyopaque) callconv(.c) void;
const Pending = struct {
    owner: *anyopaque,
    source: objc.dispatch_source_t,
    ctx: ?*anyopaque,
    func: Callback,
};
const State = struct {
    pending: std.AutoArrayHashMapUnmanaged(usize, Pending) = .empty,
    next_id: usize = 1,
};
/// An app sets a timer, and the runtime library cancels it as the window
/// closes: one table for both, in memory either may free.
const state = @import("rt_state.zig").Shared(State, "window_timers", .{}).get;
const allocator = std.heap.c_allocator;

pub const Timer = struct {
    id: usize,

    /// On the main thread. False if the timer was already taken or cancelled.
    pub fn cancel(timer: Timer) bool {
        if (!objc.isMainThread()) return false;
        const entry = state().pending.fetchSwapRemove(timer.id) orelse return false;
        dispose(entry.value.source);
        clearIfEmpty();
        return true;
    }
};

/// On the main thread. The context is borrowed until delivery, cancellation
/// or window close. Hiding a window leaves its timers scheduled.
pub fn after(window: anytype, ms: u64, ctx: ?*anyopaque, func: Callback) !Timer {
    if (!objc.isMainThread()) return error.WrongThread;
    if (window.closed) return error.WindowClosed;
    if (ms > std.math.maxInt(i64) / std.time.ns_per_ms) return error.DelayTooLong;

    const timers = state();
    const id = timers.next_id;
    if (id == 0) return error.TimerIdsExhausted;
    const source = objc.dispatchSourceTimerCreate(objc.mainQueue()) orelse return error.TimerFailed;
    errdefer {
        // Releasing a newly created, suspended dispatch source aborts GCD.
        objc.dispatchSourceCancel(source);
        objc.dispatchResume(@ptrCast(source));
        objc.dispatch_release(@ptrCast(source));
    }
    objc.dispatchSetContext(@ptrCast(source), @ptrFromInt(id));
    objc.dispatchSourceSetEventHandler(source, deliver);
    const start = if (ms == 0) objc.DISPATCH_TIME_NOW else objc.dispatchTime(objc.DISPATCH_TIME_NOW, @intCast(ms * std.time.ns_per_ms));
    objc.dispatchSourceSetTimer(source, start, objc.DISPATCH_TIME_FOREVER, 0);

    try timers.pending.put(allocator, id, .{ .owner = window, .source = source, .ctx = ctx, .func = func });
    timers.next_id +%= 1;
    objc.dispatchResume(@ptrCast(source));
    return .{ .id = id };
}

pub fn close(owner: *anyopaque) void {
    const pending = &state().pending;
    var i: usize = 0;
    while (i < pending.count()) {
        if (pending.values()[i].owner == owner) {
            const source = pending.values()[i].source;
            pending.swapRemoveAt(i);
            dispose(source);
        } else {
            i += 1;
        }
    }
    clearIfEmpty();
}

fn dispose(source: objc.dispatch_source_t) void {
    objc.dispatchSourceCancel(source);
    objc.dispatch_release(@ptrCast(source));
}

fn clearIfEmpty() void {
    const pending = &state().pending;
    if (pending.count() != 0) return;
    pending.deinit(allocator);
    pending.* = .empty;
}

fn deliver(id: ?*anyopaque) callconv(.c) void {
    const entry = state().pending.fetchSwapRemove(@intFromPtr(id)) orelse return;
    dispose(entry.value.source);
    clearIfEmpty();
    entry.value.func(entry.value.ctx);
}

test "apple GCD window timers cancel immediately, replace cleanly, and validate owner/thread/bounds" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const testing = std.testing;
    const Owner = struct { closed: bool = false };
    const Probe = struct {
        done: std.atomic.Value(bool) = .init(false),
        calls: usize = 0,
        last_tag: usize = 0,
        running: ?Timer = null,

        fn runA(ctx: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            self.last_tag = 1;
            self.done.store(true, .release);
            @import("platform.zig").wakeMain();
        }

        fn runB(ctx: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            self.last_tag = 2;
            if (self.running) |t| std.debug.assert(!t.cancel());
            self.done.store(true, .release);
            @import("platform.zig").wakeMain();
        }
    };

    var keep: Owner = .{};
    var owned: Owner = .{};
    defer close(&keep);
    defer close(&owned);
    var probe: Probe = .{};

    try testing.expectError(error.DelayTooLong, after(&keep, std.math.maxInt(u64), &probe, Probe.runA));

    // Long-delay timer cancels immediately and empties pending map.
    const long_t = try after(&keep, 60_000, &probe, Probe.runA);
    try testing.expectEqual(@as(usize, 1), state().pending.count());
    try testing.expect(long_t.cancel());
    try testing.expect(!long_t.cancel());
    try testing.expectEqual(@as(usize, 0), state().pending.count());

    // Off-thread after/cancel are rejected without touching the map.
    const off_t = try after(&keep, 60_000, &probe, Probe.runA);
    const OffThread = struct {
        owner: *Owner,
        timer: Timer,
        after_wrong: bool = false,
        cancel_rejected: bool = false,

        fn run(st: *@This()) void {
            st.after_wrong = if (after(st.owner, 10, null, Probe.runA)) |_| false else |err| err == error.WrongThread;
            st.cancel_rejected = !st.timer.cancel();
        }
    };
    var off: OffThread = .{ .owner = &keep, .timer = off_t };
    const thread = try std.Thread.spawn(.{}, OffThread.run, .{&off});
    thread.join();
    try testing.expect(off.after_wrong);
    try testing.expect(off.cancel_rejected);
    try testing.expect(off_t.cancel());

    // Owner close cancels all owner timers and rejects new ones.
    const owned_t = try after(&owned, 60_000, &probe, Probe.runA);
    owned.closed = true;
    close(&owned);
    try testing.expect(!owned_t.cancel());
    try testing.expectEqual(@as(usize, 0), state().pending.count());
    try testing.expectError(error.WindowClosed, after(&owned, 0, &probe, Probe.runA));

    // Replacing a cancelled timer runs only the replacement and self-cancel returns false.
    const first = try after(&keep, 60_000, &probe, Probe.runA);
    try testing.expect(first.cancel());
    probe.running = try after(&keep, 5, &probe, Probe.runB);
    @import("platform.zig").runUntil(2, &probe.done);
    try testing.expect(probe.done.load(.acquire));
    try testing.expectEqual(@as(usize, 1), probe.calls);
    try testing.expectEqual(@as(usize, 2), probe.last_tag);
    try testing.expectEqual(@as(usize, 0), state().pending.count());
}
