//! A title bar the app draws (`chrome.zig`), the frame kept between
//! launches (`window_place.zig`), the surface's `after_frame` and docked
//! pages, on real hidden windows: `WM_NCCALCSIZE`'s client area, the codes
//! `WM_NCHITTEST` answers at the edges, the caption and the maximize
//! button, the pointer over that button and a middle press over the
//! caption reaching the view, and a placement written and given back. The
//! idioms are `tests_window.zig`'s.
const std = @import("std");
const testing = std.testing;
const ui = @import("../ui/ui.zig");
const App = @import("app.zig").App;
const Window = @import("window.zig").Window;
const Surface = @import("surface.zig").Surface;
const loop = @import("loop.zig");
const w = @import("win32.zig");
const chrome = @import("chrome.zig");
const place = @import("window_place.zig");
const TitleBar = @import("window.zig").TitleBar;

fn makeApp(gpa: std.mem.Allocator) !*App {
    const app = try gpa.create(App);
    app.* = .{
        .gpa = gpa,
        .io = std.Io.Threaded.global_single_threaded.io(),
        .options = .{ .quit_on_last_window_closed = false },
        .flags = .{ .hidden = true },
        .gui = true,
    };
    return app;
}

/// A title bar of the app's own: a drag handle (0 to 200 pt), the
/// maximize button (200 to 240) and a plain button (240 to 280) in a band
/// 40 pt tall, and the content under it.
const Bar = struct {
    max_hovered: bool = false,
    max_clicks: u32 = 0,
    content_id: u64 = 0,
    fn view(s: *Bar, c: *ui.Context) void {
        const root = c.open(.{ .direction = .column, .width = .fill, .height = .fill }, null);
        defer c.end();
        _ = root;
        {
            _ = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = 40 } }, null);
            defer c.end();
            const drag = c.open(.{ .width = .{ .px = 200 }, .height = .fill, .window_drag = true }, null);
            _ = c.interact(drag, .{});
            c.end();
            const max = c.open(.{ .width = .{ .px = 40 }, .height = .fill, .window_maximize = true }, "max");
            const it = c.interact(max, .{});
            if (it.hovered) s.max_hovered = true;
            if (it.clicked) s.max_clicks += 1;
            c.end();
            const plain = c.open(.{ .width = .{ .px = 40 }, .height = .fill }, null);
            _ = c.interact(plain, .{});
            c.end();
        }
        const content = c.open(.{ .width = .fill, .height = .fill }, "content");
        _ = c.interact(content, .{});
        s.content_id = c.node(content).id;
        c.end();
    }
};

fn lparam(x: i32, y: i32) w.LPARAM {
    const lo: u16 = @bitCast(@as(i16, @truncate(x)));
    const hi: u16 = @bitCast(@as(i16, @truncate(y)));
    return @bitCast(@as(usize, lo) | (@as(usize, hi) << 16));
}

/// The screen point `(x, y)` points into the client area.
fn screenAt(h: w.HWND, x: f32, y: f32) w.POINT {
    const dpi = w.GetDpiForWindow(h);
    const s: f32 = if (dpi > 0) @as(f32, @floatFromInt(dpi)) / 96 else 1;
    var p: w.POINT = .{ .x = @intFromFloat(@round(x * s)), .y = @intFromFloat(@round(y * s)) };
    _ = w.ClientToScreen(h, &p);
    return p;
}

fn hit(h: w.HWND, p: w.POINT) u32 {
    return @intCast(w.SendMessageW(h, chrome.WM_NCHITTEST, 0, lparam(p.x, p.y)));
}

fn chromeless(app: *App, bar: *Bar, title_bar: TitleBar) !*Window {
    return app.newWindow(.{
        .title = "chrome",
        .width = 400,
        .height = 260,
        .visible = false,
        .title_bar = title_bar,
        .content = .{ .view = .init(bar, Bar.view) },
    });
}

