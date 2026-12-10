//! Drive one ACP session alongside the terminal. No engine stream shares the
//! terminal descriptors, and painting never waits for engine output.
const std = @import("std");
const tui = @import("nanoui_tui");
const acp = @import("acp.zig");
const Model = @import("model.zig").Model;
const photos = @import("photos.zig");
const Transport = @import("transport.zig").Transport;
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub fn run(a: Allocator, io: Io, dir: Io.Dir, cwd: []const u8, resume_id: ?[]const u8) !void {
    var terminal = try tui.Terminal.open();
    defer terminal.close();
    var self: Runtime = .{
        .a = a,
        .io = io,
        .cwd = cwd,
        .model = .init(a, cwd),
        .session = .init(a, cwd, resume_id),
    };
    defer self.deinit();
    if (Transport.spawn(a, io, dir)) |agent| {
        self.agent = agent;
        self.begin() catch |err| try self.failTransport(err);
    } else |err| {
        var desc: [200]u8 = undefined;
        const text = if (err == error.FileNotFound)
            "graff not found on PATH; install graff to start an ACP session"
        else
            try std.fmt.bufPrint(&desc, "Could not start graff acp --safe ({t})", .{err});
        try self.model.disconnect(text);
    }
    try self.paint(&terminal);

    var keys: tui.Decoder = .{};
    while (true) {
        const fd = if (self.agent) |*agent| agent.fd() else -1;
        const ready = try terminal.wait(fd, -1, keys.escapePending());
        if (ready.stop) return;
        if (ready.resize) self.dirty = true;
        if (ready.agent_out) self.serviceAgent() catch |err| try self.failTransport(err);
        if (ready.esc_timeout) if (keys.expireEscape()) |key| {
            if (try self.key(key)) return;
        };
        if (ready.input) {
            var buf: [4096]u8 = undefined;
            const n = try terminal.read(&buf);
            if (n == 0) return;
            for (buf[0..n]) |byte| if (keys.feed(byte)) |key| {
                if (try self.key(key)) return;
            };
        }
        if (self.dirty) try self.paint(&terminal);
    }
}

