//! One-shot callbacks owned by an Android window (`timerfd` on `activity.watch`).
//! Each `Timer` carries only its ID so off-thread, cancelled, or post-close
//! waits never reach a destroyed window or freed entry.
const std = @import("std");
const activity = @import("activity.zig");

const sys = struct {
    extern "c" fn close(fd: c_int) c_int;
    extern "c" fn timerfd_create(clock: c_int, flags: c_int) c_int;
    extern "c" fn timerfd_settime(fd: c_int, flags: c_int, new: *const ItimerSpec, old: ?*ItimerSpec) c_int;
};

const ItimerSpec = extern struct { interval: std.c.timespec, value: std.c.timespec };
const CLOCK_MONOTONIC = 1;
const O_NONBLOCK = 0o4000;
const O_CLOEXEC = 0o2000000;

const Callback = *const fn (?*anyopaque) callconv(.c) void;
const Entry = struct {
    source: activity.Source = .{ .fire = fire },
    id: usize,
    owner: *anyopaque,
    fd: c_int,
    ctx: ?*anyopaque,
    func: Callback,
};
const allocator = std.heap.c_allocator;

var pending: std.AutoArrayHashMapUnmanaged(usize, *Entry) = .empty;
var next_id: usize = 1;

pub const Timer = struct {
    id: usize,

    /// On the app's thread. False if already fired, cancelled, or called off-thread.
    pub fn cancel(timer: Timer) bool {
        if (!activity.onAppThread()) return false;
        const removed = pending.fetchSwapRemove(timer.id) orelse return false;
        releaseEntry(removed.value);
        clearIfEmpty();
        return true;
    }
};

/// Schedules a one-shot callback on the app's thread after `ms` milliseconds.
pub fn after(window: anytype, ms: u64, ctx: ?*anyopaque, func: Callback) !Timer {
    if (!activity.onAppThread()) return error.WrongThread;
    if (window.closed) return error.WindowClosed;
    const TimeSec = @TypeOf(@as(std.c.timespec, undefined).sec);
    const max_sec_ms: u64 = @as(u64, std.math.maxInt(TimeSec)) * 1000;
    if (ms > std.math.maxInt(i64) / std.time.ns_per_ms or ms > max_sec_ms) return error.DelayTooLong;

    const id = next_id;
    if (id == 0) return error.TimerIdsExhausted;

    const tfd = sys.timerfd_create(CLOCK_MONOTONIC, O_NONBLOCK | O_CLOEXEC);
    if (tfd < 0) return error.TimerFailed;
    errdefer _ = sys.close(tfd);

    const spec: ItimerSpec = .{
        .interval = .{ .sec = 0, .nsec = 0 },
        .value = if (ms == 0)
            // Zero disarms timerfd; arm with 1 ns for an immediate one-shot.
            .{ .sec = 0, .nsec = 1 }
        else
            .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * std.time.ns_per_ms) },
    };
    if (sys.timerfd_settime(tfd, 0, &spec, null) != 0) return error.TimerFailed;

    const entry = try allocator.create(Entry);
    errdefer allocator.destroy(entry);
    entry.* = .{
        .id = id,
        .owner = window,
        .fd = tfd,
        .ctx = ctx,
        .func = func,
    };

    try pending.put(allocator, id, entry);
    errdefer {
        _ = pending.fetchSwapRemove(id);
        clearIfEmpty();
    }
    try activity.watch(tfd, &entry.source);
    next_id +%= 1;
    return .{ .id = id };
}

/// Cancels every timer still pending for `owner`.
pub fn close(owner: *anyopaque) void {
    var i: usize = 0;
    while (i < pending.count()) {
        const entry = pending.values()[i];
        if (entry.owner == owner) {
            pending.swapRemoveAt(i);
            releaseEntry(entry);
        } else {
            i += 1;
        }
    }
    clearIfEmpty();
}

fn releaseEntry(entry: *Entry) void {
    activity.unwatch(entry.fd, &entry.source);
    _ = sys.close(entry.fd);
    allocator.destroy(entry);
}

fn clearIfEmpty() void {
    if (pending.count() != 0) return;
    pending.deinit(allocator);
    pending = .empty;
}

fn fire(s: *activity.Source, _: c_int) void {
    const entry: *Entry = @fieldParentPtr("source", s);
    _ = pending.fetchSwapRemove(entry.id);
    const ctx = entry.ctx;
    const func = entry.func;
    releaseEntry(entry);
    clearIfEmpty();
    func(ctx);
}