test "a hidden title bar's client area reaches the window's top and keeps its size" {
    const gpa = testing.allocator;
    const app = try makeApp(gpa);
    defer app.destroy();
    for ([_]TitleBar{.hidden}) |kind| {
        var bar: Bar = .{};
        const win = try chromeless(app, &bar, kind);
        const h = win.hwnd orelse return error.SkipZigTest;
        loop.runFor(0.05);
        var client: w.RECT = .{};
        _ = w.GetClientRect(h, &client);
        const dpi = w.GetDpiForWindow(h);
        const s: f64 = if (dpi > 0) @as(f64, @floatFromInt(dpi)) / 96 else 1;
        try testing.expectEqual(@as(i32, @intFromFloat(400 * s)), client.right);
        try testing.expectEqual(@as(i32, @intFromFloat(260 * s)), client.bottom);
        // WM_NCCALCSIZE gave the top band to the client: its first row is
        // the window's first row; the sides and bottom keep a frame.
        var outer: w.RECT = .{};
        _ = w.GetWindowRect(h, &outer);
        var origin: w.POINT = .{};
        _ = w.ClientToScreen(h, &origin);
        try testing.expectEqual(outer.top, origin.y);
        try testing.expect(origin.x >= outer.left);
        try testing.expectEqual(outer.bottom - origin.y - client.bottom, origin.x - outer.left);
        // The system caption's height, until the view sets its own.
        try testing.expectEqual(chrome.title_bar_height, win.surface.?.ctx.title_bar_height);
        win.destroyNow();
    }
}

test "WM_NCHITTEST: the edges' grips, the caption, the maximize button and the view" {
    const gpa = testing.allocator;
    const app = try makeApp(gpa);
    defer app.destroy();
    var bar: Bar = .{};
    const win = try chromeless(app, &bar, .hidden);
    defer win.destroyNow();
    const h = win.hwnd orelse return error.SkipZigTest;
    loop.runFor(0.05);
    const dpi = w.GetDpiForWindow(h);
    const s: f32 = if (dpi > 0) @as(f32, @floatFromInt(dpi)) / 96 else 1;
    const top_band: f32 = @as(f32, @floatFromInt(chrome.frameTop(dpi))) / s;
    // The reclaimed band's grips, over the drag handle and at the corners.
    try testing.expectEqual(chrome.HTTOP, hit(h, screenAt(h, 100, top_band * 0.5)));
    try testing.expectEqual(chrome.HTTOPLEFT, hit(h, screenAt(h, 0, 0)));
    try testing.expectEqual(chrome.HTTOPRIGHT, hit(h, screenAt(h, 399.5, 0)));
    // What the view drew: the drag handle is the caption, the maximize
    // button the system's, a plain button and the content the view's.
    try testing.expectEqual(chrome.HTCAPTION, hit(h, screenAt(h, 100, 20)));
    try testing.expectEqual(chrome.HTMAXBUTTON, hit(h, screenAt(h, 220, 20)));
    try testing.expectEqual(chrome.HTCLIENT, hit(h, screenAt(h, 260, 20)));
    try testing.expectEqual(chrome.HTCLIENT, hit(h, screenAt(h, 100, 120)));
    // The band's empty part: the caption above `title_bar_height`, the
    // view's below.
    try testing.expectEqual(chrome.HTCAPTION, hit(h, screenAt(h, 340, 20)));
    try testing.expectEqual(chrome.HTCLIENT, hit(h, screenAt(h, 340, 36)));
    // The sides and the bottom are still the system's frame.
    var outer: w.RECT = .{};
    _ = w.GetWindowRect(h, &outer);
    const mid = @divTrunc(outer.top + outer.bottom, 2);
    try testing.expectEqual(chrome.HTLEFT, hit(h, .{ .x = outer.left + 1, .y = mid }));
    try testing.expectEqual(chrome.HTRIGHT, hit(h, .{ .x = outer.right - 2, .y = mid }));
    try testing.expectEqual(chrome.HTBOTTOM, hit(h, .{ .x = @divTrunc(outer.left + outer.right, 2), .y = outer.bottom - 2 }));
    // A window that cannot maximize offers no snap layouts.
    win.setResizable(false);
    try testing.expectEqual(chrome.HTCLIENT, hit(h, screenAt(h, 220, 20)));
    // Not resizable: no top grip, the caption reaches the top.
    try testing.expectEqual(chrome.HTCAPTION, hit(h, screenAt(h, 100, top_band * 0.5)));
}

