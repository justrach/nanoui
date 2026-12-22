//! Where `loadPageRequest`'s headers go in WebKitGTK as loads replace one
//! another: hidden windows and web servers on this machine. The order of
//! WebKit's events is made, not waited for: a load is held at one of them by
//! not running the loop, or replaced from inside a callback.
//! `page_scope.zig` tests the same orders without WebKit.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const nanoui = @import("../nanoui.zig");
const gtk = @import("gtk.zig");
const wk = @import("webkit.zig");
const clock = @import("../ui/clock.zig");
const platform = @import("../platform.zig");
const shared = @import("../tests_page_request.zig");
const App = @import("app.zig").App;
const Window = @import("window.zig").Window;
const LoopbackServer = shared.LoopbackServer;

const gpa = testing.allocator;
const patience = 30.0;

/// A window's page, the app's server (`home`, whose `/redir` leads away) and
/// another origin's (`away`).
const Fixture = struct {
    away: *LoopbackServer,
    home: *LoopbackServer,
    app: *App,
    win: *Window,
    away_url: [64]u8 = undefined,
    body: [256]u8 = undefined,
    urls: [2][64]u8 = undefined,

    decisions: usize = 0,
    started: usize = 0,
    started_at_decision: usize = 0,
    finished: usize = 0,
    /// The page the view has: its URI is a load's from the time it is asked for.
    page: [64]u8 = undefined,
    page_len: usize = 0,
    errors: usize = 0,
    /// Called once, as the next redirect is decided.
    on_redirect: ?*const fn (*Fixture) anyerror!void = null,
    redirect_error: ?anyerror = null,

    /// `framed`: `home`'s pages show one of `away`'s in a frame.
    fn init(self: *Fixture, framed: bool) !void {
        self.* = .{ .away = undefined, .home = undefined, .app = undefined, .win = undefined };
        self.away = try LoopbackServer.init(gpa, testing.io, .{});
        errdefer self.away.deinit();
        const landed = try std.fmt.bufPrint(&self.away_url, "http://127.0.0.1:{d}/landed", .{self.away.port});
        self.home = try LoopbackServer.init(gpa, testing.io, .{
            .redirect_to = landed,
            .body = if (framed) try std.fmt.bufPrint(&self.body, "<!doctype html><iframe src='{s}'></iframe>", .{landed}) else "<!doctype html>ok",
        });
        errdefer self.home.deinit();
        self.app = try shared.makeHiddenApp(gpa);
        errdefer shared.freeApp(self.app);
        self.win = try self.app.newWindow(.{ .content = .{ .page = .{
            .private = true,
            .defer_initial_load = true,
            .navigation_policy = .{ .ctx = self, .decide = decide },
            .on_load_error = failed,
            .on_load_error_ctx = self,
        } } });
        _ = gtk.api.g_signal_connect_data(self.win.page.?.view, "load-changed", @ptrCast(&changed), self, null, 0);
    }

    fn deinit(self: *Fixture) void {
        shared.freeApp(self.app);
        self.home.deinit();
        self.away.deinit();
    }

    fn decide(ctx: ?*anyopaque, request: nanoui.PageNavigationRequest) nanoui.PageNavigationDecision {
        const self: *Fixture = @ptrCast(@alignCast(ctx));
        self.decisions += 1;
        self.started_at_decision = self.started;
        if (!request.is_redirect) return .allow;
        const replace = self.on_redirect orelse return .allow;
        self.on_redirect = null;
        replace(self) catch |err| {
            self.redirect_error = err;
        };
        return .allow;
    }

    fn failed(ctx: ?*anyopaque, _: []const u8, _: []const u8) void {
        const self: *Fixture = @ptrCast(@alignCast(ctx));
        self.errors += 1;
    }

    fn changed(_: *anyopaque, event: c_int, ctx: ?*anyopaque) callconv(.c) void {
        const self: *Fixture = @ptrCast(@alignCast(ctx));
        switch (event) {
            0 => self.started += 1,
            2 => {
                const uri = wk.api.webkit_web_view_get_uri(self.win.page.?.view) orelse "";
                self.page_len = if (std.fmt.bufPrint(&self.page, "{s}", .{uri})) |text| text.len else |_| 0;
            },
            3 => self.finished += 1,
            else => {},
        }
    }

    /// `home`'s page at `path`. `localhost` is the same server and another
    /// site, which 6.0 gives a process of its own.
    fn url(self: *Fixture, host: enum { @"127.0.0.1", localhost }, path: []const u8) []const u8 {
        return std.fmt.bufPrint(&self.urls[@backingInt(host)], "http://{s}:{d}{s}", .{ @tagName(host), self.home.port, path }) catch unreachable;
    }

    /// Runs the loop until the view has finished loading `path`.
    fn settle(self: *Fixture, path: []const u8) !void {
        const end = clock.now() + patience;
        while (!std.mem.endsWith(u8, self.showing(), path) or self.finished < self.started) {
            if (clock.now() > end) {
                std.debug.print("waited for {s}, showing {s}\n", .{ path, self.showing() });
                return error.Timeout;
            }
            platform.runFor(0.01);
        }
        if (self.redirect_error) |err| return err;
    }

    fn showing(self: *Fixture) []const u8 {
        return self.page[0..self.page_len];
    }

    /// Asks for a page that never answers and returns with the loop stopped
    /// between its policy decision and its `started`, which is on its way:
    /// the request that follows it has arrived.
    fn holdBeforeStarted(self: *Fixture) !void {
        for (0..20) |_| {
            const end = clock.now() + patience;
            const seen = self.decisions;
            const asked = self.home.count();
            self.win.setPageUrl(self.url(.@"127.0.0.1", "/slow"));
            while (self.decisions == seen) {
                if (clock.now() > end) return error.Timeout;
                if (gtk.api.g_main_context_iteration(null, 0) == 0) nap();
            }
            while (self.home.count() == asked) {
                if (clock.now() > end) return error.Timeout;
                nap();
            }
            // On a busy machine it can come in the decision's own turn.
            if (self.started == self.started_at_decision) return;
        }
        return error.NeverHeld;
    }

    fn nap() void {
        testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }

    /// The value of `name` in the only request a server had for `path`.
    fn sent(server: *LoopbackServer, path: []const u8, name: []const u8, buf: []u8) !?[]const u8 {
        var found: ?shared.RecordedReq = null;
        defer if (found) |r| gpa.free(r.raw);
        var i: usize = 0;
        while (server.getCopy(i)) |raw| : (i += 1) {
            const r: shared.RecordedReq = .{ .raw = raw };
            if (!std.mem.eql(u8, r.path(), path)) {
                gpa.free(raw);
                continue;
            }
            if (found != null) {
                gpa.free(raw);
                return error.SentTwice;
            }
            found = r;
        }
        const value = (found orelse return error.NotSent).headerValue(name) orelse return null;
        return try std.fmt.bufPrint(buf, "{s}", .{value});
    }

    fn expectSent(server: *LoopbackServer, path: []const u8, name: []const u8, value: ?[]const u8) !void {
        var buf: [64]u8 = undefined;
        const got = try sent(server, path, name, &buf);
        if (value) |v| try testing.expectEqualStrings(v, got orelse "(none)") else try testing.expectEqual(null, got);
    }

    fn expectScopeOver(self: *Fixture) !void {
        const scope = &self.win.page.?.scope;
        try testing.expect(!scope.watching());
        try testing.expectEqual(null, scope.current.origin_url);
        try testing.expectEqual(0, scope.replaced.items.len);
    }
};

