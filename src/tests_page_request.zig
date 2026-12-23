//! Integration and contract tests for deferred initial page loading,
//! custom request headers, cross-origin redirect header stripping, and
//! load-error callbacks across WKWebView (macOS) and WebKitGTK (Linux).
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const nanoui = @import("nanoui.zig");
const page_request = @import("page_request.zig");
const clock = @import("ui/clock.zig");
const platform = @import("platform.zig");

const mac = builtin.os.tag == .macos;
const linux = builtin.os.tag == .linux and !builtin.abi.isAndroid();
const App = if (mac) @import("app.zig").App else if (linux) @import("linux/app.zig").App else void;
const Window = if (mac) @import("window.zig").Window else if (linux) @import("linux/window.zig").Window else void;

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

pub const RecordedReq = struct {
    raw: []u8,

    pub fn path(self: RecordedReq) []const u8 {
        const sp1 = std.mem.indexOfScalar(u8, self.raw, ' ') orelse return "";
        const rest = self.raw[sp1 + 1 ..];
        const sp2 = std.mem.indexOfScalar(u8, rest, ' ') orelse return rest;
        return rest[0..sp2];
    }

    pub fn headerValue(self: RecordedReq, name: []const u8) ?[]const u8 {
        var it = std.mem.splitSequence(u8, self.raw, "\r\n");
        _ = it.next();
        while (it.next()) |line| {
            if (line.len == 0) break;
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (std.ascii.eqlIgnoreCase(line[0..colon], name)) {
                return std.mem.trim(u8, line[colon + 1 ..], " \t");
            }
        }
        return null;
    }
};

