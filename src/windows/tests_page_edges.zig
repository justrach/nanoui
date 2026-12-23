//! The resize borders over a page (`page_edges.zig`), on real hidden windows:
//! what each strip says it is, when they are away, and that they stay above
//! the window WebView2 makes. Windows 11's: without a material there is a
//! system frame, and no strips.
const std = @import("std");
const testing = std.testing;
const ui = @import("../ui/ui.zig");
const App = @import("app.zig").App;
const Window = @import("window.zig").Window;
const page_edges = @import("page_edges.zig");
const chrome = @import("chrome.zig");
const clock = @import("../ui/clock.zig");
const loop = @import("loop.zig");
const w = @import("win32.zig");
const wv = @import("webview2.zig");
const drop = @import("webview2_drop.zig");
const types = @import("../window_types.zig");

const gw_hwndnext = 2;
const gw_child = 5;
const pm_remove = 1;

fn makeApp() !*App {
    const app = try testing.allocator.create(App);
    app.* = .{
        .gpa = testing.allocator,
        .io = std.Io.Threaded.global_single_threaded.io(),
        .options = .{ .quit_on_last_window_closed = false },
        .flags = .{ .hidden = true },
        .gui = true,
    };
    return app;
}

const Empty = struct {
    fn view(_: *Empty, _: *ui.Context) void {}
};

fn dropped(_: ?*anyopaque, _: types.PageDropEvent) bool {
    return false;
}

/// The hit code of the strip `edge` at a point of `parent`'s client.
fn hit(parent: w.HWND, edge: w.HWND, x: i32, y: i32) u32 {
    var r: w.RECT = .{};
    _ = w.GetWindowRect(parent, &r);
    return @intCast(w.SendMessageW(edge, chrome.WM_NCHITTEST, 0, point(r.left + x, r.top + y)));
}

fn point(x: i32, y: i32) w.LPARAM {
    const lo: u16 = @bitCast(@as(i16, @intCast(x)));
    const hi: u16 = @bitCast(@as(i16, @intCast(y)));
    return @as(w.LPARAM, lo) | (@as(w.LPARAM, hi) << 16);
}

fn styleOf(h: w.HWND) u32 {
    return @bitCast(@as(i32, @truncate(w.GetWindowLongPtrW(h, w.GWL_STYLE))));
}

/// The strips are the window's topmost children.
fn expectOnTop(win: *Window) !void {
    var child = w.GetWindow(win.hwnd.?, gw_child);
    for (0..4) |_| {
        const h = child orelse return error.NoChild;
        try testing.expect(std.mem.indexOfScalar(w.HWND, &win.edges.?.hwnds, h) != null);
        child = w.GetWindow(h, gw_hwndnext);
    }
}

