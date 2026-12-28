//! Integration tests for composed `PageOptions.navigation_policy` across
//! WKWebView (macOS) and WebKitGTK (Linux): authorized requests, cancelled
//! redirects, cancelled subframes, synchronous close inside policy callbacks,
//! composed downloads, and trusted IPC using `Call.label` + `Call.origin()`.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const nanoui = @import("nanoui.zig");
const clock = @import("ui/clock.zig");
const platform = @import("platform.zig");
const AttachmentServer = @import("tests_page_download_server.zig").AttachmentServer;

const mac = builtin.os.tag == .macos;
const linux = builtin.os.tag == .linux and !builtin.abi.isAndroid();
const App = if (mac) @import("app.zig").App else if (linux) @import("linux/app.zig").App else void;
const Window = if (mac) @import("window.zig").Window else if (linux) @import("linux/window.zig").Window else void;

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

const NavServer = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    srv: std.Io.net.Server,
    port: u16,
    body: []const u8 = "<!doctype html><html><body>ok</body></html>",
    redirect_to: ?[]const u8 = null,
    stop: std.atomic.Value(bool) = .init(false),
    mu: std.Io.Mutex = .init,
    reqs: std.ArrayList([]u8) = .empty,
    conns: std.ArrayList(std.Io.net.Stream) = .empty,
    workers: std.ArrayList(std.Thread) = .empty,
    thread: ?std.Thread = null,

    fn init(gpa: std.mem.Allocator, body: []const u8, redirect_to: ?[]const u8) !*NavServer {
        const s = try gpa.create(NavServer);
        errdefer gpa.destroy(s);
        var addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var srv = try addr.listen(testing.io, .{ .reuse_address = true });
        errdefer srv.deinit(testing.io);
        s.* = .{ .gpa = gpa, .io = testing.io, .srv = srv, .port = srv.socket.address.getPort(), .body = body, .redirect_to = redirect_to };
        s.thread = try std.Thread.spawn(.{}, serveLoop, .{s});
        return s;
    }

    fn deinit(self: *NavServer) void {
        self.stop.store(true, .release);
        var wake: std.Io.net.IpAddress = .{ .ip4 = .loopback(self.port) };
        if (wake.connect(self.io, .{ .mode = .stream })) |st| st.close(self.io) else |_| {}
        if (self.thread) |t| t.join();
        self.mu.lockUncancelable(self.io);
        for (self.conns.items) |st| st.shutdown(self.io, .both) catch {};
        self.mu.unlock(self.io);
        for (self.workers.items) |t| t.join();
        self.workers.deinit(self.gpa);
        self.conns.deinit(self.gpa);
        self.srv.deinit(self.io);
        for (self.reqs.items) |raw| self.gpa.free(raw);
        self.reqs.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    fn count(self: *NavServer) usize {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.reqs.items.len;
    }

    fn copyReq(self: *NavServer, i: usize) ?[]u8 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (i >= self.reqs.items.len) return null;
        return self.gpa.dupe(u8, self.reqs.items[i]) catch null;
    }

    fn serveLoop(self: *NavServer) void {
        while (!self.stop.load(.acquire)) {
            const st = self.srv.accept(self.io) catch break;
            if (self.stop.load(.acquire)) {
                st.close(self.io);
                break;
            }
            const t = std.Thread.spawn(.{}, handleConn, .{ self, st }) catch {
                self.handleConn(st);
                continue;
            };
            self.mu.lockUncancelable(self.io);
            self.workers.append(self.gpa, t) catch {
                self.mu.unlock(self.io);
                t.join();
                continue;
            };
            self.mu.unlock(self.io);
        }
    }

    fn handleConn(self: *NavServer, st: std.Io.net.Stream) void {
        self.mu.lockUncancelable(self.io);
        self.conns.append(self.gpa, st) catch {};
        self.mu.unlock(self.io);
        defer {
            self.mu.lockUncancelable(self.io);
            for (self.conns.items, 0..) |c, i| {
                if (c.socket.handle == st.socket.handle) {
                    _ = self.conns.swapRemove(i);
                    break;
                }
            }
            self.mu.unlock(self.io);
            st.close(self.io);
        }
        var buf: [4096]u8 = undefined;
        var used: usize = 0;
        while (used < buf.len and !self.stop.load(.acquire)) {
            var vecs = [1][]u8{buf[used..]};
            const res = st.readWithControl(self.io, &vecs, &.{}) catch break;
            if (res.data_len == 0) break;
            used += res.data_len;
            if (std.mem.indexOf(u8, buf[0..used], "\r\n\r\n") != null) break;
        }
        if (used == 0 or self.stop.load(.acquire)) return;
        const raw = buf[0..used];
        if (!std.mem.startsWith(u8, raw, "GET /favicon.ico ")) {
            const dup = self.gpa.dupe(u8, raw) catch return;
            self.mu.lockUncancelable(self.io);
            self.reqs.append(self.gpa, dup) catch self.gpa.free(dup);
            self.mu.unlock(self.io);
        }
        var wbuf: [1024]u8 = undefined;
        var w = st.writer(self.io, &wbuf);
        if (self.redirect_to) |loc| {
            if (std.mem.startsWith(u8, raw, "GET /redir ")) {
                w.interface.print("HTTP/1.1 302 Found\r\nLocation: {s}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{loc}) catch return;
                w.interface.flush() catch {};
                return;
            }
        }
        w.interface.print("HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {d}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n{s}", .{ self.body.len, self.body }) catch return;
        w.interface.flush() catch {};
    }
};

