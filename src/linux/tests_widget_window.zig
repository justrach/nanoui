//! Widget-style windows, read back from the X server: the states and the
//! desktop that GTK 4 no longer sets and nanoui adds (GTK 3 sets its own),
//! the Motif hints for no frame, and the input shape that lets clicks
//! through, after a resize and after the window is hidden and shown again.
//! CI runs these under Xvfb, with no window manager: they check what a
//! manager reads as it takes a window on, not what one makes of it. Where a
//! manager does run (`x11.hasWindowManager`), a change while the window is
//! shown goes to it as a client message, and comes back in the property,
//! and the window is hidden only once the manager holds it (`settle`).
//! They need an X display (Wayland, or none, skips them). Where an overlay
//! is on the screen: `tests_widget_place.zig`.

const std = @import("std");
const testing = std.testing;
const ui = @import("../ui/ui.zig");
const gtk = @import("gtk.zig");
const x11 = @import("x11.zig");
const Window = @import("window.zig").Window;
const makeApp = @import("tests_window.zig").makeApp;

pub const Page = struct {
    pub fn view(_: *Page, c: *ui.Context) void {
        ui.text(c, "widget", .{});
    }
};

/// libXext's Shape calls, to read the input shape the server holds.
const Shape = struct {
    XShapeGetRectangles: *const fn (dpy: *anyopaque, w: c_ulong, kind: c_int, count: *c_int, ordering: *c_int) callconv(.c) ?*anyopaque,
    XFree: *const fn (data: ?*anyopaque) callconv(.c) c_int,
};
const shape_input = 2;

fn shapeApi() !Shape {
    var api: Shape = undefined;
    const ext = std.c.dlopen("libXext.so.6", .{ .LAZY = true }) orelse return error.SkipZigTest;
    const x = std.c.dlopen("libX11.so.6", .{ .LAZY = true }) orelse return error.SkipZigTest;
    api.XShapeGetRectangles = @ptrCast(@alignCast(std.c.dlsym(ext, "XShapeGetRectangles") orelse return error.SkipZigTest));
    api.XFree = @ptrCast(@alignCast(std.c.dlsym(x, "XFree") orelse return error.SkipZigTest));
    return api;
}

/// How many rectangles take input: none lets every click through; an
/// unshaped window has one, itself.
fn inputRects(h: x11.Handle) !c_int {
    const api = try shapeApi();
    var n: c_int = -1;
    var ordering: c_int = 0;
    const rects = api.XShapeGetRectangles(h.dpy, h.xid, shape_input, &n, &ordering);
    _ = api.XFree(rects);
    return n;
}

pub fn pump() void {
    var spins: usize = 0;
    while (spins < 200 and gtk.api.g_main_context_iteration(null, 0) != 0) : (spins += 1) {}
}

pub fn handleOf(w: *Window) !x11.Handle {
    pump();
    return x11.handle(w.gtkwindow.?) orelse error.SkipZigTest;
}

fn hasState(h: x11.Handle, name: [*:0]const u8) bool {
    var buf: [32]x11.Atom = undefined;
    const atoms = h.readAtoms("_NET_WM_STATE", &buf);
    return std.mem.indexOfScalar(x11.Atom, atoms, h.atom(name)) != null;
}

/// The window's `i`th type, the one it wants most first; none where GTK
/// wrote none.
fn typeAt(h: x11.Handle, i: usize) ?x11.Atom {
    var buf: [8]x11.Atom = undefined;
    const types = h.readAtoms("_NET_WM_WINDOW_TYPE", &buf);
    return if (types.len <= i) null else types[i];
}

fn firstType(h: x11.Handle) ?x11.Atom {
    return typeAt(h, 0);
}

fn desktop(h: x11.Handle) ?u64 {
    var buf: [1]u64 = undefined;
    const got = h.readCardinals("_NET_WM_DESKTOP", x11.xa_cardinal, &buf) orelse return null;
    return if (got.len == 1) got[0] else null;
}

