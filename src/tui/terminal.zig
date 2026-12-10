//! POSIX session ownership. An ordinary self-pipe bridges process signals to
//! poll without racing the transition into sleep or needing an idle timer.
const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const posix = std.posix;

const Size = struct { cols: usize, rows: usize };

pub const Ready = struct {
    input: bool = false,
    agent_out: bool = false,
    agent_err: bool = false,
    resize: bool = false,
    stop: bool = false,
    esc_timeout: bool = false,
};

pub const supported = builtin.os.tag == .macos or (builtin.os.tag == .linux and !builtin.abi.isAndroid());

pub const Terminal = if (supported) PosixTerminal else struct {
    pub fn open() !Terminal {
        return error.UnsupportedPlatform;
    }
    pub fn close(_: *Terminal) void {}
    pub fn size(_: *const Terminal) Size {
        return .{ .cols = 80, .rows = 24 };
    }
    pub fn read(_: *Terminal, _: []u8) !usize {
        return error.UnsupportedPlatform;
    }
    pub fn writeAll(_: *const Terminal, _: []const u8) !void {
        return error.UnsupportedPlatform;
    }
    pub fn wait(_: *Terminal, _: c_int, _: c_int, _: bool) !Ready {
        return error.UnsupportedPlatform;
    }
};

const enter_modes = "\x1b[?25s\x1b[?2004s\x1b[?1049h\x1b[?25l\x1b[?2004h\x1b[>1u";
const leave_modes = "\x1b[<u\x1b[?2004l\x1b[0m\x1b[?1049l\x1b[?25h\x1b[?2004r\x1b[?25r";
const escape_ns = 35 * std.time.ns_per_ms;
const signals = [_]posix.SIG{ .WINCH, .TERM, .INT, .HUP, .QUIT };
const resize_notice: u8 = 1;
const stop_notice: u8 = 2;
var owns_terminal = std.atomic.Value(bool).init(false);
var handler_fd = std.atomic.Value(c_int).init(-1);
var handlers_running = std.atomic.Value(u32).init(0);
var notices = std.atomic.Value(u8).init(0);

extern "c" fn cfmakeraw(termios: *posix.termios) void;

