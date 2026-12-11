//! Platform-free scoped-document streaming model shared across iOS and
//! Android: bounded chunk streaming, POSIX poll cancellation for delayed
//! providers, serial tracking, and exactly-once grant release.
const std = @import("std");
const builtin = @import("builtin");

pub const Result = enum { finished, cancelled, too_large, failed };

pub const Options = struct {
    extensions: []const []const u8 = &.{},
    max_bytes: u64,
    ctx: ?*anyopaque = null,
    /// Worker thread. Consume the bytes before returning. False stops reading.
    on_chunk: *const fn (?*anyopaque, []const u8) bool,
    /// Main/app thread, once, after the provider grant has been released.
    on_complete: *const fn (?*anyopaque, Result) void,
};

pub const ReadStep = union(enum) {
    bytes: usize,
    eof,
    cancelled,
    err,
};

/// Ensures an underlying provider grant or detached descriptor is released at most once.
pub const GrantGuard = struct {
    released: std.atomic.Value(bool) = .init(false),

    pub fn releaseOnce(self: *GrantGuard, ctx: anytype, comptime release_fn: fn (@TypeOf(ctx)) void) bool {
        if (self.released.swap(true, .acq_rel)) return false;
        release_fn(ctx);
        return true;
    }
};

pub fn streamReader(reader: anytype, options: Options, cancelled: *const std.atomic.Value(bool)) Result {
    var bytes: [32 * 1024]u8 = undefined;
    var remaining = options.max_bytes;
    while (!cancelled.load(.acquire)) {
        const len = if (remaining < bytes.len) @as(usize, @intCast(remaining)) + 1 else bytes.len;
        switch (reader.read(bytes[0..len])) {
            .eof => return .finished,
            .cancelled => return .cancelled,
            .err => return .failed,
            .bytes => |size| {
                if (size > remaining) return .too_large;
                if (cancelled.load(.acquire)) return .cancelled;
                remaining -= size;
                if (size != 0 and !options.on_chunk(options.ctx, bytes[0..size])) return .cancelled;
            },
        }
    }
    return .cancelled;
}

const is_posix = builtin.os.tag != .windows and builtin.os.tag != .wasi;

/// Streams `data_fd` until EOF or size limit while waking immediately on
/// `cancel_fd` so delayed providers never wedge owner close.
pub fn streamFd(
    data_fd: if (is_posix) std.posix.fd_t else void,
    cancel_fd: if (is_posix) std.posix.fd_t else void,
    options: Options,
    cancelled: *const std.atomic.Value(bool),
) Result {
    if (!is_posix) @compileError("streamFd is POSIX-only");
    var reader: FdReader = .{
        .data_fd = data_fd,
        .cancel_fd = cancel_fd,
        .cancelled = cancelled,
    };
    return streamReader(&reader, options, cancelled);
}

const FdReader = if (is_posix) struct {
    data_fd: std.posix.fd_t,
    cancel_fd: std.posix.fd_t,
    cancelled: *const std.atomic.Value(bool),

    pub fn read(self: *FdReader, buf: []u8) ReadStep {
        var fds = [2]std.posix.pollfd{
            .{ .fd = self.cancel_fd, .events = std.posix.POLL.IN, .revents = 0 },
            .{ .fd = self.data_fd, .events = std.posix.POLL.IN, .revents = 0 },
        };
        while (true) {
            if (self.cancelled.load(.acquire)) return .cancelled;
            _ = std.posix.poll(&fds, -1) catch return .err;
            if (self.cancelled.load(.acquire)) return .cancelled;
            if (fds[0].revents != 0) return .cancelled;
            if ((fds[1].revents & (std.posix.POLL.ERR | std.posix.POLL.NVAL)) != 0 and
                (fds[1].revents & std.posix.POLL.IN) == 0)
            {
                return .err;
            }
            const rc = std.c.read(self.data_fd, buf.ptr, buf.len);
            if (rc > 0) return .{ .bytes = @intCast(rc) };
            if (rc == 0) return .eof;
            switch (std.posix.errno(rc)) {
                .INTR, .AGAIN => continue,
                else => return .err,
            }
        }
    }
} else struct {};

