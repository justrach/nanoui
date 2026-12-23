//! Where an overlay is on the screen, read back from the X server: at its
//! `x` and `y`, where the app or the user moved it, and there again once it
//! has been hidden, whatever a window manager did in between. CI has no
//! manager, so the tests play one: they write `WM_STATE` as it does when it
//! takes a window on (`takeOn`) and put the window in a frame. With a real
//! one running most of them skip.

const std = @import("std");
const testing = std.testing;
const gtk = @import("gtk.zig");
const x11 = @import("x11.zig");
const Window = @import("window.zig").Window;
const App = @import("app.zig").App;
const makeApp = @import("tests_window.zig").makeApp;
const shared = @import("tests_widget_window.zig");
const Page = shared.Page;
const pump = shared.pump;
const handleOf = shared.handleOf;

/// libX11's calls a manager makes.
const Lib = struct {
    XChangeProperty: *const fn (dpy: *anyopaque, w: c_ulong, property: c_ulong, kind: c_ulong, format: c_int, mode: c_int, data: *const [2]c_ulong, n: c_int) callconv(.c) c_int,
    XCreateSimpleWindow: *const fn (dpy: *anyopaque, parent: c_ulong, x: c_int, y: c_int, w: c_uint, h: c_uint, border: c_uint, border_pixel: c_ulong, background: c_ulong) callconv(.c) c_ulong,
    XReparentWindow: *const fn (dpy: *anyopaque, w: c_ulong, parent: c_ulong, x: c_int, y: c_int) callconv(.c) c_int,
    XSetWindowBorderWidth: *const fn (dpy: *anyopaque, w: c_ulong, width: c_uint) callconv(.c) c_int,
    XMoveWindow: *const fn (dpy: *anyopaque, w: c_ulong, x: c_int, y: c_int) callconv(.c) c_int,
    XMapWindow: *const fn (dpy: *anyopaque, w: c_ulong) callconv(.c) c_int,
    XDestroyWindow: *const fn (dpy: *anyopaque, w: c_ulong) callconv(.c) c_int,
    XOpenDisplay: *const fn (name: ?[*:0]const u8) callconv(.c) ?*anyopaque,
    XCloseDisplay: *const fn (dpy: *anyopaque) callconv(.c) c_int,
    XSelectInput: *const fn (dpy: *anyopaque, w: c_ulong, mask: c_long) callconv(.c) c_int,
    XSync: *const fn (dpy: *anyopaque, discard: c_int) callconv(.c) c_int,
    XCheckTypedEvent: *const fn (dpy: *anyopaque, kind: c_int, event: *[24]c_long) callconv(.c) c_int,

    fn load() !Lib {
        const lib = std.c.dlopen("libX11.so.6", .{ .LAZY = true }) orelse return error.SkipZigTest;
        var out: Lib = undefined;
        inline for (@typeInfo(Lib).@"struct".field_names) |name| {
            @field(out, name) = @ptrCast(@alignCast(std.c.dlsym(lib, name) orelse return error.SkipZigTest));
        }
        return out;
    }
};

/// The manager says it holds the window (`WM_STATE`, NormalState), as it
/// takes it on and each time it shows it again; GTK hears it.
fn takeOn(h: x11.Handle) !void {
    try setState(h, 1);
}

fn setState(h: x11.Handle, state: c_ulong) !void {
    const lib = try Lib.load();
    const wm_state = h.atom("WM_STATE");
    _ = lib.XChangeProperty(h.dpy, h.xid, wm_state, wm_state, 32, 0, &.{ state, 0 }, 2);
    try heard(h);
}

/// Read back, so the server has said what was asked of it; then its events
/// are handled. `pump` alone may be too early for them.
fn heard(h: x11.Handle) !void {
    _ = try corner(h);
    pump();
}

fn corner(h: x11.Handle) ![2]c_int {
    const c = h.corners() orelse return error.TestExpectedCorner;
    return c.outer;
}

