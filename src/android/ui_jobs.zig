//! Queue of UI-thread jobs posted from Android's app thread, preserving
//! owned-context cleanup when the Activity retires or disappears first.
const std = @import("std");

pub fn Queue(comptime Env: type) type {
    return struct {
        const Self = @This();

        pub const Job = struct {
            ctx: ?*anyopaque,
            func: *const fn (ctx: ?*anyopaque, env: Env) void,
            discard: ?*const fn (?*anyopaque) void,
        };

        items: std.ArrayList(Job) = .empty,

        pub fn push(self: *Self, gpa: std.mem.Allocator, active: bool, job: Job) bool {
            if (!active) return false;
            self.items.append(gpa, job) catch return false;
            return true;
        }

        pub fn takeNext(self: *Self) ?Job {
            if (self.items.items.len == 0) return null;
            return self.items.orderedRemove(0);
        }

        pub fn takeAll(self: *Self) std.ArrayList(Job) {
            const taken = self.items;
            self.items = .empty;
            return taken;
        }

        pub fn discardList(gpa: std.mem.Allocator, list: *std.ArrayList(Job)) void {
            for (list.items) |job| if (job.discard) |discard| discard(job.ctx);
            list.deinit(gpa);
        }

        pub fn drain(
            self: *Self,
            gpa: std.mem.Allocator,
            ctx: anytype,
            comptime lockFn: fn (@TypeOf(ctx)) void,
            comptime unlockFn: fn (@TypeOf(ctx)) void,
            comptime envFn: fn (@TypeOf(ctx)) ?Env,
        ) void {
            while (true) {
                lockFn(ctx);
                const env = envFn(ctx) orelse {
                    var dropped = self.takeAll();
                    unlockFn(ctx);
                    discardList(gpa, &dropped);
                    return;
                };
                const job = self.takeNext() orelse {
                    unlockFn(ctx);
                    return;
                };
                unlockFn(ctx);
                job.func(job.ctx, env);
            }
        }
    };
}

/// Android ALooper/eventfd UI-thread host for `Queue(jni.Env)`.
pub fn Host(comptime Ops: type) type {
    const ndk = @import("ndk.zig");
    const jni = @import("jni.zig");
    const JobQueue = Queue(jni.Env);

    return struct {
        pub const Job = JobQueue.Job;

        var queue: JobQueue = .{};
        var fd: c_int = -1;
        var ui_looper: ?*ndk.ALooper = null;

        fn lockUnit(_: void) void {
            Ops.lock();
        }

        fn unlockUnit(_: void) void {
            Ops.unlock();
        }

        pub fn attach() void {
            fd = Ops.newEventFd();
            ui_looper = ndk.ALooper_forThread();
            if (ui_looper) |l| {
                ndk.ALooper_acquire(l);
                _ = ndk.ALooper_addFd(l, fd, 3, ndk.LOOPER_EVENT_INPUT, onFd, null);
            }
        }

        pub fn push(job: Job) bool {
            Ops.lock();
            defer Ops.unlock();
            if (fd < 0 or !queue.push(std.heap.c_allocator, Ops.canQueue(), job)) return false;
            const one: u64 = 1;
            _ = std.c.write(fd, std.mem.asBytes(&one), 8);
            return true;
        }

        pub fn detach() void {
            if (ui_looper) |l| {
                if (fd >= 0) _ = ndk.ALooper_removeFd(l, fd);
                ndk.ALooper_release(l);
            }
            ui_looper = null;
            Ops.lock();
            var retired_jobs = queue.takeAll();
            Ops.clearActivity();
            Ops.unlock();
            JobQueue.discardList(std.heap.c_allocator, &retired_jobs);
            if (fd >= 0) Ops.closeFd(fd);
            fd = -1;
        }

        fn onFd(watch_fd: c_int, _: c_int, _: ?*anyopaque) callconv(.c) c_int {
            var n: u64 = 0;
            _ = std.c.read(watch_fd, std.mem.asBytes(&n), 8);
            queue.drain(std.heap.c_allocator, {}, lockUnit, unlockUnit, Ops.currentEnv);
            return 1;
        }
    };
}

test "android UI job queue preserves FIFO order and discards owned jobs when inactive or drained" {
    const FakeEnv = *opaque {};
    const Q = Queue(FakeEnv);
    const TestHost = struct {
        env: ?FakeEnv = null,
        q: *Q,
        order: [4]usize = undefined,
        ran: usize = 0,
        freed: usize = 0,

        fn lock(_: *@This()) void {}
        fn unlock(_: *@This()) void {}
        fn currentEnv(self: *@This()) ?FakeEnv {
            return self.env;
        }

        fn run1(ctx: ?*anyopaque, _: FakeEnv) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.order[self.ran] = 1;
            self.ran += 1;
        }

        fn run2(ctx: ?*anyopaque, _: FakeEnv) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.order[self.ran] = 2;
            self.ran += 1;
        }

        fn retireMidDrain(ctx: ?*anyopaque, _: FakeEnv) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.env = null;
        }
    };

    const Owned = struct {
        counter: *usize,
        gpa: std.mem.Allocator,
        fn discard(ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.counter.* += 1;
            self.gpa.destroy(self);
        }
    };

    const gpa = std.testing.allocator;
    var q: Q = .{};
    defer {
        var leftover = q.takeAll();
        Q.discardList(gpa, &leftover);
    }

    var dummy_storage: u8 = 0;
    var host: TestHost = .{ .env = @ptrCast(&dummy_storage), .q = &q };

    // Inactive Activity rejects jobs immediately without enqueuing.
    try std.testing.expect(!q.push(gpa, false, .{ .ctx = &host, .func = TestHost.run1, .discard = null }));

    try std.testing.expect(q.push(gpa, true, .{ .ctx = &host, .func = TestHost.run1, .discard = null }));
    try std.testing.expect(q.push(gpa, true, .{ .ctx = &host, .func = TestHost.run2, .discard = null }));
    q.drain(gpa, &host, TestHost.lock, TestHost.unlock, TestHost.currentEnv);
    try std.testing.expectEqual(@as(usize, 2), host.ran);
    try std.testing.expectEqualSlices(usize, &.{ 1, 2 }, host.order[0..host.ran]);

    // If activity becomes null mid-drain, remaining owned jobs are discarded without leaking.
    try std.testing.expect(q.push(gpa, true, .{ .ctx = &host, .func = TestHost.retireMidDrain, .discard = null }));
    for (0..3) |_| {
        const box = try gpa.create(Owned);
        box.* = .{ .counter = &host.freed, .gpa = gpa };
        try std.testing.expect(q.push(gpa, true, .{ .ctx = box, .func = TestHost.run1, .discard = Owned.discard }));
    }
    q.drain(gpa, &host, TestHost.lock, TestHost.unlock, TestHost.currentEnv);
    try std.testing.expectEqual(@as(usize, 3), host.freed);
    try std.testing.expectEqual(@as(?Q.Job, null), q.takeNext());
}