/// A window manager's answer comes as a property change: wait for it.
fn waitState(h: x11.Handle, name: [*:0]const u8, want: bool) bool {
    var spins: usize = 0;
    while (spins < 200) : (spins += 1) {
        if (hasState(h, name) == want) return true;
        _ = gtk.api.g_main_context_iteration(null, 0);
        std.Io.sleep(testing.io, .fromMilliseconds(10), .awake) catch {};
    }
    return false;
}

/// The root's `_NET_SUPPORTED` lists `name`: a manager that holds the
/// window rewrites `_NET_WM_STATE` with only the states it has.
fn supported(h: x11.Handle, name: [*:0]const u8) bool {
    var buf: [256]x11.Atom = undefined;
    return std.mem.indexOfScalar(x11.Atom, x11.rootOf(h).readAtoms("_NET_SUPPORTED", &buf), h.atom(name)) != null;
}

/// The window's state has `name` (or lacks it): at once with no window
/// manager; with one, once it has taken the window on, and only where it
/// has that state at all.
fn expectState(h: x11.Handle, name: [*:0]const u8, want: bool) !void {
    if (!x11.hasWindowManager(h)) return testing.expectEqual(want, hasState(h, name));
    if (!supported(h, name)) return;
    try testing.expect(waitState(h, name, want));
}

/// With a window manager, until it holds the window (its `WM_STATE` says
/// shown): a window is hidden after it has settled, as an app's would be.
fn settle(h: x11.Handle) void {
    if (!x11.hasWindowManager(h)) return;
    var spins: usize = 0;
    while (spins < 200) : (spins += 1) {
        var buf: [2]u64 = undefined;
        if (h.readCardinals("WM_STATE", h.atom("WM_STATE"), &buf)) |got| if (got.len >= 1 and got[0] == 1) return;
        _ = gtk.api.g_main_context_iteration(null, 0);
        std.Io.sleep(testing.io, .fromMilliseconds(10), .awake) catch {};
    }
}

/// On every desktop, or not, as nanoui (GTK 4) or GTK 3 wrote it. A
/// manager that holds the window owns `_NET_WM_DESKTOP` and writes what it
/// keeps there (Awesome: its tag, for a window made sticky by its state),
/// so with one only the sticky state says.
fn expectAllDesktops(h: x11.Handle, want: bool) !void {
    if (x11.hasWindowManager(h)) return;
    try testing.expectEqual(want, desktop(h) == 0xFFFFFFFF);
}

test "an overlay is above, on every desktop, out of the taskbar, unframed and lets clicks through" {
    if (!gtk.ready() or !x11.isX11()) return error.SkipZigTest;
    const app = try makeApp(testing.allocator);
    defer app.destroy();
    var p: Page = .{};
    const w = try app.newWindow(.{ .title = "overlay", .width = 240, .height = 120, .visible = false, .decorations = false, .always_on_top = true, .all_spaces = true, .skip_taskbar = true, .ignores_mouse = true, .resizable = false, .content = .{ .view = .init(&p, Page.view) } });
    // On X11 it is a window, never a layer surface.
    try testing.expect(!w.widget.layer);
    w.show();
    const h = try handleOf(w);
    for ([_][*:0]const u8{ "_NET_WM_STATE_ABOVE", "_NET_WM_STATE_STICKY", "_NET_WM_STATE_SKIP_TASKBAR", "_NET_WM_STATE_SKIP_PAGER" }) |name| {
        try expectState(h, name, true);
    }
    try expectAllDesktops(h, true);
    // Each listed once, though GTK and nanoui both may have written it.
    var buf: [32]x11.Atom = undefined;
    const atoms = h.readAtoms("_NET_WM_STATE", &buf);
    for (atoms, 0..) |a, i| try testing.expect(std.mem.indexOfScalar(x11.Atom, atoms[i + 1 ..], a) == null);
    // _MOTIF_WM_HINTS: flags, functions, decorations: the decorations given, and none.
    var motif: [5]u64 = undefined;
    const hints = h.readCardinals("_MOTIF_WM_HINTS", h.atom("_MOTIF_WM_HINTS"), &motif) orelse return error.TestExpectedMotifHints;
    try testing.expect(hints.len >= 3 and hints[0] & 2 != 0 and hints[2] == 0);
    try testing.expectEqual(@as(c_int, 0), try inputRects(h));

    // Resized and laid out again, then hidden and shown: still all of it.
    w.setSize(300, 140);
    pump();
    try testing.expectEqual(@as(c_int, 0), try inputRects(h));
    settle(h);
    w.hide();
    pump();
    w.show();
    pump();
    try expectState(h, "_NET_WM_STATE_ABOVE", true);
    try expectState(h, "_NET_WM_STATE_STICKY", true);
    try expectAllDesktops(h, true);
    try testing.expectEqual(@as(c_int, 0), try inputRects(h));
}

