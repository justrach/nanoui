//! One-shot callbacks owned by a Windows window (`SetTimer` / `KillTimer`).
//! Each `Timer` carries its ID and owning thread ID so off-thread and post-close
//! cancellations return false cleanly without touching freed state.
const std = @import("std");
const w = @import("win32.zig");

const Callback = *const fn (?*anyopaque) callconv(.c) void;
const Pending = struct {
    owner: *anyopaque,
    os_id: usize,
    ctx: ?*anyopaque,
    func: Callback,
};
const allocator = std.heap.smp_allocator;

var pending: std.AutoArrayHashMapUnmanaged(usize, Pending) = .empty;
var next_id: usize = 1;

pub const Timer = struct {
    id: usize,
    thread: std.Thread.Id,

    /// On the window's main thread. False if already fired, cancelled, or called off-thread.
    pub fn cancel(timer: Timer) bool {
        if (std.Thread.getCurrentId() != timer.thread) return false;
        const entry = pending.fetchSwapRemove(timer.id) orelse return false;
        _ = w.KillTimer(null, entry.value.os_id);
        clearIfEmpty();
        return true;
    }
};

/// Schedules a one-shot callback on the main thread after `ms` milliseconds.
pub fn after(window: anytype, ms: u64, ctx: ?*anyopaque, func: Callback) !Timer {
    const owner_thread = window.main_thread orelse return error.WrongThread;
    if (std.Thread.getCurrentId() != owner_thread) return error.WrongThread;
    if (window.closed) return error.WindowClosed;
    if (ms > std.math.maxInt(u32)) return error.DelayTooLong;

    const id = next_id;
    if (id == 0) return error.TimerIdsExhausted;
    const os_id = w.SetTimer(null, 0, @intCast(@max(1, ms)), deliver);
    if (os_id == 0) return error.TimerFailed;
    errdefer _ = w.KillTimer(null, os_id);

    try pending.put(allocator, id, .{
        .owner = window,
        .os_id = os_id,
        .ctx = ctx,
        .func = func,
    });
    next_id +%= 1;
    return .{ .id = id, .thread = owner_thread };
}