test "a page still loading as loadPageRequest is called does not end the new request's scope" {
    var fx: Fixture = undefined;
    try fx.init(false);
    defer fx.deinit();
    // Once WebKit's processes run, a load needs no turn of the loop to start.
    fx.win.setPageUrl(fx.url(.@"127.0.0.1", "/first"));
    try fx.settle("/first");

    try fx.holdBeforeStarted();
    const started = fx.started;
    try fx.win.loadPageRequest(.{ .url = fx.url(.@"127.0.0.1", "/redir"), .headers = &.{.{ .name = "X-App-Scope", .value = "redir" }} });
    try testing.expectEqual(started, fx.started);
    try fx.settle("/landed");
    try Fixture.expectSent(fx.home, "/redir", "x-app-scope", "redir");
    try Fixture.expectSent(fx.away, "/landed", "x-app-scope", null);
    // The held page's, the request's, and the one without headers.
    try testing.expectEqual(started + 3, fx.started);
    try fx.expectScopeOver();
}

test "a load replaced as it redirects takes its headers nowhere, and the newer page stays" {
    const next = struct {
        fn plain(fx: *Fixture) !void {
            fx.win.setPageUrl(fx.url(.@"127.0.0.1", "/newer"));
        }
        fn otherHeader(fx: *Fixture) !void {
            try fx.win.loadPageRequest(.{ .url = fx.url(.@"127.0.0.1", "/newer"), .headers = &.{.{ .name = "X-Other", .value = "new" }} });
        }
        fn sameHeader(fx: *Fixture) !void {
            try fx.win.loadPageRequest(.{ .url = fx.url(.@"127.0.0.1", "/newer"), .headers = &.{.{ .name = "X-App-Scope", .value = "new" }} });
        }
    };
    for ([_]*const fn (*Fixture) anyerror!void{ next.plain, next.otherHeader, next.sameHeader }, 0..) |replace, i| {
        var fx: Fixture = undefined;
        try fx.init(false);
        defer fx.deinit();
        fx.win.setPageUrl(fx.url(.@"127.0.0.1", "/first"));
        try fx.settle("/first");

        fx.on_redirect = replace;
        try fx.win.loadPageRequest(.{ .url = fx.url(.localhost, "/redir"), .headers = &.{.{ .name = "X-App-Scope", .value = "old" }} });
        try fx.settle("/newer");
        platform.runFor(0.2);
        try testing.expectEqual(null, fx.on_redirect);
        try testing.expectEqual(0, fx.away.count());
        try testing.expect(std.mem.endsWith(u8, fx.showing(), "/newer"));
        try Fixture.expectSent(fx.home, "/newer", "x-app-scope", if (i == 2) "new" else null);
        try Fixture.expectSent(fx.home, "/newer", "x-other", if (i == 1) "new" else null);
        try fx.expectScopeOver();
    }
}

