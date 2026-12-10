//! Bounded, nonblocking ACP pipes. The readiness queue itself is selectable,
//! so terminal input, output, backpressure, and signals share one wait.
const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const chunk_size = 8192;
const drain_chunks = 8;
// Reserve the LF counted by the ACP frame limit (a CR, if present, counts too).
const max_line = @import("acp.zig").max_frame_bytes - 1;
// Includes JSON framing and the base64 representation of any attachment.
const max_pending = 16 << 20;

const Port = enum(usize) { stdout, stderr, stdin, exit };
pub const Ready = std.EnumSet(Port);
const Mux = struct {
    fd: c_int,
    pidfd: c_int = -1,

    fn init() !Mux {
        if (builtin.os.tag == .macos) {
            const fd = c.kqueue();
            if (fd < 0) return error.AgentWatchFailed;
            errdefer _ = c.close(fd);
            if (c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) < 0) return error.AgentWatchFailed;
            return .{ .fd = fd };
        }
        const fd = c.epoll_create1(linux.EPOLL.CLOEXEC);
        if (fd < 0) return error.AgentWatchFailed;
        return .{ .fd = fd };
    }

    fn deinit(self: Mux) void {
        if (self.pidfd >= 0) _ = c.close(self.pidfd);
        _ = c.close(self.fd);
    }

    fn watch(self: Mux, fd: c_int, port: Port, on: bool) !void {
        if (builtin.os.tag == .macos) {
            return self.changeDarwin(.{
                .ident = @intCast(fd),
                .filter = if (port == .stdin) c.EVFILT.WRITE else c.EVFILT.READ,
                .flags = if (on) c.EV.ADD else c.EV.DELETE,
                .fflags = 0,
                .data = 0,
                .udata = @backingInt(port),
            });
        }
        var ev: c.epoll_event = .{
            .events = if (port == .stdin) linux.EPOLL.OUT else linux.EPOLL.IN,
            .data = .{ .u64 = @backingInt(port) },
        };
        while (true) switch (c.errno(c.epoll_ctl(self.fd, if (on) linux.EPOLL.CTL_ADD else linux.EPOLL.CTL_DEL, fd, &ev))) {
            .SUCCESS => return,
            .INTR => continue,
            else => return error.AgentWatchFailed,
        };
    }

    fn changeDarwin(self: Mux, ev: c.Kevent) !void {
        const changes = [1]c.Kevent{ev};
        var no_events: [0]c.Kevent = .{};
        while (true) switch (c.errno(c.kevent(self.fd, &changes, 1, &no_events, 0, null))) {
            .SUCCESS => return,
            .INTR => continue,
            else => return error.AgentWatchFailed,
        };
    }

    // Pipe EOF still works when the process is too short-lived to register or
    // the Linux kernel predates pidfd_open.
    fn watchExit(self: *Mux, pid: c.pid_t) void {
        if (builtin.os.tag == .macos) {
            self.changeDarwin(.{
                .ident = @intCast(pid),
                .filter = c.EVFILT.PROC,
                .flags = c.EV.ADD | c.EV.ONESHOT,
                .fflags = c.NOTE.EXIT,
                .data = 0,
                .udata = @backingInt(Port.exit),
            }) catch {};
        } else {
            const rc = linux.pidfd_open(pid, 0);
            if (linux.errno(rc) != .SUCCESS) return;
            const fd: c_int = @intCast(rc);
            self.watch(fd, .exit, true) catch {
                _ = c.close(fd);
                return;
            };
            self.pidfd = fd;
        }
    }

    fn keepExitReady(self: Mux) !void {
        // Linux's level-triggered pidfd stays readable. On macOS NOTE_EXIT
        // is one-shot, so keep the mux awake even if descendants hold pipes
        // open and the final full burst used up all their buffered data.
        if (builtin.os.tag == .macos) try self.changeDarwin(.{
            .ident = 0,
            .filter = c.EVFILT.USER,
            .flags = c.EV.ADD,
            .fflags = c.NOTE.TRIGGER,
            .data = 0,
            .udata = @backingInt(Port.exit),
        });
    }

    fn ready(self: Mux) !Ready {
        var set: Ready = .empty;
        if (builtin.os.tag == .macos) {
            var events: [4]c.Kevent = undefined;
            const no_changes: [0]c.Kevent = .{};
            const timeout: c.timespec = .{ .sec = 0, .nsec = 0 };
            const rc = c.kevent(self.fd, &no_changes, 0, &events, events.len, &timeout);
            switch (c.errno(rc)) {
                .SUCCESS => for (events[0..@intCast(rc)]) |e| {
                    if (e.flags & c.EV.ERROR != 0) return error.AgentWatchFailed;
                    set.insert(@fromBackingInt(@intCast(e.udata)));
                },
                .INTR => {},
                else => return error.AgentWatchFailed,
            }
        } else {
            var events: [4]c.epoll_event = undefined;
            const rc = c.epoll_wait(self.fd, &events, events.len, 0);
            switch (c.errno(rc)) {
                .SUCCESS => for (events[0..@intCast(rc)]) |e| set.insert(@fromBackingInt(@intCast(e.data.u64))),
                .INTR => {},
                else => return error.AgentWatchFailed,
            }
        }
        return set;
    }
};