fn makeHiddenApp(gpa: std.mem.Allocator) !*App {
    if (mac) {
        const objc = @import("objc.zig");
        const app = try gpa.create(App);
        app.* = .{
            .gpa = gpa,
            .io = testing.io,
            .options = .{ .quit_on_last_window_closed = false },
            .nsapp = objc.msg(objc.Object, objc.class("NSApplication"), "sharedApplication", .{}),
            .delegate = objc.msg(objc.Object, objc.class("NSObject"), "new", .{}),
            .flags = .{ .hidden = true },
        };
        return app;
    } else if (linux) {
        const gtk = @import("linux/gtk.zig");
        const wk = @import("linux/webkit.zig");
        _ = setenv("WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS", "1", 1);
        if (!gtk.ready() or !wk.load()) return error.SkipZigTest;
        const app = try gpa.create(App);
        app.* = .{
            .gpa = gpa,
            .io = testing.io,
            .options = .{ .name = "nanoui-nav-policy-tests", .quit_on_last_window_closed = false },
            .flags = .{ .hidden = true },
            .gui = true,
            .cpu_only = true,
        };
        return app;
    }
    return error.SkipZigTest;
}

fn freeApp(app: *App) void {
    if (mac) {
        while (app.windows.items.len > 0) app.windows.items[app.windows.items.len - 1].close();
        platform.runFor(0.05);
        @import("ui/surface_wake.zig").sweep();
        app.windows.deinit(app.gpa);
        app.services.deinit(app.gpa);
        @import("objc.zig").release(app.delegate);
        app.gpa.destroy(app);
    } else if (linux) {
        app.destroy();
    }
}

fn pumpUntil(cond: *const bool, timeout_s: f64) !void {
    const end = clock.now() + timeout_s;
    while (!cond.* and clock.now() < end) platform.runFor(0.01);
    if (!cond.*) return error.Timeout;
}

fn pumpCount(srv: *NavServer, want: usize, timeout_s: f64) !void {
    const end = clock.now() + timeout_s;
    while (srv.count() < want and clock.now() < end) platform.runFor(0.01);
    if (srv.count() < want) return error.Timeout;
}