pub fn SerialTracker(comptime Owner: type) type {
    return struct {
        const Self = @This();
        pub const Slot = struct { serial: u32, owner: Owner };

        next_serial: u32 = 0,
        slots: [8]?Slot = @splat(null),

        pub fn register(self: *Self, owner: Owner) error{ DocumentReaderBusy, DocumentIdsExhausted }!u32 {
            for (self.slots) |slot| if (slot) |s| if (s.owner == owner) return error.DocumentReaderBusy;
            const serial = std.math.add(u32, self.next_serial, 1) catch return error.DocumentIdsExhausted;
            for (&self.slots) |*slot| if (slot.* == null) {
                self.next_serial = serial;
                slot.* = .{ .serial = serial, .owner = owner };
                return serial;
            };
            return error.DocumentReaderBusy;
        }

        pub fn takeBySerial(self: *Self, serial: u32) ?Slot {
            if (serial == 0) return null;
            for (&self.slots) |*slot| if (slot.*) |s| if (s.serial == serial) {
                slot.* = null;
                return s;
            };
            return null;
        }

        pub fn takeByOwner(self: *Self, owner: Owner) ?Slot {
            for (&self.slots) |*slot| if (slot.*) |s| if (s.owner == owner) {
                slot.* = null;
                return s;
            };
            return null;
        }

        pub fn reset(self: *Self) void {
            self.slots = @splat(null);
        }
    };
}

test "document read model handles exact fit, overflow, and mid-stream chunk cancel" {
    const testing = std.testing;
    const SliceReader = struct {
        data: []const u8,
        pos: usize = 0,
        step: usize = 3,
        pub fn read(self: *@This(), out: []u8) ReadStep {
            if (self.pos >= self.data.len) return .eof;
            const n = @min(@min(self.step, out.len), self.data.len - self.pos);
            @memcpy(out[0..n], self.data[self.pos..][0..n]);
            self.pos += n;
            return .{ .bytes = n };
        }
    };
    const Collect = struct {
        buf: [32]u8 = undefined,
        len: usize = 0,
        stop_after: usize = 100,
        fn chunk(ctx: ?*anyopaque, data: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            @memcpy(self.buf[self.len..][0..data.len], data);
            self.len += data.len;
            return self.len < self.stop_after;
        }
        fn noop(_: ?*anyopaque, _: Result) void {}
    };

    var cancelled: std.atomic.Value(bool) = .init(false);

    var r1: SliceReader = .{ .data = "hello world" };
    var c1: Collect = .{};
    try testing.expectEqual(Result.finished, streamReader(&r1, .{
        .max_bytes = 11,
        .ctx = &c1,
        .on_chunk = Collect.chunk,
        .on_complete = Collect.noop,
    }, &cancelled));
    try testing.expectEqualStrings("hello world", c1.buf[0..c1.len]);

    var r2: SliceReader = .{ .data = "123456" };
    var c2: Collect = .{};
    try testing.expectEqual(Result.too_large, streamReader(&r2, .{
        .max_bytes = 5,
        .ctx = &c2,
        .on_chunk = Collect.chunk,
        .on_complete = Collect.noop,
    }, &cancelled));

    var r3: SliceReader = .{ .data = "abcdefgh" };
    var c3: Collect = .{ .stop_after = 3 };
    try testing.expectEqual(Result.cancelled, streamReader(&r3, .{
        .max_bytes = 16,
        .ctx = &c3,
        .on_chunk = Collect.chunk,
        .on_complete = Collect.noop,
    }, &cancelled));
    try testing.expectEqual(@as(usize, 3), c3.len);
}

