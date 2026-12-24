//! `requestIdleCallback` in a real webview (WKWebView, WebKitGTK), which
//! `bridge.js` supplies where the engine doesn't. The page checks what any
//! engine's own does too, so this still holds once WebKit ships it.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const clock = @import("ui/clock.zig");
const platform = @import("platform.zig");
const rig = @import("tests_page_request.zig");

const mac = builtin.os.tag == .macos;
const linux = builtin.os.tag == .linux and !builtin.abi.isAndroid();

/// Asks for `/idle-good`, or `/idle-bad` and what was wrong.
const page =
    \\<!doctype html><script>
    \\(function () {
    \\  var bad = [], left = 2;
    \\  function check(ok, what) { if (!ok) bad.push(what); }
    \\  function say() { fetch(bad.length ? '/idle-bad-' + bad.join('-') : '/idle-good').catch(function () {}); }
    \\  // Late enough for the cancelled one to have run.
    \\  function done() { if (--left === 0) setTimeout(say, 100); }
    \\  try {
    \\    var native = String(window.requestIdleCallback).indexOf('[native code]') >= 0;
    \\    var threw = false;
    \\    try { requestIdleCallback(); } catch (e) { threw = e instanceof TypeError; }
    \\    check(threw, 'nofunction');
    \\    cancelIdleCallback(requestIdleCallback(function () { check(false, 'cancelled'); }));
    \\    var id = requestIdleCallback(function (d) {
    \\      var t = d.timeRemaining();
    \\      check(id > 0, 'id');
    \\      check(d.didTimeout === false, 'early');
    \\      check(t <= 50 && (native ? t >= 0 : t > 0), 'remaining');
    \\      done();
    \\    });
    \\    // The page is busy past this one's timeout. An engine's own may still
    \\    // find an idle period for it first.
    \\    requestIdleCallback(function (d) { check(native || d.didTimeout === true, 'timeout'); done(); }, { timeout: 20 });
    \\    for (var end = performance.now() + 60; performance.now() < end;);
    \\  } catch (e) { bad.push('threw'); say(); }
    \\})();
    \\</script>
;

test "a page's idle callbacks run, cancel and say when they are late" {
    if (!mac and !linux) return error.SkipZigTest;
    const pool = if (mac) @import("objc.zig").Pool.push() else {};
    defer if (mac) pool.pop();
    const gpa = testing.allocator;
    const server = try rig.LoopbackServer.init(gpa, testing.io, .{ .body = page });
    defer server.deinit();
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/main", .{server.port});

    const app = try rig.makeHiddenApp(gpa);
    defer rig.freeApp(app);
    _ = try app.newWindow(.{ .title = "idle", .visible = false, .content = .{ .page = .{ .url = url, .private = true } } });
    const end = clock.now() + 15;
    while (!server.hasPath("/idle-") and clock.now() < end) platform.runFor(0.01);
    if (server.hasPath("/idle-good")) return;
    var i: usize = 0;
    while (server.getCopy(i)) |raw| : (i += 1) {
        defer gpa.free(raw);
        std.debug.print("asked for {s}\n", .{raw[0 .. std.mem.indexOf(u8, raw, "\r\n") orelse raw.len]});
    }
    return error.IdleCallbackWrong;
}