test "navigation_policy authorizes initial request, cancels redirects and subframes, and handles close" {
    if (!mac and !linux) return error.SkipZigTest;
    const pool = if (mac) @import("objc.zig").Pool.push() else {};
    defer if (mac) pool.pop();

    const gpa = testing.allocator;
    const blocked_target = try NavServer.init(gpa, "<!doctype html>blocked", null);
    defer blocked_target.deinit();
    var target_buf: [64]u8 = undefined;
    const target_url = try std.fmt.bufPrint(&target_buf, "http://127.0.0.1:{d}/blocked", .{blocked_target.port});

    var main_html_buf: [256]u8 = undefined;
    const main_html = try std.fmt.bufPrint(&main_html_buf, "<!doctype html><p>top</p><iframe src=\"{s}\"></iframe>", .{target_url});
    const srv = try NavServer.init(gpa, main_html, target_url);
    defer srv.deinit();

    const app = try makeHiddenApp(gpa);
    defer freeApp(app);

    const Policy = struct {
        deny_prefix: []const u8,
        close_prefix: []const u8 = "http://invalid.invalid",
        window: ?*Window = null,
        saw_main: bool = false,
        saw_redirect: bool = false,
        saw_subframe: bool = false,
        denied_hits: usize = 0,

        fn decide(ctx: ?*anyopaque, req: nanoui.PageNavigationRequest) nanoui.PageNavigationDecision {
            const p: *@This() = @ptrCast(@alignCast(ctx.?));
            if (std.mem.startsWith(u8, req.url, p.close_prefix)) {
                if (p.window) |w| {
                    p.window = null;
                    w.close();
                }
                return .cancel;
            }
            if (std.mem.startsWith(u8, req.url, p.deny_prefix)) {
                p.denied_hits += 1;
                if (req.is_redirect) p.saw_redirect = true;
                if (!req.is_main_frame) p.saw_subframe = true;
                return .cancel;
            }
            if (req.is_main_frame and !req.is_redirect and !req.is_new_window) p.saw_main = true;
            return .allow;
        }
    };
    var state: Policy = .{ .deny_prefix = target_url };
    const win = try app.newWindow(.{
        .title = "nav-policy",
        .visible = false,
        .content = .{ .page = .{
            .private = true,
            .defer_initial_load = true,
            .navigation_policy = .{ .ctx = &state, .decide = Policy.decide },
        } },
    });

    var auth_buf: [64]u8 = undefined;
    const auth_url = try std.fmt.bufPrint(&auth_buf, "http://127.0.0.1:{d}/auth", .{srv.port});
    try win.loadPageRequest(.{ .url = auth_url, .headers = &.{.{ .name = "X-Policy-Token", .value = "ok" }} });
    try pumpCount(srv, 1, 15.0);
    const req0 = srv.copyReq(0).?;
    defer gpa.free(req0);
    try testing.expect(std.mem.indexOf(u8, req0, "X-Policy-Token: ok") != null or std.mem.indexOf(u8, req0, "x-policy-token: ok") != null);
    // The server counts a request before it answers it: the page has yet to
    // arrive, and its frame to ask the policy.
    const frame_end = clock.now() + 5.0;
    while (state.denied_hits == 0 and clock.now() < frame_end) platform.runFor(0.01);
    platform.runFor(0.15);
    try testing.expect(state.saw_main);
    try testing.expect(state.denied_hits >= 1);
    if (mac) try testing.expect(state.saw_subframe);
    try testing.expectEqual(@as(usize, 0), blocked_target.count());

    var redir_buf: [64]u8 = undefined;
    const redir_url = try std.fmt.bufPrint(&redir_buf, "http://127.0.0.1:{d}/redir", .{srv.port});
    const denied_before = state.denied_hits;
    win.setPageUrl(redir_url);
    try pumpCount(srv, 2, 15.0);
    const end = clock.now() + 5.0;
    while (state.denied_hits == denied_before and clock.now() < end) platform.runFor(0.01);
    try testing.expect(state.denied_hits > denied_before);
    if (mac) try testing.expect(state.saw_redirect);
    platform.runFor(0.15);
    try testing.expectEqual(@as(usize, 0), blocked_target.count());

    // Synchronous close inside navigation_policy must tear down safely.
    var close_url_buf: [64]u8 = undefined;
    const close_url = try std.fmt.bufPrint(&close_url_buf, "http://127.0.0.1:{d}/close-me", .{srv.port});
    state.close_prefix = close_url;
    state.window = win;
    win.setPageUrl(close_url);
    const deadline = clock.now() + 5.0;
    while (state.window != null and clock.now() < deadline) platform.runFor(0.01);
    try testing.expect(state.window == null);
    platform.runFor(0.05);
}

