//! `PageOptions.ipc_policy` in a real webview (WKWebView, WebKitGTK): who a
//! page's documents can pass for. What each message means is `page_ipc.zig`'s
//! and `tests_ipc.zig`'s to test; here the engine says who sent it.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const nanoui = @import("nanoui.zig");
const clock = @import("ui/clock.zig");
const platform = @import("platform.zig");
const rig = @import("tests_page_request.zig");
const LoopbackServer = rig.LoopbackServer;
const makeHiddenApp = rig.makeHiddenApp;
const freeApp = rig.freeApp;

const mac = builtin.os.tag == .macos;
const linux = builtin.os.tag == .linux and !builtin.abi.isAndroid();

const ping =
    \\<script>
    \\(function(){
    \\  var m = '{"t":"call","id":1,"m":"IpcGate.ping","a":[]}';
    \\  if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.nanoui)
    \\    window.webkit.messageHandlers.nanoui.postMessage(m);
    \\  else if (window.chrome && window.chrome.webview)
    \\    window.chrome.webview.postMessage(JSON.parse(m));
    \\  fetch('/posted').catch(function(){});
    \\})();
    \\</script>
;

const IpcGate = struct {
    hits: usize = 0,
    pub fn ping(self: *@This(), _: *nanoui.Call) void {
        self.hits += 1;
    }
};

test "PageIpcPolicy ipc_policy refuses a real iframe when main_frame_only" {
    if (!mac and !linux) return error.SkipZigTest;
    const pool = if (mac) @import("objc.zig").Pool.push() else {};
    defer if (mac) pool.pop();
    const gpa = testing.allocator;
    const child = try LoopbackServer.init(gpa, testing.io, .{ .body = "<!doctype html>" ++ ping });
    defer child.deinit();
    var child_buf: [64]u8 = undefined;
    const child_url = try std.fmt.bufPrint(&child_buf, "http://127.0.0.1:{d}/child", .{child.port});
    var page_buf: [768]u8 = undefined;
    const body = try std.fmt.bufPrint(&page_buf, "<!doctype html>{s}<iframe src=\"{s}\"></iframe>", .{ ping, child_url });
    const main = try LoopbackServer.init(gpa, testing.io, .{ .body = body });
    defer main.deinit();
    var main_buf: [64]u8 = undefined;
    const main_url = try std.fmt.bufPrint(&main_buf, "http://127.0.0.1:{d}/main", .{main.port});

    const app = try makeHiddenApp(gpa);
    defer freeApp(app);
    var gate: IpcGate = .{};
    try app.bind(&gate);
    _ = try app.newWindow(.{ .title = "ipc-iframe-main", .visible = false, .content = .{ .page = .{
        .url = main_url,
        .private = true,
        .ipc_policy = .{ .main_frame_only = true },
    } } });
    const end = clock.now() + 15;
    while ((!main.hasPath("/posted") or !child.hasPath("/posted")) and clock.now() < end)
        platform.runFor(0.01);
    try testing.expect(main.hasPath("/posted"));
    try testing.expect(child.hasPath("/posted"));
    platform.runFor(0.2);
    try testing.expectEqual(@as(usize, 1), gate.hits);
}

test "PageIpcPolicy ipc_policy refuses a cross-origin iframe by origin" {
    if (!mac and !linux) return error.SkipZigTest;
    const pool = if (mac) @import("objc.zig").Pool.push() else {};
    defer if (mac) pool.pop();
    const gpa = testing.allocator;
    const child = try LoopbackServer.init(gpa, testing.io, .{ .body = "<!doctype html>" ++ ping });
    defer child.deinit();
    var child_buf: [64]u8 = undefined;
    const child_url = try std.fmt.bufPrint(&child_buf, "http://127.0.0.1:{d}/child", .{child.port});
    var page_buf: [768]u8 = undefined;
    const body = try std.fmt.bufPrint(&page_buf, "<!doctype html>{s}<iframe src=\"{s}\"></iframe>", .{ ping, child_url });
    const main = try LoopbackServer.init(gpa, testing.io, .{ .body = body });
    defer main.deinit();
    var origin_buf: [64]u8 = undefined;
    const main_origin = try std.fmt.bufPrint(&origin_buf, "http://127.0.0.1:{d}", .{main.port});
    const allowed = [_][]const u8{main_origin};
    var main_buf: [80]u8 = undefined;
    const main_url = try std.fmt.bufPrint(&main_buf, "{s}/main", .{main_origin});

    const app = try makeHiddenApp(gpa);
    defer freeApp(app);
    var gate: IpcGate = .{};
    try app.bind(&gate);
    _ = try app.newWindow(.{ .title = "ipc-iframe-origin", .visible = false, .content = .{ .page = .{
        .url = main_url,
        .private = true,
        .ipc_policy = .{ .origins = &allowed },
    } } });
    const end = clock.now() + 15;
    while ((!main.hasPath("/posted") or !child.hasPath("/posted")) and clock.now() < end)
        platform.runFor(0.01);
    try testing.expect(main.hasPath("/posted"));
    try testing.expect(child.hasPath("/posted"));
    platform.runFor(0.2);
    try testing.expectEqual(@as(usize, 1), gate.hits);
}

