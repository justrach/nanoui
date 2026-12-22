//! What a WebKitGTK page shows once `PageOptions.on_load_error` returns: the
//! page the app asked for in it, or else WebKit's own error page. Hidden
//! windows and web servers on this machine.
const std = @import("std");
const testing = std.testing;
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

/// A window whose first page is on a port where nobody listens, the app's
/// server (`home`, whose `/redir` leads away) and another origin's (`away`).
const Fixture = struct {
    away: *LoopbackServer,
    home: *LoopbackServer,
    app: *App,
    win: *Window,
    /// What the app does in `on_load_error`.
    answer: *const fn (self: *Fixture, url: []const u8) anyerror!void,
    answer_error: ?anyerror = null,
    errors: usize = 0,
    started: usize = 0,
    committed: usize = 0,
    finished: usize = 0,
    /// Where the view was as it last committed a page. WebKit's error page
    /// has the URL that failed.
    page: [64]u8 = undefined,
    page_len: usize = 0,
    away_url: []const u8 = "",
    dead_url: []const u8 = "",
    bufs: [3][64]u8 = undefined,

    fn init(self: *Fixture, answer: *const fn (*Fixture, []const u8) anyerror!void) !void {
        self.* = .{ .away = undefined, .home = undefined, .app = undefined, .win = undefined, .answer = answer };
        self.away = try LoopbackServer.init(gpa, testing.io, .{});
        errdefer self.away.deinit();
        self.away_url = try std.fmt.bufPrint(&self.bufs[0], "http://127.0.0.1:{d}/landed", .{self.away.port});
        self.home = try LoopbackServer.init(gpa, testing.io, .{ .redirect_to = self.away_url });
        errdefer self.home.deinit();
        self.app = try shared.makeHiddenApp(gpa);
        errdefer shared.freeApp(self.app);
        self.win = try self.app.newWindow(.{ .content = .{ .page = .{
            .private = true,
            .defer_initial_load = true,
            .on_load_error = failed,
            .on_load_error_ctx = self,
        } } });
        _ = gtk.api.g_signal_connect_data(self.win.page.?.view, "load-changed", @ptrCast(&changed), self, null, 0);

        var addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var gone = try addr.listen(testing.io, .{});
        const port = gone.socket.address.getPort();
        gone.deinit(testing.io);
        self.dead_url = try std.fmt.bufPrint(&self.bufs[1], "http://127.0.0.1:{d}/dead", .{port});
        self.win.setPageUrl(self.dead_url);
    }

    fn deinit(self: *Fixture) void {
        shared.freeApp(self.app);
        self.home.deinit();
        self.away.deinit();
    }

    fn failed(ctx: ?*anyopaque, url: []const u8, _: []const u8) void {
        const self: *Fixture = @ptrCast(@alignCast(ctx));
        self.errors += 1;
        self.answer(self, url) catch |err| {
            self.answer_error = err;
        };
    }

    fn changed(view: *gtk.Widget, event: c_int, ctx: ?*anyopaque) callconv(.c) void {
        const self: *Fixture = @ptrCast(@alignCast(ctx));
        switch (event) {
            0 => self.started += 1,
            2 => {
                self.committed += 1;
                const uri = wk.api.webkit_web_view_get_uri(view) orelse "";
                self.page_len = if (std.fmt.bufPrint(&self.page, "{s}", .{uri})) |text| text.len else |_| 0;
            },
            3 => self.finished += 1,
            else => {},
        }
    }

    /// `home`'s page at `path`.
    fn at(self: *Fixture, path: []const u8) []const u8 {
        return std.fmt.bufPrint(&self.bufs[2], "http://127.0.0.1:{d}{s}", .{ self.home.port, path }) catch unreachable;
    }

    /// Runs the loop until the view shows some page and no other is on its way.
    fn settle(self: *Fixture) !void {
        const end = clock.now() + patience;
        while (self.committed == 0 or self.finished < self.started) {
            if (clock.now() > end) return error.Timeout;
            platform.runFor(0.01);
        }
        platform.runFor(0.2);
    }

    fn expectShowing(self: *Fixture, wanted: []const u8) !void {
        try testing.expectEqualStrings(wanted, self.page[0..self.page_len]);
        // One page and not one after another: nothing flashed by.
        try testing.expectEqual(1, self.committed);
    }
};