pub const Transport = struct {
    io: Io,
    child: std.process.Child,
    mux: Mux,
    pending: Pending,
    writes_armed: bool = false,
    lines: Lines,
    stderr: Tail = .{},

    pub fn spawn(a: Allocator, io: Io, cwd: Io.Dir) !Transport {
        var child = try std.process.spawn(io, .{
            .argv = &.{ "graff", "acp", "--safe" },
            .cwd = .{ .dir = cwd },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
            .pgid = 0,
        });
        errdefer _ = stopChild(io, &child, false);
        var mux = try Mux.init();
        errdefer mux.deinit();
        try nonblocking(child.stdin.?.handle);
        try nonblocking(child.stdout.?.handle);
        try nonblocking(child.stderr.?.handle);
        if (builtin.os.tag == .macos) {
            // On Linux std.process.Init's Io already handles SIGPIPE.
            if (c.fcntl(child.stdin.?.handle, c.F.SETNOSIGPIPE, @as(c_int, 1)) < 0) return error.AgentPipeSetupFailed;
        }
        try mux.watch(child.stdout.?.handle, .stdout, true);
        try mux.watch(child.stderr.?.handle, .stderr, true);
        mux.watchExit(child.id.?);
        return .{ .io = io, .child = child, .mux = mux, .pending = .{ .a = a }, .lines = .{ .a = a } };
    }

    pub fn deinit(self: *Transport) void {
        _ = self.stop(false);
        self.mux.deinit();
        self.pending.bytes.deinit(self.pending.a);
        self.lines.line.deinit(self.lines.a);
        self.* = undefined;
    }

    pub fn stop(self: *Transport, exited: bool) ?std.process.Child.Term {
        return stopChild(self.io, &self.child, exited);
    }

    pub fn fd(self: *const Transport) c_int {
        return self.mux.fd;
    }

    pub fn ready(self: *const Transport) !Ready {
        return self.mux.ready();
    }

    pub fn keepExitReady(self: *const Transport) !void {
        try self.mux.keepExitReady();
    }

    pub fn writer(self: *Transport) *Io.Writer {
        return &self.pending.writer;
    }

    pub fn queued(self: *const Transport) usize {
        return self.pending.remaining().len;
    }

    pub fn arm(self: *Transport) !void {
        const armed = self.queued() != 0;
        if (self.writes_armed == armed) return;
        try self.mux.watch(self.child.stdin.?.handle, .stdin, armed);
        self.writes_armed = armed;
    }

    pub fn writeChunk(self: *Transport) !usize {
        const bytes = self.pending.remaining();
        if (bytes.len == 0) return 0;
        const rc = c.write(self.child.stdin.?.handle, bytes.ptr, @min(bytes.len, chunk_size));
        switch (c.errno(rc)) {
            .SUCCESS => {
                const count: usize = @intCast(rc);
                self.pending.consume(count);
                try self.arm();
                return count;
            },
            .INTR, .AGAIN => return 0,
            .PIPE => return error.AgentInputClosed,
            else => return error.AgentWriteFailed,
        }
    }

    pub const Read = enum { data, interrupted, idle, eof };

    pub fn readOutput(self: *Transport, context: anytype, comptime onLine: anytype) !Read {
        var buf: [chunk_size]u8 = undefined;
        const rc = c.read(self.child.stdout.?.handle, &buf, buf.len);
        switch (c.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) {
                    if (self.lines.line.items.len != 0) return error.TruncatedAcpLine;
                    return .eof;
                }
                try self.lines.feed(buf[0..@intCast(rc)], context, onLine);
                return .data;
            },
            .INTR => return .interrupted,
            .AGAIN => return .idle,
            else => return error.AgentReadFailed,
        }
    }

    pub fn readStderr(self: *Transport) !Read {
        const file = self.child.stderr orelse return .eof;
        var buf: [chunk_size]u8 = undefined;
        const rc = c.read(file.handle, &buf, buf.len);
        switch (c.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) {
                    file.close(self.io);
                    self.child.stderr = null;
                    return .eof;
                }
                self.stderr.feed(buf[0..@intCast(rc)]);
                return .data;
            },
            .INTR => return .interrupted,
            .AGAIN => return .idle,
            else => return error.AgentStderrReadFailed,
        }
    }

    /// Once the direct child has exited, stop on would-block as well as EOF:
    /// an inherited pipe may never close. False means yield and resume.
    pub fn drainOutput(self: *Transport, context: anytype, comptime onLine: anytype) !bool {
        for (0..drain_chunks) |_| switch (try self.readOutput(context, onLine)) {
            .eof => return true,
            .idle => {
                if (self.lines.line.items.len != 0) return error.TruncatedAcpLine;
                return true;
            },
            .data, .interrupted => {},
        };
        return false;
    }

    pub fn drainStderr(self: *Transport) !bool {
        for (0..drain_chunks) |_| switch (try self.readStderr()) {
            .idle, .eof => return true,
            .data, .interrupted => {},
        };
        return false;
    }

    pub fn diagnostic(self: *const Transport, buf: *[512]u8) []const u8 {
        return self.stderr.diagnostic(buf);
    }
};