const PosixTerminal = struct {
    input: c_int,
    output: c_int,
    saved: posix.termios,
    wake_pipe: [2]c_int,
    previous: [signals.len]posix.Sigaction = undefined,
    escape_deadline: ?i64 = null,

    /// The sole terminal owner borrows stdin and stdout. Defer `close` and
    /// leave the event loop when `wait` reports `stop` to restore the session.
    pub fn open() !Terminal {
        return openFds(posix.STDIN_FILENO, posix.STDOUT_FILENO);
    }

    fn openFds(input: c_int, output: c_int) !Terminal {
        if (c.isatty(input) == 0 or c.isatty(output) == 0) return error.NotATerminal;
        if (owns_terminal.cmpxchgStrong(false, true, .acquire, .monotonic) != null)
            return error.TerminalAlreadyOpen;
        errdefer owns_terminal.store(false, .release);
        var term: Terminal = .{
            .input = input,
            .output = output,
            .saved = try posix.tcgetattr(input),
            .wake_pipe = try nonblockingPipe(),
        };
        var installed: usize = 0;
        errdefer term.closeWake(installed);
        handler_fd.store(term.wake_pipe[1], .seq_cst);
        var action: posix.Sigaction = .{ .handler = .{ .handler = signalHandler }, .mask = posix.sigemptyset(), .flags = 0 };
        for (signals) |sig| posix.sigaddset(&action.mask, sig);
        for (signals) |sig| {
            if (c.sigaction(sig, &action, &term.previous[installed]) != 0) return error.SignalInstallFailed;
            installed += 1;
        }
        var raw = term.saved;
        cfmakeraw(&raw);
        raw.cc[@backingInt(posix.V.MIN)] = 1;
        raw.cc[@backingInt(posix.V.TIME)] = 0;
        try posix.tcsetattr(input, .NOW, raw);
        errdefer term.restoreModes();
        try term.writeAll(enter_modes);
        return term;
    }

    pub fn close(self: *Terminal) void {
        if (self.wake_pipe[0] < 0) return;
        self.restoreModes();
        self.closeWake(signals.len);
        owns_terminal.store(false, .release);
    }

    fn restoreModes(self: *Terminal) void {
        // Discard bytes still queued for the raw application, rather than
        // passing them to the shell. On Darwin a switch to canonical mode
        // without a flush also sets the kernel's pending-input (PENDIN) flag.
        posix.tcsetattr(self.input, .FLUSH, self.saved) catch {
            posix.tcsetattr(self.input, .NOW, self.saved) catch {};
        };
        self.writeAll(leave_modes) catch {};
    }

    fn closeWake(self: *Terminal, installed: usize) void {
        handler_fd.store(-1, .seq_cst);
        for (signals[0..installed], self.previous[0..installed]) |sig, *previous| {
            _ = c.sigaction(sig, previous, null);
        }
        // A signal could already be running on another thread. Don't let it
        // write to a recycled fd; the handler only performs a nonblocking write.
        while (handlers_running.load(.seq_cst) != 0) std.Thread.yield() catch {};
        closePair(self.wake_pipe);
        self.wake_pipe = .{ -1, -1 };
        notices.store(0, .monotonic);
    }

    pub fn size(self: *const Terminal) Size {
        var ws: posix.winsize = undefined;
        for ([_]c_int{ self.output, self.input }) |fd| {
            if (c.ioctl(fd, @bitCast(@as(u32, c.T.IOCGWINSZ)), &ws) == 0 and ws.col != 0 and ws.row != 0)
                return .{ .cols = ws.col, .rows = ws.row };
        }
        return .{ .cols = 80, .rows = 24 };
    }

    pub fn read(self: *Terminal, buf: []u8) !usize {
        if (self.wake_pipe[0] < 0) return error.TerminalClosed;
        const n = try posix.read(self.input, buf);
        if (n != 0) self.escape_deadline = null;
        return n;
    }

    pub fn writeAll(self: *const Terminal, bytes: []const u8) !void {
        if (self.wake_pipe[0] < 0) return error.TerminalClosed;
        try writeFd(self.output, bytes);
    }

    /// Pipe EOF/error is reported as readable. Use -1 for unowned pipes.
    /// Poll has an infinite timeout unless the decoder has a bare Escape.
    pub fn wait(self: *Terminal, agent_out: c_int, agent_err: c_int, partial_escape: bool) !Ready {
        if (self.wake_pipe[0] < 0) return error.TerminalClosed;
        if (!partial_escape) {
            self.escape_deadline = null;
        } else if (self.escape_deadline == null) {
            self.escape_deadline = (try monotonic()) + escape_ns;
        }
        const bad = c.POLL.HUP | c.POLL.ERR | c.POLL.NVAL;
        var fds: [4]c.pollfd = .{
            .{ .fd = self.input, .events = c.POLL.IN, .revents = 0 },
            .{ .fd = self.wake_pipe[0], .events = c.POLL.IN, .revents = 0 },
            .{ .fd = agent_out, .events = c.POLL.IN, .revents = 0 },
            .{ .fd = agent_err, .events = c.POLL.IN, .revents = 0 },
        };
        while (true) {
            const timeout: c_int = if (self.escape_deadline) |deadline| blk: {
                const remaining = @max(0, deadline - try monotonic());
                break :blk @intCast(@divFloor(remaining + std.time.ns_per_ms - 1, std.time.ns_per_ms));
            } else -1;
            switch (posix.errno(c.poll(&fds, fds.len, timeout))) {
                .SUCCESS => {},
                .INTR => continue, // Recompute from the original deadline.
                else => return error.PollFailed,
            }
            if (fds[1].revents & c.POLL.IN != 0) try drain(self.wake_pipe[0]);
            if (fds[1].revents & bad != 0) return error.SignalPipeFailed;
            const signals_ready = notices.swap(0, .acq_rel);
            var ready: Ready = .{
                .input = fds[0].revents & c.POLL.IN != 0,
                .agent_out = fds[2].revents & (c.POLL.IN | bad) != 0,
                .agent_err = fds[3].revents & (c.POLL.IN | bad) != 0,
                .resize = signals_ready & resize_notice != 0,
                .stop = signals_ready & stop_notice != 0 or fds[0].revents & bad != 0,
            };
            // When bytes are ready, let input complete the ESC sequence first.
            if (!ready.input) if (self.escape_deadline) |deadline| {
                if (try monotonic() >= deadline) {
                    ready.esc_timeout = true;
                    self.escape_deadline = null;
                }
            };
            if (ready.input or ready.agent_out or ready.agent_err or ready.resize or ready.stop or ready.esc_timeout)
                return ready;
        }
    }
};

fn signalHandler(sig: posix.SIG) callconv(.c) void {
    _ = handlers_running.fetchAdd(1, .seq_cst);
    defer _ = handlers_running.fetchSub(1, .seq_cst);
    const fd = handler_fd.load(.seq_cst);
    if (fd < 0) return;
    const errno = c._errno();
    const saved = errno.*;
    defer errno.* = saved;
    _ = notices.fetchOr(if (sig == .WINCH) resize_notice else stop_notice, .release);
    // A full pipe is already readable. The atomic flags retain even a
    // termination notice that arrives while every pipe slot is occupied.
    while (posix.errno(c.write(fd, "\x00", 1)) == .INTR) {}
}

fn monotonic() !i64 {
    var ts: c.timespec = undefined;
    if (c.clock_gettime(.MONOTONIC, &ts) != 0) return error.ClockFailed;
    return @as(i64, ts.sec) * std.time.ns_per_s + ts.nsec;
}

fn drain(fd: c_int) !void {
    var bytes: [256]u8 = undefined;
    for (0..16) |_| {
        const n = posix.read(fd, &bytes) catch |err| switch (err) {
            error.WouldBlock => return,
            else => return err,
        };
        if (n == 0) return error.SignalPipeFailed;
    }
}

