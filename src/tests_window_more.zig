//! More of the Mac window, never shown: windows opened while the app runs
//! (a second window from a menu) and closed by the app with `on_close`
//! told; the frame; keys as the view gets them (Shift+1 as '1' with
//! Shift, a bare letter), keys let go (Command's too, which AppKit drops),
//! all of them when the window stops being key, and auto-repeat; the
//! menu's key equivalents held back for a view that captures chords.
const std = @import("std");
const testing = std.testing;
const objc = @import("objc.zig");
const ui = @import("ui/ui.zig");
const App = @import("app.zig").App;
const Window = @import("window.zig").Window;

const Keys = struct {
    got: ?ui.Shortcut = null,
    up: ?ui.Shortcut = null,
    repeated: bool = false,
    supported: bool = false,
    released: u32 = 0,
    take: bool = true,
    closed: u32 = 0,
    frames: u32 = 0,

    fn view(k: *Keys, c: *ui.Context) void {
        k.frames += 1;
        k.supported = c.key_up_supported;
        if (c.input.key_up) |u| k.up = u;
        if (c.input.keys_released) k.released += 1;
        if (c.input.shortcut) |s| {
            k.got = s;
            k.repeated = c.input.repeat;
            if (k.take) _ = c.shortcut(s);
        }
        ui.text(c, "keys", .{});
    }

    fn onClose(ctx: *anyopaque, _: *Window) void {
        const k: *Keys = @ptrCast(@alignCast(ctx));
        k.closed += 1;
    }
};

fn makeApp(gpa: std.mem.Allocator) !*App {
    const app = try gpa.create(App);
    app.* = .{
        .gpa = gpa,
        .io = testing.io,
        .options = .{ .quit_on_last_window_closed = false },
        .nsapp = objc.msg(objc.Object, objc.class("NSApplication"), "sharedApplication", .{}),
        .delegate = objc.msg(objc.Object, objc.class("NSObject"), "new", .{}),
        .flags = .{ .hidden = true },
    };
    return app;
}

fn freeApp(app: *App) void {
    app.running = false;
    while (app.windows.items.len > 0) app.windows.items[app.windows.items.len - 1].close();
    app.windows.deinit(app.gpa);
    objc.release(app.delegate);
    app.gpa.destroy(app);
}

/// A key press as AppKit makes it: `chars` typed, `ign` without modifiers.
fn keyEvent(code: u16, flags: objc.NSUInteger, chars: []const u8, ign: []const u8) objc.Object {
    return keyEventOf(10, code, flags, chars, ign, objc.NO);
}

/// NSEventTypeKeyDown (10) or NSEventTypeKeyUp (11), repeated or not.
fn keyEventOf(kind: objc.NSUInteger, code: u16, flags: objc.NSUInteger, chars: []const u8, ign: []const u8, repeat: objc.BOOL) objc.Object {
    return objc.msg(objc.Object, objc.class("NSEvent"), "keyEventWithType:location:modifierFlags:timestamp:windowNumber:context:characters:charactersIgnoringModifiers:isARepeat:keyCode:", .{
        kind, objc.CGPoint{}, flags, @as(f64, 0), @as(objc.NSInteger, 0), @as(?objc.Object, null), objc.nsString(chars), objc.nsString(ign), repeat, code,
    });
}

const shift: objc.NSUInteger = 1 << 17;
const cmd: objc.NSUInteger = 1 << 20;

test "a window opened while the app runs, closed by the app, tells on_close" {
    const app = try makeApp(testing.allocator);
    defer freeApp(app);
    var k: Keys = .{};
    _ = try app.newWindow(.{ .title = "main", .width = 300, .height = 200, .visible = false, .content = .{ .view = .init(&k, Keys.view) } });
    // As after `run` began: a second window from a menu.
    app.running = true;
    const aux = try app.newWindow(.{ .title = "aux", .width = 240, .height = 160, .resizable = false, .visible = false, .on_close = .{ .ctx = &k, .func = Keys.onClose }, .content = .{ .view = .init(&k, Keys.view) } });
    try testing.expectEqual(@as(usize, 2), app.windows.items.len);
    const f = aux.frame();
    try testing.expectEqual(@as(f64, 240), f.width);
    try testing.expect(f.height >= 160);
    aux.close();
    try testing.expectEqual(@as(u32, 1), k.closed);
    try testing.expectEqual(@as(usize, 1), app.windows.items.len);
    try testing.expect(!app.stopping);
}

