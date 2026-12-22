//! No HWNDs or WebView2 runtime: `loadPageRequest`'s headers as navigations
//! replace one another, their events in the order WebView2 documents. The
//! second starts before the first completes, and a redirect starts its
//! navigation again under the same id.
const std = @import("std");
const testing = std.testing;
const Page = @import("../page_webview2.zig").Page;
const target = @import("../page_webview2_target.zig");
const handlers = @import("../page_webview2_handlers.zig");
const page = @import("../page.zig");
const Window = @import("window.zig").Window;
const App = @import("app.zig").App;
const wv = @import("webview2.zig");
const Com = wv.Com;
const HRESULT = wv.HRESULT;
const gpa = testing.allocator;

extern "ole32" fn CoTaskMemAlloc(cb: usize) callconv(.winapi) ?*anyopaque;

const canceled = 14; // COREWEBVIEW2_WEB_ERROR_STATUS_OPERATION_CANCELED
const redirected = "https://away.example/landed";

fn unexpected() callconv(.winapi) void {
    @panic("unexpected COM call");
}

/// The environment, the view and the request they make, as one object.
const Runtime = struct {
    com: Com = .{ .vtable = &vtable },
    refs: u32 = 1,
    /// Navigations asked for with a URL alone, and with headers.
    plain: usize = 0,
    scoped: usize = 0,
    url: [64]u8 = undefined,
    url_len: usize = 0,

    const vtable = table();
    fn table() [64]*const anyopaque {
        var t: [64]*const anyopaque = @splat(&unexpected);
        t[0] = &queryInterface;
        t[1] = &addRef;
        t[2] = &release;
        t[5] = &navigate;
        t[8] = &createRequest;
        t[63] = &navigateWithRequest;
        return t;
    }
    fn self(c: *Com) *Runtime {
        return @fieldParentPtr("com", c);
    }
    fn queryInterface(c: *Com, _: *const wv.Guid, out: *?*anyopaque) callconv(.winapi) HRESULT {
        _ = addRef(c);
        out.* = c;
        return wv.S_OK;
    }
    fn addRef(c: *Com) callconv(.winapi) u32 {
        self(c).refs += 1;
        return self(c).refs;
    }
    fn release(c: *Com) callconv(.winapi) u32 {
        self(c).refs -= 1;
        return self(c).refs;
    }
    fn navigate(c: *Com, uri: [*:0]const u16) callconv(.winapi) HRESULT {
        const r = self(c);
        r.plain += 1;
        r.url_len = std.unicode.utf16LeToUtf8(&r.url, std.mem.span(uri)) catch return -1;
        return wv.S_OK;
    }
    fn createRequest(c: *Com, _: [*:0]const u16, _: [*:0]const u16, _: ?*Com, _: [*:0]const u16, out: *?*Com) callconv(.winapi) HRESULT {
        _ = addRef(c);
        out.* = c;
        return wv.S_OK;
    }
    fn navigateWithRequest(c: *Com, _: *Com) callconv(.winapi) HRESULT {
        self(c).scoped += 1;
        return wv.S_OK;
    }
};

const Starting = struct {
    com: Com = .{ .vtable = &vtable },
    id: u64,
    url: []const u8,
    redirect: bool = false,
    cancelled: bool = false,

    const vtable = table();
    fn table() [10]*const anyopaque {
        var t: [10]*const anyopaque = @splat(&unexpected);
        t[3] = &uri;
        t[5] = &isRedirected;
        t[8] = &cancel;
        t[9] = &navigationId;
        return t;
    }
    fn self(c: *Com) *Starting {
        return @fieldParentPtr("com", c);
    }
    fn uri(c: *Com, out: *wv.PWSTR) callconv(.winapi) HRESULT {
        var units: [64]u16 = undefined;
        const n = std.unicode.utf8ToUtf16Le(&units, self(c).url) catch return -1;
        const mem: [*]u16 = @ptrCast(@alignCast(CoTaskMemAlloc((n + 1) * 2) orelse return -1));
        @memcpy(mem[0..n], units[0..n]);
        mem[n] = 0;
        out.* = mem[0..n :0];
        return wv.S_OK;
    }
    fn isRedirected(c: *Com, out: *wv.BOOL) callconv(.winapi) HRESULT {
        out.* = @intFromBool(self(c).redirect);
        return wv.S_OK;
    }
    fn cancel(c: *Com, on: wv.BOOL) callconv(.winapi) HRESULT {
        self(c).cancelled = on != 0;
        return wv.S_OK;
    }
    fn navigationId(c: *Com, out: *u64) callconv(.winapi) HRESULT {
        out.* = self(c).id;
        return wv.S_OK;
    }
};

