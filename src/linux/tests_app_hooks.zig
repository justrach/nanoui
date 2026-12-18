//! `App.Options`' hooks on Linux: the launch's URLs to `on_open_urls`, and
//! the windows' focus to `on_active`. The windows need a display (CI runs
//! them under Xvfb, with no window manager) and skip without one. Those
//! that need the focus show a window on X11 and skip where none takes it.

const std = @import("std");
const testing = std.testing;
const ui = @import("../ui/ui.zig");
const gtk = @import("gtk.zig");
const App = @import("app.zig").App;
const makeApp = @import("tests_window.zig").makeApp;
const dialog = @import("dialog.zig");
const x11 = @import("x11.zig");

const Page = struct {
    fn view(_: *Page, c: *ui.Context) void {
        ui.text(c, "hooks", .{});
    }
};

test "the launch's URLs reach on_open_urls once, whole" {
    const gpa = testing.allocator;
    const app = try gpa.create(App);
    app.* = .{ .gpa = gpa, .io = testing.io, .options = .{ .quit_on_last_window_closed = false }, .headless = true };
    defer app.destroy();
    const Got = struct {
        var calls: usize = 0;
        var n: usize = 0;
        var first: [64]u8 = undefined;
        var len: usize = 0;
        fn on(_: ?*anyopaque, urls: []const []const u8) void {
            calls += 1;
            n = urls.len;
            len = @min(urls[0].len, first.len);
            @memcpy(first[0..len], urls[0][0..len]);
        }
    };
    app.options.on_open_urls = Got.on;
    app.launch_urls = try @import("../app_hooks.zig").urlArgs(gpa, &.{ "/usr/bin/app", "--nanoui-hidden", "notes.txt", "alchemist://open?project=1", "https://exa\nmple.com" });
    app.deliverLaunchUrls();
    app.deliverLaunchUrls();
    try testing.expectEqual(@as(usize, 1), Got.calls);
    try testing.expectEqual(@as(usize, 1), Got.n);
    try testing.expectEqualStrings("alchemist://open?project=1", Got.first[0..Got.len]);
}

test "launch URLs no hook asks for are freed with the app" {
    const gpa = testing.allocator;
    const app = try gpa.create(App);
    app.* = .{ .gpa = gpa, .io = testing.io, .options = .{}, .headless = true };
    app.launch_urls = try @import("../app_hooks.zig").urlArgs(gpa, &.{ "app", "https://example.com" });
    app.deliverLaunchUrls();
    try testing.expectEqual(@as(usize, 1), app.launch_urls.len);
    app.destroy();
}

const Heard = struct {
    calls: usize = 0,
    last: ?bool = null,
    fn on(ctx: ?*anyopaque, active: bool) void {
        const self: *Heard = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        self.last = active;
    }
};

/// Runs GLib's pending sources until the app's wait for its windows is over.
fn settle(app: *App) void {
    var spins: usize = 0;
    while (app.active_source != 0 and spins < 1000) : (spins += 1) _ = gtk.api.g_main_context_iteration(null, 0);
}

test "is-active from any window asks the windows once, when GLib is idle" {
    const app = try makeApp(testing.allocator);
    defer app.destroy();
    var heard: Heard = .{};
    app.options.ctx = &heard;
    app.options.on_active = Heard.on;
    var p: Page = .{};
    const a = try app.newWindow(.{ .title = "a", .width = 200, .height = 120, .visible = false, .content = .{ .view = .init(&p, Page.view) } });
    const b = try app.newWindow(.{ .title = "b", .width = 200, .height = 120, .visible = false, .content = .{ .view = .init(&p, Page.view) } });
    settle(app);
    // The focus leaving one window and entering the other: one wait.
    gtk.api.g_object_notify(a.gtkwindow.?, "is-active");
    const source = app.active_source;
    try testing.expect(source != 0);
    gtk.api.g_object_notify(b.gtkwindow.?, "is-active");
    try testing.expectEqual(source, app.active_source);
    settle(app);
    try testing.expectEqual(@as(c_uint, 0), app.active_source);
    // Hidden windows have no focus, and the app was not active: nothing changed.
    try testing.expectEqual(@as(usize, 0), heard.calls);

    // As if a window had had it: the app is now not active, said once.
    app.active.now = true;
    gtk.api.g_object_notify(a.gtkwindow.?, "is-active");
    settle(app);
    try testing.expectEqual(@as(usize, 1), heard.calls);
    try testing.expectEqual(@as(?bool, false), heard.last);
    gtk.api.g_object_notify(b.gtkwindow.?, "is-active");
    settle(app);
    try testing.expectEqual(@as(usize, 1), heard.calls);
}