test "Shift+1 reaches the view as '1' with Shift, a bare letter as itself" {
    const pool = objc.Pool.push();
    defer pool.pop();
    const app = try makeApp(testing.allocator);
    defer freeApp(app);
    var k: Keys = .{};
    const w = try app.newWindow(.{ .title = "keys", .width = 200, .height = 120, .visible = false, .content = .{ .view = .init(&k, Keys.view) } });
    const view = w.surface.?.nsview;
    objc.msg(void, view, "keyDown:", .{keyEvent(18, shift, "!", "!")});
    const s = k.got orelse return error.NoShortcut;
    try testing.expectEqual(@as(u21, '1'), s.key);
    try testing.expect(s.shift and !s.cmd and !s.ctrl and !s.alt);
    k.got = null;
    objc.msg(void, view, "keyDown:", .{keyEvent(0, 0, "a", "a")});
    try testing.expectEqual(@as(u21, 'a'), k.got.?.key);
    try testing.expect(!k.got.?.shift);
    // Home, with no modifiers.
    k.got = null;
    objc.msg(void, view, "keyDown:", .{keyEvent(115, 0, "\u{F729}", "\u{F729}")});
    try testing.expectEqual(ui.Shortcut.home, k.got.?.key);
}

test "keyUp: the view sees the key let go, with its modifiers" {
    const pool = objc.Pool.push();
    defer pool.pop();
    const app = try makeApp(testing.allocator);
    defer freeApp(app);
    var k: Keys = .{};
    const w = try app.newWindow(.{ .title = "up", .width = 200, .height = 120, .visible = false, .content = .{ .view = .init(&k, Keys.view) } });
    const view = w.surface.?.nsview;
    try testing.expect(k.supported);
    // K, with Shift held: named as the shortcut names it, 'k' with Shift.
    objc.msg(void, view, "keyUp:", .{keyEventOf(11, 40, shift, "K", "K", objc.NO)});
    const u = k.up orelse return error.NoKeyUp;
    try testing.expectEqual(@as(u21, 'k'), u.key);
    try testing.expect(u.shift and !u.cmd and !u.alt);
    try testing.expect(w.surface.?.ctx.input.key_up == null);
    // An arrow: AppKit's code point.
    k.up = null;
    objc.msg(void, view, "keyUp:", .{keyEventOf(11, 123, 0, "\u{F702}", "\u{F702}", objc.NO)});
    try testing.expectEqual(ui.Shortcut.left, k.up.?.key);
}

test "a key let go with Command held reaches the view; resigning key lets every key go" {
    const pool = objc.Pool.push();
    defer pool.pop();
    const app = try makeApp(testing.allocator);
    defer freeApp(app);
    var k: Keys = .{};
    const w = try app.newWindow(.{ .title = "cmd-up", .width = 200, .height = 120, .visible = false, .content = .{ .view = .init(&k, Keys.view) } });
    const surface_keys = @import("ui/surface_keys.zig");
    // L held, then ⌘ pressed, then L let go: the key-up carries Command.
    try testing.expect(surface_keys.sendCommandKeyUp(w.nswindow, keyEventOf(11, 37, cmd, "l", "l", objc.NO)));
    const u = k.up orelse return error.NoKeyUp;
    try testing.expectEqual(@as(u21, 'l'), u.key);
    try testing.expect(u.cmd);
    // One without Command goes AppKit's own way.
    try testing.expect(!surface_keys.sendCommandKeyUp(w.nswindow, keyEventOf(11, 37, 0, "l", "l", objc.NO)));
    const s = w.surface.?;
    s.ctx.input.shift = true;
    surface_keys.keyWindowChanged(s, false);
    try testing.expectEqual(@as(u32, 1), k.released);
    try testing.expect(!s.ctx.input.shift and !s.ctx.input.keys_released);
}