test "the pointer over the maximize button reaches the view: hover and click" {
    const gpa = testing.allocator;
    const app = try makeApp(gpa);
    defer app.destroy();
    var bar: Bar = .{};
    const win = try chromeless(app, &bar, .hidden);
    defer win.destroyNow();
    const h = win.hwnd orelse return error.SkipZigTest;
    loop.runFor(0.05);
    const p = screenAt(h, 220, 20);
    _ = w.SendMessageW(h, chrome.WM_NCMOUSEMOVE, chrome.HTMAXBUTTON, lparam(p.x, p.y));
    try testing.expect(bar.max_hovered);
    _ = w.SendMessageW(h, chrome.WM_NCLBUTTONDOWN, chrome.HTMAXBUTTON, lparam(p.x, p.y));
    _ = w.SendMessageW(h, chrome.WM_NCLBUTTONUP, chrome.HTMAXBUTTON, lparam(p.x, p.y));
    try testing.expectEqual(@as(u32, 1), bar.max_clicks);
    // Elsewhere in the frame the messages are the system's.
    _ = w.SendMessageW(h, chrome.WM_NCLBUTTONUP, chrome.HTCAPTION, lparam(p.x, p.y));
    try testing.expectEqual(@as(u32, 1), bar.max_clicks);
}

test "a middle press over the caption or a drag handle reaches the view, as on the Mac" {
    const gpa = testing.allocator;
    const app = try makeApp(gpa);
    defer app.destroy();
    var bar: Bar = .{};
    const win = try chromeless(app, &bar, .hidden);
    defer win.destroyNow();
    const h = win.hwnd orelse return error.SkipZigTest;
    const in = &win.surface.?.ctx.input;
    loop.runFor(0.05);
    // A `window_drag` box, the empty band and the maximize button: the
    // system calls each part of its frame, and gives a middle press there
    // to the non-client messages.
    for ([_][2]f32{ .{ 100, 20 }, .{ 340, 20 }, .{ 220, 20 } }) |at| {
        const p = screenAt(h, at[0], at[1]);
        const code = hit(h, p);
        try testing.expect(code == chrome.HTCAPTION or code == chrome.HTMAXBUTTON);
        try testing.expectEqual(@as(w.LRESULT, 0), w.SendMessageW(h, chrome.WM_NCMBUTTONDOWN, code, lparam(p.x, p.y)));
        try testing.expect(in.down and in.button == .middle and in.click_count == 1);
        // Held, it took the capture: its release comes as a client message.
        _ = w.SendMessageW(h, w.WM_MBUTTONUP, 0, lparam(10, 10));
        try testing.expect(!in.down);
    }
    // A double click there, and a release still arriving as a non-client one.
    const p = screenAt(h, 100, 20);
    _ = w.SendMessageW(h, chrome.WM_NCMBUTTONDBLCLK, chrome.HTCAPTION, lparam(p.x, p.y));
    try testing.expect(in.down and in.button == .middle and in.click_count == 2);
    _ = w.SendMessageW(h, chrome.WM_NCMBUTTONUP, chrome.HTCAPTION, lparam(p.x, p.y));
    try testing.expect(!in.down);
    // A left press on the caption stays the system's (its move loop).
    try testing.expect(chrome.handle(win, h, chrome.WM_NCLBUTTONDOWN, chrome.HTCAPTION, lparam(p.x, p.y)) == null);
    // Over a resize grip a middle press is not the view's either.
    try testing.expect(chrome.handle(win, h, chrome.WM_NCMBUTTONDOWN, chrome.HTTOP, lparam(p.x, p.y)) == null);
}

