//! A message through `handlePageMessage`, the way a webview hands one over:
//! what the method sees in `Call` (the page, its label, the sending
//! document's URL and origin) and the reply the page gets.
const std = @import("std");
const page_mod = @import("page.zig");
const window_types = @import("window_types.zig");

const testing = std.testing;

const FakeApp = struct {
    gpa: std.mem.Allocator,
    services: std.StringHashMapUnmanaged(I.Service) = .empty,
};

const FakePage = struct {
    queue: struct {
        gpa: std.mem.Allocator,
        options: window_types.PageOptions = .{},
        current_url: []const u8 = "",
        dispatching: bool = false,
        dead: bool = false,
        flush_scheduled: bool = false,
    },
    sent: std.ArrayList(u8) = .empty,
    /// Window messages that reached the page or its window.
    acts: usize = 0,

    pub fn enqueue(self: *FakePage, msg: []const u8, hold: bool) void {
        _ = hold;
        self.sent.appendSlice(self.queue.gpa, msg) catch {};
    }
    pub fn domReady(self: *FakePage) void {
        self.acts += 1;
    }
    pub fn startDrag(self: *FakePage) void {
        self.acts += 1;
    }
};

const FakeWindow = struct {
    app: *FakeApp,
    page: ?*FakePage = null,

    pub fn showPage(self: *FakeWindow, _: usize) void {
        self.page.?.acts += 1;
    }
    pub fn zoom(self: *FakeWindow) void {
        self.page.?.acts += 1;
    }
    pub fn close(self: *FakeWindow) void {
        self.page.?.acts += 1;
    }
    pub fn minimize(self: *FakeWindow) void {
        self.page.?.acts += 1;
    }
    pub fn setTitle(self: *FakeWindow, _: []const u8) void {
        self.page.?.acts += 1;
    }
};

const I = @import("ipc.zig").ipc(FakeWindow, FakeApp);

/// What the method saw, copied out of the call's arena.
const Seen = struct {
    page: ?*anyopaque = null,
    label: [64]u8 = undefined,
    label_len: usize = 0,
    url: [128]u8 = undefined,
    url_len: usize = 0,
    origin: [64]u8 = undefined,
    origin_len: usize = 0,
};

const Code = struct {
    seen: Seen = .{},

    /// Where the webview keeps the source, overwritten as a navigation would.
    source: ?[]u8 = null,

    pub fn who(self: *Code, call: *I.Call) []const u8 {
        if (self.source) |s| @memset(s, 'x');
        self.seen.page = call.page;
        self.seen.label_len = copy(&self.seen.label, call.label);
        self.seen.url_len = copy(&self.seen.url, call.url);
        self.seen.origin_len = copy(&self.seen.origin, call.origin());
        return call.origin();
    }

    fn copy(dst: []u8, src: []const u8) usize {
        const n = @min(dst.len, src.len);
        @memcpy(dst[0..n], src[0..n]);
        return n;
    }
};

const Rig = struct {
    app: FakeApp,
    window: FakeWindow,
    page: FakePage,
    code: Code = .{},

    fn init(self: *Rig, label: []const u8, current: []const u8) !void {
        self.* = .{
            .app = .{ .gpa = testing.allocator },
            .window = undefined,
            .page = .{ .queue = .{ .gpa = testing.allocator, .options = .{ .label = label }, .current_url = current } },
        };
        self.window = .{ .app = &self.app, .page = &self.page };
        const svc = I.service(Code, &self.code);
        try self.app.services.put(testing.allocator, svc.name, svc);
    }

    fn deinit(self: *Rig) void {
        self.app.services.deinit(testing.allocator);
        self.page.sent.deinit(testing.allocator);
    }
};

const call_body = "{\"t\":\"call\",\"id\":7,\"m\":\"Code.who\",\"a\":[]}";

test "a call carries its page, label and the sending document's origin" {
    var r: Rig = undefined;
    try r.init("motion-code", "/code.html");
    defer r.deinit();
    I.handlePageMessage(&r.window, &r.page, call_body, page_mod.origin ++ "/code.html?x=1", true);
    try testing.expectEqual(@as(?*anyopaque, @ptrCast(&r.page)), r.code.seen.page);
    try testing.expectEqualStrings("motion-code", r.code.seen.label[0..r.code.seen.label_len]);
    try testing.expectEqualStrings(page_mod.origin ++ "/code.html?x=1", r.code.seen.url[0..r.code.seen.url_len]);
    try testing.expectEqualStrings(page_mod.origin, r.code.seen.origin[0..r.code.seen.origin_len]);
    try testing.expectEqualStrings("{\"t\":\"reply\",\"id\":7,\"ok\":true,\"v\":\"" ++ page_mod.origin ++ "\"}", r.page.sent.items);
}

/// Methods that fail, and one that takes an argument.
const Failing = struct {
    calls: usize = 0,

    pub fn add(self: *Failing, title: []const u8) !usize {
        self.calls += 1;
        if (title.len == 0) return error.EmptyTitle;
        return title.len;
    }
};