test "navigation_policy composes with download and enforces trusted IPC Call.label and Call.origin" {
    if (!mac and !linux) return error.SkipZigTest;
    const pool = if (mac) @import("objc.zig").Pool.push() else {};
    defer if (mac) pool.pop();

    const gpa = testing.allocator;
    const io = testing.io;
    const payload = "policy-download-ok";
    const dl_srv = try AttachmentServer.init(gpa, payload);
    defer dl_srv.deinit();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    const dest = try std.fs.path.join(gpa, &.{ base, "out.bin" });
    defer gpa.free(dest);

    const app = try makeHiddenApp(gpa);
    defer freeApp(app);

    const DlState = struct {
        dest_path: []const u8,
        policy_saw_dl: bool = false,
        done: bool = false,
        status: ?nanoui.PageDownloadStatus = null,
        fn policy(ctx: ?*anyopaque, req: nanoui.PageNavigationRequest) nanoui.PageNavigationDecision {
            const s: *@This() = @ptrCast(@alignCast(ctx.?));
            if (std.mem.endsWith(u8, req.url, "/dl")) s.policy_saw_dl = true;
            return .allow;
        }
        fn choose(ctx: ?*anyopaque, _: nanoui.PageDownloadRequest, d: *nanoui.PageDownloadDestination) void {
            d.choose(@as(*@This(), @ptrCast(@alignCast(ctx.?))).dest_path);
        }
        fn complete(ctx: ?*anyopaque, res: nanoui.PageDownloadResult) void {
            const s: *@This() = @ptrCast(@alignCast(ctx.?));
            s.status = res.status;
            s.done = true;
        }
    };
    var dl_state: DlState = .{ .dest_path = dest };
    var dl_url_buf: [64]u8 = undefined;
    const dl_url = try std.fmt.bufPrint(&dl_url_buf, "http://127.0.0.1:{d}/dl", .{dl_srv.port});
    const dl_win = try app.newWindow(.{
        .title = "nav-policy-dl",
        .visible = false,
        .content = .{ .page = .{
            .url = dl_url,
            .private = true,
            .navigation_policy = .{ .ctx = &dl_state, .decide = DlState.policy },
            .download = .{ .ctx = &dl_state, .decide_destination = DlState.choose, .on_complete = DlState.complete },
        } },
    });
    try pumpUntil(&dl_state.done, 15.0);
    try testing.expect(dl_state.policy_saw_dl);
    try testing.expectEqual(@as(?nanoui.PageDownloadStatus, .finished), dl_state.status);
    const saved = try tmp.dir.readFileAlloc(io, "out.bin", gpa, .limited(64));
    defer gpa.free(saved);
    try testing.expectEqualStrings(payload, saved);
    dl_win.close();

    // Trusted typed IPC: gate calls on Call.label and Call.origin().
    const ipc_call = "<script>window.webkit.messageHandlers.nanoui.postMessage('{\"t\":\"call\",\"id\":1,\"m\":\"TrustedGate.act\",\"a\":[]}');</script>";
    const child_srv = try NavServer.init(gpa, "<!doctype html>" ++ ipc_call, null);
    defer child_srv.deinit();
    var child_buf: [64]u8 = undefined;
    const child_url = try std.fmt.bufPrint(&child_buf, "http://127.0.0.1:{d}/child", .{child_srv.port});
    var main_buf: [320]u8 = undefined;
    const page_body = try std.fmt.bufPrint(&main_buf, "<!doctype html>{s}<iframe src=\"{s}\"></iframe>", .{ ipc_call, child_url });
    const main_srv = try NavServer.init(gpa, page_body, null);
    defer main_srv.deinit();
    var main_origin_buf: [64]u8 = undefined;
    const main_origin = try std.fmt.bufPrint(&main_origin_buf, "http://127.0.0.1:{d}", .{main_srv.port});
    var main_url_buf: [64]u8 = undefined;
    const main_url = try std.fmt.bufPrint(&main_url_buf, "{s}/app", .{main_origin});

    const TrustedGate = struct {
        trusted_origin: []const u8,
        accepted: bool = false,
        rejected: usize = 0,
        pub fn act(self: *@This(), call: *nanoui.Call) bool {
            if (std.mem.eql(u8, call.label, "trusted") and std.mem.eql(u8, call.origin(), self.trusted_origin)) {
                self.accepted = true;
                return true;
            }
            self.rejected += 1;
            return false;
        }
    };
    var gate: TrustedGate = .{ .trusted_origin = main_origin };
    try app.bind(&gate);

    _ = try app.newWindow(.{ .title = "trusted", .visible = false, .content = .{ .page = .{
        .url = main_url,
        .label = "trusted",
        .private = true,
        .navigation_policy = .{ .ctx = null, .decide = struct {
            fn f(_: ?*anyopaque, _: nanoui.PageNavigationRequest) nanoui.PageNavigationDecision {
                return .allow;
            }
        }.f },
    } } });
    _ = try app.newWindow(.{ .title = "untrusted", .visible = false, .content = .{ .page = .{
        .url = main_url,
        .label = "untrusted",
        .private = true,
    } } });
    try pumpUntil(&gate.accepted, 15.0);
    const rej_end = clock.now() + 5.0;
    const want_rej: usize = if (mac) 2 else 1;
    while (gate.rejected < want_rej and clock.now() < rej_end) platform.runFor(0.01);
    try testing.expect(gate.rejected >= want_rej);
}