test "a scope is over once its load finishes or fails" {
    var fx: Fixture = undefined;
    try fx.init(false);
    defer fx.deinit();
    const headers: []const nanoui.PageHeader = &.{.{ .name = "X-App-Scope", .value = "one" }};
    try fx.win.loadPageRequest(.{ .url = fx.url(.@"127.0.0.1", "/page"), .headers = headers });
    try testing.expect(fx.win.page.?.scope.watching());
    try fx.settle("/page");
    try Fixture.expectSent(fx.home, "/page", "x-app-scope", "one");
    try fx.expectScopeOver();

    // Nobody listens here any more.
    var addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var gone = try addr.listen(testing.io, .{});
    const port = gone.socket.address.getPort();
    gone.deinit(testing.io);
    var buf: [64]u8 = undefined;
    const dead = try std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}/dead", .{port});
    const end = clock.now() + patience;
    try fx.win.loadPageRequest(.{ .url = dead, .headers = headers });
    while (fx.errors == 0 and clock.now() < end) platform.runFor(0.01);
    try testing.expectEqual(1, fx.errors);
    try fx.expectScopeOver();
}

test "a frame from another origin loads in its place in a page that loadPageRequest shows" {
    var fx: Fixture = undefined;
    try fx.init(true);
    defer fx.deinit();
    try fx.win.loadPageRequest(.{ .url = fx.url(.@"127.0.0.1", "/page"), .headers = &.{.{ .name = "X-App-Scope", .value = "top" }} });
    try fx.settle("/page");
    platform.runFor(0.2);
    try testing.expect(std.mem.endsWith(u8, fx.showing(), "/page"));
    try Fixture.expectSent(fx.home, "/page", "x-app-scope", "top");
    try Fixture.expectSent(fx.away, "/landed", "x-app-scope", null);
}