test "an unframed window above others and out of the taskbar is a utility window, which tilers float" {
    if (!gtk.ready() or !x11.isX11() or x11.managerStacks()) return error.SkipZigTest;
    const app = try makeApp(testing.allocator);
    defer app.destroy();
    var p: Page = .{};
    const w = try app.newWindow(.{ .title = "utility", .width = 200, .height = 100, .visible = false, .decorations = false, .always_on_top = true, .skip_taskbar = true, .content = .{ .view = .init(&p, Page.view) } });
    w.show();
    const h = try handleOf(w);
    const wanted = h.atom("_NET_WM_WINDOW_TYPE_UTILITY");
    try testing.expectEqual(wanted, firstType(h));
    // A dialog too, which is what bspwm floats. Under GTK 3 it floats the
    // window as it is, and would center a dialog whatever its place.
    if (gtk.v4) try testing.expectEqual(h.atom("_NET_WM_WINDOW_TYPE_DIALOG"), typeAt(h, 1));
    // A manager reads it each time it takes the window on.
    settle(h);
    w.hide();
    pump();
    w.show();
    pump();
    try testing.expectEqual(wanted, firstType(h));

    // Managers leave a utility window out of the task list: one that didn't
    // ask for that stays an ordinary window.
    const listed = try app.newWindow(.{ .title = "listed", .width = 200, .height = 100, .visible = false, .decorations = false, .always_on_top = true, .content = .{ .view = .init(&p, Page.view) } });
    listed.show();
    const l = try handleOf(listed);
    try testing.expect(firstType(l) != l.atom("_NET_WM_WINDOW_TYPE_UTILITY"));
}

test "kept above before it is first shown, an overlay is a utility window; no longer, an ordinary one" {
    if (!gtk.ready() or !x11.isX11() or x11.managerStacks()) return error.SkipZigTest;
    const app = try makeApp(testing.allocator);
    defer app.destroy();
    var p: Page = .{};
    const w = try app.newWindow(.{ .title = "later", .width = 200, .height = 100, .visible = false, .decorations = false, .skip_taskbar = true, .content = .{ .view = .init(&p, Page.view) } });
    w.setAlwaysOnTop(true);
    w.show();
    const h = try handleOf(w);
    try testing.expectEqual(h.atom("_NET_WM_WINDOW_TYPE_UTILITY"), firstType(h));
    settle(h);
    // Lowered while it is shown: a manager reads the kind as it next shows it.
    w.setAlwaysOnTop(false);
    w.hide();
    pump();
    w.show();
    pump();
    try testing.expectEqual(h.atom("_NET_WM_WINDOW_TYPE_NORMAL"), firstType(h));
    // And while it is hidden.
    settle(h);
    w.hide();
    pump();
    w.setAlwaysOnTop(true);
    w.show();
    pump();
    try testing.expectEqual(h.atom("_NET_WM_WINDOW_TYPE_UTILITY"), firstType(h));
}