/// Shows `body` from a server of its own under `origins`, until `done` says
/// so, and returns how many calls got through.
fn hitsFrom(body: []const u8, policy: nanoui.PageIpcPolicy, ctx: anytype, comptime done: fn (@TypeOf(ctx), *LoopbackServer, *const IpcGate) bool) !usize {
    const pool = if (mac) @import("objc.zig").Pool.push() else {};
    defer if (mac) pool.pop();
    const gpa = testing.allocator;
    const main = try LoopbackServer.init(gpa, testing.io, .{ .body = body });
    defer main.deinit();
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/main", .{main.port});
    const app = try makeHiddenApp(gpa);
    defer freeApp(app);
    var gate: IpcGate = .{};
    try app.bind(&gate);
    _ = try app.newWindow(.{ .title = "ipc-policy", .visible = false, .content = .{ .page = .{
        .url = url,
        .private = true,
        .ipc_policy = policy,
    } } });
    const end = clock.now() + 15;
    while (!done(ctx, main, &gate)) {
        if (clock.now() > end) return error.Timeout;
        platform.runFor(0.01);
    }
    platform.runFor(0.2);
    return gate.hits;
}

test "PageIpcPolicy: a page going to an allowed origin is not there yet" {
    if (!mac and !linux) return error.SkipZigTest;
    const there = try LoopbackServer.init(testing.allocator, testing.io, .{});
    defer there.deinit();
    var origin_buf: [64]u8 = undefined;
    const origin = try std.fmt.bufPrint(&origin_buf, "http://127.0.0.1:{d}", .{there.port});
    var body_buf: [1024]u8 = undefined;
    // `/slow` never answers, so this document stays and goes on posting.
    const pending =
        \\<!doctype html><script>
        \\setTimeout(function(){{location.href='{s}/slow';}},100);
        \\setInterval(function(){{
        \\  window.webkit.messageHandlers.nanoui.postMessage('{{"t":"call","id":1,"m":"IpcGate.ping","a":[]}}');
        \\}},50);
        \\</script>
    ;
    const body = try std.fmt.bufPrint(&body_buf, pending, .{origin});
    // Once the navigation is pending: three more calls, or half a second.
    const Wait = struct {
        there: *LoopbackServer,
        heard: bool,
        hits: usize = 0,
        since: ?f64 = null,

        fn done(self: *@This(), _: *LoopbackServer, gate: *const IpcGate) bool {
            if (!self.there.hasPath("/slow")) return false;
            const since = self.since orelse {
                self.since = clock.now();
                self.hits = gate.hits;
                return false;
            };
            return if (self.heard) gate.hits >= self.hits + 3 else clock.now() - since > 0.5;
        }
    };
    // Any origin may call: the document is still heard while it leaves.
    var open: Wait = .{ .there = there, .heard = true };
    try testing.expect(try hitsFrom(body, .{}, &open, Wait.done) >= 3);
    // Only where it is going may: none of those calls pass for that.
    const next = try LoopbackServer.init(testing.allocator, testing.io, .{});
    defer next.deinit();
    const next_origin = try std.fmt.bufPrint(&origin_buf, "http://127.0.0.1:{d}", .{next.port});
    const next_body = try std.fmt.bufPrint(&body_buf, pending, .{next_origin});
    var shut: Wait = .{ .there = next, .heard = false };
    const allowed = [_][]const u8{next_origin};
    try testing.expectEqual(@as(usize, 0), try hitsFrom(next_body, .{ .origins = &allowed }, &shut, Wait.done));
}

test "PageIpcPolicy: a foreign page's blob document is not the app's own" {
    if (!mac and !linux) return error.SkipZigTest;
    // The foreign page goes to a document it made: the top one, with a URL
    // that is no http origin.
    const body =
        \\<!doctype html><script>
        \\var page='<script>window.webkit.messageHandlers.nanoui.postMessage(\'{"t":"call","id":1,"m":"IpcGate.ping","a":[]}\');'+
        \\  'fetch("'+location.origin+'/blob").catch(function(){});<\/script>';
        \\setTimeout(function(){location.href=URL.createObjectURL(new Blob([page],{type:'text/html'}));},50);
        \\</script>
    ;
    const done = struct {
        fn done(_: void, main: *LoopbackServer, _: *const IpcGate) bool {
            return main.hasPath("/blob");
        }
    }.done;
    const own = [_][]const u8{"nanoui://localhost"};
    try testing.expectEqual(@as(usize, 0), try hitsFrom(body, .{ .origins = &own, .main_frame_only = true }, {}, done));
}

test "PageIpcPolicy: the main frame stays the main frame through garbage collections" {
    if (!mac and !linux) return error.SkipZigTest;
    const body =
        \\<!doctype html><script>
        \\var n=0;(function go(){
        \\  for(var i=0;i<40;i++)new Array(50000).fill(i).map(String);
        \\  window.webkit.messageHandlers.nanoui.postMessage('{"t":"call","id":1,"m":"IpcGate.ping","a":[]}');
        \\  if(++n<5)setTimeout(go,20);else fetch('/posted').catch(function(){});
        \\})();
        \\</script>
    ;
    const done = struct {
        fn done(_: void, main: *LoopbackServer, _: *const IpcGate) bool {
            return main.hasPath("/posted");
        }
    }.done;
    try testing.expectEqual(@as(usize, 5), try hitsFrom(body, .{ .main_frame_only = true }, {}, done));
}