fn nonblocking(fd: c_int) !void {
    const raw = c.fcntl(fd, c.F.GETFL);
    if (raw < 0) return error.AgentPipeSetupFailed;
    const nonblock = 1 << @bitOffsetOf(c.O, "NONBLOCK");
    if (c.fcntl(fd, c.F.SETFL, raw | @as(c_int, nonblock)) < 0) return error.AgentPipeSetupFailed;
}

fn stopChild(io: Io, child: *std.process.Child, exited: bool) ?std.process.Child.Term {
    const pid = child.id orelse return null;
    // The child's separate process group makes quit independent of whether
    // the child handles TERM, or has a running tool inherited in that group.
    // Signal the group only while we still own the unreaped leader PID.
    if (exited) _ = c.kill(-pid, .KILL);
    var status: c_int = undefined;
    while (true) {
        const rc = c.waitpid(pid, &status, c.W.NOHANG);
        if (rc == pid or (rc < 0 and c.errno(rc) == .CHILD)) {
            if (child.stdin) |file| file.close(io);
            if (child.stdout) |file| file.close(io);
            if (child.stderr) |file| file.close(io);
            child.stdin = null;
            child.stdout = null;
            child.stderr = null;
            child.id = null;
            return if (rc == pid) std.Io.Threaded.statusToTerm(@bitCast(status)) else null;
        }
        if (rc < 0 and c.errno(rc) == .INTR) continue;
        break;
    }
    _ = c.kill(-pid, .KILL);
    _ = c.kill(pid, .KILL);
    const term = child.wait(io) catch return null;
    // Do not report our own forced cleanup as an engine crash.
    return if (term == .signal and term.signal == .KILL) null else term;
}

const Pending = struct {
    a: Allocator,
    bytes: std.ArrayList(u8) = .empty,
    offset: usize = 0,
    writer: Io.Writer = .{ .buffer = &.{}, .vtable = &.{ .drain = drain } },

    fn remaining(self: *const Pending) []const u8 {
        return self.bytes.items[self.offset..];
    }

    fn consume(self: *Pending, count: usize) void {
        self.offset += count;
        if (self.remaining().len == 0) {
            self.offset = 0;
            if (self.bytes.capacity > 65536) {
                self.bytes.deinit(self.a);
                self.bytes = .empty;
            } else self.bytes.clearRetainingCapacity();
        }
    }

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *Pending = @fieldParentPtr("writer", w);
        const prefix = data[0 .. data.len - 1];
        const last = data[data.len - 1];
        var count = std.math.mul(usize, last.len, splat) catch return error.WriteFailed;
        for (prefix) |part| count = std.math.add(usize, count, part.len) catch return error.WriteFailed;
        if (count > max_pending - self.remaining().len) return error.WriteFailed;
        if (count > max_pending - self.bytes.items.len) {
            const pending = self.remaining();
            std.mem.copyForwards(u8, self.bytes.items, pending);
            self.bytes.items.len = pending.len;
            self.offset = 0;
        }
        self.bytes.ensureUnusedCapacity(self.a, count) catch return error.WriteFailed;
        for (prefix) |part| self.bytes.appendSliceAssumeCapacity(part);
        if (last.len != 0) for (0..splat) |_| self.bytes.appendSliceAssumeCapacity(last);
        return count;
    }
};

