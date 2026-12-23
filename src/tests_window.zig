//! The Mac window's own tests: what `Options` asks of AppKit. Real windows,
//! never shown, and their style bits, collection behavior and alpha read
//! back from the NSWindow (as `windows/tests_window.zig` reads Win32's).

const std = @import("std");
const testing = std.testing;
const objc = @import("objc.zig");
const ui = @import("ui/ui.zig");
const App = @import("app.zig").App;
const Window = @import("window.zig").Window;

pub const Page = struct {
    pub fn view(_: *Page, c: *ui.Context) void {
        ui.text(c, "window", .{});
    }
};

/// An app that runs hidden: no Dock icon, no menus, no focus.
pub fn makeApp(gpa: std.mem.Allocator) !*App {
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

pub fn freeApp(app: *App) void {
    while (app.windows.items.len > 0) app.windows.items[app.windows.items.len - 1].close();
    @import("ui/surface_wake.zig").sweep();
    app.windows.deinit(app.gpa);
    objc.release(app.delegate);
    app.gpa.destroy(app);
}

fn styleMask(w: *Window) objc.NSUInteger {
    return objc.msg(objc.NSUInteger, w.nswindow, "styleMask", .{});
}

fn yes(w: *Window, comptime selector: [:0]const u8) bool {
    return objc.msg(objc.BOOL, w.nswindow, selector, .{}) == objc.YES;
}

test "Backdrop: AppKit chooses a material, reuses it for tint and restores the content and focus" {
    const app = try makeApp(testing.allocator);
    defer freeApp(app);
    var p: Page = .{};
    const w = try app.newWindow(.{ .visible = false, .content = .{ .view = .init(&p, Page.view) } });
    const s = w.surface.?;
    const original = objc.msg(objc.Object, w.nswindow, "contentView", .{});
    const original_color = objc.retain(objc.msg(objc.Object, w.nswindow, "backgroundColor", .{}));
    defer objc.release(original_color);
    const was_opaque = yes(w, "isOpaque");
    const glass = objc.classOpt("NSGlassEffectView") != null;
    try testing.expect(w.supportsBackdrop(.none));
    try testing.expect(w.supportsBackdrop(.auto));
    try testing.expect(w.supportsBackdrop(.blur));
    try testing.expectEqual(glass, w.supportsBackdrop(.liquid_glass));
    try testing.expect(!w.supportsBackdrop(.mica));
    try testing.expect(!w.supportsBackdrop(.background_effect));
    try testing.expect(objc.msg(bool, w.nswindow, "makeFirstResponder:", .{s.nsview}));
    w.setBackdrop(.auto, .{});
    const effect = objc.msg(objc.Object, w.nswindow, "contentView", .{});
    const Backdrop = @import("window_types.zig").Backdrop;
    const chosen: Backdrop = if (glass) .liquid_glass else .vibrancy;
    try testing.expectEqual(chosen, w.effectiveBackdrop());
    if (glass) {
        try testing.expectEqual(0, objc.msg(objc.NSInteger, effect, "style", .{}));
        try testing.expectEqual(0, objc.msg(objc.CGFloat, effect, "cornerRadius", .{}));
        try testing.expectEqual(original, objc.msg(objc.Object, effect, "contentView", .{}));
    }
    w.setBackdrop(.liquid_glass, .{ .opacity = 0.35 });
    s.frame();
    try testing.expectEqual(chosen, w.effectiveBackdrop());
    try testing.expectEqual(effect, objc.msg(objc.Object, w.nswindow, "contentView", .{}));
    try testing.expectEqual(!s.ctx.access.reduce_transparency, s.ctx.transparent_root);
    try testing.expectEqual(@as(f32, if (s.ctx.access.reduce_transparency) 1 else 0.35), s.ctx.node(0).style.background.?.a);
    w.setBackdrop(.blur, .{});
    const vibrancy = objc.msg(objc.Object, w.nswindow, "contentView", .{});
    try testing.expectEqual(Backdrop.vibrancy, w.effectiveBackdrop());
    try testing.expectEqual(21, objc.msg(objc.NSInteger, vibrancy, "material", .{}));
    try testing.expectEqual(0, objc.msg(objc.NSInteger, vibrancy, "blendingMode", .{}));
    w.setBackdrop(.none, .{});
    s.frame();
    try testing.expect(!s.ctx.transparent_root);
    try testing.expectEqual(was_opaque, yes(w, "isOpaque"));
    try testing.expect(objc.msg(bool, original_color, "isEqual:", .{objc.msg(objc.Object, w.nswindow, "backgroundColor", .{})}));
    try testing.expectEqual(original, objc.msg(objc.Object, w.nswindow, "contentView", .{}));
    try testing.expectEqual(s.nsview, objc.msg(objc.Object, w.nswindow, "firstResponder", .{}));
}

test "Backdrop: a stage attached over a material stays under Metal after switching it off" {
    const app = try makeApp(testing.allocator);
    defer freeApp(app);
    var p: Page = .{};
    const w = try app.newWindow(.{
        .visible = false,
        .decorations = false,
        .backdrop = .auto,
        .content = .{ .view = .init(&p, Page.view) },
    });
    const s = w.surface.?;
    const stage = objc.new("NSView");
    defer objc.release(stage);
    s.attachBackdrop(stage);
    const host = objc.msg(objc.Object, stage, "superview", .{});
    try testing.expectEqual(host, w.backdrop_saved.?.content);
    w.setBackdrop(.blur, .{});
    w.setBackdrop(.background_effect, .{});
    s.frame();
    try testing.expect(w.effectiveBackdrop() == .none);
    try testing.expectEqual(host, objc.msg(objc.Object, w.nswindow, "contentView", .{}));
    try testing.expectEqual(host, objc.msg(objc.Object, s.nsview, "superview", .{}));
    try testing.expect(s.ctx.transparent_root);
    try testing.expectEqual(0, s.ctx.root_alpha);
}

test "a window without decorations is borderless and still takes keys" {
    const app = try makeApp(testing.allocator);
    defer freeApp(app);
    var p: Page = .{};
    const plain = try app.newWindow(.{ .title = "plain", .width = 200, .height = 120, .visible = false, .content = .{ .view = .init(&p, Page.view) } });
    const bare = try app.newWindow(.{ .title = "bare", .width = 200, .height = 120, .visible = false, .decorations = false, .title_bar = .hidden, .content = .{ .view = .init(&p, Page.view) } });
    const panel = try app.newWindow(.{ .title = "panel", .width = 200, .height = 120, .visible = false, .decorations = false, .kind = .panel, .content = .{ .view = .init(&p, Page.view) } });

    // Titled (1) stays on a decorated window; a borderless one has no bits.
    try testing.expect(styleMask(plain) & 1 != 0);
    try testing.expectEqual(@as(objc.NSUInteger, 0), styleMask(bare));
    try testing.expectEqual(@as(objc.NSUInteger, 0), styleMask(panel));
    // AppKit says no for a borderless window unless its class says yes.
    try testing.expect(yes(bare, "canBecomeKeyWindow"));
    try testing.expect(yes(bare, "canBecomeMainWindow"));
    try testing.expect(yes(panel, "canBecomeKeyWindow"));
    try testing.expect(objc.msg(objc.BOOL, panel.nswindow, "isKindOfClass:", .{objc.class("NSPanel")}) == objc.YES);
}

test "skip_taskbar leaves Command-` and the Window menu, all_spaces still joins every Space" {
    const app = try makeApp(testing.allocator);
    defer freeApp(app);
    var p: Page = .{};
    const plain = try app.newWindow(.{ .title = "plain", .width = 200, .height = 120, .visible = false, .content = .{ .view = .init(&p, Page.view) } });
    const tool = try app.newWindow(.{ .title = "tool", .width = 200, .height = 120, .visible = false, .skip_taskbar = true, .all_spaces = true, .content = .{ .view = .init(&p, Page.view) } });

    const wanted: objc.NSUInteger = (1 << 0) | (1 << 6) | (1 << 8); // all Spaces, IgnoresCycle, full screen auxiliary
    try testing.expectEqual(wanted, objc.msg(objc.NSUInteger, tool.nswindow, "collectionBehavior", .{}) & wanted);
    try testing.expect(yes(tool, "isExcludedFromWindowsMenu"));
    try testing.expect(objc.msg(objc.NSUInteger, plain.nswindow, "collectionBehavior", .{}) & (1 << 6) == 0);
    try testing.expect(!yes(plain, "isExcludedFromWindowsMenu"));
}

test "opacity is the window's alpha, at creation and after" {
    const app = try makeApp(testing.allocator);
    defer freeApp(app);
    var p: Page = .{};
    const win = try app.newWindow(.{ .title = "glass", .width = 200, .height = 120, .visible = false, .opacity = 0.5, .content = .{ .view = .init(&p, Page.view) } });
    try testing.expectApproxEqAbs(@as(f64, 0.5), objc.msg(f64, win.nswindow, "alphaValue", .{}), 1e-6);
    win.setOpacity(0.25);
    try testing.expectApproxEqAbs(@as(f64, 0.25), objc.msg(f64, win.nswindow, "alphaValue", .{}), 1e-6);
    // Clamped, as on Windows.
    win.setOpacity(3);
    try testing.expectApproxEqAbs(@as(f64, 1), objc.msg(f64, win.nswindow, "alphaValue", .{}), 1e-6);

    // The room for a window beside it, where there is a screen at all.
    const screens = objc.msg(objc.Object, objc.class("NSScreen"), "screens", .{});
    if (objc.msg(objc.NSUInteger, screens, "count", .{}) > 0) {
        const m = win.monitorSize();
        try testing.expect(m[0] > 0 and m[1] > 0);
    }
}

test "hide_caption_buttons hides only a hidden title bar's lights, keeping the frame" {
    const app = try makeApp(testing.allocator);
    defer freeApp(app);
    var p: Page = .{};
    const content = @import("window.zig").Content{ .view = .init(&p, Page.view) };
    const normal = try app.newWindow(.{ .visible = false, .hide_caption_buttons = true, .content = content });
    const lights = try app.newWindow(.{ .visible = false, .title_bar = .hidden, .content = content });
    const custom = try app.newWindow(.{
        .visible = false,
        .title_bar = .hidden,
        .hide_caption_buttons = true,
        .traffic_lights = .{ .x = 24, .y = 24 },
        .content = content,
    });
    try testing.expectEqual(styleMask(lights), styleMask(custom));
    custom.setSize(640, 480);
    try testing.expect(!custom.can_place_lights and custom.lights == null);
    for ([_]*Window{ normal, lights, custom }) |win| {
        for (0..3) |i| {
            const b = objc.msg(objc.Object, win.nswindow, "standardWindowButton:", .{@as(objc.NSUInteger, i)});
            try testing.expectEqual(win == custom, objc.msg(objc.BOOL, b, "isHidden", .{}) == objc.YES);
        }
    }
}

test "traffic_lights puts the buttons in a taller bar, and clicks beside them reach the view" {
    const app = try makeApp(testing.allocator);
    defer freeApp(app);
    var p: Page = .{};
    const win = try app.newWindow(.{ .title = "lights", .width = 600, .height = 400, .visible = false, .title_bar = .hidden, .traffic_lights = .{ .x = 26, .y = 26 }, .content = .{ .view = .init(&p, Page.view) } });

    const check = struct {
        fn at(w: *Window) !void {
            var last_x: f64 = 0;
            for (0..3) |i| {
                const b = objc.msg(objc.Object, w.nswindow, "standardWindowButton:", .{@as(objc.NSUInteger, i)});
                const f = objc.msg(objc.CGRect, b, "frame", .{});
                const bar = objc.msg(objc.Object, b, "superview", .{});
                const bar_h = objc.msg(objc.CGRect, bar, "bounds", .{}).size.height;
                try testing.expectApproxEqAbs(@as(f64, 26), bar_h - (f.origin.y + f.size.height / 2), 0.5);
                if (i == 0) try testing.expectApproxEqAbs(@as(f64, 26), f.origin.x + f.size.width / 2, 0.5) //
                else try testing.expect(f.origin.x - last_x >= 16);
                last_x = f.origin.x;
            }
        }
    }.at;
    try check(win);
    // AppKit lays the title bar out again on a resize: they are put back.
    win.setSize(720, 480);
    try check(win);

    // In the strip, past the buttons but inside the grown title bar: the
    // view takes it, or a tab row there could never be clicked.
    const content = objc.msg(objc.Object, win.nswindow, "contentView", .{});
    const theme_frame = objc.msg(objc.Object, content, "superview", .{});
    const h = objc.msg(objc.CGRect, theme_frame, "bounds", .{}).size.height;
    const hit = objc.msg(?objc.Object, theme_frame, "hitTest:", .{objc.CGPoint{ .x = 300, .y = h - 40 }}) orelse return error.NoHit;
    try testing.expect(objc.msg(objc.BOOL, hit, "isDescendantOf:", .{content}) == objc.YES);
    // The hit view must also keep the press so its controls can handle it.
    try testing.expect(objc.msg(objc.BOOL, hit, "mouseDownCanMoveWindow", .{}) == objc.NO);
}

test "traffic_lights repairs a layout that finishes after its frame notification" {
    const pool = objc.Pool.push();
    defer pool.pop();
    const app = try makeApp(testing.allocator);
    defer freeApp(app);
    var p: Page = .{};
    const win = try app.newWindow(.{ .title = "lights", .width = 600, .height = 400, .visible = false, .title_bar = .hidden, .traffic_lights = .{ .x = 26, .y = 26 }, .content = .{ .view = .init(&p, Page.view) } });
    const green = objc.msg(objc.Object, win.nswindow, "standardWindowButton:", .{@as(objc.NSUInteger, 2)});
    const center = objc.msg(objc.Object, objc.class("NSNotificationCenter"), "defaultCenter", .{});

    @import("platform.zig").runFor(0.02);
    // Model a reentrant AppKit layout: notification first, then its final
    // green-button write while our placement guard suppresses more callbacks.
    // Repeated notifications must coalesce, not create a self-sustaining loop.
    for (0..3) |_| objc.msg(void, center, "postNotificationName:object:", .{ NSViewFrameDidChangeNotification, green });
    var frame = objc.msg(objc.CGRect, green, "frame", .{});
    frame.origin.y += 20;
    win.lights.?.placing = true;
    objc.msg(void, green, "setFrame:", .{frame});
    win.lights.?.placing = false;
    try testing.expectApproxEqAbs(frame.origin.y, objc.msg(objc.CGRect, green, "frame", .{}).origin.y, 0.5);
    @import("platform.zig").runFor(0.02);

    for (0..3) |i| {
        const b = objc.msg(objc.Object, win.nswindow, "standardWindowButton:", .{@as(objc.NSUInteger, i)});
        const bounds = objc.msg(objc.CGRect, b, "bounds", .{});
        const at = objc.msg(objc.CGPoint, b, "convertPoint:toView:", .{ objc.CGPoint{ .x = bounds.size.width / 2, .y = bounds.size.height / 2 }, @as(?objc.Object, null) });
        const height = objc.msg(objc.CGRect, win.nswindow, "frame", .{}).size.height;
        try testing.expectApproxEqAbs(@as(f64, 26), height - at.y, 0.5);
        try testing.expectApproxEqAbs(26 + @as(f64, @floatFromInt(i)) * win.lights.?.spacing, at.x, 0.5);
    }
    try testing.expect(!win.lights.?.pending);
    try testing.expect(!yes(win, "isVisible"));

    // A queued repair must be harmless when its window closes first.
    objc.msg(void, center, "postNotificationName:object:", .{ NSViewFrameDidChangeNotification, green });
    try testing.expect(win.lights.?.pending);
    win.close();
    @import("platform.zig").runFor(0.02);
    try testing.expectEqual(@as(usize, 0), app.windows.items.len);
}

extern "c" const NSViewFrameDidChangeNotification: objc.Object;

test "traffic_lights is left alone without a hidden title bar" {
    const app = try makeApp(testing.allocator);
    defer freeApp(app);
    var p: Page = .{};
    const win = try app.newWindow(.{ .title = "plain", .width = 300, .height = 200, .visible = false, .traffic_lights = .{ .x = 26, .y = 26 }, .content = .{ .view = .init(&p, Page.view) } });
    try testing.expect(win.lights == null);
}

test "traffic_lights centers in Context.title_bar_height and follows per-frame changes" {
    const BarView = struct {
        bar_h: f32 = 44,
        lights: ?ui.Point = null,

        fn view(self: *@This(), c: *ui.Context) void {
            c.title_bar_height = self.bar_h;
            c.traffic_lights = self.lights;
            ui.text(c, "bar", .{});
        }
    };
    const expectAt = struct {
        fn check(w: *Window, want_x: f64, want_y: f64) !void {
            const win_h = objc.msg(objc.CGRect, w.nswindow, "frame", .{}).size.height;
            const l = w.lights orelse return error.MissingLights;
            for (0..3) |i| {
                const b = objc.msg(objc.Object, w.nswindow, "standardWindowButton:", .{@as(objc.NSUInteger, i)});
                const bounds = objc.msg(objc.CGRect, b, "bounds", .{});
                const at = objc.msg(objc.CGPoint, b, "convertPoint:toView:", .{
                    objc.CGPoint{ .x = bounds.size.width / 2, .y = bounds.size.height / 2 },
                    @as(?objc.Object, null),
                });
                try testing.expectApproxEqAbs(want_y, win_h - at.y, 0.5);
                try testing.expectApproxEqAbs(want_x + @as(f64, @floatFromInt(i)) * l.spacing, at.x, 0.5);
            }
        }
    }.check;

    const app = try makeApp(testing.allocator);
    defer freeApp(app);
    var v: BarView = .{};
    const win = try app.newWindow(.{ .title = "bar", .width = 600, .height = 400, .visible = false, .title_bar = .hidden, .content = .{ .view = .init(&v, BarView.view) } });

    try testing.expect(win.lights != null);
    try expectAt(win, 22, 22);
    const content = objc.msg(objc.Object, win.nswindow, "contentView", .{});
    const theme_frame = objc.msg(objc.Object, content, "superview", .{});
    const h = objc.msg(objc.CGRect, theme_frame, "bounds", .{}).size.height;
    const hit = objc.msg(?objc.Object, theme_frame, "hitTest:", .{objc.CGPoint{ .x = 300, .y = h - 36 }}) orelse return error.NoHit;
    try testing.expect(objc.msg(objc.BOOL, hit, "isDescendantOf:", .{content}) == objc.YES);

    v.bar_h = 52;
    win.surface.?.frame();
    try expectAt(win, 26, 26);

    v.bar_h = 34;
    win.surface.?.frame();
    try expectAt(win, @import("window_lights.zig").Lights.autoX(win.lights.?.default_x, 17), 17);

    v.lights = .{ .x = 24, .y = 21 };
    win.surface.?.frame();
    try expectAt(win, 24, 21);

    v.lights = null;
    v.bar_h = 28;
    win.surface.?.frame();
    try expectAt(win, win.lights.?.default_x, win.lights.?.default_y);
}

const wake = @import("ui/surface_wake.zig");

/// Closes a window whose surface has a wake queued `after` seconds out, as
/// the last window of a running app closes. Returns the wake's token. The
/// app is left running: `makeApp`'s `quit_on_last_window_closed = false`
/// keeps the close from quitting it (`stop:` and an event posted here).
fn closeWithWake(app: *App, p: *Page, after: f64) !?*anyopaque {
    const w = try app.newWindow(.{ .title = "closing", .width = 200, .height = 120, .visible = false, .content = .{ .view = .init(p, Page.view) } });
    const s = w.surface.?;
    wake.at(s, @import("ui/cf.zig").CACurrentMediaTime() + after);
    app.running = true;
    w.close();
    return wake.token(s);
}

test "a surface closed with a wake queued is freed when the app stops, though the wake never runs" {
    const app = try makeApp(testing.allocator);
    var p: Page = .{};
    // An hour off, so it never runs: the surface waits for it, and the
    // sweep (`freeApp`, as `App.destroy`) frees it.
    const id = try closeWithWake(app, &p, 3600);
    try testing.expect(wake.find(id) != null);
    app.running = false;
    freeApp(app);
    try testing.expect(wake.find(id) == null);
}

test "a wake that runs after its surface was freed finds nothing" {
    const app = try makeApp(testing.allocator);
    var p: Page = .{};
    const id = try closeWithWake(app, &p, 0);
    app.running = false;
    freeApp(app);
    try testing.expect(wake.find(id) == null);
    // The wake runs now, with no surface for its id.
    @import("platform.zig").runFor(0.05);
}

test "a surface closed with a wake queued is freed by the wake while the app runs" {
    const app = try makeApp(testing.allocator);
    var p: Page = .{};
    const id = try closeWithWake(app, &p, 0);
    // The wake is due now; a loaded machine may take a while to run it.
    var waited: f64 = 0;
    while (wake.find(id) != null and waited < 1) : (waited += 0.02) @import("platform.zig").runFor(0.02);
    try testing.expect(wake.find(id) == null);
    app.running = false;
    freeApp(app);
}

const Moves = struct {
    n: u32 = 0,
    fn onMove(ctx: *anyopaque, _: *Window) void {
        const m: *Moves = @ptrCast(@alignCast(ctx));
        m.n += 1;
    }
};

test "level and ignores_mouse are applied on a hidden window, on its screen, told when it moves" {
    const app = try makeApp(testing.allocator);
    defer freeApp(app);
    var p: Page = .{};
    var buf: [16]@import("screens.zig").Screen = undefined;
    const all = app.screens(&buf);
    const on: ?u32 = if (all.len > 0) all[0].id else null;
    var moves: Moves = .{};
    const feed = try app.newWindow(.{
        .title = "feed",
        .width = 320,
        .height = 180,
        .visible = false,
        .decorations = false,
        .level = .status,
        .ignores_mouse = true,
        .screen = on,
        .x = 40,
        .y = 30,
        .on_move = .{ .ctx = &moves, .func = Moves.onMove },
        .content = .{ .view = .init(&p, Page.view) },
    });
    try testing.expect(!feed.isVisible());
    try testing.expectEqual(@as(objc.NSInteger, 25), objc.msg(objc.NSInteger, feed.nswindow, "level", .{}));
    try testing.expectEqual(@import("window.zig").Level.status, feed.level());
    try testing.expect(yes(feed, "ignoresMouseEvents"));
    feed.setLevel(.screen_saver);
    try testing.expectEqual(@as(objc.NSInteger, 1000), objc.msg(objc.NSInteger, feed.nswindow, "level", .{}));
    feed.setIgnoresMouse(false);
    try testing.expect(!yes(feed, "ignoresMouseEvents"));
    // From the screen's top left.
    if (all.len > 0) {
        const f = feed.frame();
        try testing.expectApproxEqAbs(all[0].frame.x + 40, f.x, 0.5);
        try testing.expectApproxEqAbs(all[0].frame.y + 30, f.y, 0.5);
    }
    // Over a frame of its own, still hidden.
    feed.setFrame(.{ .x = 10, .y = 20, .width = 300, .height = 160 });
    const g = feed.frame();
    try testing.expectApproxEqAbs(@as(f64, 10), g.x, 0.5);
    try testing.expectApproxEqAbs(@as(f64, 160), g.height, 0.5);
    try testing.expect(moves.n > 0);
    try testing.expect(!feed.isVisible());
    // A plain window stacks normally and takes clicks.
    const plain = try app.newWindow(.{ .title = "plain", .width = 200, .height = 120, .visible = false, .content = .{ .view = .init(&p, Page.view) } });
    try testing.expectEqual(@import("window.zig").Level.normal, plain.level());
    try testing.expect(!yes(plain, "ignoresMouseEvents"));
    // An island window sits above the menu bar (.island = 26) and stays stationary.
    const isl = try app.newWindow(.{ .title = "island", .width = 280, .height = 38, .visible = false, .title_bar = .popover, .level = .island, .stationary = true, .content = .{ .view = .init(&p, Page.view) } });
    try testing.expectEqual(@import("window.zig").Level.island, isl.level());
    try testing.expect(objc.msg(objc.NSUInteger, isl.nswindow, "collectionBehavior", .{}) & (1 << 4) != 0);
    const mouse = Window.mouseLocation();
    try testing.expect(!std.math.isNan(mouse[0]) and !std.math.isNan(mouse[1]));
}

const Counter = struct {
    frames: u32 = 0,
    fn view(k: *Counter, c: *ui.Context) void {
        k.frames += 1;
        ui.text(c, "wake", .{});
    }
};

fn asker(w: *Window) void {
    std.Io.sleep(testing.io, .fromMilliseconds(20), .awake) catch {};
    w.redrawFromAnyThread();
    w.redrawFromAnyThread();
}

test "a window redrawn from another thread draws on the main thread" {
    const app = try makeApp(testing.allocator);
    defer freeApp(app);
    var k: Counter = .{};
    const w = try app.newWindow(.{ .title = "wake", .width = 200, .height = 120, .visible = false, .content = .{ .view = .init(&k, Counter.view) } });
    const th = try std.Thread.spawn(.{}, asker, .{w});
    th.join();
    try testing.expect(w.surface.?.wake_pending.load(.acquire));
    const before = k.frames;
    @import("platform.zig").runFor(0.2);
    try testing.expect(!w.surface.?.wake_pending.load(.acquire));
    // Hidden, the frame waits until it shows; either way it was asked for.
    try testing.expect(k.frames > before or w.surface.?.pending or w.surface.?.full_pending);
}

const Themed = struct {
    chosen: ?ui.Theme = null,
    seen: ?ui.Theme = null,
    fn view(self: *Themed, c: *ui.Context) void {
        c.theme_chosen = self.chosen;
        self.seen = c.theme;
        ui.text(c, "themed", .{});
    }
};

fn appearanceName(w: *Window) []const u8 {
    const a = objc.msg(objc.Object, w.nswindow, "effectiveAppearance", .{});
    return objc.fromNSString(objc.msg(?objc.Object, a, "name", .{}));
}

test "the view's theme choice draws that theme and sets the window's appearance" {
    const app = try makeApp(testing.allocator);
    defer freeApp(app);
    var p: Themed = .{ .chosen = ui.Theme.dark_theme };
    const w = try app.newWindow(.{ .title = "themed", .width = 200, .height = 120, .visible = false, .content = .{ .view = .init(&p, Themed.view) } });

    // The frame that made the window built the view again with the choice.
    try testing.expect(p.seen.?.dark);
    try testing.expectEqualStrings("NSAppearanceNameDarkAqua", appearanceName(w));

    w.setTheme(ui.Theme.light);
    w.surface.?.frame();
    try testing.expect(!p.seen.?.dark);
    try testing.expectEqualStrings("NSAppearanceNameAqua", appearanceName(w));
    w.setTheme(null);
    w.surface.?.frame();
    try testing.expect(p.seen.?.dark);
    try testing.expectEqualStrings("NSAppearanceNameDarkAqua", appearanceName(w));

    p.chosen = ui.Theme.light;
    w.surface.?.frame();
    try testing.expect(!p.seen.?.dark);
    try testing.expectEqualStrings("NSAppearanceNameAqua", appearanceName(w));

    // Auto hands the window back to the system's appearance.
    p.chosen = null;
    w.surface.?.frame();
    try testing.expect(objc.msg(?objc.Object, w.nswindow, "appearance", .{}) == null);
}

test "closing during a theme change stops the frame" {
    const Closing = struct {
        window: ?*Window = null,
        closing: bool = false,
        closed: bool = false,
        rebuilt_after_close: bool = false,

        fn view(self: *@This(), c: *ui.Context) void {
            if (self.closed) self.rebuilt_after_close = true;
            c.theme_chosen = if (self.closing) ui.Theme.dark_theme else null;
            if (self.closing) if (self.window) |w| {
                self.window = null;
                self.closed = true;
                w.close();
            };
            ui.text(c, "closing", .{});
        }
    };
    const app = try makeApp(testing.allocator);
    defer freeApp(app);
    var p: Closing = .{};
    p.window = try app.newWindow(.{ .title = "closing", .width = 200, .height = 120, .visible = false, .content = .{ .view = .init(&p, Closing.view) } });
    const surface = p.window.?.surface.?;
    const token = surface.token();
    p.closing = true;
    surface.frame();

    try testing.expect(p.closed);
    try testing.expect(!p.rebuilt_after_close);
    try testing.expectEqual(@as(usize, 0), app.windows.items.len);
    try testing.expect(wake.find(token) == null);
}

fn drawableSize(w: *Window) objc.CGSize {
    return objc.msg(objc.CGSize, w.surface.?.renderer.layer, "drawableSize", .{});
}

test "a window hidden lets its drawables go, as one covered does" {
    const app = try makeApp(testing.allocator);
    defer freeApp(app);
    var p: Page = .{};
    const w = try app.newWindow(.{ .title = "hidden", .width = 200, .height = 120, .visible = false, .content = .{ .view = .init(&p, Page.view) } });
    const s = w.surface.?;
    // As if it had been shown and drawn: the window itself stays off screen.
    s.is_visible = true;
    try testing.expect(drawableSize(w).width > 1);

    // One point square, in pixels at the surface's scale.
    const point: f64 = @max(1, @round(s.scale));
    w.hide();
    try testing.expect(!s.is_visible);
    try testing.expect(s.released);
    try testing.expect(s.pending);
    try testing.expectEqual(point, drawableSize(w).width);
    try testing.expectEqual(point, drawableSize(w).height);

    // AppKit's occlusion change, when it comes, finds nothing more to do.
    s.occlusionChanged();
    try testing.expect(s.released);
    try testing.expectEqual(point, drawableSize(w).width);
}