test "under a manager that stacks windows an overlay stays an ordinary window, which may be full screen" {
    if (!gtk.ready() or !x11.isX11()) return error.SkipZigTest;
    const top = x11.root() orelse return error.SkipZigTest;
    if (x11.hasWindowManager(top)) return error.SkipZigTest;
    const lib = std.c.dlopen("libX11.so.6", .{ .LAZY = true }) orelse return error.SkipZigTest;
    const change: *const fn (dpy: *anyopaque, w: c_ulong, property: c_ulong, kind: c_ulong, format: c_int, mode: c_int, data: *const anyopaque, n: c_int) callconv(.c) c_int = @ptrCast(@alignCast(std.c.dlsym(lib, "XChangeProperty").?));
    const remove: *const fn (dpy: *anyopaque, w: c_ulong, property: c_ulong) callconv(.c) c_int = @ptrCast(@alignCast(std.c.dlsym(lib, "XDeleteProperty").?));
    const create: *const fn (dpy: *anyopaque, parent: c_ulong, x: c_int, y: c_int, w: c_uint, h: c_uint, border: c_uint, border_pixel: c_ulong, background: c_ulong) callconv(.c) c_ulong = @ptrCast(@alignCast(std.c.dlsym(lib, "XCreateSimpleWindow").?));
    const destroy: *const fn (dpy: *anyopaque, w: c_ulong) callconv(.c) c_int = @ptrCast(@alignCast(std.c.dlsym(lib, "XDestroyWindow").?));

    // As a manager says it is there, and what it is called.
    const says = create(top.dpy, top.xid, 0, 0, 1, 1, 0, 0, 0);
    defer _ = destroy(top.dpy, says);
    const check = top.atom("_NET_SUPPORTING_WM_CHECK");
    const id = [1]c_ulong{says};
    for ([_]c_ulong{ top.xid, says }) |w| _ = change(top.dpy, w, check, x11.xa_window, 32, 0, &id, 1);
    defer _ = remove(top.dpy, top.xid, check);
    const app = try makeApp(testing.allocator);
    defer app.destroy();
    var p: Page = .{};
    // `wmname compiz`: a tiler's own window is no longer named.
    const root_id = [1]c_ulong{top.xid};
    _ = change(top.dpy, top.xid, top.atom("_NET_WM_NAME"), top.atom("UTF8_STRING"), 8, 0, "compiz", 6);
    defer _ = remove(top.dpy, top.xid, top.atom("_NET_WM_NAME"));
    _ = change(top.dpy, top.xid, check, x11.xa_window, 32, 0, &root_id, 1);
    try testing.expect(!x11.managerStacks());
    _ = change(top.dpy, top.xid, check, x11.xa_window, 32, 0, &id, 1);
    for ([_][]const u8{ "Mutter", "i3" }, [_]bool{ true, false }) |name, stacks| {
        _ = change(top.dpy, says, top.atom("_NET_WM_NAME"), top.atom("UTF8_STRING"), 8, 0, name.ptr, @intCast(name.len));
        try testing.expectEqual(stacks, x11.managerStacks());
        const w = try app.newWindow(.{ .title = "overlay", .width = 200, .height = 100, .visible = false, .decorations = false, .always_on_top = true, .skip_taskbar = true, .content = .{ .view = .init(&p, Page.view) } });
        w.show();
        const h = try handleOf(w);
        try testing.expectEqual(!stacks, firstType(h) == h.atom("_NET_WM_WINDOW_TYPE_UTILITY"));
    }
}

test "clicks reach the window again, and leave it again, at run time" {
    if (!gtk.ready() or !x11.isX11()) return error.SkipZigTest;
    const app = try makeApp(testing.allocator);
    defer app.destroy();
    var p: Page = .{};
    const w = try app.newWindow(.{ .title = "feed", .width = 200, .height = 100, .visible = false, .decorations = false, .ignores_mouse = true, .content = .{ .view = .init(&p, Page.view) } });
    w.show();
    const h = try handleOf(w);
    try testing.expectEqual(@as(c_int, 0), try inputRects(h));
    w.setIgnoresMouse(false);
    pump();
    try testing.expectEqual(@as(c_int, 1), try inputRects(h));
    w.setIgnoresMouse(true);
    pump();
    try testing.expectEqual(@as(c_int, 0), try inputRects(h));

    // An ordinary window made click-through later, while hidden.
    const later = try app.newWindow(.{ .title = "later", .width = 200, .height = 100, .visible = false, .content = .{ .view = .init(&p, Page.view) } });
    later.setIgnoresMouse(true);
    later.show();
    try testing.expectEqual(@as(c_int, 0), try inputRects(try handleOf(later)));
}