/// The user takes the window somewhere, which is never as soon as the app's
/// own last move (`Place.keep`): that is long over by then.
fn drag(w: *Window, h: x11.Handle, x: c_int, y: c_int) !void {
    if (w.widget.place.sent) |*sent| sent.at -= 1;
    h.move(x, y);
    try heard(h);
}

fn at(w: *Window) [2]f64 {
    const f = w.frame();
    return .{ f.x, f.y };
}

/// An app with one overlay, for a test that plays the manager.
const Overlay = struct {
    app: *App,
    page: Page = .{},
    w: *Window = undefined,

    const Options = struct { x: ?f64 = null, y: ?f64 = null, above: bool = true, skip: bool = true, visible: bool = false };

    fn init(o: *Overlay, options: Options) !void {
        if (!gtk.ready() or !x11.isX11()) return error.SkipZigTest;
        o.* = .{ .app = try makeApp(testing.allocator) };
        errdefer o.app.destroy();
        const top = x11.root() orelse return error.SkipZigTest;
        if (x11.hasWindowManager(top)) return error.SkipZigTest;
        o.w = try o.app.newWindow(.{
            .title = "overlay",
            .width = 200,
            .height = 100,
            .x = options.x,
            .y = options.y,
            .visible = options.visible,
            .decorations = false,
            .always_on_top = options.above,
            .skip_taskbar = options.skip,
            .content = .{ .view = .init(&o.page, Page.view) },
        });
    }

    fn again(o: *Overlay) void {
        o.w.hide();
        pump();
        o.w.show();
        pump();
    }
};

test "an overlay opens at its x and y, and setPosition moves it" {
    var o: Overlay = undefined;
    try o.init(.{ .x = 40, .y = 60 });
    defer o.app.destroy();
    o.w.show();
    // Before any manager has it, as well as after.
    try testing.expectEqual([2]f64{ 40, 60 }, at(o.w));
    const h = try handleOf(o.w);
    try testing.expectEqual([2]c_int{ 40, 60 }, try corner(h));
    o.w.setPosition(90, 30);
    pump();
    try testing.expectEqual([2]c_int{ 90, 30 }, try corner(h));
    // An app that saves where its window is, and opens it there again.
    try testing.expectEqual([2]f64{ 90, 30 }, at(o.w));
}

test "an overlay the user has moved stays there, also when it is shown again" {
    var o: Overlay = undefined;
    try o.init(.{ .x = 40, .y = 60 });
    defer o.app.destroy();
    o.w.show();
    const h = try handleOf(o.w);
    // The manager puts it elsewhere as it takes it on: it is moved back.
    h.move(520, 350);
    try takeOn(h);
    if (gtk.v4) try testing.expectEqual([2]c_int{ 40, 60 }, try corner(h));
    o.w.setPosition(90, 30);
    try takeOn(h);
    try testing.expectEqual([2]c_int{ 90, 30 }, try corner(h));
    // The user drags it, and comes back to its desktop.
    try drag(o.w, h, 300, 200);
    try takeOn(h);
    try testing.expectEqual([2]c_int{ 300, 200 }, try corner(h));
    o.w.hide();
    pump();
    // GTK 3 reports a hidden window's place its own way.
    if (gtk.v4) try testing.expectEqual([2]f64{ 300, 200 }, at(o.w));
    o.w.show();
    pump();
    try testing.expectEqual([2]c_int{ 300, 200 }, try corner(h));
}

test "an overlay hidden before a manager has placed it opens where it was asked to" {
    if (!gtk.v4) return error.SkipZigTest;
    var o: Overlay = undefined;
    try o.init(.{ .x = 40, .y = 60 });
    defer o.app.destroy();
    o.w.show();
    const h = try handleOf(o.w);
    // The manager has put it somewhere and not yet said that it holds it.
    h.move(0, 0);
    o.again();
    try testing.expectEqual([2]c_int{ 40, 60 }, try corner(h));
    // Slow about that hide, it lets go of the window and takes it on again.
    try takeOn(h);
    try setState(h, 0);
    h.move(520, 350);
    try takeOn(h);
    try testing.expectEqual([2]c_int{ 40, 60 }, try corner(h));
}

