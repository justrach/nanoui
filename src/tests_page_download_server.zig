//! Loopback HTTP attachments for the hidden native webview tests.
const std = @import("std");
const testing = std.testing;

pub const AttachmentServer = struct {
    payload: []const u8,
    gpa: std.mem.Allocator,
    srv: std.Io.net.Server,
    port: u16,
    stop: std.atomic.Value(bool) = .init(false),
    saw_auth_header: std.atomic.Value(bool) = .init(false),
    raw_hits: std.atomic.Value(u32) = .init(0),
    dl_hits: std.atomic.Value(u32) = .init(0),
    finish_truncated: std.Io.Event = .unset,
    interrupted_hits: std.atomic.Value(u32) = .init(0),
    interrupted_sent: std.atomic.Value(bool) = .init(false),
    network_fail_hits: std.atomic.Value(u32) = .init(0),
    finish_network_fail: std.Io.Event = .unset,
    finish_interrupted: std.Io.Event = .unset,
    mu: std.Io.Mutex = .init,
    conns: std.ArrayList(std.Io.net.Stream) = .empty,
    workers: std.ArrayList(std.Thread) = .empty,
    thread: ?std.Thread = null,

    pub const truncated_route = "/truncated";
    pub const interrupted_route = "/interrupted";
    pub const network_fail_route = "/network-fail";
    pub const raw_route = "/raw.bin";
    /// A page whose two iframes load `raw_route` and `/dl`.
    pub const frames_route = "/frames";
    const truncated_body = 1024;

    pub fn init(gpa: std.mem.Allocator, payload: []const u8) !*AttachmentServer {
        const s = try gpa.create(AttachmentServer);
        errdefer gpa.destroy(s);
        var addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var srv = try addr.listen(testing.io, .{ .reuse_address = true });
        errdefer srv.deinit(testing.io);
        s.* = .{ .payload = payload, .gpa = gpa, .srv = srv, .port = srv.socket.address.getPort() };
        s.thread = try std.Thread.spawn(.{}, run, .{s});
        return s;
    }

    pub fn deinit(self: *AttachmentServer) void {
        self.stop.store(true, .release);
        self.releaseTruncated();
        self.releaseNetworkFail();
        self.releaseInterrupted();
        var addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(self.port) };
        if (addr.connect(testing.io, .{ .mode = .stream })) |st| st.close(testing.io) else |_| {}
        if (self.thread) |t| t.join();
        self.mu.lockUncancelable(testing.io);
        for (self.conns.items) |st| st.shutdown(testing.io, .both) catch {};
        self.mu.unlock(testing.io);
        for (self.workers.items) |t| t.join();
        self.conns.deinit(self.gpa);
        self.workers.deinit(self.gpa);
        self.srv.deinit(testing.io);
        self.gpa.destroy(self);
    }

    pub fn releaseTruncated(self: *AttachmentServer) void {
        self.finish_truncated.set(testing.io);
    }

    pub fn releaseInterrupted(self: *AttachmentServer) void {
        self.finish_interrupted.set(testing.io);
    }

    pub fn releaseNetworkFail(self: *AttachmentServer) void {
        self.finish_network_fail.set(testing.io);
    }

    fn removeConn(self: *AttachmentServer, st: std.Io.net.Stream) void {
        self.mu.lockUncancelable(testing.io);
        defer self.mu.unlock(testing.io);
        for (self.conns.items, 0..) |c, i| {
            if (c.socket.handle == st.socket.handle) {
                _ = self.conns.swapRemove(i);
                break;
            }
        }
    }

    fn run(self: *AttachmentServer) void {
        while (!self.stop.load(.acquire)) {
            const st = self.srv.accept(testing.io) catch break;
            if (self.stop.load(.acquire)) {
                st.close(testing.io);
                break;
            }
            self.mu.lockUncancelable(testing.io);
            self.conns.append(self.gpa, st) catch {
                self.mu.unlock(testing.io);
                st.close(testing.io);
                continue;
            };
            self.mu.unlock(testing.io);
            self.workers.ensureUnusedCapacity(self.gpa, 1) catch {
                self.removeConn(st);
                st.close(testing.io);
                continue;
            };
            const t = std.Thread.spawn(.{}, handleConn, .{ self, st }) catch {
                self.removeConn(st);
                st.close(testing.io);
                continue;
            };
            self.workers.appendAssumeCapacity(t);
        }
    }

    fn handleConn(self: *AttachmentServer, st: std.Io.net.Stream) void {
        defer {
            self.removeConn(st);
            st.close(testing.io);
        }
        var rbuf: [2048]u8 = undefined;
        var used: usize = 0;
        while (used < rbuf.len and !self.stop.load(.acquire)) {
            var vecs = [1][]u8{rbuf[used..]};
            const res = st.readWithControl(testing.io, &vecs, &.{}) catch break;
            if (res.data_len == 0) break;
            used += res.data_len;
            if (std.mem.indexOf(u8, rbuf[0..used], "\r\n\r\n") != null) break;
        }
        const req = rbuf[0..used];
        if (req.len == 0 or self.stop.load(.acquire)) return;
        if (std.mem.startsWith(u8, req, "GET " ++ interrupted_route ++ " ")) {
            self.interruptAttachment(st, req);
            return;
        }
        if (std.mem.startsWith(u8, req, "GET " ++ network_fail_route ++ " ")) {
            self.networkFailAttachment(st);
            return;
        }
        const truncated = std.mem.startsWith(u8, req, "GET " ++ truncated_route ++ " ");
        // Bytes no engine shows, without an attachment header.
        const raw = std.mem.startsWith(u8, req, "GET " ++ raw_route ++ " ");
        const dl = std.mem.startsWith(u8, req, "GET /dl ");
        if (raw) _ = self.raw_hits.fetchAdd(1, .acq_rel);
        if (dl) _ = self.dl_hits.fetchAdd(1, .acq_rel);
        if (truncated or raw or dl) {
            var wbuf: [1024]u8 = undefined;
            var wr = st.writer(testing.io, &wbuf);
            const disposition = if (raw) "" else "Content-Disposition: attachment; filename=\"server-export.bin\"\r\n";
            // A truncated body is long enough to be sniffed (libsoup reads 512
            // bytes, or to the end, before WebKitGTK sees the response), then
            // stops one byte short of its length.
            const pad = if (truncated and self.payload.len < truncated_body) truncated_body - self.payload.len else 0;
            wr.interface.print("HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\n{s}Content-Length: {d}\r\nConnection: close\r\n\r\n", .{ disposition, self.payload.len + pad + @as(usize, @intFromBool(truncated)) }) catch return;
            wr.interface.writeAll(self.payload) catch return;
            wr.interface.splatByteAll(0, pad) catch return;
            wr.interface.flush() catch return;
            if (truncated) self.finish_truncated.waitUncancelable(testing.io);
        } else {
            if (std.mem.indexOf(u8, req, "X-Nano-Test: ok") != null) self.saw_auth_header.store(true, .release);
            const frames = std.mem.startsWith(u8, req, "GET " ++ frames_route ++ " ");
            const body = if (frames)
                "<!doctype html><iframe src=\"" ++ raw_route ++ "\"></iframe><iframe src=\"/dl\"></iframe>"
            else
                "<!doctype html><p>ok</p>";
            var wbuf: [1024]u8 = undefined;
            var wr = st.writer(testing.io, &wbuf);
            wr.interface.print("HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body }) catch return;
            wr.interface.flush() catch {};
        }
    }

    /// Give the engine a real attachment to intercept and hold the origin
    /// until the host has observed bytes. The retry can resume at the
    /// boundary or restart with the full attachment.
    fn interruptAttachment(self: *AttachmentServer, st: std.Io.net.Stream, req: []const u8) void {
        var buffer: [1024]u8 = undefined;
        var writer = st.writer(testing.io, &buffer);
        const out = &writer.interface;
        const headers = "Content-Type: application/octet-stream\r\n" ++
            "Content-Disposition: attachment; filename=\"interrupted.bin\"\r\n" ++
            "Accept-Ranges: bytes\r\nETag: \"fixture-v1\"\r\nConnection: close\r\n";
        const len = self.payload.len;
        const retry = self.interrupted_hits.fetchAdd(1, .acq_rel) != 0;
        var range_buf: [64]u8 = undefined;
        const range = std.fmt.bufPrint(&range_buf, "\r\nrange: bytes={d}-", .{len}) catch unreachable;
        if (retry and std.ascii.findIgnoreCase(req, range) != null) {
            out.print("HTTP/1.1 206 Partial Content\r\n{s}Content-Length: {d}\r\nContent-Range: bytes {d}-{d}/{d}\r\n\r\n", .{
                headers, len, len, len * 2 - 1, len * 2,
            }) catch return;
        } else {
            out.print("HTTP/1.1 200 OK\r\n{s}Content-Length: {d}\r\n\r\n", .{ headers, len * 2 }) catch return;
            out.writeAll(self.payload) catch return;
        }
        if (retry) {
            out.splatByteAll('R', len) catch return;
            out.flush() catch {};
            return;
        }
        out.flush() catch return;
        self.finish_interrupted.waitUncancelable(testing.io);
        if (self.stop.load(.acquire)) return;
        st.shutdown(testing.io, .both) catch return;
        self.interrupted_sent.store(true, .release);
    }

    /// Incomplete chunked transfer without Accept-Ranges so HTTP engines reject
    /// resumption and report a real network failure.
    fn networkFailAttachment(self: *AttachmentServer, st: std.Io.net.Stream) void {
        var buffer: [1024]u8 = undefined;
        var writer = st.writer(testing.io, &buffer);
        const out = &writer.interface;
        const retry = self.network_fail_hits.fetchAdd(1, .acq_rel) != 0;
        if (retry) {
            out.print("HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{}) catch return;
            out.flush() catch {};
            return;
        }
        const pad = if (self.payload.len < truncated_body) truncated_body - self.payload.len else 0;
        out.print(
            "HTTP/1.1 200 OK\r\n" ++
                "Content-Type: application/octet-stream\r\n" ++
                "Content-Disposition: attachment; filename=\"network-fail.bin\"\r\n" ++
                "Transfer-Encoding: chunked\r\n" ++
                "Accept-Ranges: none\r\n" ++
                "Connection: close\r\n\r\n{x}\r\n",
            .{self.payload.len + pad},
        ) catch return;
        out.writeAll(self.payload) catch return;
        out.splatByteAll(0, pad) catch return;
        out.writeAll("\r\n") catch return;
        out.flush() catch return;
        self.finish_network_fail.waitUncancelable(testing.io);
        if (self.stop.load(.acquire)) return;
        out.writeAll("10\r\nabc") catch {};
        out.flush() catch {};
        st.shutdown(testing.io, .both) catch {};
    }
};