test "a page asked for in on_load_error is the one the window gets" {
    const answers = struct {
        fn anotherPage(fx: *Fixture, _: []const u8) !void {
            fx.win.setPageUrl(fx.at("/retry"));
        }
        /// The same page, which fails again, then another.
        fn samePageFirst(fx: *Fixture, url: []const u8) !void {
            fx.win.setPageUrl(if (fx.errors == 1) url else fx.at("/retry"));
        }
    };
    for ([_]*const fn (*Fixture, []const u8) anyerror!void{ answers.anotherPage, answers.samePageFirst }, 1..) |answer, errors| {
        var fx: Fixture = undefined;
        try fx.init(answer);
        defer fx.deinit();
        try fx.settle();
        try fx.expectShowing(fx.at("/retry"));
        try testing.expectEqual(errors, fx.errors);
        try testing.expectEqual(1, fx.home.count());
    }
}

test "loadPageRequest in on_load_error keeps its headers to its own origin" {
    var fx: Fixture = undefined;
    // The failed load's FINISHED comes after this returns: the request's
    // scope outlives it, or its redirect would take the header along.
    try fx.init(struct {
        fn answer(f: *Fixture, _: []const u8) !void {
            try f.win.loadPageRequest(.{ .url = f.at("/redir"), .headers = &.{.{ .name = "X-App-Scope", .value = "retry" }} });
        }
    }.answer);
    defer fx.deinit();
    try fx.settle();
    try testing.expectEqual(null, fx.answer_error);
    try fx.expectShowing(fx.away_url);
    try expectSent(fx.home, "/redir", "retry");
    try expectSent(fx.away, "/landed", null);
}

/// `server` had one request, for `path`, and its `X-App-Scope` was `value`.
fn expectSent(server: *LoopbackServer, path: []const u8, value: ?[]const u8) !void {
    try testing.expectEqual(1, server.count());
    const raw = server.getCopy(0) orelse return error.OutOfMemory;
    defer gpa.free(raw);
    const req: shared.RecordedReq = .{ .raw = raw };
    try testing.expectEqualStrings(path, req.path());
    try testing.expectEqualStrings(value orelse "(none)", req.headerValue("x-app-scope") orelse "(none)");
}

test "WebKit's error page stays when on_load_error loads nothing" {
    const answers = struct {
        fn logs(_: *Fixture, _: []const u8) !void {}
        fn isRefused(fx: *Fixture, _: []const u8) !void {
            try fx.win.loadPageRequest(.{ .url = "javascript:alert(1)" });
        }
    };
    for ([_]*const fn (*Fixture, []const u8) anyerror!void{ answers.logs, answers.isRefused }, [_]?anyerror{ null, error.InvalidUrl }) |answer, refusal| {
        var fx: Fixture = undefined;
        try fx.init(answer);
        defer fx.deinit();
        try fx.settle();
        try testing.expectEqual(refusal, fx.answer_error);
        try fx.expectShowing(fx.dead_url);
        try testing.expectEqual(1, fx.errors);
    }
}

test "a window closed in on_load_error is gone, whether or not it asked for a page first" {
    const answers = struct {
        fn closes(fx: *Fixture, _: []const u8) !void {
            fx.win.close();
        }
        fn loadsAndCloses(fx: *Fixture, _: []const u8) !void {
            fx.win.setPageUrl(fx.at("/retry"));
            fx.win.close();
        }
    };
    for ([_]*const fn (*Fixture, []const u8) anyerror!void{ answers.closes, answers.loadsAndCloses }) |answer| {
        var fx: Fixture = undefined;
        try fx.init(answer);
        defer fx.deinit();
        const end = clock.now() + patience;
        while (fx.errors == 0 and clock.now() < end) platform.runFor(0.01);
        platform.runFor(0.2);
        try testing.expectEqual(1, fx.errors);
        try testing.expectEqual(0, fx.app.windows.items.len);
        try testing.expectEqual(0, fx.committed);
    }
}