const Runtime = struct {
    a: Allocator,
    io: Io,
    cwd: []const u8,
    model: Model,
    session: acp.Session,
    agent: ?Transport = null,
    previous: ?tui.Frame = null,
    dirty: bool = true,
    running: bool = false,
    saw_exit: bool = false,
    stdout_drained: bool = false,
    stderr_drained: bool = false,
    // Number of queued bytes through the prompt's newline. Keep the draft and
    // photo until all those bytes are actually accepted by the pipe.
    prompt_bytes: usize = 0,
    problem: [1024]u8 = undefined,
    problem_len: usize = 0,
    unresolved_problem: bool = false,

    fn deinit(self: *Runtime) void {
        if (self.agent) |*agent| {
            if (self.saw_exit) _ = agent.stop(true);
            agent.deinit();
        }
        if (self.previous) |*previous| previous.deinit();
        self.session.deinit();
        self.model.deinit();
    }

    fn begin(self: *Runtime) !void {
        const agent = &self.agent.?;
        try self.session.begin(agent.writer());
        try agent.arm();
    }

    fn serviceAgent(self: *Runtime) !void {
        const agent = if (self.agent) |*agent| agent else return;
        const ready = try agent.ready();
        if (ready.contains(.exit) and !self.saw_exit) {
            self.saw_exit = true;
            try agent.keepExitReady();
            try self.model.apply(.clear_permission);
            self.dirty = true;
        }
        if (self.saw_exit) {
            if (self.stdout_drained and self.stderr_drained) return error.AgentExited;
            if (!self.stderr_drained) self.stderr_drained = try agent.drainStderr();
            if (!self.stdout_drained) self.stdout_drained = try agent.drainOutput(self, onLine);
            // Keep a wake even after the last burst so a real prompt result
            // can paint before the final disconnect replaces its status.
            return;
        }
        if (ready.contains(.stderr)) _ = try agent.readStderr();
        var write_failure: ?anyerror = null;
        if (ready.contains(.stdin)) self.writeChunk() catch |err| {
            write_failure = err;
        };
        if (ready.contains(.stdout) and try agent.readOutput(self, onLine) == .eof) return error.AgentOutputClosed;
        if (write_failure) |err| return err;
    }

    fn writeChunk(self: *Runtime) !void {
        const n = try self.agent.?.writeChunk();
        if (self.prompt_bytes == 0) return;
        self.prompt_bytes -|= n;
        if (self.prompt_bytes == 0) {
            try self.model.submitted();
            try self.onEvent(.running);
        }
    }

    fn onLine(self: *Runtime, line: []const u8) !void {
        const agent = &self.agent.?;
        self.unresolved_problem = false;
        // Process final responses but never queue traffic to a dead peer.
        var discard: Io.Writer.Discarding = .init(&.{});
        const writer = if (self.saw_exit) &discard.writer else agent.writer();
        try self.session.receive(line, writer, self, onEvent);
        // A prompt error is followed by done in the same frame. A standalone
        // problem is a malformed exchange or a rejected handshake.
        if (self.unresolved_problem) return error.AgentProtocolError;
        if (!self.saw_exit) try agent.arm();
    }

    fn onEvent(self: *Runtime, event: acp.Event) !void {
        if (self.prompt_bytes != 0 and event != .problem) return error.PrematureAgentResponse;
        switch (event) {
            .running => {
                if (self.running) return;
                self.running = true;
            },
            .done => {
                if (self.unresolved_problem) try self.model.apply(.{ .problem = self.problem[0..self.problem_len] });
                self.unresolved_problem = false;
                self.running = false;
            },
            .problem => |message| {
                // Distinguish a prompt error from a standalone protocol error
                // after the parser has delivered all events for this frame.
                self.unresolved_problem = true;
                self.problem_len = @min(message.len, self.problem.len);
                @memcpy(self.problem[0..self.problem_len], message[0..self.problem_len]);
                return;
            },
            .permission => if (self.saw_exit) return,
            else => {},
        }
        try self.model.apply(event);
        self.dirty = true;
    }

    fn onDisconnect(_: void, _: acp.Event) !void {
        // Let the session release its pending requests, but don't treat its
        // synthetic done on disconnect as a result sent by the agent.
    }

    fn failTransport(self: *Runtime, err: anyerror) !void {
        var stderr_buffer: [512]u8 = undefined;
        const agent = if (self.agent) |*agent| agent else return;
        // EOF and pipe failures can race stderr readiness. Capture what is
        // already present without waiting for a stalled process or descendant.
        if (!self.stderr_drained) for (0..4) |_| if ((agent.readStderr() catch break) != .data) break;
        const diagnostic = agent.diagnostic(&stderr_buffer);
        const term = agent.stop(self.saw_exit);
        agent.deinit();
        self.agent = null;
        self.prompt_bytes = 0;
        try self.session.disconnected({}, onDisconnect);
        const reason = switch (err) {
            error.AgentProtocolError => self.problem[0..@min(self.problem_len, 384)],
            error.AgentExited, error.AgentOutputClosed => "ACP connection closed",
            error.AgentInputClosed => "Agent closed ACP input",
            error.AcpLineTooLong => "Agent sent an oversized ACP line",
            error.TruncatedAcpLine => "Agent sent a truncated ACP line",
            else => @errorName(err),
        };
        var details: [1024]u8 = undefined;
        var out: Io.Writer = .fixed(&details);
        if (term) |status| {
            try out.print("Agent {f}: {s}", .{ status, reason });
        } else try out.print("Agent disconnected: {s}", .{reason});
        if (diagnostic.len != 0) try out.print(" — {s}", .{diagnostic});
        try self.model.disconnect(out.buffered());
        self.dirty = true;
    }

    fn key(self: *Runtime, pressed: tui.Key) !bool {
        // While a prompt's bytes are in flight, preserve the exact draft for
        // commit or failure. Ctrl+C can still exit if the peer stops reading.
        if (self.prompt_bytes != 0) return pressed == .ctrl_c;
        if (self.saw_exit and self.agent != null and pressed == .ctrl_c) return true;
        self.dirty = true;
        const action = try self.model.key(pressed);
        switch (action) {
            .none => {},
            .quit => return true,
            .submit => self.submit() catch |err| switch (err) {
                error.FrameTooLarge => try self.model.note("Prompt or attachment exceeds the ACP size limit"),
                error.ImageNotSupported => try self.model.note("This agent does not accept images; remove the photo before submitting"),
                error.InvalidImage => try self.model.note("Could not send this attachment"),
                error.SessionNotReady => try self.model.note("Agent is not ready"),
                else => try self.failTransport(err),
            },
            .cancel => self.cancel() catch |err| try self.failTransport(err),
            .permission => |index| self.reply(index) catch |err| switch (err) {
                error.InvalidOption => try self.model.note("Choose one of the displayed permission options"),
                else => try self.failTransport(err),
            },
            .attach => |path| try self.attach(path),
            .paste_image => try self.paste(),
        }
        return false;
    }

    fn submit(self: *Runtime) !void {
        if (self.saw_exit) return;
        const agent = if (self.agent) |*agent| agent else return;
        const image: ?acp.Image = if (self.model.photo) |photo| .{ .data = photo.bytes, .mime_type = "image/png" } else null;
        if (image != null and !self.session.can_image) return error.ImageNotSupported;
        try self.session.prompt(self.model.draft(), image, agent.writer());
        self.prompt_bytes = agent.queued();
        try agent.arm();
    }

    fn cancel(self: *Runtime) !void {
        if (self.saw_exit) return;
        const agent = if (self.agent) |*agent| agent else return;
        try self.session.cancel(agent.writer());
        try self.model.apply(.clear_permission);
        try agent.arm();
    }

    fn reply(self: *Runtime, index: ?usize) !void {
        if (self.saw_exit) return;
        const agent = if (self.agent) |*agent| agent else return;
        try self.session.reply(index, agent.writer());
        try self.model.apply(.clear_permission);
        try agent.arm();
    }

    fn attach(self: *Runtime, path: []const u8) !void {
        const photo = photos.fromFile(self.a, self.io, self.cwd, path) catch |err| {
            var buf: [128]u8 = undefined;
            return self.model.note(try std.fmt.bufPrint(&buf, "Could not attach PNG ({t})", .{err}));
        };
        self.model.setPhoto(photo);
    }

    fn paste(self: *Runtime) !void {
        const value = photos.clipboard(self.a, self.io) catch |err| {
            var buf: [128]u8 = undefined;
            return self.model.note(try std.fmt.bufPrint(&buf, "Could not paste ({t})", .{err}));
        };
        switch (value) {
            .image => |photo| self.model.setPhoto(photo),
            .text => |text| {
                defer self.a.free(text);
                _ = try self.model.key(.{ .paste = text });
            },
        }
    }

    fn paint(self: *Runtime, terminal: *tui.Terminal) !void {
        const size = terminal.size();
        var frame: tui.Frame = try .init(self.a, size.cols, size.rows);
        errdefer frame.deinit();
        try self.model.paint(&frame);
        var ansi: Io.Writer.Allocating = .init(self.a);
        defer ansi.deinit();
        try frame.renderAnsi(if (self.previous) |*previous| previous else null, &ansi.writer);
        try terminal.writeAll(ansi.written());
        if (self.previous) |*previous| previous.deinit();
        self.previous = frame;
        self.dirty = false;
    }
};

test {
    _ = @import("transport.zig");
}
