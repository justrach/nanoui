//! Menus built and rebuilt without the app running (macOS): lazy
//! submenus, filled when they open; the app menu's Settings…, there when
//! the app has settings and answered by its delegate.
const std = @import("std");
const objc = @import("../objc.zig");
const menu = @import("../menu.zig");
const testing = std.testing;

fn titleAt(m: objc.Object, i: usize) []const u8 {
    const it = objc.msg(objc.Object, m, "itemAtIndex:", .{@as(objc.NSInteger, @intCast(i))});
    return objc.fromNSString(objc.msg(?objc.Object, it, "title", .{}));
}

fn count(m: objc.Object) usize {
    return @intCast(objc.msg(objc.NSInteger, m, "numberOfItems", .{}));
}

test "setSubmenu replaces children" {
    const pool = objc.Pool.push();
    defer pool.pop();
    const m = try menu.Menu.create(testing.allocator, "Test", &.{
        .{ .label = "Bookmarks", .id = "marks", .submenu = &.{
            .{ .label = "A", .id = "a" },
            .{ .label = "Folder", .id = "folder", .submenu = &.{.{ .label = "Deep", .id = "deep" }} },
        } },
        .{ .label = "Other", .id = "other" },
    });
    defer m.destroy();
    const marks = m.item("marks").?;
    try testing.expect(m.item("deep") != null);
    try marks.setSubmenu(&.{ .{ .label = "C", .id = "c" }, .separator, .{ .label = "D", .id = "d", .image_symbol = "star" } });
    const sub = marks.submenu.?;
    try testing.expectEqual(@as(usize, 3), count(sub));
    try testing.expectEqualStrings("C", titleAt(sub, 0));
    try testing.expectEqualStrings("D", titleAt(sub, 2));
    // The old items are gone, however deep; the others stay.
    try testing.expect(m.item("a") == null and m.item("folder") == null and m.item("deep") == null);
    try testing.expect(m.item("c") != null and m.item("other") != null);
    try testing.expectEqual(@as(usize, 4), m.items.items.len); // marks, other, c, d
}

const Opened = struct {
    n: u32 = 0,
    fn fill(s: *Opened, it: *menu.Item) void {
        s.n += 1;
        it.setSubmenu(&.{.{ .label = "Recent", .id = "recent" }}) catch {};
    }
};

test "on_open fills the submenu before it shows" {
    const pool = objc.Pool.push();
    defer pool.pop();
    var opened: Opened = .{};
    const m = try menu.Menu.create(testing.allocator, "Test", &.{
        .{ .label = "History", .id = "history", .submenu = &.{}, .on_open = .of(&opened, Opened.fill) },
    });
    defer m.destroy();
    const sub = m.item("history").?.submenu.?;
    // AppKit asks the menu's delegate as it opens.
    const delegate = objc.msg(objc.Object, sub, "delegate", .{});
    objc.msg(void, delegate, "menuNeedsUpdate:", .{sub});
    try testing.expectEqual(@as(u32, 1), opened.n);
    try testing.expectEqualStrings("Recent", titleAt(sub, 0));
    m.item("recent").?.setAccelerator("Cmd+Shift+H");
    const ns = m.item("recent").?.ns;
    try testing.expectEqualStrings("h", objc.fromNSString(objc.msg(?objc.Object, ns, "keyEquivalent", .{})));
}

/// A menu's items by title, a separator as "-".
fn expectItems(m: objc.Object, want: []const []const u8) !void {
    try testing.expectEqual(want.len, count(m));
    for (want, 0..) |w, i| {
        const it = objc.msg(objc.Object, m, "itemAtIndex:", .{@as(objc.NSInteger, @intCast(i))});
        try testing.expectEqualStrings(w, if (objc.msg(objc.BOOL, it, "isSeparatorItem", .{})) "-" else titleAt(m, i));
    }
}

fn submenuAt(m: objc.Object, i: usize) objc.Object {
    const it = objc.msg(objc.Object, m, "itemAtIndex:", .{@as(objc.NSInteger, @intCast(i))});
    return objc.msg(objc.Object, it, "submenu", .{});
}

const app_menu = [_][]const u8{ "About Test", "-", "Hide Test", "Hide Others", "Show All", "-", "Quit Test" };
const app_menu_settings = [_][]const u8{ "About Test", "-", "Settings…", "-", "Hide Test", "Hide Others", "Show All", "-", "Quit Test" };

test "the app menu has Settings… after About only when the app has settings" {
    const pool = objc.Pool.push();
    defer pool.pop();
    const without = try menu.Menu.create(testing.allocator, "Test", &.{.{ .role = .app_menu }});
    defer without.destroy();
    try expectItems(submenuAt(without.ns, 0), &app_menu);
    const with = try menu.Menu.createWith(testing.allocator, "Test", &.{.{ .role = .app_menu }}, .{ .settings = true });
    defer with.destroy();
    try expectItems(submenuAt(with.ns, 0), &app_menu_settings);
}