test "document read model POSIX pipe cancels blocked delayed chunk and releases grant once" {
    if (!is_posix) return error.SkipZigTest;
    const testing = std.testing;
    const Sink = struct {
        var collected: [32]u8 = undefined;
        var len: usize = 0;
        var release_calls: usize = 0;
        var chunk1_seen: std.atomic.Value(bool) = .init(false);

        fn onChunk(_: ?*anyopaque, data: []const u8) bool {
            @memcpy(collected[len..][0..data.len], data);
            len += data.len;
            chunk1_seen.store(true, .release);
            return true;
        }
        fn onComplete(_: ?*anyopaque, _: Result) void {}
        fn closeFd(fd: std.posix.fd_t) void {
            release_calls += 1;
            _ = std.c.close(fd);
        }
    };

    // Case 1: Delayed final chunk finishes cleanly and GrantGuard releases fd once.
    {
        Sink.len = 0;
        Sink.release_calls = 0;
        Sink.chunk1_seen.store(false, .release);
        var data_pipe: [2]std.posix.fd_t = undefined;
        var cancel_pipe: [2]std.posix.fd_t = undefined;
        try testing.expectEqual(@as(c_int, 0), std.c.pipe(&data_pipe));
        try testing.expectEqual(@as(c_int, 0), std.c.pipe(&cancel_pipe));
        defer _ = std.c.close(cancel_pipe[0]);
        defer _ = std.c.close(cancel_pipe[1]);

        var guard: GrantGuard = .{};
        var cancelled: std.atomic.Value(bool) = .init(false);
        const Producer = struct {
            wfd: std.posix.fd_t,
            fn run(self: *@This()) void {
                const a = "part1-";
                _ = std.c.write(self.wfd, a.ptr, a.len);
                while (!Sink.chunk1_seen.load(.acquire)) std.Thread.yield() catch {};
                const b = "part2";
                _ = std.c.write(self.wfd, b.ptr, b.len);
                _ = std.c.close(self.wfd);
            }
        };
        var p: Producer = .{ .wfd = data_pipe[1] };
        const th = try std.Thread.spawn(.{}, Producer.run, .{&p});
        const res = streamFd(data_pipe[0], cancel_pipe[0], .{
            .max_bytes = 64,
            .on_chunk = Sink.onChunk,
            .on_complete = Sink.onComplete,
        }, &cancelled);
        th.join();
        try testing.expect(guard.releaseOnce(data_pipe[0], Sink.closeFd));
        try testing.expect(!guard.releaseOnce(data_pipe[0], Sink.closeFd));
        try testing.expectEqual(Result.finished, res);
        try testing.expectEqualStrings("part1-part2", Sink.collected[0..Sink.len]);
        try testing.expectEqual(@as(usize, 1), Sink.release_calls);
    }

    // Case 2: Cancel pipe interrupts a provider blocked before final chunk.
    {
        Sink.len = 0;
        Sink.release_calls = 0;
        Sink.chunk1_seen.store(false, .release);
        var data_pipe: [2]std.posix.fd_t = undefined;
        var cancel_pipe: [2]std.posix.fd_t = undefined;
        try testing.expectEqual(@as(c_int, 0), std.c.pipe(&data_pipe));
        try testing.expectEqual(@as(c_int, 0), std.c.pipe(&cancel_pipe));
        defer _ = std.c.close(data_pipe[1]);
        defer _ = std.c.close(cancel_pipe[0]);
        defer _ = std.c.close(cancel_pipe[1]);

        var guard: GrantGuard = .{};
        var cancelled: std.atomic.Value(bool) = .init(false);
        var got: Result = .failed;
        const Worker = struct {
            dfd: std.posix.fd_t,
            cfd: std.posix.fd_t,
            cancel_flag: *std.atomic.Value(bool),
            guard: *GrantGuard,
            out: *Result,
            fn run(self: *@This()) void {
                self.out.* = streamFd(self.dfd, self.cfd, .{
                    .max_bytes = 64,
                    .on_chunk = Sink.onChunk,
                    .on_complete = Sink.onComplete,
                }, self.cancel_flag);
                _ = self.guard.releaseOnce(self.dfd, Sink.closeFd);
            }
        };
        var w: Worker = .{
            .dfd = data_pipe[0],
            .cfd = cancel_pipe[0],
            .cancel_flag = &cancelled,
            .guard = &guard,
            .out = &got,
        };
        const th = try std.Thread.spawn(.{}, Worker.run, .{&w});
        const first = "chunk";
        _ = std.c.write(data_pipe[1], first.ptr, first.len);
        while (!Sink.chunk1_seen.load(.acquire)) std.Thread.yield() catch {};
        cancelled.store(true, .release);
        _ = std.c.write(cancel_pipe[1], "x", 1);
        th.join();
        try testing.expect(!guard.releaseOnce(data_pipe[0], Sink.closeFd));
        try testing.expectEqual(Result.cancelled, got);
        try testing.expectEqualStrings("chunk", Sink.collected[0..Sink.len]);
        try testing.expectEqual(@as(usize, 1), Sink.release_calls);
    }
}

test "serial tracker isolates owners, rejects stale serials, and survives reset" {
    const testing = std.testing;
    var tracker: SerialTracker(usize) = .{};
    const s1 = try tracker.register(1);
    try testing.expectError(error.DocumentReaderBusy, tracker.register(1));
    const s2 = try tracker.register(2);
    try testing.expect(s2 > s1);
    try testing.expect(tracker.takeBySerial(0) == null);
    try testing.expectEqual(s1, tracker.takeBySerial(s1).?.serial);
    try testing.expect(tracker.takeBySerial(s1) == null);
    try testing.expectEqual(s2, tracker.takeByOwner(2).?.serial);
    const s3 = try tracker.register(1);
    tracker.reset();
    try testing.expect(tracker.takeBySerial(s3) == null);
    const s4 = try tracker.register(1);
    try testing.expect(s4 > s3);
}
