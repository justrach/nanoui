//! One-shot callbacks owned by a Linux window (`g_timeout_add`). The timer
//! carries its ID and main-thread ID so cancelled or cross-thread calls never
//! touch a destroyed owner or pending map.
const std = @import("std");
const gtk = @import("gtk.zig");

const Callback = *const fn (?*anyopaque) callconv(.c) void;
const Pending = struct {
    owner: *anyopaque,
    source_id: c_uint,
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
        _ = gtk.api.g_source_remove(entry.value.source_id);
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
    if (!gtk.load()) return error.Unavailable;

    const id = next_id;
    if (id == 0) return error.TimerIdsExhausted;
    const source_id = gtk.api.g_timeout_add(@intCast(ms), deliver, @ptrFromInt(id));
    if (source_id == 0) return error.TimerFailed;
    errdefer _ = gtk.api.g_source_remove(source_id);

    try pending.put(allocator, id, .{
        .owner = window,
        .source_id = source_id,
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
            const source_id = pending.values()[i].source_id;
            pending.swapRemoveAt(i);
            _ = gtk.api.g_source_remove(source_id);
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

fn deliver(id: ?*anyopaque) callconv(.c) c_int {
    const entry = pending.fetchSwapRemove(@intFromPtr(id)) orelse return 0;
    clearIfEmpty();
    entry.value.func(entry.value.ctx);
    return 0;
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
    if (!gtk.load()) return error.SkipZigTest;
    const ok = if (gtk.v4) gtk.v4api.gtk_init_check() else gtk.v3.gtk_init_check(null, null);
    if (ok == 0) return error.SkipZigTest;
    const app = try gpa.create(App);
    app.* = .{
        .gpa = gpa,
        .io = testing.io,
        .options = .{ .quit_on_last_window_closed = false },
        .flags = .{ .hidden = true },
        .gui = true,
        .cpu_only = true,
    };
    return app;
}

fn pumpUntil(done: *const std.atomic.Value(bool)) void {
    for (0..300) |_| {
        if (done.load(.acquire)) return;
        loop.runFor(0.01);
    }
}

test "linux window timers cover cancel, replace, owner close, hide, already started, wrong thread and bounds" {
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
            c.saw_closed_err = if (win.after(0, null, Probe.runA)) |_| false else |err| err == error.WindowClosed;
        }
    };
    var close_probe: CloseProbe = .{};
    const app = try makeApp(testing.allocator);
    defer app.destroy();
    var page: EmptyView = .{};
    const keep = try app.newWindow(.{ .title = "Keep timer", .width = 120, .height = 80, .visible = false, .content = .{ .view = .init(&page, EmptyView.view) } });
    const closing = try app.newWindow(.{ .title = "Close timer", .width = 120, .height = 80, .visible = false, .content = .{ .view = .init(&page, EmptyView.view) }, .on_close = .{ .ctx = &close_probe, .func = CloseProbe.onClose } });

    var probe: Probe = .{};

    // Delay bounds and off-thread rejection.
    try testing.expectError(error.DelayTooLong, keep.after(@as(u64, std.math.maxInt(u32)) + 1, &probe, Probe.runA));
    const cancelled = try keep.after(0, &probe, Probe.runA);

    const ThreadCheck = struct {
        window: @TypeOf(keep),
        timer: Timer,
        wrong_thread: bool = false,
        cancel_rejected: bool = false,

        fn run(st: *@This()) void {
            st.wrong_thread = if (st.window.after(0, null, Probe.runA)) |_| false else |err| err == error.WrongThread;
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

    // Owner close cancels pending timers and marks closed during teardown.
    const owned = try closing.after(0, &probe, Probe.runA);
    closing.close();
    try testing.expect(!owned.cancel());
    try testing.expect(close_probe.saw_closed_err);

    // Replacement: cancel first timer, schedule second, hide window; only second runs and self-cancel returns false.
    const replaced = try keep.after(5, &probe, Probe.runA);
    try testing.expect(replaced.cancel());
    probe.running = try keep.after(0, &probe, Probe.runB);
    keep.hide();

    pumpUntil(&probe.done);
    try testing.expect(probe.done.load(.acquire));
    try testing.expectEqual(@as(usize, 1), probe.calls);
    try testing.expectEqual(@as(usize, 2), probe.last_tag);
}