test "a failed call's reply names the error" {
    var r: Rig = undefined;
    try r.init("", "/index.html");
    defer r.deinit();
    var failing: Failing = .{};
    const svc = I.service(Failing, &failing);
    try r.app.services.put(testing.allocator, svc.name, svc);
    const cases = [_]struct { method: []const u8, args: []const u8, reply: []const u8 }{
        .{ .method = "Failing.add", .args = "[\"milk\"]", .reply = "\"ok\":true,\"v\":4" },
        .{ .method = "Failing.add", .args = "[\"\"]", .reply = "\"ok\":false,\"e\":\"Failing.add: EmptyTitle\"" },
        .{ .method = "Failing.add", .args = "[]", .reply = "\"ok\":false,\"e\":\"Failing.add: MissingArgument\"" },
        .{ .method = "Failing.add", .args = "[1]", .reply = "\"ok\":false,\"e\":\"Failing.add: InvalidArgument\"" },
        .{ .method = "Failing.add", .args = "[\"a\",\"b\"]", .reply = "\"ok\":false,\"e\":\"Failing.add: TooManyArguments\"" },
        .{ .method = "Failing.nope", .args = "[]", .reply = "\"ok\":false,\"e\":\"Failing.nope: UnknownMethod\"" },
        .{ .method = "Nobody.add", .args = "[]", .reply = "\"ok\":false,\"e\":\"Nobody.add: UnknownService\"" },
        .{ .method = "add", .args = "[]", .reply = "\"ok\":false,\"e\":\"add: UnknownMethod\"" },
    };
    for (cases) |case| {
        r.page.sent.clearRetainingCapacity();
        const body = try std.fmt.allocPrint(testing.allocator, "{{\"t\":\"call\",\"id\":3,\"m\":\"{s}\",\"a\":{s}}}", .{ case.method, case.args });
        defer testing.allocator.free(body);
        const reply = try std.fmt.allocPrint(testing.allocator, "{{\"t\":\"reply\",\"id\":3,{s}}}", .{case.reply});
        defer testing.allocator.free(reply);
        I.handlePageMessage(&r.window, &r.page, body, "", true);
        try testing.expectEqualStrings(reply, r.page.sent.items);
    }
    try testing.expectEqual(@as(usize, 2), failing.calls);
}

test "a page that navigated itself is seen where it went" {
    var r: Rig = undefined;
    try r.init("motion-code", "/code.html");
    defer r.deinit();
    I.handlePageMessage(&r.window, &r.page, call_body, "https://evil.example/x", true);
    try testing.expectEqualStrings("https://evil.example", r.code.seen.origin[0..r.code.seen.origin_len]);
}

test "without a source the app's path resolves onto its origin" {
    var r: Rig = undefined;
    try r.init("", "/code.html");
    defer r.deinit();
    // `handleMessage` is the window's own page, with no source to give.
    I.handleMessage(&r.window, call_body);
    try testing.expectEqualStrings(page_mod.origin ++ "/code.html", r.code.seen.url[0..r.code.seen.url_len]);
    try testing.expectEqualStrings(page_mod.origin, r.code.seen.origin[0..r.code.seen.origin_len]);
    // A remote page's URL stays as it is.
    r.page.queue.current_url = "http://localhost:5173/";
    I.handleMessage(&r.window, call_body);
    try testing.expectEqualStrings("http://localhost:5173", r.code.seen.origin[0..r.code.seen.origin_len]);
}

test "a page's IPC policy refuses a foreign origin before the service" {
    var r: Rig = undefined;
    try r.init("", "/");
    defer r.deinit();
    r.page.queue.options.ipc_policy = .{ .origins = &.{page_mod.origin} };
    I.handlePageMessage(&r.window, &r.page, call_body, "https://evil.example/x", true);
    try testing.expectEqual(@as(?*anyopaque, null), r.code.seen.page);
    try testing.expectEqualStrings("{\"t\":\"reply\",\"id\":7,\"ok\":false,\"e\":\"Code.who: CallerNotAllowed\"}", r.page.sent.items);
    // Its own origin is served.
    r.page.sent.clearRetainingCapacity();
    I.handlePageMessage(&r.window, &r.page, call_body, page_mod.origin ++ "/index.html", true);
    try testing.expectEqualStrings(page_mod.origin, r.code.seen.origin[0..r.code.seen.origin_len]);
}

test "a page's IPC policy refuses a subframe when main_frame_only" {
    var r: Rig = undefined;
    try r.init("", "/");
    defer r.deinit();
    r.page.queue.options.ipc_policy = .{ .origins = &.{page_mod.origin}, .main_frame_only = true };
    I.handlePageMessage(&r.window, &r.page, call_body, page_mod.origin ++ "/frame.html", false);
    try testing.expectEqual(@as(?*anyopaque, null), r.code.seen.page);
    try testing.expectEqualStrings("", r.page.sent.items);
    I.handlePageMessage(&r.window, &r.page, call_body, page_mod.origin ++ "/index.html", true);
    try testing.expectEqual(@as(?*anyopaque, @ptrCast(&r.page)), r.code.seen.page);
}