test "a repeated keyDown: sets input.repeat" {
    const pool = objc.Pool.push();
    defer pool.pop();
    const app = try makeApp(testing.allocator);
    defer freeApp(app);
    var k: Keys = .{};
    const w = try app.newWindow(.{ .title = "repeat", .width = 200, .height = 120, .visible = false, .content = .{ .view = .init(&k, Keys.view) } });
    const view = w.surface.?.nsview;
    objc.msg(void, view, "keyDown:", .{keyEventOf(10, 38, 0, "j", "j", objc.NO)});
    try testing.expectEqual(@as(u21, 'j'), k.got.?.key);
    try testing.expect(!k.repeated);
    objc.msg(void, view, "keyDown:", .{keyEventOf(10, 38, 0, "j", "j", objc.YES)});
    try testing.expect(k.repeated);
    try testing.expect(!w.surface.?.ctx.input.repeat);
}

test "with menu key equivalents held back, a chord goes to the focused view" {
    const pool = objc.Pool.push();
    defer pool.pop();
    const app = try makeApp(testing.allocator);
    defer freeApp(app);
    var k: Keys = .{};
    const w = try app.newWindow(.{ .title = "capture", .width = 200, .height = 120, .visible = false, .content = .{ .view = .init(&k, Keys.view) } });
    const view = w.surface.?.nsview;
    _ = objc.msg(objc.BOOL, w.nswindow, "makeFirstResponder:", .{view});
    const ev = keyEvent(17, cmd, "t", "t");
    try testing.expect(objc.msg(objc.BOOL, view, "performKeyEquivalent:", .{ev}) == objc.NO);
    try testing.expect(k.got == null);
    ui.suspendMenuKeyEquivalents(true);
    defer ui.suspendMenuKeyEquivalents(false);
    try testing.expect(objc.msg(objc.BOOL, view, "performKeyEquivalent:", .{ev}) == objc.YES);
    try testing.expectEqual(@as(u21, 't'), k.got.?.key);
    try testing.expect(k.got.?.cmd);
    // The menu bar says no while held back.
    const m = try @import("menu.zig").Menu.create(testing.allocator, "Test", &.{
        .{ .label = "File", .submenu = &.{.{ .label = "New Tab", .id = "t", .accelerator = "Cmd+T" }} },
    });
    defer m.destroy();
    try testing.expect(objc.msg(objc.BOOL, m.ns, "performKeyEquivalent:", .{ev}) == objc.NO);
}

test "a view that closes its window inside an event frame does not touch the freed surface" {
    const pool = objc.Pool.push();
    defer pool.pop();
    const app = try makeApp(testing.allocator);
    defer freeApp(app);

    const Closer = struct {
        w: ?*Window = null,
        buf: ui.TextBuffer = .{},
        fn view(self: *@This(), c: *ui.Context) void {
            const tf = ui.textField(c, &self.buf, .{ .width = .{ .px = 160 } });
            if (c.focus == 0) c.focusCycle(false);
            if (tf.submitted or c.shortcut(.{ .key = 'w', .cmd = true }) or ui.button(c, "Close", .{}).clicked) {
                if (self.w) |win| {
                    self.w = null;
                    win.close();
                }
            }
        }
    };

    // 1. Closing on a shortcut inside keyDown:
    {
        var cl: Closer = .{};
        defer cl.buf.deinit();
        cl.w = try app.newWindow(.{ .title = "close-key", .width = 200, .height = 120, .visible = false, .content = .{ .view = .init(&cl, Closer.view) } });
        const nsview = cl.w.?.surface.?.nsview;
        objc.msg(void, nsview, "keyDown:", .{keyEvent(13, cmd, "w", "w")});
        try testing.expect(cl.w == null);
    }

    // 2. Closing on insertNewline: inside textinput.flush
    {
        var cl: Closer = .{};
        defer cl.buf.deinit();
        cl.w = try app.newWindow(.{ .title = "close-enter", .width = 200, .height = 120, .visible = false, .content = .{ .view = .init(&cl, Closer.view) } });
        const nsview = cl.w.?.surface.?.nsview;
        objc.msg(void, nsview, "doCommandBySelector:", .{objc.sel("insertNewline:")});
        try testing.expect(cl.w == null);
    }
}