const Completed = struct {
    com: Com = .{ .vtable = &vtable },
    id: u64,
    status: u32,

    const vtable = table();
    fn table() [6]*const anyopaque {
        var t: [6]*const anyopaque = @splat(&unexpected);
        t[3] = &isSuccess;
        t[4] = &webErrorStatus;
        t[5] = &navigationId;
        return t;
    }
    fn self(c: *Com) *Completed {
        return @fieldParentPtr("com", c);
    }
    fn isSuccess(c: *Com, out: *wv.BOOL) callconv(.winapi) HRESULT {
        out.* = @intFromBool(self(c).status == 0);
        return wv.S_OK;
    }
    fn webErrorStatus(c: *Com, out: *u32) callconv(.winapi) HRESULT {
        out.* = self(c).status;
        return wv.S_OK;
    }
    fn navigationId(c: *Com, out: *u64) callconv(.winapi) HRESULT {
        out.* = self(c).id;
        return wv.S_OK;
    }
};

const Fixture = struct {
    app: *App,
    page: *Page,
    runtime: Runtime = .{},

    fn init(self: *Fixture) !void {
        const app = try gpa.create(App);
        app.* = .{ .gpa = gpa, .io = std.Io.Threaded.global_single_threaded.io(), .options = .{ .quit_on_last_window_closed = false } };
        const win = try gpa.create(Window);
        win.* = .{ .app = app };
        try app.windows.append(gpa, win);
        const p = try gpa.create(Page);
        const handles = try target.Handles.init(@ptrFromInt(0x1000), null);
        p.* = .{
            .queue = page.Queue(Window).init(win, .{}),
            .hwnd = handles.parent,
            .owner_hwnd = handles.owner,
            .target = try Page.Target.create(gpa, p),
            .data_dir = try gpa.dupeSentinel(u16, &.{}, 0),
        };
        win.page = p;
        self.* = .{ .app = app, .page = p };
        p.environment = &self.runtime.com;
        p.webview = &self.runtime.com;
        self.runtime.refs += 2;
    }

    fn request(self: *Fixture, url: []const u8) !void {
        try self.page.loadRequest(.{ .url = url, .headers = &.{.{ .name = "X-Key", .value = "k" }} });
    }

    /// Whether the navigation goes on.
    fn starting(self: *Fixture, id: u64, url: []const u8, redirect: bool) bool {
        var args: Starting = .{ .id = id, .url = url, .redirect = redirect };
        _ = handlers.NavigationStarting.invoke(self.page, null, &args.com);
        return !args.cancelled;
    }

    fn completed(self: *Fixture, id: u64, status: u32) void {
        var args: Completed = .{ .id = id, .status = status };
        _ = handlers.NavigationCompleted.invoke(self.page, null, &args.com);
    }

    fn scoped(self: *Fixture) bool {
        return self.page.scope.origin_url != null;
    }

    fn went(self: *Fixture) []const u8 {
        return self.runtime.url[0..self.runtime.url_len];
    }
};

test "WebView2: a page still loading as loadRequest is called does not end the new request's scope" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.app.destroy();
    fx.page.load("https://app.example/slow");
    try testing.expect(fx.starting(1, "https://app.example/slow", false));
    try fx.request("https://app.example/redir");
    try testing.expect(fx.starting(2, "https://app.example/redir", false));
    fx.completed(1, canceled);
    try testing.expect(fx.scoped());

    // Within its origin the headers go along; to another, a new navigation.
    try testing.expect(fx.starting(2, "https://app.example/next", true));
    try testing.expect(!fx.starting(2, redirected, true));
    try testing.expectEqualStrings(redirected, fx.went());
    try testing.expectEqual(1, fx.runtime.scoped);
    try testing.expect(!fx.scoped());
}

test "WebView2: a replaced navigation completes before the new one starts, or redirects late" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.app.destroy();
    try fx.request("https://old.example/redir");
    try testing.expect(fx.starting(1, "https://old.example/redir", false));
    try fx.request("https://app.example/redir");
    // Cancelled, and nothing loaded over the newer request.
    try testing.expect(!fx.starting(1, redirected, true));
    try testing.expectEqual(0, fx.runtime.plain);
    fx.completed(1, 0);
    try testing.expect(fx.scoped());
    try testing.expect(fx.starting(2, "https://app.example/redir", false));
    try testing.expect(!fx.starting(2, redirected, true));
    try testing.expectEqualStrings(redirected, fx.went());
}

test "WebView2: a scope is over once its navigation completes, fails, or gives way to a link's" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.app.destroy();
    for ([_]u32{ 0, 12, canceled }, 1..) |status, id| {
        try fx.request("https://app.example/page");
        try testing.expect(fx.starting(id, "https://app.example/page", false));
        fx.completed(id, status);
        try testing.expect(!fx.scoped());
    }
    try fx.request("https://app.example/page");
    try testing.expect(fx.starting(8, "https://app.example/page", false));
    try testing.expect(fx.starting(9, "https://link.example/", false));
    fx.completed(8, canceled);
    fx.completed(9, 0);
    try testing.expect(!fx.scoped());
}