test "a subframe with no source is not the host document" {
    var r: Rig = undefined;
    try r.init("", "/code.html");
    defer r.deinit();
    r.page.queue.options.ipc_policy = .{ .origins = &.{page_mod.origin} };
    I.handlePageMessage(&r.window, &r.page, call_body, "", false);
    try testing.expectEqual(@as(?*anyopaque, null), r.code.seen.page);
    try testing.expectEqualStrings("", r.page.sent.items);
}

const window_messages = [_][]const u8{
    "{\"t\":\"dom-ready\"}",
    "{\"t\":\"page\",\"id\":1}",
    "{\"t\":\"drag\"}",
    "{\"t\":\"dblclick\"}",
    "{\"t\":\"win\",\"op\":\"close\"}",
    "{\"t\":\"win\",\"op\":\"minimize\"}",
    "{\"t\":\"win\",\"op\":\"zoom\"}",
    "{\"t\":\"win\",\"op\":\"title\",\"v\":\"x\"}",
};

test "a refused subframe gets no reply and cannot act on the window" {
    for ([_]window_types.PageIpcPolicy{
        .{ .main_frame_only = true },
        .{ .origins = &.{page_mod.origin} },
    }) |policy| {
        var r: Rig = undefined;
        try r.init("", "/");
        defer r.deinit();
        r.page.queue.options.ipc_policy = policy;
        I.handlePageMessage(&r.window, &r.page, call_body, "https://evil.example/x", false);
        for (window_messages) |m| I.handlePageMessage(&r.window, &r.page, m, "https://evil.example/x", false);
        try testing.expectEqual(@as(?*anyopaque, null), r.code.seen.page);
        try testing.expectEqualStrings("", r.page.sent.items);
        try testing.expectEqual(@as(usize, 0), r.page.acts);
        // The main frame's still work: the page bar is in every document.
        for (window_messages) |m| I.handlePageMessage(&r.window, &r.page, m, page_mod.origin ++ "/", true);
        try testing.expectEqual(window_messages.len, r.page.acts);
    }
}

test "without a policy a subframe is served and answered, as before" {
    var r: Rig = undefined;
    try r.init("", "/");
    defer r.deinit();
    I.handlePageMessage(&r.window, &r.page, call_body, "https://other.example/x", false);
    try testing.expectEqualStrings("https://other.example", r.code.seen.origin[0..r.code.seen.origin_len]);
    try testing.expect(std.mem.indexOf(u8, r.page.sent.items, "\"ok\":true") != null);
    for (window_messages) |m| I.handlePageMessage(&r.window, &r.page, m, "https://other.example/x", false);
    try testing.expectEqual(window_messages.len, r.page.acts);
}

test "a listed subframe is served, but its reply is not the main frame's" {
    var r: Rig = undefined;
    try r.init("", "/");
    defer r.deinit();
    r.page.queue.options.ipc_policy = .{ .origins = &.{"https://app.example.com"} };
    I.handlePageMessage(&r.window, &r.page, call_body, "https://app.example.com/f", false);
    try testing.expectEqual(@as(?*anyopaque, @ptrCast(&r.page)), r.code.seen.page);
    try testing.expectEqualStrings("", r.page.sent.items);
}

test "under a policy a main frame with no source is nobody" {
    var r: Rig = undefined;
    try r.init("", "/code.html");
    defer r.deinit();
    r.page.queue.options.ipc_policy = .{ .origins = &.{page_mod.origin} };
    I.handlePageMessage(&r.window, &r.page, call_body, "", true);
    try testing.expectEqual(@as(?*anyopaque, null), r.code.seen.page);
    try testing.expect(std.mem.indexOf(u8, r.page.sent.items, "CallerNotAllowed") != null);
}

test "a blob document is refused, main frame or not" {
    var r: Rig = undefined;
    try r.init("", "/");
    defer r.deinit();
    r.page.queue.options.ipc_policy = .{ .origins = &.{page_mod.origin} };
    for ([_]bool{ true, false }) |main|
        I.handlePageMessage(&r.window, &r.page, call_body, "blob:https://evil.example/0f0f", main);
    try testing.expectEqual(@as(?*anyopaque, null), r.code.seen.page);
}

test "a call's URL outlives the webview's copy of it" {
    var r: Rig = undefined;
    try r.init("", "/");
    defer r.deinit();
    var buf = (page_mod.origin ++ "/a").*;
    r.code.source = &buf;
    I.handlePageMessage(&r.window, &r.page, call_body, &buf, true);
    try testing.expectEqualStrings(page_mod.origin ++ "/a", r.code.seen.url[0..r.code.seen.url_len]);
}

test "a URL too long to keep clears the current one" {
    const Q = page_mod.Queue(FakeWindow);
    var q: Q = .{ .window = undefined, .gpa = testing.allocator, .options = .{} };
    q.setCurrent("/a.html");
    try testing.expectEqualStrings("/a.html", q.current_url);
    const long: [@typeInfo(@FieldType(Q, "current_buf")).array.len + 1]u8 = @splat('a');
    q.setCurrent(&long);
    try testing.expectEqualStrings("", q.current_url);
}