test "native key-ups pumped during a Mac view build are delivered in order" {
    const pool = objc.Pool.push();
    defer pool.pop();
    const app = try makeApp(testing.allocator);
    defer freeApp(app);
    const Nested = struct {
        nsview: ?objc.Object = null,
        send: bool = false,
        count: usize = 0,
        seen: [2]u21 = @splat(0),
        fn view(n: *@This(), c: *ui.Context) void {
            if (c.input.key_up) |up| {
                n.seen[n.count] = up.key;
                n.count += 1;
            }
            if (n.send) {
                n.send = false;
                objc.msg(void, n.nsview.?, "keyUp:", .{keyEventOf(11, 40, 0, "k", "k", objc.NO)});
                objc.msg(void, n.nsview.?, "keyUp:", .{keyEventOf(11, 37, 0, "l", "l", objc.NO)});
            }
            ui.text(c, "nested", .{});
        }
    };
    var nested: Nested = .{};
    const win = try app.newWindow(.{ .title = "nested keys", .width = 200, .height = 120, .visible = false, .content = .{ .view = .init(&nested, Nested.view) } });
    const s = win.surface.?;
    nested.nsview = s.nsview;
    nested.send = true;
    s.frame();
    try testing.expectEqual(@as(usize, 2), nested.count);
    try testing.expectEqualSlices(u21, &.{ 'k', 'l' }, &nested.seen);
    s.frame();
    try testing.expectEqual(@as(usize, 2), nested.count);
}

test "same-window responder transfer releases native held keys without resigning key window" {
    const pool = objc.Pool.push();
    defer pool.pop();
    const app = try makeApp(testing.allocator);
    defer freeApp(app);
    var keys: Keys = .{};
    const win = try app.newWindow(.{ .title = "responder", .width = 200, .height = 120, .visible = false, .content = .{ .view = .init(&keys, Keys.view) } });
    const s = win.surface.?;
    try testing.expect(objc.msg(objc.BOOL, win.nswindow, "makeFirstResponder:", .{s.nsview}));
    objc.msg(void, s.nsview, "keyDown:", .{keyEvent(40, shift, "K", "K")});
    const before = keys.released;
    const was_key = objc.msg(objc.BOOL, win.nswindow, "isKeyWindow", .{});
    // A native text responder exercises the same NSWindow transition as a
    // docked WKWebView, with no web process, network, profile, or visible UI.
    const other = objc.msg(objc.Object, objc.class("NSTextView"), "new", .{});
    defer objc.release(other);
    objc.msg(void, s.nsview, "addSubview:", .{other});
    try testing.expect(objc.msg(objc.BOOL, win.nswindow, "makeFirstResponder:", .{other}));
    try testing.expectEqual(was_key, objc.msg(objc.BOOL, win.nswindow, "isKeyWindow", .{}));
    try testing.expectEqual(before + 1, keys.released);
    try testing.expect(!s.ctx.input.shift and !s.ctx.input.keys_release_pending);
    try testing.expectEqual(@as(u64, 0), s.ctx.focus);
}