/// A web server on this machine. `/posted` is 204; `/slow` never answers.
pub const LoopbackServer = struct {
    const Response = struct {
        redirect_to: ?[]const u8 = null,
        body: []const u8 = "<!doctype html><html><body>ok</body></html>",
    };

    gpa: std.mem.Allocator,
    io: std.Io,
    srv: std.Io.net.Server,
    port: u16,
    response: Response,
    stop: std.atomic.Value(bool) = .init(false),
    mu: std.Io.Mutex = .init,
    reqs: std.ArrayList(RecordedReq) = .empty,
    conns: std.ArrayList(std.Io.net.Stream) = .empty,
    workers: std.ArrayList(std.Thread) = .empty,
    thread: ?std.Thread = null,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, response: Response) !*LoopbackServer {
        const s = try gpa.create(LoopbackServer);
        errdefer gpa.destroy(s);
        var addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        const srv = try addr.listen(io, .{ .reuse_address = true });
        s.* = .{
            .gpa = gpa,
            .io = io,
            .srv = srv,
            .port = srv.socket.address.getPort(),
            .response = response,
        };
        s.thread = try std.Thread.spawn(.{}, serveLoop, .{s});
        return s;
    }

    pub fn deinit(self: *LoopbackServer) void {
        self.stop.store(true, .release);
        var wake_addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(self.port) };
        if (wake_addr.connect(self.io, .{ .mode = .stream })) |st| {
            st.close(self.io);
        } else |_| {}
        if (self.thread) |t| t.join();
        self.mu.lockUncancelable(self.io);
        for (self.conns.items) |st| st.shutdown(self.io, .both) catch {};
        self.mu.unlock(self.io);
        for (self.workers.items) |t| t.join();
        self.workers.deinit(self.gpa);
        self.conns.deinit(self.gpa);
        self.srv.deinit(self.io);
        for (self.reqs.items) |r| self.gpa.free(r.raw);
        self.reqs.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    pub fn count(self: *LoopbackServer) usize {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.reqs.items.len;
    }

    pub fn hasPath(self: *LoopbackServer, suffix: []const u8) bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (self.reqs.items) |r| {
            if (std.mem.indexOf(u8, r.path(), suffix) != null) return true;
        }
        return false;
    }

    pub fn getCopy(self: *LoopbackServer, idx: usize) ?[]u8 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (idx >= self.reqs.items.len) return null;
        return self.gpa.dupe(u8, self.reqs.items[idx].raw) catch null;
    }

    fn serveLoop(self: *LoopbackServer) void {
        while (!self.stop.load(.acquire)) {
            const stream = self.srv.accept(self.io) catch break;
            if (self.stop.load(.acquire)) {
                stream.close(self.io);
                break;
            }
            const t = std.Thread.spawn(.{}, handleConn, .{ self, stream }) catch {
                self.handleConn(stream);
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

    fn handleConn(self: *LoopbackServer, stream: std.Io.net.Stream) void {
        self.mu.lockUncancelable(self.io);
        self.conns.append(self.gpa, stream) catch {};
        self.mu.unlock(self.io);
        defer {
            self.mu.lockUncancelable(self.io);
            for (self.conns.items, 0..) |c, i| {
                if (c.socket.handle == stream.socket.handle) {
                    _ = self.conns.swapRemove(i);
                    break;
                }
            }
            self.mu.unlock(self.io);
            stream.close(self.io);
        }
        if (self.stop.load(.acquire)) return;
        var buf: [8192]u8 = undefined;
        var used: usize = 0;
        while (used < buf.len) {
            var vecs = [1][]u8{buf[used..]};
            const res = stream.readWithControl(self.io, &vecs, &.{}) catch break;
            if (res.data_len == 0) break;
            used += res.data_len;
            if (std.mem.indexOf(u8, buf[0..used], "\r\n\r\n") != null) break;
        }
        const raw = buf[0..used];
        if (raw.len == 0) return;

        const req_path = (RecordedReq{ .raw = buf[0..used] }).path();
        if (!std.mem.eql(u8, req_path, "/favicon.ico")) {
            const recorded = self.gpa.dupe(u8, raw) catch return;
            self.mu.lockUncancelable(self.io);
            self.reqs.append(self.gpa, .{ .raw = recorded }) catch self.gpa.free(recorded);
            self.mu.unlock(self.io);
        }

        if (std.mem.eql(u8, req_path, "/slow")) {
            // Until the page gives up, or `deinit` shuts the connection.
            var vecs = [1][]u8{&buf};
            while ((stream.readWithControl(self.io, &vecs, &.{}) catch return).data_len > 0) {}
            return;
        }
        var wbuf: [1024]u8 = undefined;
        var w = stream.writer(self.io, &wbuf);
        if (std.mem.eql(u8, req_path, "/posted")) {
            w.interface.writeAll("HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nConnection: close\r\n\r\n") catch return;
            w.interface.flush() catch {};
            return;
        }
        if (std.mem.startsWith(u8, req_path, "/redir")) {
            if (self.response.redirect_to) |loc| {
                w.interface.print("HTTP/1.1 302 Found\r\nLocation: {s}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{loc}) catch return;
                w.interface.flush() catch {};
                return;
            }
        }
        const body = self.response.body;
        w.interface.print("HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {d}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n{s}", .{ body.len, body }) catch return;
        w.interface.flush() catch {};
    }
};

fn pumpUntilCount(srv: *LoopbackServer, expected: usize, timeout_s: f64) !void {
    const end = clock.now() + timeout_s;
    while (srv.count() < expected) {
        if (clock.now() > end) return error.Timeout;
        platform.runFor(0.01);
    }
}

pub fn freeApp(app: *App) void {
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

pub fn makeHiddenApp(gpa: std.mem.Allocator) !*App {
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
            .options = .{ .name = "nanoui-tests", .quit_on_last_window_closed = false },
            .flags = .{ .hidden = true },
            .gui = true,
            .cpu_only = true,
        };
        return app;
    }
    return error.SkipZigTest;
}

const ErrorCapture = struct {
    called: bool = false,

    fn onError(ctx: ?*anyopaque, _: []const u8, _: []const u8) void {
        const self: *ErrorCapture = @ptrCast(@alignCast(ctx));
        self.called = true;
    }
};

test "deferred initial load sends 0 requests idle, scoped headers on loadPageRequest, stripped on setPageUrl and cross-origin redirect" {
    if (!mac and !linux) return error.SkipZigTest;
    const pool = if (mac) @import("objc.zig").Pool.push() else {};
    defer if (mac) pool.pop();

    const gpa = testing.allocator;
    const srv_b = try LoopbackServer.init(gpa, testing.io, .{});
    defer srv_b.deinit();

    var redir_target: [128]u8 = undefined;
    const url_landed = try std.fmt.bufPrint(&redir_target, "http://127.0.0.1:{d}/landed", .{srv_b.port});
    const srv_a = try LoopbackServer.init(gpa, testing.io, .{ .redirect_to = url_landed });
    defer srv_a.deinit();

    const app = try makeHiddenApp(gpa);
    defer freeApp(app);

    var url_init_buf: [128]u8 = undefined;
    var url_auth_buf: [128]u8 = undefined;
    var url_plain_buf: [128]u8 = undefined;
    var url_redir_buf: [128]u8 = undefined;
    const url_init = try std.fmt.bufPrint(&url_init_buf, "http://127.0.0.1:{d}/initial", .{srv_a.port});
    const url_auth = try std.fmt.bufPrint(&url_auth_buf, "http://127.0.0.1:{d}/auth", .{srv_a.port});
    const url_plain = try std.fmt.bufPrint(&url_plain_buf, "http://127.0.0.1:{d}/plain", .{srv_a.port});
    const url_redir = try std.fmt.bufPrint(&url_redir_buf, "http://127.0.0.1:{d}/redir", .{srv_a.port});

    var err_cap: ErrorCapture = .{};
    const win = try app.newWindow(.{
        .title = "req-test",
        .content = .{ .page = .{
            .url = url_init,
            .private = true,
            .defer_initial_load = true,
            .on_load_error = ErrorCapture.onError,
            .on_load_error_ctx = &err_cap,
        } },
    });

    // 1. Validation rejects invalid requests before sending anything.
    try testing.expectError(error.InvalidUrl, win.loadPageRequest(.{ .url = "javascript:alert(1)" }));
    try testing.expectError(error.InvalidHeaderName, win.loadPageRequest(.{
        .url = url_auth,
        .headers = &.{.{ .name = "Bad Header", .value = "x" }},
    }));
    try testing.expectError(error.InvalidHeaderValue, win.loadPageRequest(.{
        .url = url_auth,
        .headers = &.{.{ .name = "Authorization", .value = "a\r\nb" }},
    }));

    // 2. Idle deferred window sends 0 document requests.
    platform.runFor(0.25);
    try testing.expectEqual(@as(usize, 0), srv_a.count());

    // 3. Explicit authenticated initial navigation sends headers once.
    try win.loadPageRequest(.{
        .url = url_auth,
        .headers = &.{
            .{ .name = "Authorization", .value = "Bearer test-token-123" },
            .{ .name = "X-App-Scope", .value = "initial" },
        },
    });
    try pumpUntilCount(srv_a, 1, 15.0);
    const req1 = srv_a.getCopy(0).?;
    defer gpa.free(req1);
    const r1: RecordedReq = .{ .raw = req1 };
    try testing.expectEqualStrings("/auth", r1.path());
    try testing.expectEqualStrings("Bearer test-token-123", r1.headerValue("authorization") orelse "");
    try testing.expectEqualStrings("initial", r1.headerValue("x-app-scope") orelse "");

    // 4. Subsequent plain setPageUrl carries neither custom header.
    win.setPageUrl(url_plain);
    try pumpUntilCount(srv_a, 2, 15.0);
    const req2 = srv_a.getCopy(1).?;
    defer gpa.free(req2);
    const r2: RecordedReq = .{ .raw = req2 };
    try testing.expectEqualStrings("/plain", r2.path());
    try testing.expectEqual(@as(?[]const u8, null), r2.headerValue("authorization"));
    try testing.expectEqual(@as(?[]const u8, null), r2.headerValue("x-app-scope"));

    // 5. Cross-origin 302 redirect (A -> B) strips both custom headers.
    try win.loadPageRequest(.{
        .url = url_redir,
        .headers = &.{
            .{ .name = "Authorization", .value = "Bearer redir-secret" },
            .{ .name = "X-App-Scope", .value = "redir" },
        },
    });
    try pumpUntilCount(srv_a, 3, 15.0);
    try pumpUntilCount(srv_b, 1, 15.0);
    const req_b = srv_b.getCopy(0).?;
    defer gpa.free(req_b);
    const rb: RecordedReq = .{ .raw = req_b };
    try testing.expectEqualStrings("/landed", rb.path());
    try testing.expectEqual(@as(?[]const u8, null), rb.headerValue("authorization"));
    try testing.expectEqual(@as(?[]const u8, null), rb.headerValue("x-app-scope"));

    // 6. Unreachable port delivers on_load_error.
    var dead_addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var dead_srv = try dead_addr.listen(testing.io, .{});
    const dead_port = dead_srv.socket.address.getPort();
    dead_srv.deinit(testing.io);
    var url_dead_buf: [128]u8 = undefined;
    const url_dead = try std.fmt.bufPrint(&url_dead_buf, "http://127.0.0.1:{d}/fail", .{dead_port});
    try win.loadPageRequest(.{ .url = url_dead });
    const end = clock.now() + 10.0;
    while (!err_cap.called and clock.now() < end) platform.runFor(0.02);
    try testing.expect(err_cap.called);
}

const DockView = struct {
    fn view(_: *DockView, c: *nanoui.ui.Context) void {
        nanoui.ui.text(c, "host", .{});
    }
};

test "macOS docked page supports deferred startup and loadRequest" {
    if (!mac) return error.SkipZigTest;
    const pool = @import("objc.zig").Pool.push();
    defer pool.pop();

    const gpa = testing.allocator;
    const srv = try LoopbackServer.init(gpa, testing.io, .{});
    defer srv.deinit();

    const app = try makeHiddenApp(gpa);
    defer freeApp(app);

    var dock_state: DockView = .{};
    const win = try app.newWindow(.{
        .width = 400,
        .height = 300,
        .content = .{ .view = nanoui.ui.View.init(&dock_state, DockView.view) },
    });

    var url_buf: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/docked", .{srv.port});
    const pg = try win.dockPage(.{
        .parent = win.surface.?.nativeHandle(),
        .url = url,
        .private = true,
        .defer_initial_load = true,
    });
    platform.runFor(0.25);
    try testing.expectEqual(@as(usize, 0), srv.count());

    try pg.loadRequest(.{
        .url = url,
        .headers = &.{.{ .name = "Authorization", .value = "Bearer docked-tok" }},
    });
    try pumpUntilCount(srv, 1, 15.0);
    const req = srv.getCopy(0).?;
    defer gpa.free(req);
    const r: RecordedReq = .{ .raw = req };
    try testing.expectEqualStrings("/docked", r.path());
    try testing.expectEqualStrings("Bearer docked-tok", r.headerValue("authorization") orelse "");
}

const FrameReport = struct {
    main_url: []const u8,
    child_url: []const u8,
    main_calls: usize = 0,
    child_calls: usize = 0,
    unexpected_calls: usize = 0,

    pub fn record(self: *FrameReport, call: *nanoui.Call) void {
        if (std.mem.eql(u8, self.main_url, call.url)) {
            self.main_calls += 1;
        } else if (std.mem.eql(u8, self.child_url, call.url)) {
            self.child_calls += 1;
        } else {
            self.unexpected_calls += 1;
        }
    }
};

test "WKWebView reports the sending URL for main frame and cross-origin iframe calls" {
    if (!mac) return error.SkipZigTest;
    const pool = @import("objc.zig").Pool.push();
    defer pool.pop();

    const send =
        \\<script>
        \\window.webkit.messageHandlers.nanoui.postMessage('{"t":"call","id":9,"m":"FrameReport.record","a":[]}');
        \\</script>
    ;
    const gpa = testing.allocator;
    const child = try LoopbackServer.init(gpa, testing.io, .{ .body = "<!doctype html>" ++ send });
    defer child.deinit();
    var child_buf: [64]u8 = undefined;
    const child_url = try std.fmt.bufPrint(&child_buf, "http://127.0.0.1:{d}/child", .{child.port});
    var page_buf: [512]u8 = undefined;
    const body = try std.fmt.bufPrint(&page_buf, "<!doctype html>{s}<iframe src=\"{s}\"></iframe>", .{ send, child_url });
    const main = try LoopbackServer.init(gpa, testing.io, .{ .body = body });
    defer main.deinit();
    var main_buf: [64]u8 = undefined;
    const main_url = try std.fmt.bufPrint(&main_buf, "http://127.0.0.1:{d}/main", .{main.port});

    const app = try makeHiddenApp(gpa);
    defer freeApp(app);
    var report: FrameReport = .{ .main_url = main_url, .child_url = child_url };
    try app.bind(&report);
    const win = try app.newWindow(.{ .title = "Frame source test", .content = .{ .page = .{
        .private = true,
        .defer_initial_load = true,
    } } });
    try win.loadPageRequest(.{ .url = main_url, .headers = &.{.{ .name = "X-Test-Scope", .value = "top" }} });

    const end = clock.now() + 15;
    while ((report.main_calls == 0 or report.child_calls == 0) and report.unexpected_calls == 0 and clock.now() < end)
        platform.runFor(0.01);
    try testing.expectEqual(@as(usize, 1), report.main_calls);
    try testing.expectEqual(@as(usize, 1), report.child_calls);
    try testing.expectEqual(@as(usize, 0), report.unexpected_calls);
    const req = child.getCopy(0) orelse return error.MissingChildRequest;
    defer gpa.free(req);
    try testing.expectEqual(@as(?[]const u8, null), (RecordedReq{ .raw = req }).headerValue("x-test-scope"));
}

fn checkPageBackground(win: *Window, transparent: bool) !void {
    if (mac) {
        const objc = @import("objc.zig");
        const view = win.page.?.webview;
        // Check the resulting view, including after navigation and material changes.
        try testing.expectEqual(!transparent, objc.msg(bool, view, "isOpaque", .{}));
        try testing.expectEqual(win.nswindow, objc.msg(objc.Object, view, "window", .{}));
    } else {
        const wk = @import("linux/webkit.zig");
        const view = win.page.?.view;
        const alpha: f64 = if (transparent) 0 else 1;
        if (wk.six) {
            var rgba: [4]f32 = undefined;
            wk.v6.webkit_web_view_get_background_color(view, &rgba);
            try testing.expectEqual(alpha, rgba[3]);
        } else {
            var rgba: [4]f64 = undefined;
            wk.v4x.webkit_web_view_get_background_color(view, &rgba);
            try testing.expectEqual(alpha, rgba[3]);
        }
    }
}

test "macOS page windows apply the initial theme and switch back to inherited appearance" {
    if (!mac) return error.SkipZigTest;
    const objc = @import("objc.zig");
    const pool = objc.Pool.push();
    defer pool.pop();
    const app = try makeHiddenApp(testing.allocator);
    defer freeApp(app);
    const win = try app.newWindow(.{
        .visible = false,
        .backdrop = .auto,
        .theme = nanoui.ui.Theme.dark_theme,
        .content = .{ .page = .{ .private = true, .transparent = true, .defer_initial_load = true } },
    });
    const effect = objc.msg(objc.Object, win.nswindow, "contentView", .{});
    for ([_]bool{ true, false }) |dark| {
        if (!dark) win.setTheme(nanoui.ui.Theme.light);
        const appearance = objc.msg(objc.Object, win.nswindow, "appearance", .{});
        const name = objc.fromNSString(objc.msg(objc.Object, appearance, "name", .{}));
        try testing.expectEqualStrings(if (dark) "NSAppearanceNameDarkAqua" else "NSAppearanceNameAqua", name);
    }
    win.setTheme(null);
    try testing.expect(objc.msg(?objc.Object, win.nswindow, "appearance", .{}) == null);
    try testing.expectEqual(effect, objc.msg(objc.Object, win.nswindow, "contentView", .{}));
}

test "Backdrop: WebKit transparency is opt-in and preserves page CSS through navigation and material changes" {
    if (!mac and !linux) return error.SkipZigTest;
    const pool = if (mac) @import("objc.zig").Pool.push() else {};
    defer if (mac) pool.pop();
    const app = try makeHiddenApp(testing.allocator);
    defer freeApp(app);
    const Background = struct {
        color: ?bool = null,
        pub fn painted(self: *@This(), solid: bool) void {
            self.color = solid;
        }
    };
    var report: Background = .{};
    try app.bind(&report);
    const script =
        \\<script>nanoui.call("Background.painted", getComputedStyle(document.body).backgroundColor === "rgb(17, 34, 51)")</script>
    ;
    const assets = [_]nanoui.Asset{
        .{ .path = "/index.html", .data = "<!doctype html><body>" ++ script },
        .{ .path = "/solid.html", .data = "<!doctype html><body style='background:#112233'>" ++ script },
    };
    // Keep a native window open alongside the WebView as in the Backdrop example.
    var native: struct {
        fn view(_: *@This(), _: *nanoui.ui.Context) void {}
    } = .{};
    if (linux) _ = try app.newWindow(.{ .visible = false, .content = .{ .view = .init(&native, @TypeOf(native).view) } });
    for ([_]bool{ false, true }) |transparent| {
        report.color = null;
        const win = try app.newWindow(.{
            .visible = false,
            .backdrop = if (linux and transparent) .none else .auto,
            .content = .{ .page = .{ .url = "/", .assets = &assets, .transparent = transparent } },
        });
        defer win.close();
        if (linux) {
            // Even a page opened without a material must be ready to add
            // the blur node without replacing its WebKit view later.
            const can = @import("linux/transparent.zig").canBlur();
            try testing.expectEqual(can, win.supportsBackdrop(.blur));
            if (can) {
                const parent: *const fn (*anyopaque) callconv(.c) ?*anyopaque =
                    @ptrCast(@alignCast(std.c.dlsym(null, "gtk_widget_get_parent").?));
                const name: *const fn (*anyopaque) callconv(.c) [*:0]const u8 =
                    @ptrCast(@alignCast(std.c.dlsym(null, "g_type_name_from_instance").?));
                const offload = parent(win.page.?.view) orelse return error.MissingOffload;
                try testing.expectEqualStrings("GtkGraphicsOffload", std.mem.span(name(offload)));
                try testing.expectEqual(win.blur_box.?, parent(offload));
            }
        }
        try checkPageBackground(win, transparent);
        for ([_]nanoui.Backdrop{ .auto, .blur, .none, .auto }, 0..) |b, i| {
            const solid = i == 1 or i == 2;
            win.setBackdrop(b, .{});
            if (linux) try testing.expectEqual(b != .none and win.supportsBackdrop(b), win.effectiveBackdrop().isMaterial());
            if (i > 0) win.setPageUrl(if (solid) "/solid.html" else "/");
            const deadline = clock.now() + 15;
            while (report.color == null and clock.now() < deadline) platform.runFor(0.01);
            try testing.expectEqual(@as(?bool, solid), report.color);
            report.color = null;
            try checkPageBackground(win, transparent);
        }
    }
}

test {
    _ = @import("tests_page_ipc.zig");
}