fn writeFd(fd: c_int, bytes: []const u8) !void {
    var rest = bytes;
    while (rest.len != 0) {
        const n = c.write(fd, rest.ptr, @min(rest.len, 1024 * 1024));
        switch (posix.errno(n)) {
            .SUCCESS => if (n > 0) {
                rest = rest[@intCast(n)..];
            } else return error.WriteFailed,
            .INTR => continue,
            else => return error.WriteFailed,
        }
    }
}

fn closePair(fds: [2]c_int) void {
    for (fds) |fd| _ = c.close(fd);
}

fn nonblockingPipe() ![2]c_int {
    var fds: [2]c_int = undefined;
    if (builtin.os.tag == .linux) {
        if (c.pipe2(&fds, .{ .NONBLOCK = true, .CLOEXEC = true }) != 0) return error.SignalPipeFailed;
        return fds;
    }
    if (c.pipe(&fds) != 0) return error.SignalPipeFailed;
    errdefer closePair(fds);
    const nonblocking: c_int = @bitCast(posix.O{ .NONBLOCK = true });
    for (fds) |fd| {
        if (c.fcntl(fd, c.F.SETFD, @as(c_int, posix.FD_CLOEXEC)) != 0 or c.fcntl(fd, c.F.SETFL, nonblocking) != 0)
            return error.SignalPipeFailed;
    }
    return fds;
}

extern "c" fn posix_openpt(flags: posix.O) c_int;
extern "c" fn grantpt(fd: c_int) c_int;
extern "c" fn unlockpt(fd: c_int) c_int;
extern "c" fn ptsname(fd: c_int) ?[*:0]const u8;

fn testPty() ![2]c_int {
    const flags: posix.O = .{ .ACCMODE = .RDWR, .CLOEXEC = true, .NOCTTY = true, .NONBLOCK = true };
    const master = posix_openpt(flags);
    if (master < 0) return error.SkipZigTest;
    errdefer _ = c.close(master);
    if (grantpt(master) != 0 or unlockpt(master) != 0) return error.SkipZigTest;
    const slave = c.open(ptsname(master) orelse return error.SkipZigTest, flags);
    if (slave < 0) return error.SkipZigTest;
    return .{ master, slave };
}

fn expectBytes(fd: c_int, expected: []const u8) !void {
    var bytes: [128]u8 = undefined;
    var got: usize = 0;
    while (got < expected.len) {
        var fds = [_]c.pollfd{.{ .fd = fd, .events = c.POLL.IN, .revents = 0 }};
        try std.testing.expect(try posix.poll(&fds, 1000) == 1);
        const n = try posix.read(fd, bytes[got..expected.len]);
        try std.testing.expect(n != 0);
        got += n;
    }
    try std.testing.expectEqualStrings(expected, bytes[0..got]);
}

test "terminal session restores a private PTY and wakes for input, pipes and signals" {
    if (!supported) return error.SkipZigTest;
    const t = std.testing;
    const pty = try testPty();
    defer closePair(pty);
    const before = try posix.tcgetattr(pty[1]);
    var winsize: posix.winsize = .{ .col = 97, .row = 31, .xpixel = 0, .ypixel = 0 };
    const set_size: u32 = if (builtin.os.tag == .macos) 0x80087467 else c.T.IOCSWINSZ;
    try t.expectEqual(@as(c_int, 0), c.ioctl(pty[1], @bitCast(set_size), &winsize));
    var terminal = try PosixTerminal.openFds(pty[1], pty[1]);
    defer terminal.close();
    try t.expectError(error.TerminalAlreadyOpen, PosixTerminal.openFds(pty[1], pty[1]));
    try t.expectEqual(Size{ .cols = 97, .rows = 31 }, terminal.size());
    try t.expect(!(try posix.tcgetattr(pty[1])).lflag.ICANON);
    try expectBytes(pty[0], enter_modes);

    const out = try nonblockingPipe();
    defer closePair(out);
    const err = try nonblockingPipe();
    defer closePair(err);
    try writeFd(pty[0], "x");
    try writeFd(out[1], "a");
    try writeFd(err[1], "b");
    try t.expectEqual(@as(c_int, 0), c.raise(.WINCH));
    const ready = try terminal.wait(out[0], err[0], false);
    try t.expect(ready.input and ready.agent_out and ready.agent_err and ready.resize);
    try t.expect(!ready.stop and !ready.esc_timeout);
    var bytes: [1]u8 = undefined;
    try t.expectEqual(@as(usize, 1), try terminal.read(&bytes));
    try t.expectEqualStrings("x", &bytes);
    try t.expect((try terminal.wait(-1, -1, true)).esc_timeout);
    try t.expectEqual(@as(c_int, 0), c.raise(.TERM));
    try t.expect((try terminal.wait(-1, -1, false)).stop);

    terminal.close();
    try expectBytes(pty[0], leave_modes);
    try t.expectEqualDeep(before, try posix.tcgetattr(pty[1]));
}