test "a manager that says at each request that it holds the overlay is not asked for ever" {
    var o: Overlay = undefined;
    try o.init(.{ .x = 40, .y = 60 });
    defer o.app.destroy();
    const lib = try Lib.load();
    o.w.show();
    const h = try handleOf(o.w);
    // A second connection, which hears what a manager hears: requests are
    // sent to the root.
    const dpy = lib.XOpenDisplay(null) orelse return error.SkipZigTest;
    defer _ = lib.XCloseDisplay(dpy);
    const substructure_notify = 1 << 19;
    _ = lib.XSelectInput(dpy, x11.rootOf(h).xid, substructure_notify);
    _ = lib.XSync(dpy, 0);
    const client_message = 33;
    var event: [24]c_long = undefined;
    var counts: [2]usize = .{ 0, 0 };
    for (&counts) |*count| {
        for (0..10) |_| try takeOn(h);
        _ = lib.XSync(dpy, 0);
        while (lib.XCheckTypedEvent(dpy, client_message, &event) != 0) count.* += 1;
    }
    try testing.expect(counts[0] > 0);
    try testing.expectEqual(0, counts[1]);
    // Let go of and taken on again, it is asked anew.
    try setState(h, 0);
    try takeOn(h);
    _ = lib.XSync(dpy, 0);
    try testing.expect(lib.XCheckTypedEvent(dpy, client_message, &event) != 0);
}

test "taken on while it is hidden again, and shown at once, an overlay stays where the user puts it" {
    if (!gtk.v4) return error.SkipZigTest;
    var o: Overlay = undefined;
    try o.init(.{ .x = 40, .y = 60 });
    defer o.app.destroy();
    o.w.show();
    const h = try handleOf(o.w);
    o.w.hide();
    // Late, about the show before: a manager that holds a window already
    // (Mutter) doesn't say so again when it is mapped.
    try takeOn(h);
    o.w.show();
    pump();
    try testing.expectEqual([2]c_int{ 40, 60 }, try corner(h));
    try heard(h);
    try drag(o.w, h, 300, 200);
    try testing.expectEqual([2]f64{ 300, 200 }, at(o.w));
    o.again();
    try testing.expectEqual([2]c_int{ 300, 200 }, try corner(h));
}

test "dragged back to where it was moved from, an overlay stays there" {
    if (!gtk.v4) return error.SkipZigTest;
    var o: Overlay = undefined;
    try o.init(.{ .x = 40, .y = 60 });
    defer o.app.destroy();
    o.w.show();
    const h = try handleOf(o.w);
    try takeOn(h);
    o.w.setPosition(300, 200);
    try heard(h);
    // By the user, to the very place: not a move still to be made.
    try drag(o.w, h, 40, 60);
    o.again();
    try testing.expectEqual([2]c_int{ 40, 60 }, try corner(h));
    try testing.expectEqual([2]f64{ 40, 60 }, at(o.w));
}

test "out of view in its manager's frame, an overlay is where the user put it" {
    if (!gtk.v4) return error.SkipZigTest;
    var o: Overlay = undefined;
    try o.init(.{ .x = 40, .y = 60 });
    defer o.app.destroy();
    const lib = try Lib.load();
    o.w.show();
    const h = try handleOf(o.w);
    const frame = lib.XCreateSimpleWindow(h.dpy, x11.rootOf(h).xid, 40, 60, 200, 100, 0, 0, 0);
    _ = lib.XReparentWindow(h.dpy, h.xid, frame, 0, 0);
    _ = lib.XMapWindow(h.dpy, frame);
    try takeOn(h);
    _ = lib.XMoveWindow(h.dpy, h.xid, 0, 0);
    _ = lib.XMoveWindow(h.dpy, frame, 300, 200);
    // Another desktop, or another window's full screen: i3 says Withdrawn,
    // as for a window it lets go of, and keeps this one.
    try setState(h, 0);
    try testing.expectEqual([2]f64{ 300, 200 }, at(o.w));
    try takeOn(h);
    try testing.expectEqual([2]c_int{ 300, 200 }, try corner(h));
    // Back on the screen itself, before its frame goes with everything in it.
    _ = lib.XReparentWindow(h.dpy, h.xid, x11.rootOf(h).xid, 300, 200);
    _ = lib.XDestroyWindow(h.dpy, frame);
}