const Lines = struct {
    a: Allocator,
    line: std.ArrayList(u8) = .empty,

    fn feed(self: *Lines, bytes: []const u8, context: anytype, comptime onLine: anytype) !void {
        var segments = std.mem.splitScalar(u8, bytes, '\n');
        while (segments.next()) |segment| {
            if (segment.len > max_line - self.line.items.len) return error.AcpLineTooLong;
            if (segments.index == null) {
                try self.line.appendSlice(self.a, segment);
            } else if (self.line.items.len == 0) {
                if (segment.len != 0) try onLine(context, withoutCr(segment));
            } else {
                try self.line.appendSlice(self.a, segment);
                try onLine(context, withoutCr(self.line.items));
                self.line.clearRetainingCapacity();
            }
        }
    }

    fn withoutCr(line: []const u8) []const u8 {
        return if (line.len != 0 and line[line.len - 1] == '\r') line[0 .. line.len - 1] else line;
    }
};

const Tail = struct {
    bytes: [4096]u8 = undefined,
    len: usize = 0,

    fn feed(self: *Tail, bytes: []const u8) void {
        const add = bytes[bytes.len -| self.bytes.len..];
        const keep = @min(self.len, self.bytes.len - add.len);
        std.mem.copyForwards(u8, &self.bytes, self.bytes[self.len - keep .. self.len]);
        @memcpy(self.bytes[keep..][0..add.len], add);
        self.len = keep + add.len;
    }

    fn diagnostic(self: *const Tail, buf: *[512]u8) []const u8 {
        const tail = std.mem.trimEnd(u8, self.bytes[0..self.len], " \t\r\n");
        const start = if (std.mem.lastIndexOfScalar(u8, tail, '\n')) |i| i + 1 else 0;
        const line = tail[@max(start, tail.len -| buf.len)..];
        for (line, buf[0..line.len]) |b, *out| out.* = if (std.ascii.isPrint(b)) b else '?';
        return buf[0..line.len];
    }
};

test "one pollable handle reports both read and write readiness" {
    var pipe: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.pipe(&pipe));
    defer _ = c.close(pipe[0]);
    defer _ = c.close(pipe[1]);
    try nonblocking(pipe[0]);
    try nonblocking(pipe[1]);
    const mux = try Mux.init();
    defer mux.deinit();
    try mux.watch(pipe[0], .stdout, true);
    try mux.watch(pipe[1], .stdin, true);
    var event: [1]c.pollfd = .{.{ .fd = mux.fd, .events = c.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(@as(c_int, 1), c.poll(&event, 1, 100));
    const initial = try mux.ready();
    try std.testing.expect(initial.contains(.stdin));
    try std.testing.expect(!initial.contains(.stdout));
    try mux.watch(pipe[1], .stdin, false);
    try std.testing.expectEqual(@as(isize, 1), c.write(pipe[1], "x", 1));
    try std.testing.expectEqual(@as(c_int, 1), c.poll(&event, 1, 100));
    const readable = try mux.ready();
    try std.testing.expect(readable.contains(.stdout));
    try std.testing.expect(!readable.contains(.stdin));
}

test "exit continuation stays selectable without a readable pipe on macOS" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const mux = try Mux.init();
    defer mux.deinit();
    try mux.keepExitReady();
    var event: [1]c.pollfd = .{.{ .fd = mux.fd, .events = c.POLL.IN, .revents = 0 }};
    for (0..2) |_| {
        try std.testing.expectEqual(@as(c_int, 1), c.poll(&event, 1, 100));
        try std.testing.expect((try mux.ready()).contains(.exit));
    }
}

