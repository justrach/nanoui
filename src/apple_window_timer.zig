//! One-shot callbacks owned by a macOS or iOS window. The existing main-queue
//! timer carries only an ID, so a cancelled timer cannot retain app state.
const std = @import("std");
const objc = @import("objc.zig");

const Callback = *const fn (?*anyopaque) callconv(.c) void;
const Pending = struct { owner: *anyopaque, ctx: ?*anyopaque, func: Callback };
const allocator = std.heap.smp_allocator;
var pending: std.AutoArrayHashMapUnmanaged(usize, Pending) = .empty;
var next_id: usize = 1;

pub const Timer = struct {
    id: usize,

    /// On the main thread. False if the timer was already taken or cancelled.
    pub fn cancel(timer: Timer) bool {
        if (!objc.isMainThread()) return false;
        const removed = pending.swapRemove(timer.id);
        clearIfEmpty();
        return removed;
    }
};

/// On the main thread. The context is borrowed until delivery, cancellation
/// or window close. Hiding a window leaves its timers scheduled.
pub fn after(window: anytype, ms: u64, ctx: ?*anyopaque, func: Callback) !Timer {
    if (!objc.isMainThread()) return error.WrongThread;
    if (window.closed) return error.WindowClosed;
    if (ms > std.math.maxInt(i64) / std.time.ns_per_ms) return error.DelayTooLong;

    const id = next_id;
    if (id == 0) return error.TimerIdsExhausted;
    try pending.put(allocator, id, .{ .owner = window, .ctx = ctx, .func = func });
    next_id +%= 1;
    @TypeOf(window.app.*).after(ms, @ptrFromInt(id), deliver);
    return .{ .id = id };
}

pub fn close(owner: *anyopaque) void {
    var i: usize = 0;
    while (i < pending.count()) {
        if (pending.values()[i].owner == owner) {
            pending.swapRemoveAt(i);
        } else {
            i += 1;
        }
    }
    clearIfEmpty();
}

fn clearIfEmpty() void {
    if (pending.count() != 0) return;
    pending.deinit(allocator);
    pending = .empty;
}

fn deliver(id: ?*anyopaque) callconv(.c) void {
    const entry = pending.fetchSwapRemove(@intFromPtr(id)) orelse return;
    clearIfEmpty();
    entry.value.func(entry.value.ctx);
}