test "frame_autosave: a hidden window's placement is kept and given back" {
    const gpa = testing.allocator;
    const app = try makeApp(gpa);
    defer app.destroy();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [256]u8 = undefined;
    app.placement_dir = try std.fmt.bufPrint(&dir_buf, ".zig-cache\\tmp\\{s}", .{tmp.sub_path});
    var bar: Bar = .{};
    const options: @import("window.zig").Options = .{ .title = "kept", .width = 320, .height = 200, .visible = false, .frame_autosave = "TestMain", .content = .{ .view = .init(&bar, Bar.view) } };
    const first = try app.newWindow(options);
    const h1 = first.hwnd orelse return error.SkipZigTest;
    first.setPosition(140, 90);
    first.setSize(360, 240);
    var kept: w.RECT = .{};
    _ = w.GetWindowRect(h1, &kept);
    first.destroyNow();
    // Written as it closed.
    var buf: [128]u8 = undefined;
    const text = try tmp.dir.readFile(app.io, "TestMain.placement", &buf);
    try testing.expect(place.decode(text) != null);
    // A window made with the name opens where the first one was, at its
    // size, whatever its own options say — and stays hidden.
    var again = options;
    again.width = 200;
    again.height = 120;
    const second = try app.newWindow(again);
    defer second.destroyNow();
    const h2 = second.hwnd.?;
    var got: w.RECT = .{};
    _ = w.GetWindowRect(h2, &got);
    try testing.expectEqual(kept, got);
    try testing.expect(w.IsWindowVisible(h2) == 0);
    // Without a name, nothing is kept or read.
    var plain = options;
    plain.frame_autosave = null;
    const third = try app.newWindow(plain);
    defer third.destroyNow();
    var r3: w.RECT = .{};
    _ = w.GetWindowRect(third.hwnd.?, &r3);
    try testing.expect(!std.meta.eql(kept, r3));
}

const Hook = struct {
    bar: *Bar,
    calls: u32 = 0,
    content: ?ui.Rect = null,
    fn after(ctx: ?*anyopaque, s: *Surface) bool {
        const self: *Hook = @ptrCast(@alignCast(ctx.?));
        self.calls += 1;
        self.content = s.ctx.rects.get(self.bar.content_id);
        return false;
    }
};

test "after_frame runs after each frame with its layout; a dock without WebView2 says so" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const app = try makeApp(gpa);
    defer app.destroy();
    var profile_buf: [256]u8 = undefined;
    app.webview_profile = try std.fmt.bufPrint(&profile_buf, ".zig-cache\\tmp\\{s}\\WebView2", .{tmp.sub_path});
    var bar: Bar = .{};
    const win = try chromeless(app, &bar, .hidden);
    defer win.destroyNow();
    const h = win.hwnd orelse return error.SkipZigTest;
    const s = win.surface.?;
    var hook: Hook = .{ .bar = &bar };
    s.after_frame_ctx = &hook;
    s.after_frame = Hook.after;
    s.frame();
    try testing.expect(hook.calls >= 1);
    try testing.expectEqual(@as(?*anyopaque, @ptrCast(h)), s.nativeHandle());
    const r = hook.content orelse return error.NoContentRect;
    try testing.expectEqual(@as(f32, 40), r.y);
    // Docking makes the window clip its children, whether or not WebView2
    // is here to make the page; without it, the error says why.
    if (win.dockPage(.{ .url = "/", .transparent = true })) |p| {
        p.setFrame(r.x, r.y, r.w, r.h);
        p.hide();
        p.show();
        p.destroy();
        try testing.expectEqual(@as(usize, 0), win.docked.items.len);
    } else |err| try testing.expectEqual(error.WebView2Missing, err);
    const style: u32 = @bitCast(@as(i32, @truncate(w.GetWindowLongPtrW(h, w.GWL_STYLE))));
    try testing.expect(style & 0x02000000 != 0);
}