test "Settings… is ⌘, and goes to the app's delegate, wherever it is placed" {
    const pool = objc.Pool.push();
    defer pool.pop();
    const m = try menu.Menu.create(testing.allocator, "Test", &.{
        .{ .label = "File", .submenu = &.{.{ .role = .settings, .id = "settings" }} },
    });
    defer m.destroy();
    const ns = m.item("settings").?.ns;
    try testing.expectEqualStrings("Settings…", objc.fromNSString(objc.msg(?objc.Object, ns, "title", .{})));
    try testing.expectEqualStrings(",", objc.fromNSString(objc.msg(?objc.Object, ns, "keyEquivalent", .{})));
    try testing.expectEqual(menu.mod_cmd, objc.msg(objc.NSUInteger, ns, "keyEquivalentModifierMask", .{}));
    try testing.expectEqual(objc.sel("nanouiSettings:"), objc.msg(objc.SEL, ns, "action", .{}));
    // No target: AppKit sends it up the responder chain, to the app's delegate.
    try testing.expect(objc.msg(?objc.Object, ns, "target", .{}) == null);
}

const app_mod = @import("../app.zig");

/// `App.create`, hidden; `arena` and `env` outlive it.
fn hiddenApp(arena: *std.heap.ArenaAllocator, env: *std.process.Environ.Map, options: app_mod.Options) !*app_mod.App {
    return app_mod.App.create(@as(std.process.Init, .{
        .minimal = .{ .environ = .empty, .args = .{ .vector = &.{ "settings-test", "--nanoui-hidden" } } },
        .arena = arena,
        .gpa = testing.allocator,
        .io = testing.io,
        .environ_map = env,
        .preopens = .empty,
    }), options);
}

const Settings = struct {
    opened: u32 = 0,
    clicked: u32 = 0,
    fn open(ctx: ?*anyopaque) void {
        const s: *Settings = @ptrCast(@alignCast(ctx.?));
        s.opened += 1;
    }
    fn click(s: *Settings, _: *menu.Item) void {
        s.clicked += 1;
    }
};

test "on_settings: the app menu's Settings… calls it, through the app's delegate" {
    const pool = objc.Pool.push();
    defer pool.pop();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var s: Settings = .{};
    const app = try hiddenApp(&arena, &env, .{ .name = "Test", .ctx = &s, .on_settings = Settings.open });
    defer app.destroy();
    const sub = submenuAt(app.main_menu.?.ns, 0);
    try expectItems(sub, &app_menu_settings);
    // Chosen as a click chooses it: its action, with no target, finds the delegate.
    objc.msg(void, sub, "performActionForItemAtIndex:", .{@as(objc.NSInteger, 2)});
    try testing.expectEqual(@as(u32, 1), s.opened);
    try testing.expect(objc.msg(objc.BOOL, objc.msg(objc.Object, sub, "itemAtIndex:", .{@as(objc.NSInteger, 2)}), "isEnabled", .{}));
    // ⌘, as AppKit offers it to the menu bar first (keyDown, 43: the comma's key).
    const ev = objc.msg(objc.Object, objc.class("NSEvent"), "keyEventWithType:location:modifierFlags:timestamp:windowNumber:context:characters:charactersIgnoringModifiers:isARepeat:keyCode:", .{
        @as(objc.NSUInteger, 10), objc.CGPoint{}, menu.mod_cmd, @as(f64, 0), @as(objc.NSInteger, 0), @as(?objc.Object, null), objc.nsString(","), objc.nsString(","), objc.NO, @as(u16, 43),
    });
    try testing.expect(objc.msg(objc.BOOL, app.main_menu.?.ns, "performKeyEquivalent:", .{ev}));
    try testing.expectEqual(@as(u32, 2), s.opened);
}

test "without on_settings the app menu is as it was, and a Settings… named without a click is disabled" {
    const pool = objc.Pool.push();
    defer pool.pop();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var s: Settings = .{};
    const app = try hiddenApp(&arena, &env, .{ .name = "Test", .ctx = &s });
    defer app.destroy();
    try expectItems(submenuAt(app.main_menu.?.ns, 0), &app_menu);
    try app.setMenu(&.{
        .{ .role = .app_menu },
        .{ .label = "Tools", .submenu = &.{
            .{ .role = .settings, .id = "plain" },
            .{ .role = .settings, .id = "own", .label = "Options…", .click = .of(&s, Settings.click) },
        } },
    });
    try expectItems(submenuAt(app.main_menu.?.ns, 0), &app_menu);
    const plain = app.menuItem("plain").?.ns;
    try testing.expect(!objc.msg(objc.BOOL, plain, "isEnabled", .{}));
    // One with a click of its own is the app's: enabled, and the click runs.
    const own = app.menuItem("own").?.ns;
    try testing.expect(objc.msg(objc.BOOL, own, "isEnabled", .{}));
    try testing.expectEqualStrings("Options…", objc.fromNSString(objc.msg(?objc.Object, own, "title", .{})));
    const tools = submenuAt(app.main_menu.?.ns, 1);
    objc.msg(void, tools, "performActionForItemAtIndex:", .{@as(objc.NSInteger, 1)});
    try testing.expectEqual(@as(u32, 1), s.clicked);
    // The delegate, asked anyway, has nothing to call.
    objc.msg(void, app.delegate, "nanouiSettings:", .{@as(?objc.Object, null)});
    try testing.expectEqual(@as(u32, 0), s.opened);
}