test "post-exit drain keeps final frames past one burst and stops on an inherited idle pipe" {
    const t = std.testing;
    var temp = t.tmpDir(.{});
    defer temp.cleanup();
    {
        const output = try temp.dir.createFile(t.io, "stream", .{});
        defer output.close(t.io);
        var row: [chunk_size]u8 = @splat(' ');
        row[row.len - 1] = '\n';
        for (0..drain_chunks) |_| try output.writeStreamingAll(t.io, &row);
        try output.writeStreamingAll(t.io, "final result\n");
    }
    const input = try temp.dir.openFile(t.io, "stream", .{});
    defer input.close(t.io);
    var agent: Transport = .{
        .io = t.io,
        .child = .{ .id = null, .thread_handle = {}, .stdin = null, .stdout = input, .stderr = null, .request_resource_usage_statistics = false },
        .mux = try Mux.init(),
        .pending = .{ .a = t.allocator },
        .lines = .{ .a = t.allocator },
    };
    defer agent.deinit();
    const Record = struct {
        fn accept(seen: *bool, line: []const u8) !void {
            if (std.mem.eql(u8, line, "final result")) seen.* = true;
        }
    };
    var seen = false;
    try t.expect(!try agent.drainOutput(&seen, Record.accept));
    try t.expect(!seen);
    try t.expect(try agent.drainOutput(&seen, Record.accept));
    try t.expect(seen);

    var pipe: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), c.pipe(&pipe));
    defer _ = c.close(pipe[0]);
    defer _ = c.close(pipe[1]);
    try nonblocking(pipe[0]);
    agent.child.stdout = .{ .handle = pipe[0], .flags = .{ .nonblocking = true } };
    try t.expect(try agent.drainOutput(&seen, Record.accept));
}

test "split reads preserve lines and allow CRLF" {
    const a = std.testing.allocator;
    var lines: Lines = .{ .a = a };
    defer lines.line.deinit(a);
    const Example = struct {
        fn accept(w: *Io.Writer, line: []const u8) !void {
            try w.writeAll(line);
            try w.writeByte('|');
        }
    };
    var capture: Io.Writer.Allocating = .init(a);
    defer capture.deinit();
    try lines.feed("sam", &capture.writer, Example.accept);
    try lines.feed("ple\r\nnext\nla", &capture.writer, Example.accept);
    try std.testing.expectEqualStrings("sample|next|", capture.written());
    try std.testing.expectEqualStrings("la", lines.line.items);
}

test "wire line limit reserves byte space for the final LF" {
    const t = std.testing;
    var lines: Lines = .{ .a = t.allocator };
    defer lines.line.deinit(t.allocator);
    const payload = try t.allocator.alloc(u8, max_line);
    defer t.allocator.free(payload);
    @memset(payload, 'x');
    const Record = struct {
        fn accept(len: *usize, line: []const u8) !void {
            len.* = line.len;
        }
    };
    var frame_len: usize = 0;
    try lines.feed(payload, &frame_len, Record.accept);
    try t.expectError(error.AcpLineTooLong, lines.feed("x\n", &frame_len, Record.accept));
    try t.expectEqual(@as(usize, 0), frame_len);
    try lines.feed("\n", &frame_len, Record.accept);
    try t.expectEqual(max_line, frame_len);
}

test "ACP write queue retains ordering across partial writes" {
    const a = std.testing.allocator;
    var p: Pending = .{ .a = a };
    defer p.bytes.deinit(a);
    try p.writer.writeAll("first\n");
    p.consume(3);
    try p.writer.writeAll("second\n");
    try std.testing.expectEqualStrings("st\nsecond\n", p.remaining());
    p.consume(p.remaining().len);
    try std.testing.expectEqual(@as(usize, 0), p.remaining().len);
    try std.testing.expectError(error.WriteFailed, p.writer.splatByteAll('x', max_pending + 1));
}

test "stderr keeps a bounded terminal-safe diagnostic" {
    var tail: Tail = .{};
    const noise: [5000]u8 = @splat('x');
    tail.feed(&noise);
    tail.feed("\nfailed\x1b[31m\n\n");
    var safe: [512]u8 = undefined;
    try std.testing.expectEqualStrings("failed?[31m", tail.diagnostic(&safe));
}