test "an overlay in a manager's frame doesn't creep by it" {
    if (!gtk.v4) return error.SkipZigTest;
    var o: Overlay = undefined;
    try o.init(.{ .x = 40, .y = 60 });
    defer o.app.destroy();
    const lib = try Lib.load();
    o.w.show();
    const h = try handleOf(o.w);
    const top = x11.rootOf(h);
    for (0..2) |_| {
        // A frame with a border and a title bar, where the window was.
        const frame = lib.XCreateSimpleWindow(h.dpy, top.xid, 40, 60, 200, 125, 4, 0, 0);
        _ = lib.XReparentWindow(h.dpy, h.xid, frame, 0, 25);
        _ = lib.XMapWindow(h.dpy, frame);
        try takeOn(h);
        _ = lib.XMoveWindow(h.dpy, frame, 40, 60);
        // As `move` had put the window itself, not the frame.
        _ = lib.XMoveWindow(h.dpy, h.xid, 0, 25);
        try testing.expectEqual([2]c_int{ 40, 60 }, try corner(h));
        try testing.expectEqual([2]f64{ 40, 60 }, at(o.w));
        o.w.hide();
        pump();
        // Let go of, it is the screen's again.
        _ = lib.XReparentWindow(h.dpy, h.xid, top.xid, 44, 89);
        _ = lib.XDestroyWindow(h.dpy, frame);
        try setState(h, 0);
        o.w.show();
        pump();
        try testing.expectEqual([2]c_int{ 40, 60 }, try corner(h));
    }
    // A border on the window itself, as bspwm draws it.
    _ = lib.XSetWindowBorderWidth(h.dpy, h.xid, 3);
    try takeOn(h);
    for (0..2) |_| o.again();
    try testing.expectEqual([2]c_int{ 40, 60 }, try corner(h));
}

test "a window made an overlay at run time is placed, and stays where the user puts it" {
    if (!gtk.v4) return error.SkipZigTest;
    var o: Overlay = undefined;
    // Asked for before it is shown, x and y count as they do for an option.
    try o.init(.{ .x = 40, .y = 60, .above = false, .skip = false });
    o.w.setAlwaysOnTop(true);
    try testing.expectEqual([2]f64{ 40, 60 }, at(o.w));
    o.w.show();
    try testing.expectEqual([2]c_int{ 40, 60 }, try corner(try handleOf(o.w)));
    o.app.destroy();

    // Pinned while a manager holds it already.
    try o.init(.{ .above = false, .skip = false });
    defer o.app.destroy();
    o.w.show();
    const h = try handleOf(o.w);
    try takeOn(h);
    h.move(10, 20);
    o.w.setAlwaysOnTop(true);
    pump();
    try testing.expectEqual([2]c_int{ 10, 20 }, try corner(h));
    o.w.setPosition(90, 30);
    pump();
    try testing.expectEqual([2]c_int{ 90, 30 }, try corner(h));
    try drag(o.w, h, 300, 200);
    try takeOn(h);
    try testing.expectEqual([2]c_int{ 300, 200 }, try corner(h));
}

test "moved twice and hidden at once, an overlay opens where it was sent last" {
    if (!gtk.v4) return error.SkipZigTest;
    var o: Overlay = undefined;
    try o.init(.{ .x = 40, .y = 60 });
    defer o.app.destroy();
    o.w.show();
    const h = try handleOf(o.w);
    try takeOn(h);
    o.w.setPosition(100, 100);
    o.w.setPosition(200, 200);
    // The manager has got no further than the first.
    h.move(100, 100);
    try heard(h);
    o.again();
    try testing.expectEqual([2]c_int{ 200, 200 }, try corner(h));
}