test "always_on_top follows setAlwaysOnTop, shown or hidden" {
    if (!gtk.ready() or !x11.isX11()) return error.SkipZigTest;
    const app = try makeApp(testing.allocator);
    defer app.destroy();
    var p: Page = .{};
    const w = try app.newWindow(.{ .title = "top", .width = 200, .height = 100, .visible = false, .always_on_top = true, .content = .{ .view = .init(&p, Page.view) } });
    w.show();
    const h = try handleOf(w);
    try expectState(h, "_NET_WM_STATE_ABOVE", true);
    // Not on every desktop: only what was asked.
    try expectState(h, "_NET_WM_STATE_STICKY", false);
    try expectAllDesktops(h, false);

    // Shown, the change goes to the window manager, which writes the
    // property; with none (Xvfb) nothing answers, so only where one runs.
    if (x11.hasWindowManager(h)) {
        w.setAlwaysOnTop(false);
        try testing.expect(waitState(h, "_NET_WM_STATE_ABOVE", false));
        w.setAlwaysOnTop(true);
        try testing.expect(waitState(h, "_NET_WM_STATE_ABOVE", true));
    }
    // Hidden, the change is kept for the next time it is shown.
    settle(h);
    w.hide();
    pump();
    w.setAlwaysOnTop(false);
    w.show();
    pump();
    try expectState(h, "_NET_WM_STATE_ABOVE", false);
    settle(h);
    w.hide();
    pump();
    w.setAlwaysOnTop(true);
    w.show();
    pump();
    try expectState(h, "_NET_WM_STATE_ABOVE", true);
}

test "an ordinary window is left as it was" {
    if (!gtk.ready() or !x11.isX11()) return error.SkipZigTest;
    const app = try makeApp(testing.allocator);
    defer app.destroy();
    var p: Page = .{};
    const w = try app.newWindow(.{ .title = "plain", .width = 200, .height = 100, .visible = false, .content = .{ .view = .init(&p, Page.view) } });
    w.show();
    const h = try handleOf(w);
    // Nothing of nanoui's follows it.
    try testing.expect(!w.widget.hooked and !w.widget.layer);
    for ([_][*:0]const u8{ "_NET_WM_STATE_ABOVE", "_NET_WM_STATE_STICKY", "_NET_WM_STATE_SKIP_TASKBAR", "_NET_WM_STATE_SKIP_PAGER" }) |name| {
        try expectState(h, name, false);
    }
    try expectAllDesktops(h, false);
    try testing.expectEqual(@as(c_int, 1), try inputRects(h));
}

test "GDK's error traps and the global shortcuts' handler leave each other's errors alone" {
    if (!gtk.ready() or !x11.isX11()) return error.SkipZigTest;
    const app = try makeApp(testing.allocator);
    defer app.destroy();
    var p: Page = .{};
    const w = try app.newWindow(.{ .title = "traps", .width = 200, .height = 100, .visible = false, .always_on_top = true, .content = .{ .view = .init(&p, Page.view) } });
    w.show();
    const h = try handleOf(w);
    const nop = struct {
        fn f(_: ?*anyopaque) void {}
    }.f;
    const Shortcut = @import("../ui/input.zig").Shortcut;
    // Our connection is open, and its Xlib handler on top of GDK's.
    const chord: Shortcut = .{ .key = Shortcut.f(9), .ctrl = true, .alt = true, .shift = true };
    const reg = &app.global_shortcuts;
    _ = reg.register(testing.allocator, .x11, chord, .{ .func = nop }) catch |e| switch (e) {
        error.GlobalShortcutsUnsupported => return error.SkipZigTest,
        else => return e,
    };
    defer reg.deinit(testing.allocator);
    // A grab that fails on our connection is ours: GDK is not told, or it would abort.
    try testing.expectError(error.ShortcutUnavailable, reg.register(testing.allocator, .x11, chord, .{ .func = nop }));
    _ = h.atom("_NET_WM_STATE");
    // A request GDK trapped, for a window that is gone, fails on GDK's
    // connection and is ignored there, though our handler is on top.
    const gone: x11.Handle = .{ .display = h.display, .dpy = h.dpy, .xid = 0x7ffffff0 };
    gone.requestAllDesktops();
    gone.setAllDesktops();
    _ = h.atom("_NET_WM_STATE");
    pump();
    // Still standing, and the window is still ours.
    try expectState(h, "_NET_WM_STATE_ABOVE", true);
}