test "a closed window is no longer heard, and its going asks the others" {
    const app = try makeApp(testing.allocator);
    defer app.destroy();
    var heard: Heard = .{};
    app.options.ctx = &heard;
    app.options.on_active = Heard.on;
    var p: Page = .{};
    const a = try app.newWindow(.{ .title = "a", .width = 200, .height = 120, .visible = false, .content = .{ .view = .init(&p, Page.view) } });
    // GTK 4 disposes a window, and says `destroy`, only when its last
    // reference goes: only GTK 3's can be kept past its going.
    const kept: ?*anyopaque = if (gtk.v4) null else gtk.api.g_object_ref(a.gtkwindow.?);
    defer if (kept) |win| gtk.api.g_object_unref(win);
    settle(app);
    app.active.now = true;
    a.destroyNow();
    // The window that went may have had the focus: the app asks, and no
    // window is left to have it.
    var spins: usize = 0;
    while ((app.windows.items.len != 0 or app.active_source != 0) and spins < 1000) : (spins += 1) _ = gtk.api.g_main_context_iteration(null, 0);
    try testing.expectEqual(@as(usize, 0), app.windows.items.len);
    try testing.expectEqual(@as(usize, 1), heard.calls);
    try testing.expectEqual(@as(?bool, false), heard.last);
    // The GtkWindow, kept alive here, no longer reaches the app.
    if (kept) |win| {
        gtk.api.g_object_notify(win, "is-active");
        try testing.expectEqual(@as(c_uint, 0), app.active_source);
    }
}

test "an app destroyed while it waits for its windows leaves no source behind" {
    const gpa = testing.allocator;
    const app = try makeApp(gpa);
    var heard: Heard = .{};
    app.options.ctx = &heard;
    app.options.on_active = Heard.on;
    var p: Page = .{};
    const a = try app.newWindow(.{ .title = "a", .width = 200, .height = 120, .visible = false, .content = .{ .view = .init(&p, Page.view) } });
    settle(app);
    app.active.now = true;
    gtk.api.g_object_notify(a.gtkwindow.?, "is-active");
    const source = app.active_source;
    try testing.expect(source != 0);
    app.destroy();
    try testing.expect(gtk.api.g_main_context_find_source_by_id(null, source) == null);
    _ = gtk.api.g_main_context_iteration(null, 0);
    // Going is not a change the hooks hear.
    try testing.expectEqual(@as(usize, 0), heard.calls);
}

test "without on_active nothing waits on the windows" {
    const app = try makeApp(testing.allocator);
    defer app.destroy();
    var p: Page = .{};
    const a = try app.newWindow(.{ .title = "a", .width = 200, .height = 120, .visible = false, .content = .{ .view = .init(&p, Page.view) } });
    gtk.api.g_object_notify(a.gtkwindow.?, "is-active");
    try testing.expectEqual(@as(c_uint, 0), app.active_source);
}

/// Turns GLib's loop for about `ms` milliseconds, or until `done` says so.
fn pumpUntil(ms: usize, ctx: anytype, comptime done: fn (@TypeOf(ctx)) bool) bool {
    var spins: usize = 0;
    while (spins < ms / 10) : (spins += 1) {
        while (gtk.api.g_main_context_iteration(null, 0) != 0) {}
        if (done(ctx)) return true;
        std.Io.sleep(testing.io, .fromMilliseconds(10), .awake) catch {};
    }
    return done(ctx);
}

fn isActive(win: *gtk.Widget) bool {
    return gtk.api.gtk_window_is_active(win) != 0;
}

/// Shows `win` and gives it the focus; false where none comes (no X11,
/// or a session that keeps it elsewhere).
fn focus(win: *gtk.Widget) bool {
    if (gtk.v4) gtk.api.gtk_widget_set_visible(win, 1) else gtk.v3.gtk_widget_show_all(win);
    gtk.api.gtk_window_present(win);
    return pumpUntil(2000, win, isActive);
}