test "hit codes: a window with no system frame answers all four edges itself" {
    // `all_edges` is what `hitAt` sets for a window whose client is the whole
    // window: nothing else would answer the side and bottom grips.
    var p: chrome.Probe = .{ .x = 500, .y = 300, .client_width = 1000, .client_height = 600, .resizable = true, .zoomed = false, .maximizable = true, .frame_top = 8, .corner = 8, .part = .client, .all_edges = true };
    try testing.expectEqual(chrome.HTCLIENT, chrome.hitCode(p));
    p.y = 596;
    try testing.expectEqual(chrome.HTBOTTOM, chrome.hitCode(p));
    p.x = 2;
    try testing.expectEqual(chrome.HTBOTTOMLEFT, chrome.hitCode(p));
    p.x = 998;
    try testing.expectEqual(chrome.HTBOTTOMRIGHT, chrome.hitCode(p));
    p.y = 300;
    try testing.expectEqual(chrome.HTRIGHT, chrome.hitCode(p));
    p.x = 2;
    try testing.expectEqual(chrome.HTLEFT, chrome.hitCode(p));
    // The top band wins over the view, as it does on an ordinary chromeless
    // window: its extreme corners are the top grips.
    p.y = 2;
    p.x = 500;
    try testing.expectEqual(chrome.HTTOP, chrome.hitCode(p));
    p.x = 2;
    try testing.expectEqual(chrome.HTTOPLEFT, chrome.hitCode(p));
    p.x = 998;
    try testing.expectEqual(chrome.HTTOPRIGHT, chrome.hitCode(p));
    // Maximised there is nothing to resize, so the view answers again.
    p.zoomed = true;
    p.part = .caption;
    p.y = 596;
    try testing.expectEqual(chrome.HTCAPTION, chrome.hitCode(p));
    // Without `all_edges` the same point is the view's: an ordinary chromeless
    // window's side and bottom grips are the system's.
    p.zoomed = false;
    p.all_edges = false;
    p.part = .client;
    try testing.expectEqual(chrome.HTCLIENT, chrome.hitCode(p));
}

test "a backdrop window's client is the whole window" {
    const gpa = testing.allocator;
    const app = try makeApp(gpa);
    defer app.destroy();
    var bar: Bar = .{};
    // Created with the material, because `baseStyle` decides the style once:
    // setting `backdrop` afterwards leaves the window a `WS_OVERLAPPEDWINDOW`
    // with a frame. `.title_bar = .hidden` is what asks for the app-drawn bar.
    const win = app.newWindow(.{
        .title = "backdrop",
        .width = 400,
        .height = 260,
        .visible = false,
        .title_bar = .hidden,
        .backdrop = .mica,
        .content = .{ .view = .init(&bar, Bar.view) },
    }) catch return error.SkipZigTest;
    defer win.destroyNow();
    // A build without materials turns this into the ordinary model; the test
    // only means something where the window really has none.
    if (!win.backdrop.isMaterial()) return error.SkipZigTest;
    const h = win.hwnd orelse return error.SkipZigTest;
    loop.runFor(0.05);
    var client: w.RECT = .{};
    _ = w.GetClientRect(h, &client);
    var outer: w.RECT = .{};
    _ = w.GetWindowRect(h, &outer);
    var origin: w.POINT = .{};
    _ = w.ClientToScreen(h, &origin);
    // No system frame is left: the client starts at the window's own corner
    // and is as tall and as wide as the window, not inset on any side.
    try testing.expectEqual(outer.left, origin.x);
    try testing.expectEqual(outer.top, origin.y);
    try testing.expectEqual(outer.bottom - outer.top, client.bottom);
    try testing.expectEqual(outer.right - outer.left, client.right);
}

test "baseStyle: a material takes the caption away only when the app draws the bar" {
    const hidden = chrome.baseStyle(true, .hidden, .mica);
    try testing.expectEqual(@as(u32, 0x80000000 | 0x00040000 | 0x00020000 | 0x00010000 | 0x00080000), hidden);
    // The system's caption, its menu and its buttons stay: what Microsoft's
    // own Win32 Mica sample does, and the only combination that keeps them.
    const native = chrome.baseStyle(true, .default, .mica);
    try testing.expectEqual(w.WS_OVERLAPPEDWINDOW, native);
    // And with no material at all the two title bars differ only in whether
    // the caption is there.
    try testing.expectEqual(w.WS_OVERLAPPEDWINDOW, chrome.baseStyle(true, .hidden, .none));
    try testing.expectEqual(w.WS_OVERLAPPEDWINDOW, chrome.baseStyle(true, .default, .none));
    // Borderless is borderless however the title bar is asked for.
    try testing.expectEqual(w.WS_POPUP, chrome.baseStyle(false, .hidden, .mica));
}