test "native termination veto runs before stopping or termination callbacks" {
    const pool = objc.Pool.push();
    defer pool.pop();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    const Gate = struct {
        allow: bool = false,
        asked: usize = 0,
        terminated: usize = 0,
        fn should(ctx: ?*anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.asked += 1;
            return self.allow;
        }
        fn done(ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.terminated += 1;
        }
        fn view(_: *@This(), _: *ui.Context) void {}
    };
    var gate: Gate = .{};
    const app = try App.create(@as(std.process.Init, .{
        .minimal = .{ .environ = .empty, .args = .{ .vector = &.{ "termination-veto-test", "--nanoui-hidden" } } },
        .arena = &arena,
        .gpa = testing.allocator,
        .io = testing.io,
        .environ_map = &env,
        .preopens = .empty,
    }), .{ .ctx = &gate, .should_terminate = Gate.should, .on_terminate = Gate.done });
    defer app.destroy();
    const window = try app.newWindow(.{ .visible = false, .content = .{ .view = .init(&gate, Gate.view) } });
    try testing.expectEqual(objc.NO, objc.msg(objc.BOOL, window.nswindow, "isVisible", .{}));
    // Real delegate + real hidden window; keep NSApp itself idle when quit
    // is finally allowed so App.quit stops short of posting to an unstarted loop.
    const response = objc.msg(objc.NSUInteger, app.delegate, "applicationShouldTerminate:", .{app.nsapp});
    try testing.expectEqual(@as(objc.NSUInteger, 0), response);
    try testing.expect(!app.stopping);
    try testing.expectEqual(@as(usize, 1), gate.asked);
    try testing.expectEqual(@as(usize, 0), gate.terminated);
    app.quit();
    try testing.expect(!app.stopping);
    try testing.expectEqual(@as(usize, 2), gate.asked);
    try testing.expectEqual(@as(usize, 0), gate.terminated);
    gate.allow = true;
    _ = objc.msg(objc.NSUInteger, app.delegate, "applicationShouldTerminate:", .{app.nsapp});
    try testing.expect(app.stopping);
    try testing.expectEqual(@as(usize, 3), gate.asked);
    try testing.expectEqual(@as(usize, 1), gate.terminated);
    app.quit();
    try testing.expectEqual(@as(usize, 3), gate.asked);
    try testing.expectEqual(@as(usize, 1), gate.terminated);
}

test "stock dialog buttons keep natural widths in a narrow native row" {
    const Actions = struct {
        cancel: ?ui.Rect = null,
        remove: ?ui.Rect = null,

        fn view(a: *@This(), c: *ui.Context) void {
            const row = ui.div(c).row().wFull().justifyEnd().gap(8).p(8);
            defer row.end();
            a.cancel = ui.button(c, "Cancel", .{}).rect;
            a.remove = ui.button(c, "Remove", .{ .variant = .primary }).rect;
        }
    };
    const pool = objc.Pool.push();
    defer pool.pop();
    const app = try makeApp(testing.allocator);
    defer freeApp(app);

    var narrow_width: ?f32 = null;
    var narrow_buttons: Actions = .{};
    for ([_]f32{ 210, 360 }) |width| {
        var native: Actions = .{};
        const window = try app.newWindow(.{
            .title = "Confirmation",
            .width = width,
            .height = 180,
            .visible = false,
            .content = .{ .view = .init(&native, Actions.view) },
        });
        defer window.close();
        const surface = window.surface.?;
        surface.frame();
        surface.frame();

        var offscreen: Actions = .{};
        var t: ui.Tester = undefined;
        try t.init(testing.allocator, .init(&offscreen, Actions.view), .{
            .width = surface.size.w,
            .height = surface.size.h,
            .scale = surface.scale,
        });
        defer t.deinit();
        t.frame();
        try testing.expectApproxEqAbs(native.cancel.?.h, native.remove.?.h, 0.01);
        try testing.expect(native.remove.?.w < surface.size.w / 2);
        try testing.expect(native.cancel.?.w < surface.size.w / 2);
        try testing.expectApproxEqAbs(native.cancel.?.h, offscreen.cancel.?.h, 0.01);
        try testing.expectApproxEqAbs(native.remove.?.h, offscreen.remove.?.h, 0.01);
        try testing.expectApproxEqAbs(native.cancel.?.w, offscreen.cancel.?.w, 0.01);
        try testing.expectApproxEqAbs(native.remove.?.w, offscreen.remove.?.w, 0.01);

        if (narrow_width) |narrow| {
            try testing.expect(surface.size.w > narrow);
            try testing.expectApproxEqAbs(narrow_buttons.cancel.?.w, native.cancel.?.w, 0.01);
            try testing.expectApproxEqAbs(narrow_buttons.remove.?.w, native.remove.?.w, 0.01);
        } else {
            narrow_width = surface.size.w;
            narrow_buttons = native;
        }
    }
}