test "the strips over a page are the window's borders while it can be resized" {
    if (!@import("backdrop.zig").supported(.auto)) return error.SkipZigTest;
    const app = try makeApp();
    defer app.destroy();
    var empty: Empty = .{};
    const win = try app.newWindow(.{
        .width = 400,
        .height = 300,
        .visible = false,
        .title_bar = .hidden,
        .backdrop = .auto,
        .content = .{ .view = .init(&empty, Empty.view) },
    });
    const h = win.hwnd orelse return error.SkipZigTest;
    // A native view answers for its own edges.
    try testing.expect(win.edges == null);
    try page_edges.Edges.attach(win);
    const left, const top, const right, const bottom = win.edges.?.hwnds;

    var r: w.RECT = .{};
    _ = w.GetClientRect(h, &r);
    const mid_x = @divTrunc(r.right, 2);
    const mid_y = @divTrunc(r.bottom, 2);
    try testing.expectEqual(chrome.HTLEFT, hit(h, left, 1, mid_y));
    try testing.expectEqual(chrome.HTRIGHT, hit(h, right, r.right - 2, mid_y));
    try testing.expectEqual(chrome.HTTOP, hit(h, top, mid_x, 1));
    try testing.expectEqual(chrome.HTBOTTOM, hit(h, bottom, mid_x, r.bottom - 2));
    try testing.expectEqual(chrome.HTTOPLEFT, hit(h, left, 1, 1));
    try testing.expectEqual(chrome.HTBOTTOMRIGHT, hit(h, right, r.right - 2, r.bottom - 2));

    // The window hears the press that starts the sizing. Taken off the queue:
    // answered, it would follow the mouse until a button goes up.
    _ = w.SendMessageW(left, chrome.WM_NCLBUTTONDOWN, chrome.HTLEFT, point(1, mid_y));
    var msg: w.MSG = undefined;
    try testing.expect(w.PeekMessageW(&msg, h, chrome.WM_NCLBUTTONDOWN, chrome.WM_NCLBUTTONDOWN, pm_remove) != 0);
    try testing.expectEqual(@as(w.WPARAM, chrome.HTLEFT), msg.wParam);

    // A window made later is over them until they are raised, as WebView2's is.
    const static = std.unicode.utf8ToUtf16LeStringLiteral("STATIC");
    const page = w.CreateWindowExW(0, static, static, 0x40000000 | w.WS_VISIBLE, 0, 0, r.right, r.bottom, h, null, w.GetModuleHandleW(null), null).?;
    _ = w.SetWindowPos(page, null, 0, 0, 0, 0, w.SWP_NOMOVE | w.SWP_NOSIZE | w.SWP_NOACTIVATE);
    try testing.expectEqual(page, w.GetWindow(h, gw_child).?);
    page_edges.raise(win);
    try expectOnTop(win);

    // They follow the size, and are away when it is fixed.
    win.setSize(500, 350);
    _ = w.GetClientRect(h, &r);
    try testing.expectEqual(chrome.HTRIGHT, hit(h, right, r.right - 2, mid_y));
    var o: w.RECT = .{};
    _ = w.GetWindowRect(h, &o);
    const t = chrome.edgeWidth(w.GetDpiForWindow(h));
    const places = [4]w.RECT{
        .{ .left = o.left, .top = o.top, .right = o.left + t, .bottom = o.bottom },
        .{ .left = o.left, .top = o.top, .right = o.right, .bottom = o.top + t },
        .{ .left = o.right - t, .top = o.top, .right = o.right, .bottom = o.bottom },
        .{ .left = o.left, .top = o.bottom - t, .right = o.right, .bottom = o.bottom },
    };
    for (win.edges.?.hwnds, places) |e, place| {
        var at: w.RECT = .{};
        _ = w.GetWindowRect(e, &at);
        try testing.expectEqual(place, at);
        try testing.expect(styleOf(e) & w.WS_VISIBLE != 0);
        // A plain window here would cut the page out below it.
        try testing.expect(w.GetWindowLongPtrW(e, w.GWL_EXSTYLE) & w.WS_EX_LAYERED != 0);
    }
    win.setResizable(false);
    for (win.edges.?.hwnds) |e| try testing.expect(styleOf(e) & w.WS_VISIBLE == 0);
    win.setResizable(true);
    for (win.edges.?.hwnds) |e| try testing.expect(styleOf(e) & w.WS_VISIBLE != 0);
}

test "a page over a material can be resized from every edge once WebView2 is there" {
    if (w.GetEnvironmentVariableW(wv.utf8LitZ("NANOUI_TEST_WEBVIEW2_DROP"), null, 0) == 0) return error.SkipZigTest;
    const gpa = testing.allocator;
    const ole = drop.OleInitialize(null) >= 0;
    defer if (ole) drop.OleUninitialize();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const profile = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(profile);
    const app = try makeApp();
    app.webview_profile = profile;
    defer app.destroy();

    var empty: Empty = .{};
    // A page WebView2 gives a window of its own, one in nanoui's (for file
    // drops), and one docked beside a native view.
    for ([_]enum { plain, drops, docked }{ .plain, .drops, .docked }) |kind| for ([_]bool{ true, false }) |material| {
        const options: types.PageOptions = .{
            .url = "/index.html",
            .transparent = true,
            .assets = &.{.{ .path = "/index.html", .data = "<!doctype html>page" }},
            .file_drop = if (kind == .drops) .{ .on_drop = dropped } else null,
        };
        const win = try app.newWindow(.{
            .width = 400,
            .height = 300,
            .visible = false,
            .title_bar = .hidden,
            .backdrop = if (material) .auto else .none,
            .content = if (kind == .docked) .{ .view = .init(&empty, Empty.view) } else .{ .page = options },
        });
        defer win.destroyNow();
        try testing.expect((win.edges != null) == (kind != .docked and win.effectiveBackdrop().isMaterial()));
        const page = if (kind == .docked) try win.dockPage(options) else win.page.?;
        win.startPages();
        const end = clock.now() + 30;
        while (!page.queue.dom_ready and clock.now() < end) loop.runFor(0.01);
        try testing.expect(page.queue.dom_ready);
        // With a system frame the borders are the system's, outside the page.
        try testing.expectEqual(win.effectiveBackdrop().isMaterial(), win.edges != null);
        if (win.edges != null) try expectOnTop(win);
    };
    loop.runFor(0.15);
}