test "a size outside the modal loop is never deferred" {
    // The bug this pins: a `WM_SIZE` from a maximise set the presenter's
    // `resizing` flag, but only `WM_EXITSIZEMOVE` ever cleared it, and a
    // maximise never enters that loop. The flag stayed raised for the rest of
    // the window's life, so `ResizeBuffers` was deferred forever and every
    // frame was stretched into the old chain -- the trail that followed the
    // window, and the ring of stale pixels around it.
    const d3d = @import("d3d.zig");

    // A drag: the loop is open and will close it again.
    try std.testing.expect(d3d.deferResize(true));

    // A maximise, a `SetWindowPos`, a restore: no loop is open, so nothing
    // would ever end the resize and it must not begin.
    try std.testing.expect(!d3d.deferResize(false));
}

test "a material and layered presentation are exclusive, at creation and after" {
    // The bug this pins: a window made with a material and switched to `.none`
    // kept `WS_EX_NOREDIRECTIONBITMAP`, so GDI had no surface to draw into and
    // the window came apart on the switch. The reverse double-presented.
    const neither: u32 = 0;

    // A material: no redirection surface, and never layered.
    const material = @import("chrome.zig").backdropExStyle(neither, true, true);
    try std.testing.expect(material & w.WS_EX_NOREDIRECTIONBITMAP != 0);
    try std.testing.expect(material & w.WS_EX_LAYERED == 0);

    // Translucent, no material: layered, and no redirection surface claim.
    const translucent = @import("chrome.zig").backdropExStyle(neither, false, true);
    try std.testing.expect(translucent & w.WS_EX_LAYERED != 0);
    try std.testing.expect(translucent & w.WS_EX_NOREDIRECTIONBITMAP == 0);

    // Neither: plain, and the bits are actively cleared rather than left over.
    const plain = @import("chrome.zig").backdropExStyle(material, false, false);
    try std.testing.expect(plain & w.WS_EX_NOREDIRECTIONBITMAP == 0);
    try std.testing.expect(plain & w.WS_EX_LAYERED == 0);

    // Losing a material keeps whatever the window also asked for, and anything
    // that has nothing to do with presenting.
    const tool = w.WS_EX_TOOLWINDOW;
    const from_material = @import("chrome.zig").backdropExStyle(material | tool, false, true);
    try std.testing.expect(from_material & w.WS_EX_NOREDIRECTIONBITMAP == 0);
    try std.testing.expect(from_material & w.WS_EX_LAYERED != 0);
    try std.testing.expect(from_material & tool != 0);
}