/// The first of the process's windows other than `except`, active if asked.
fn otherToplevel(except: *gtk.Widget, active: bool) ?*gtk.Widget {
    if (gtk.v4) {
        const list = gtk.v4api.gtk_window_get_toplevels();
        var i: c_uint = 0;
        while (i < gtk.v4api.g_list_model_get_n_items(list)) : (i += 1) {
            const win = gtk.v4api.g_list_model_get_item(list, i) orelse continue;
            gtk.api.g_object_unref(win); // GTK keeps its own reference
            if (win != except and (!active or isActive(win))) return win;
        }
        return null;
    }
    const head = gtk.v3.gtk_window_list_toplevels();
    defer gtk.v3.g_list_free(head);
    var node = head;
    while (node) |n| : (node = n.next) {
        const win = n.data orelse continue;
        if (win != except and (!active or isActive(win))) return win;
    }
    return null;
}

/// Answers the message box from inside its wait, as a person would: once
/// it has the focus, the focus goes back to the app's window, then the
/// box is answered, so its going leaves the focus where it was.
const Responder = struct {
    owner: *gtk.Widget,
    heard: *Heard,
    ticks: usize = 0,
    box: ?*gtk.Widget = null,
    box_focused: bool = false,
    calls_while_up: ?usize = null,

    fn tick(data: ?*anyopaque) callconv(.c) c_int {
        const r: *Responder = @ptrCast(@alignCast(data));
        r.ticks += 1;
        if (r.box == null) {
            if (otherToplevel(r.owner, true)) |box| {
                r.box = box;
                r.box_focused = true;
            } else if (r.ticks > 50) r.box = otherToplevel(r.owner, false);
            if (r.box == null) return 1;
            // Whatever the app heard while its own box had the focus.
            _ = pumpUntil(100, {}, never);
            r.calls_while_up = r.heard.calls;
            gtk.api.gtk_window_present(r.owner);
            return 1;
        }
        if (!isActive(r.owner) and r.ticks < 150) return 1;
        gtk.api.gtk_dialog_response(r.box.?, 0);
        return 0; // G_SOURCE_REMOVE
    }

    fn never(_: void) bool {
        return false;
    }
};

const LastIs = struct { heard: *Heard, active: bool };

fn lastIs(want: LastIs) bool {
    const last = want.heard.last orelse return false;
    return last == want.active;
}

test "a message box over the app's window reports nothing, nor does its going" {
    if (!x11.isX11()) return error.SkipZigTest;
    const app = try makeApp(testing.allocator);
    defer app.destroy();
    var heard: Heard = .{};
    app.options.ctx = &heard;
    app.options.on_active = Heard.on;
    var p: Page = .{};
    const a = try app.newWindow(.{ .title = "owner", .width = 200, .height = 120, .visible = false, .content = .{ .view = .init(&p, Page.view) } });
    if (!focus(a.gtkwindow.?)) return error.SkipZigTest;
    _ = pumpUntil(1000, LastIs{ .heard = &heard, .active = true }, lastIs);
    try testing.expectEqual(@as(usize, 1), heard.calls);
    try testing.expectEqual(@as(?bool, true), heard.last);

    var r: Responder = .{ .owner = a.gtkwindow.?, .heard = &heard };
    _ = gtk.api.g_timeout_add(20, Responder.tick, &r);
    const answer = dialog.message(.{ .title = "on_active", .buttons = &.{"OK"} });
    try testing.expectEqual(@as(usize, 0), answer.button);
    try testing.expect(r.box != null);
    // The box had the focus, and the app was still active all along.
    if (r.box_focused) try testing.expectEqual(@as(?usize, 1), r.calls_while_up);
    settle(app);
    _ = pumpUntil(200, {}, Responder.never);
    settle(app);
    try testing.expectEqual(@as(usize, 1), heard.calls);
    try testing.expectEqual(@as(?bool, true), heard.last);
}

test "with none of the process's windows focused the app is not active" {
    if (!x11.isX11()) return error.SkipZigTest;
    const app = try makeApp(testing.allocator);
    defer app.destroy();
    var heard: Heard = .{};
    app.options.ctx = &heard;
    app.options.on_active = Heard.on;
    var p: Page = .{};
    const a = try app.newWindow(.{ .title = "only", .width = 200, .height = 120, .visible = false, .content = .{ .view = .init(&p, Page.view) } });
    if (!focus(a.gtkwindow.?)) return error.SkipZigTest;
    try testing.expect(pumpUntil(1000, LastIs{ .heard = &heard, .active = true }, lastIs));
    try testing.expect(gtk.anyToplevelActive());
    // Hidden, it gives the focus up, and nothing of the process has it.
    a.hide();
    try testing.expect(pumpUntil(2000, LastIs{ .heard = &heard, .active = false }, lastIs));
    try testing.expect(!gtk.anyToplevelActive());
    try testing.expectEqual(@as(usize, 2), heard.calls);
}