test "Dock reopen policy restores minimized windows and ignores spurious visible flag" {
    const app_mod = @import("app.zig");
    try testing.expectEqual(app_mod.ReopenAction.keep_visible, app_mod.decideReopen(true, false, false));
    try testing.expectEqual(app_mod.ReopenAction.keep_visible, app_mod.decideReopen(true, false, true));
    try testing.expectEqual(app_mod.ReopenAction.keep_visible, app_mod.decideReopen(true, true, false));
    try testing.expectEqual(app_mod.ReopenAction.keep_visible, app_mod.decideReopen(true, true, true));
    try testing.expectEqual(app_mod.ReopenAction.restore_minimized, app_mod.decideReopen(false, true, false));
    try testing.expectEqual(app_mod.ReopenAction.restore_minimized, app_mod.decideReopen(false, true, true));
    try testing.expectEqual(app_mod.ReopenAction.call_reopen, app_mod.decideReopen(false, false, true));
    try testing.expectEqual(app_mod.ReopenAction.appkit_default, app_mod.decideReopen(false, false, false));

    const pool = objc.Pool.push();
    defer pool.pop();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    const Counter = struct {
        reopened: usize = 0,
        fn reopen(ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.reopened += 1;
        }
        fn view(_: *@This(), _: *ui.Context) void {}
    };
    var state: Counter = .{};
    const app = try App.create(@as(std.process.Init, .{
        .minimal = .{ .environ = .empty, .args = .{ .vector = &.{ "dock-reopen-test", "--nanoui-hidden" } } },
        .arena = &arena,
        .gpa = testing.allocator,
        .io = testing.io,
        .environ_map = &env,
        .preopens = .empty,
    }), .{ .ctx = &state, .on_reopen = Counter.reopen });
    defer app.destroy();
    const w = try app.newWindow(.{ .visible = false, .content = .{ .view = .init(&state, Counter.view) } });
    try testing.expectEqual(objc.NO, objc.msg(objc.BOOL, w.nswindow, "isVisible", .{}));

    // AppKit can pass hasVisibleWindows = YES even with nothing on screen;
    // `on_reopen` must still run and suppress duplicate AppKit handling.
    const ret_hook = objc.msg(objc.BOOL, app.delegate, "applicationShouldHandleReopen:hasVisibleWindows:", .{ app.nsapp, objc.YES });
    try testing.expectEqual(objc.NO, ret_hook);
    try testing.expectEqual(@as(usize, 1), state.reopened);

    // Without `on_reopen`, return YES so AppKit can perform default restoration.
    app.options.on_reopen = null;
    const ret_default = objc.msg(objc.BOOL, app.delegate, "applicationShouldHandleReopen:hasVisibleWindows:", .{ app.nsapp, objc.YES });
    try testing.expectEqual(objc.YES, ret_default);
}

test "page keys reach the view on key-down while text has focus" {
    const Page = struct {
        text: ui.TextBuffer = .{},
        actions: usize = 0,
        repeats: usize = 0,

        fn view(p: *@This(), c: *ui.Context) void {
            if (c.shortcut(.{ .key = ui.Shortcut.page_up }) or
                c.shortcut(.{ .key = ui.Shortcut.page_down }))
            {
                p.actions += 1;
                if (c.input.repeat) p.repeats += 1;
            }
            _ = ui.textArea(c, &p.text, .{});
        }
    };
    const pool = objc.Pool.push();
    defer pool.pop();
    const app = try makeApp(testing.allocator);
    defer freeApp(app);
    var page: Page = .{};
    defer page.text.deinit();
    page.text.focus();
    const w = try app.newWindow(.{ .title = "page keys", .width = 320, .height = 200, .visible = false, .content = .{ .view = .init(&page, Page.view) } });
    const surface = w.surface.?;
    surface.frame();
    try testing.expect(surface.ctx.focused_text != null);

    const codes = [_]u16{ 116, 121 };
    const chars = [_][]const u8{ "\u{F72C}", "\u{F72D}" };
    for (codes, chars, 0..) |code, text, i| {
        objc.msg(void, surface.nsview, "keyDown:", .{keyEvent(code, 0, text, text)});
        try testing.expectEqual(i * 2 + 1, page.actions);
        objc.msg(void, surface.nsview, "keyDown:", .{keyEventOf(10, code, 0, text, text, objc.YES)});
        try testing.expectEqual(i * 2 + 2, page.actions);
        try testing.expectEqual(i + 1, page.repeats);
        objc.msg(void, surface.nsview, "keyUp:", .{keyEventOf(11, code, 0, text, text, objc.NO)});
        try testing.expectEqual(i * 2 + 2, page.actions);
    }
}