/// Cancels every timer still pending for `owner`.
pub fn close(owner: *anyopaque) void {
    var i: usize = 0;
    while (i < pending.count()) {
        if (pending.values()[i].owner == owner) {
            const os_id = pending.values()[i].os_id;
            pending.swapRemoveAt(i);
            _ = w.KillTimer(null, os_id);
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

fn deliver(_: ?w.HWND, _: u32, os_id: usize, _: u32) callconv(.winapi) void {
    _ = w.KillTimer(null, os_id);
    const values = pending.values();
    for (values, 0..) |entry, i| {
        if (entry.os_id == os_id) {
            pending.swapRemoveAt(i);
            clearIfEmpty();
            entry.func(entry.ctx);
            return;
        }
    }
}

const testing = std.testing;
const ui = @import("../ui/ui.zig");
const App = @import("app.zig").App;
const loop = @import("loop.zig");

const EmptyView = struct {
    fn view(_: *@This(), c: *ui.Context) void {
        ui.text(c, "timer", .{});
    }
};

fn makeApp(gpa: std.mem.Allocator) !*App {
    const app = try gpa.create(App);
    app.* = .{
        .gpa = gpa,
        .io = std.Io.Threaded.global_single_threaded.io(),
        .options = .{ .quit_on_last_window_closed = false },
        .flags = .{ .hidden = true },
        .gui = true,
    };
    return app;
}

fn pumpUntil(done: *const std.atomic.Value(bool)) void {
    for (0..300) |_| {
        if (done.load(.acquire)) return;
        loop.runFor(0.01);
    }
}

test "windows window timers cover cancel, replace, owner close, hide, already started, wrong thread and bounds" {
    const Probe = struct {
        done: std.atomic.Value(bool) = .init(false),
        calls: usize = 0,
        last_tag: usize = 0,
        running: ?Timer = null,

        fn runA(ctx: ?*anyopaque) callconv(.c) void {
            const p: *@This() = @ptrCast(@alignCast(ctx.?));
            p.calls += 1;
            p.last_tag = 1;
            p.done.store(true, .release);
        }

        fn runB(ctx: ?*anyopaque) callconv(.c) void {
            const p: *@This() = @ptrCast(@alignCast(ctx.?));
            p.calls += 1;
            p.last_tag = 2;
            if (p.running) |timer| std.debug.assert(!timer.cancel());
            p.done.store(true, .release);
        }
    };

    const CloseProbe = struct {
        saw_closed_err: bool = false,
        fn onClose(ctx: *anyopaque, win: *@import("window.zig").Window) void {
            const c: *@This() = @ptrCast(@alignCast(ctx));
            c.saw_closed_err = if (win.after(10, null, Probe.runA)) |_| false else |err| err == error.WindowClosed;
        }
    };
    var close_probe: CloseProbe = .{};
    const app = try makeApp(testing.allocator);
    defer app.destroy();
    var page: EmptyView = .{};
    const keep = try app.newWindow(.{ .title = "Keep timer", .width = 120, .height = 80, .visible = false, .content = .{ .view = .init(&page, EmptyView.view) } });
    if (keep.hwnd == null) return error.SkipZigTest;
    const immediate_close = try app.newWindow(.{ .title = "Immediate close timer", .width = 120, .height = 80, .visible = false, .content = .{ .view = .init(&page, EmptyView.view) }, .on_close = .{ .ctx = &close_probe, .func = CloseProbe.onClose } });
    const deferred_close = try app.newWindow(.{ .title = "Deferred close timer", .width = 120, .height = 80, .visible = false, .content = .{ .view = .init(&page, EmptyView.view) } });

    var probe: Probe = .{};

    // Delay bounds and off-thread rejection.
    try testing.expectError(error.DelayTooLong, keep.after(@as(u64, std.math.maxInt(u32)) + 1, &probe, Probe.runA));
    const cancelled = try keep.after(10, &probe, Probe.runA);

    const ThreadCheck = struct {
        window: @TypeOf(keep),
        timer: Timer,
        wrong_thread: bool = false,
        cancel_rejected: bool = false,

        fn run(st: *@This()) void {
            st.wrong_thread = if (st.window.after(10, null, Probe.runA)) |_| false else |err| err == error.WrongThread;
            st.cancel_rejected = !st.timer.cancel();
        }
    };
    var off: ThreadCheck = .{ .window = keep, .timer = cancelled };
    const thread = try std.Thread.spawn(.{}, ThreadCheck.run, .{&off});
    thread.join();
    try testing.expect(off.wrong_thread);
    try testing.expect(off.cancel_rejected);

    // Cancellation and double-cancel.
    try testing.expect(cancelled.cancel());
    try testing.expect(!cancelled.cancel());

    // Synchronous teardown cancels pending timers and marks closed.
    const owned_immediate = try immediate_close.after(10, &probe, Probe.runA);
    immediate_close.destroyNow();
    try testing.expect(!owned_immediate.cancel());
    try testing.expect(close_probe.saw_closed_err);

    // Deferred close (WM_CLOSE) cancels pending timers cleanly before delivery.
    const owned_deferred = try deferred_close.after(150, &probe, Probe.runA);
    deferred_close.close();
    loop.runFor(0.05);
    try testing.expect(!owned_deferred.cancel());
    try testing.expectEqual(@as(usize, 0), probe.calls);

    // Replacement: cancel first timer, schedule second, hide window; only second runs and self-cancel returns false.
    const replaced = try keep.after(10, &probe, Probe.runA);
    try testing.expect(replaced.cancel());
    probe.running = try keep.after(10, &probe, Probe.runB);
    keep.hide();

    pumpUntil(&probe.done);
    try testing.expect(probe.done.load(.acquire));
    try testing.expectEqual(@as(usize, 1), probe.calls);
    try testing.expectEqual(@as(usize, 2), probe.last_tag);
}