test "a material switched off and on leaves the presentation alone" {
    const gpa = testing.allocator;
    const app = try makeApp(gpa);
    defer app.destroy();
    var bar: Bar = .{};
    const win = app.newWindow(.{
        .title = "backdrop switch",
        .width = 400,
        .height = 260,
        .visible = false,
        .title_bar = .hidden,
        .backdrop = .mica,
        .content = .{ .view = .init(&bar, Bar.view) },
    }) catch return error.SkipZigTest;
    defer win.destroyNow();
    if (!win.backdrop.isMaterial()) return error.SkipZigTest;
    const h = win.hwnd orelse return error.SkipZigTest;

    // The bug this pins, and it was worth a window to find: switching a
    // material off cleared `WS_EX_NOREDIRECTIONBITMAP`, and switching it back
    // on set the style again — but the DWM decides whether to allocate a
    // redirection surface at `CreateWindowExW`, and does not revisit it. The
    // window kept its surface, the composition visual had nowhere to draw, and
    // a material switched off and on again never came back.
    //
    // So the presentation is a property of the window and does not move.
    try testing.expect(win.composition);
    const before: u32 = @bitCast(@as(i32, @truncate(w.GetWindowLongPtrW(h, w.GWL_EXSTYLE))));
    try testing.expect(before & w.WS_EX_NOREDIRECTIONBITMAP != 0);

    win.setBackdrop(.none, .{});
    const off: u32 = @bitCast(@as(i32, @truncate(w.GetWindowLongPtrW(h, w.GWL_EXSTYLE))));
    try testing.expect(!win.backdrop.isMaterial());
    try testing.expect(win.composition);
    try testing.expectEqual(before, off);

    win.setBackdrop(.mica, .{});
    const on: u32 = @bitCast(@as(i32, @truncate(w.GetWindowLongPtrW(h, w.GWL_EXSTYLE))));
    try testing.expect(win.backdrop.isMaterial());
    try testing.expect(win.composition);
    try testing.expectEqual(before, on);

    // The root stays the composition window's for both states: `.none` is a
    // different clear colour, not a different kind of window. `root_alpha` is
    // the tint over the material and only means anything while one is on —
    // without one the clear colour carries the window's `opacity` instead, and
    // a root wash as well would multiply the two.
    // The wash over a material is the backdrop's own tint — a different
    // question from the window's opacity, which `clearColour` answers when
    // there is no material. Setting one must not move the other.
    win.setOpacity(0.4);
    win.setBackdrop(.mica, .{ .opacity = 0.7 });
    loop.runFor(0.05);
    if (win.surface) |s| {
        try testing.expect(s.ctx.transparent_root);
        try testing.expectApproxEqAbs(@as(f32, 0.7), s.ctx.root_alpha, 0.001);
    }
    win.setBackdrop(.none, .{});
    loop.runFor(0.05);
    if (win.surface) |s| {
        try testing.expect(s.ctx.transparent_root);
        try testing.expectEqual(@as(f32, 0), s.ctx.root_alpha);
    }
}

test "an opacity set during a material is what the frame is cleared to after it" {
    const gpa = testing.allocator;
    const app = try makeApp(gpa);
    defer app.destroy();
    var bar: Bar = .{};
    const win = app.newWindow(.{
        .title = "opacity round trip",
        .width = 300,
        .height = 200,
        .visible = false,
        .title_bar = .hidden,
        .backdrop = .mica,
        .content = .{ .view = .init(&bar, Bar.view) },
    }) catch return error.SkipZigTest;
    defer win.destroyNow();
    if (!win.backdrop.isMaterial()) return error.SkipZigTest;
    const s = win.surface orelse return error.SkipZigTest;
    const gpu = @import("surface_gpu.zig");

    // A composition chain carries alpha, so the clear colour is the only thing
    // an opacity can mean on such a window: `SetLayeredWindowAttributes` does
    // not reach a chain. This asserts the colour the frame is really cleared
    // to, which is the part the bug was in — asserting `win.opacity` proves
    // nothing, because `setOpacity` writes that field before it branches.
    win.setOpacity(0.5);
    loop.runFor(0.02);

    // With the material on the frame is cleared to nothing, or the clear
    // would cover the very material it exists to show.
    try testing.expectEqual(@as(f32, 0), gpu.clearColour(s).a);

    win.setBackdrop(.none, .{});
    loop.runFor(0.02);

    // Without it, the frame is cleared to the theme's background at the
    // opacity the window was told to have — which is the round trip the review
    // asked for: set during a material, honoured once it is gone.
    try testing.expect(!win.backdrop.isMaterial());
    const clear = gpu.clearColour(s);
    try testing.expectApproxEqAbs(@as(f32, 0.5), clear.a, 0.01);
    // Premultiplied, like the chain it is written into: every channel is scaled
    // by the alpha. A channel greater than the alpha would make source-over add
    // instead of blend — `DXGI_ALPHA_MODE_PREMULTIPLIED`'s documented rule — and
    // a half-opaque window would come out bright instead of faded.
    try testing.expectApproxEqAbs(s.ctx.theme.background.r * 0.5, clear.r, 0.001);
    try testing.expect(clear.r <= clear.a + 0.001);
    try testing.expect(clear.g <= clear.a + 0.001);
    try testing.expect(clear.b <= clear.a + 0.001);
}