test "the macOS accessibility tree includes nested AppKit controls" {
    const pool = objc.Pool.push();
    defer pool.pop();
    const app = try makeApp(testing.allocator);
    defer freeApp(app);
    var state: Keys = .{};
    const w = try app.newWindow(.{ .title = "Mixed view", .width = 320, .height = 200, .visible = false, .content = .{ .view = .init(&state, Keys.view) } });
    const view = w.surface.?.nsview;
    const field = objc.msg(objc.Object, objc.class("NSTextField"), "textFieldWithString:", .{objc.nsString("Native text")});
    const nested = objc.msg(objc.Object, objc.alloc("NSView"), "initWithFrame:", .{objc.CGRect{ .size = .{ .width = 200, .height = 44 } }});
    defer objc.release(nested);
    objc.msg(void, nested, "addSubview:", .{field});
    objc.msg(void, view, "addSubview:", .{nested});

    const children = objc.msg(objc.Object, view, "accessibilityChildren", .{});
    try testing.expectEqual(@as(objc.NSUInteger, 2), objc.msg(objc.NSUInteger, children, "count", .{}));
    const rendered = objc.msg(objc.Object, children, "firstObject", .{});
    try testing.expectEqualStrings("keys", objc.fromNSString(objc.msg(?objc.Object, rendered, "accessibilityLabel", .{})));
    const native = objc.msg(objc.Object, children, "lastObject", .{});
    try testing.expectEqualStrings("AXTextField", objc.fromNSString(objc.msg(?objc.Object, native, "accessibilityRole", .{})));
    try testing.expectEqualStrings("Native text", objc.fromNSString(objc.msg(?objc.Object, native, "accessibilityValue", .{})));

    objc.msg(void, nested, "removeFromSuperview", .{});
    const removed = objc.msg(objc.Object, view, "accessibilityChildren", .{});
    try testing.expectEqual(@as(objc.NSUInteger, 1), objc.msg(objc.NSUInteger, removed, "count", .{}));
}

test "window timers cancel, survive hiding and never fire after owner close" {
    const Probe = struct {
        done: std.atomic.Value(bool) = .init(false),
        calls: usize = 0,
        running: ?@import("apple_window_timer.zig").Timer = null,

        fn run(ctx: ?*anyopaque) callconv(.c) void {
            const p: *@This() = @ptrCast(@alignCast(ctx.?));
            p.calls += 1;
            if (p.running) |timer| std.debug.assert(!timer.cancel());
            p.done.store(true, .release);
            @import("platform.zig").wakeMain();
        }
    };
    const pool = objc.Pool.push();
    defer pool.pop();
    const app = try makeApp(testing.allocator);
    defer freeApp(app);
    var state: Keys = .{};
    var probe: Probe = .{};
    const keep = try app.newWindow(.{ .title = "Keep timer", .visible = false, .content = .{ .view = .init(&state, Keys.view) } });
    const close = try app.newWindow(.{ .title = "Cancel timers", .visible = false, .content = .{ .view = .init(&state, Keys.view) } });

    const cancelled = try keep.after(0, &probe, Probe.run);
    try testing.expect(cancelled.cancel());
    try testing.expect(!cancelled.cancel());
    const owned = try close.after(0, &probe, Probe.run);
    close.close();
    try testing.expect(!owned.cancel());
    probe.running = try keep.after(0, &probe, Probe.run);
    keep.hide();
    @import("platform.zig").runUntil(2, &probe.done);
    try testing.expect(probe.done.load(.acquire));
    try testing.expectEqual(@as(usize, 1), probe.calls);
}