test "an overlay with no x and y opens in the middle of the screen, and center puts it there" {
    var o: Overlay = undefined;
    try o.init(.{});
    defer o.app.destroy();
    const before = at(o.w);
    o.w.show();
    const h = try handleOf(o.w);
    const got = try corner(h);
    try testing.expect(got[0] > 0 and got[1] > 0);
    // GTK 3 centers a window only as it is shown.
    if (!gtk.v4) return;
    try testing.expectEqual([2]f64{ @floatFromInt(got[0]), @floatFromInt(got[1]) }, before);
    try takeOn(h);
    o.w.setPosition(5, 5);
    pump();
    o.w.center();
    pump();
    try testing.expectEqual(got, try corner(h));
    // Resized and centered at once: by its new size.
    o.w.setSize(240, 160);
    o.w.center();
    pump();
    try testing.expectEqual([2]c_int{ got[0] - 20, got[1] - 30 }, try corner(h));
}

test "on_close can still ask where the overlay was" {
    if (!gtk.v4) return error.SkipZigTest;
    const Saved = struct {
        var place: [2]f64 = undefined;
        var hooked = true;
        fn save(_: *anyopaque, w: *Window) void {
            place = at(w);
            // Asked too late to matter, and nothing may be left connected to
            // the window, which is freed next.
            w.setAlwaysOnTop(false);
            hooked = w.widget.hooked;
        }
    };
    var o: Overlay = undefined;
    try o.init(.{ .x = 40, .y = 60 });
    defer o.app.destroy();
    o.w.on_close = .{ .ctx = &o, .func = Saved.save };
    o.w.show();
    const h = try handleOf(o.w);
    try takeOn(h);
    try drag(o.w, h, 300, 200);
    o.w.close();
    pump();
    try testing.expectEqual([2]f64{ 300, 200 }, Saved.place);
    try testing.expect(!Saved.hooked);

    // Not for a window nanoui never placed: it doesn't know.
    const plain = try o.app.newWindow(.{ .title = "plain", .width = 200, .height = 100, .x = 40, .y = 60, .decorations = false, .content = .{ .view = .init(&o.page, Page.view) } });
    plain.on_close = .{ .ctx = &o, .func = Saved.save };
    pump();
    plain.close();
    pump();
    try testing.expectEqual([2]f64{ 0, 0 }, Saved.place);
}

test "should_close may close the window itself, asked by the window's close button" {
    if (!gtk.ready()) return error.SkipZigTest;
    // Pages of its own: a window read after it is freed is then a crash.
    const app = try makeApp(std.heap.page_allocator);
    defer app.destroy();
    const Closer = struct {
        closed: u32 = 0,
        fn should(_: *anyopaque, w: *Window) bool {
            // Closing asks this again, and is let through.
            w.should_close = null;
            w.close();
            return true;
        }
        fn onClose(ctx: *anyopaque, _: *Window) void {
            const c: *@This() = @ptrCast(@alignCast(ctx));
            c.closed += 1;
        }
    };
    const lib = std.c.dlopen(if (gtk.v4) "libgtk-4.so.1" else "libgtk-3.so.0", .{ .LAZY = true }) orelse return error.SkipZigTest;
    // As a window manager's close button does: `close-request`, or GTK 3's
    // `delete-event`.
    const closeButton: *const fn (*gtk.Widget) callconv(.c) void = @ptrCast(@alignCast(std.c.dlsym(lib, "gtk_window_close") orelse return error.SkipZigTest));
    var c: Closer = .{};
    var p: Page = .{};
    const w = try app.newWindow(.{ .title = "closer", .width = 200, .height = 100, .should_close = .{ .ctx = &c, .func = Closer.should }, .on_close = .{ .ctx = &c, .func = Closer.onClose }, .content = .{ .view = .init(&p, Page.view) } });
    w.show();
    pump();
    closeButton(w.gtkwindow.?);
    pump();
    try testing.expectEqual(@as(u32, 1), c.closed);
    try testing.expectEqual(@as(usize, 0), app.windows.items.len);
}
