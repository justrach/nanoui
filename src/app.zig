//! The application: lifecycle, the menu bar, tray icons, bound services, timers.
const std = @import("std");
const objc = @import("objc.zig");
const tsgen = @import("tsgen.zig");
const dev = @import("dev.zig");
const window_mod = @import("window.zig");
const ipc = @import("ipc.zig").ipc(window_mod.Window, App);
const menu_mod = @import("menu.zig");
const tray_mod = @import("tray.zig");
const Window = window_mod.Window;
const launch_mod = @import("app_launch.zig");
const global_shortcuts = @import("global_shortcuts_mac.zig");
const Shortcut = @import("ui/input.zig").Shortcut;

pub const Options = struct {
    name: []const u8 = "nanoui",
    /// Allow the macOS runtime to install Zig's debug signal handlers.
    runtime_segfault_handler: bool = true,
    /// Quit when the last window closes.
    quit_on_last_window_closed: bool = true,
    /// Given to the hooks below.
    ctx: ?*anyopaque = null,
    /// Links the system asks the app to open (the default browser's).
    on_open_urls: ?*const fn (ctx: ?*anyopaque, urls: []const []const u8) void = null,
    /// The Dock icon was clicked with no non-minimized window on screen; if a
    /// window is minimized in the Dock, nanoui restores it instead of opening
    /// a second window and calls `on_reopen` only when no window remains.
    on_reopen: ?*const fn (ctx: ?*anyopaque) void = null,
    /// The Dock icon's menu, above the system's items.
    dock_menu: ?[]const menu_mod.MenuItem = null,
    /// Asked before any quit takes effect (including the native Quit command).
    /// False leaves the app running; after asynchronous confirmation, call
    /// `quit` again and return true only once it is safe to terminate.
    should_terminate: ?*const fn (ctx: ?*anyopaque) bool = null,
    /// The app is about to quit (⌘Q, its last window, `quit`): save what must be saved.
    on_terminate: ?*const fn (ctx: ?*anyopaque) void = null,
    /// Handoff from another device: the page's address.
    on_continue_activity: ?*const fn (ctx: ?*anyopaque, url: []const u8) void = null,
    /// The app became active (true) or stopped being active.
    on_active: ?*const fn (ctx: ?*anyopaque, active: bool) void = null,
    /// What the About panel (the menu's `.about` role, `showAbout`) shows.
    about: extras.About = .{},
    /// Settings… (⌘,), the menu's `.settings` role, calls this. Set, the
    /// app menu has it after About; null, the app menu has none, and a
    /// `.settings` item the menu bar names without a click is disabled.
    on_settings: ?*const fn (ctx: ?*anyopaque) void = null,
    /// `.accessory`: a menu bar app (a tray, `LSUIElement`), with no Dock
    /// icon and no menu bar of its own, which can still show windows: it
    /// does not come forward at launch, and a window it shows comes
    /// forward with `Window.focus`. `.regular`: a Dock icon and menus,
    /// whatever the bundle's Info.plist says.
    activation: Activation = .regular,
};

const extras = @import("app_extras.zig");
pub const About = extras.About;
pub const Presentation = extras.Presentation;
pub const Screen = @import("screens.zig").Screen;
pub const Activation = enum { regular, accessory };

/// `NSApplicationActivationPolicy`: regular (0), accessory (1), or
/// prohibited (2) for hidden runs, which never show anything.
pub fn activationPolicy(hidden: bool, activation: Activation) objc.NSInteger {
    if (hidden) return 2;
    return switch (activation) {
        .regular => 0,
        .accessory => 1,
    };
}

test "activation policies: accessory apps have no Dock icon, hidden runs nothing" {
    try std.testing.expectEqual(@as(objc.NSInteger, 0), activationPolicy(false, .regular));
    try std.testing.expectEqual(@as(objc.NSInteger, 1), activationPolicy(false, .accessory));
    try std.testing.expectEqual(@as(objc.NSInteger, 2), activationPolicy(true, .accessory));
    try std.testing.expectEqual(@as(objc.NSInteger, 2), activationPolicy(true, .regular));
}

pub const App = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    options: Options,
    nsapp: objc.Object,
    delegate: objc.Object,
    windows: std.ArrayList(*Window) = .empty,
    services: std.StringHashMapUnmanaged(ipc.Service) = .empty,
    events: std.ArrayList(tsgen.Service) = .empty,
    main_menu: ?*menu_mod.Menu = null,
    dock_menu: ?*menu_mod.Menu = null,
    trays: std.ArrayList(*tray_mod.Tray) = .empty,
    /// The generated client, built once on first request.
    client_js: ?[]u8 = null,
    flags: dev.Flags = .{},
    running: bool = false,
    stopping: bool = false,
    /// `NANOUI_DEBUG=1`: log windows' ids and frames, for tools and tests.
    debug: bool = false,
    /// Files the system asks the app to open (Finder's Open With, `open -a`,
    /// a file named when it was launched); without it they're ignored.
    open_files: ?OpenFiles = null,
    /// Opened in the background by an update's restart (`NANOUI_RESTORE=quiet`,
    /// update_auto.zig): until it has finished launching, the app doesn't
    /// activate and its windows open behind; the updater puts them back.
    quiet: bool = false,
    /// Told when the app goes out of sight: it resigns active, or a window
    /// hides or is covered (an update waiting may go in).
    away_hook: ?AwayHook = null,
    /// AppKit's launch: finished by `run`, or before it by a dialog
    /// (`app_launch.zig`); its work (activation) is done once.
    launch: launch_mod.State = .{},
    global_shortcuts: global_shortcuts.Registry = .{},

    pub const AwayHook = struct {
        ctx: *anyopaque,
        func: *const fn (ctx: *anyopaque) void,
    };

    pub fn wentAway(self: *App) void {
        if (self.away_hook) |h| h.func(h.ctx);
    }

    pub const OpenFiles = struct {
        ctx: *anyopaque,
        /// The files' paths, valid for the call.
        func: *const fn (ctx: *anyopaque, paths: []const []const u8) void,
    };

    /// iPad's New Window (`ios/scenes.zig`): the system doesn't ask for windows here.
    pub fn onNewWindow(_: *App, _: *anyopaque, _: *const fn (ctx: *anyopaque, app: *App) void) void {}

    /// Takes the files the system asks the app to open.
    pub fn onOpenFiles(self: *App, ctx: *anyopaque, func: *const fn (ctx: *anyopaque, paths: []const []const u8) void) void {
        self.open_files = .{ .ctx = ctx, .func = func };
    }

    pub const GlobalShortcut = global_shortcuts.Registration;
    pub const GlobalShortcutCallback = global_shortcuts.Callback;

    pub fn registerGlobalShortcut(self: *App, shortcut: Shortcut, callback: GlobalShortcutCallback) !GlobalShortcut {
        return global_shortcuts.registerApp(self, shortcut, callback);
    }

    pub fn unregisterGlobalShortcut(self: *App, registration: GlobalShortcut) !void {
        try global_shortcuts.unregisterApp(self, registration);
    }

    /// Creates the app. Call from `main`, on the main thread.
    pub fn create(init: anytype, options: Options) !*App {
        if (@TypeOf(init) == std.process.Init.Minimal) {
            if (@import("rt.zig").enabled) {
                const Ext = struct {
                    extern fn nanoui_rt_app_create_minimal(min_ptr: *const std.process.Init.Minimal, opts_ptr: *const Options, out: **App) callconv(.c) u8;
                };
                var out: *App = undefined;
                if (Ext.nanoui_rt_app_create_minimal(&init, &options, &out) != 0) return error.AppInitFailed;
                return out;
            }
            return @import("rt.zig").createFromMinimal(init, options);
        }
        if (@import("rt.zig").enabled) {
            const Ext = struct {
                extern fn nanoui_rt_app_create(init_ptr: *const std.process.Init, opts_ptr: *const Options, out: **App) callconv(.c) u8;
            };
            var out: *App = undefined;
            if (Ext.nanoui_rt_app_create(&init, &options, &out) != 0) return error.AppInitFailed;
            return out;
        }
        return createImpl(init, options);
    }

    pub fn createImpl(init: std.process.Init, options: Options) !*App {
        if (!objc.isMainThread()) return error.NotMainThread;
        const gpa = init.gpa;
        const self = try gpa.create(App);
        errdefer gpa.destroy(self);

        const flags = try dev.Flags.parse(init);

        const nsapp = objc.msg(objc.Object, objc.class("NSApplication"), "sharedApplication", .{});
        const delegate = objc.msg(objc.Object, delegateClass(), "new", .{});
        objc.setZig(delegate, self);

        self.* = .{
            .gpa = gpa,
            .io = init.io,
            .options = options,
            .nsapp = nsapp,
            .delegate = delegate,
            .flags = flags,
            .debug = init.environ_map.get("NANOUI_DEBUG") != null,
            .quiet = std.mem.eql(u8, init.environ_map.get("NANOUI_RESTORE") orelse "", "quiet"),
        };
        // A plain binary (not an .app bundle) still gets a Dock icon and
        // menus; an accessory app (a menu bar app) neither; hidden runs
        // (tests, snapshots) get neither, nor focus.
        _ = objc.msg(objc.BOOL, nsapp, "setActivationPolicy:", .{activationPolicy(flags.hidden, options.activation)});
        objc.msg(void, nsapp, "setDelegate:", .{delegate});
        try self.setMenu(&default_menu);
        // New code from an object file, as it is rebuilt (hot.zig).
        if (flags.hot orelse init.environ_map.get("NANOUI_HOT")) |object| {
            const hot = @import("hot.zig");
            if (hot.supported) hot.startImpl(self, object) catch |e| std.debug.print("nanoui: hot reloading is off: {s}\n", .{@errorName(e)});
        }
        return self;
    }

    /// Every connected screen, the primary first (`screens.zig`).
    pub fn screens(_: *const App, out: []Screen) []Screen {
        return @import("screens.zig").list(out);
    }

    /// The standard About panel, with `Options.about`'s name, version and icon.
    pub fn showAbout(self: *App) void {
        extras.showAbout(self.nsapp, self.options.about, self.options.name);
    }

    /// Adds a file to the system's recent documents (Open Recent, the
    /// Dock icon's menu).
    pub fn addRecentDocument(_: *App, path: []const u8) void {
        extras.addRecentDocument(path);
    }

    pub fn clearRecentDocuments(_: *App) void {
        extras.clearRecentDocuments();
    }

    /// Hides the menu bar and the Dock (or lets them come back at the
    /// screen's edge) while the app is active: a full-screen view over a
    /// whole screen. `.{}` puts them back. Not when hidden.
    pub fn setPresentationOptions(self: *App, p: Presentation) void {
        if (self.flags.hidden) return;
        objc.msg(void, self.nsapp, "setPresentationOptions:", .{p.mask()});
    }

    pub fn destroy(self: *App) void {
        if (@import("rt.zig").enabled) {
            const Ext = struct {
                extern fn nanoui_rt_app_destroy(app: *App) callconv(.c) void;
            };
            return Ext.nanoui_rt_app_destroy(self);
        }
        self.destroyImpl();
    }

    pub fn destroyImpl(self: *App) void {
        // A reload after this must not look for the app's windows.
        if (@import("hot.zig").supported) @import("hot.zig").detachImpl(self);
        while (self.windows.items.len > 0) {
            const w = self.windows.items[self.windows.items.len - 1];
            w.close();
        }
        // Surfaces closed with ticks or wakes queued, which won't run now.
        @import("ui/surface_wake.zig").sweep();
        self.windows.deinit(self.gpa);
        self.services.deinit(self.gpa);
        self.events.deinit(self.gpa);
        for (self.trays.items) |t| t.destroy();
        self.trays.deinit(self.gpa);
        if (self.main_menu) |m| m.destroy();
        if (self.dock_menu) |m| m.destroy();
        if (self.client_js) |js| self.gpa.free(js);
        self.global_shortcuts.deinit(self.gpa);
        objc.setZig(self.delegate, null);
        objc.msg(void, self.nsapp, "setDelegate:", .{@as(?objc.Object, null)});
        objc.release(self.delegate);
        self.gpa.destroy(self);
    }

    /// Binds a service: pages call its methods as `Name.method(...)`
    /// through the generated client (`nanoui.js`).
    pub fn bind(self: *App, service: anytype) !void {
        const T = @typeInfo(@TypeOf(service)).pointer.child;
        const svc = ipc.service(T, service);
        try self.services.put(self.gpa, svc.name, svc);
    }

    /// Declares a typed event (`nanoui.Event(...)`) for the generated client.
    pub fn registerEvent(self: *App, comptime E: type) !void {
        try self.events.append(self.gpa, E.client);
    }

    pub fn newWindow(self: *App, options: window_mod.Options) !*Window {
        if (@import("rt.zig").enabled) {
            const Ext = struct {
                extern fn nanoui_rt_app_new_window(app: *App, opts_ptr: *const window_mod.Options, out: **Window) callconv(.c) u8;
            };
            var out: *Window = undefined;
            if (Ext.nanoui_rt_app_new_window(self, &options, &out) != 0) return error.WindowInitFailed;
            return out;
        }
        return self.newWindowImpl(options);
    }

    pub fn newWindowImpl(self: *App, options: window_mod.Options) !*Window {
        const w = try Window.create(self, options);
        errdefer w.close();
        try self.windows.append(self.gpa, w);
        return w;
    }

    pub fn removeWindow(self: *App, w: *Window) void {
        for (self.windows.items, 0..) |item, i| {
            if (item == w) {
                _ = self.windows.orderedRemove(i);
                break;
            }
        }
        if (self.windows.items.len == 0 and self.options.quit_on_last_window_closed and self.running) self.quit();
    }

    /// Runs the event loop until the app quits. With
    /// `--nanoui-generate=<dir>` it writes the client instead and returns.
    pub fn run(self: *App) !void {
        if (@import("rt.zig").enabled) {
            const Ext = struct {
                extern fn nanoui_rt_app_run(app: *App) callconv(.c) u8;
            };
            if (Ext.nanoui_rt_app_run(self) != 0) return error.AppRunFailed;
            return;
        }
        return self.runImpl();
    }

    pub fn runImpl(self: *App) !void {
        if (self.flags.generate_dir) |dir| return self.writeClient(dir);
        if (self.flags.snapshot) |path| return dev.snapshot(self, path);
        // Quit before the loop started: nothing to run.
        if (self.stopping) return;
        self.running = true;
        const steps = self.flags.play;
        var player: @import("play.zig").Player(App) = undefined;
        if (steps) |script| player.start(self, script);
        defer if (steps != null) player.stop();
        // `run` finishes launching, unless a dialog already did (`app_launch.zig`).
        self.launch.finished = true;
        objc.msg(void, self.nsapp, "run", .{});
        self.running = false;
    }

    /// Stops the event loop; `run` returns once the current event is handled.
    pub fn quit(self: *App) void {
        if (self.stopping) return;
        if (self.options.should_terminate) |f| if (!f(self.options.ctx)) return;
        self.stopping = true;
        if (self.options.on_terminate) |f| f(self.options.ctx);
        if (!self.running) return;
        objc.msg(void, self.nsapp, "stop:", .{@as(?objc.Object, null)});
        // `stop:` takes effect after the next event: post one.
        const ev = objc.msg(objc.Object, objc.class("NSEvent"), "otherEventWithType:location:modifierFlags:timestamp:windowNumber:context:subtype:data1:data2:", .{
            @as(objc.NSUInteger, 15), objc.CGPoint{}, @as(objc.NSUInteger, 0), @as(f64, 0), @as(objc.NSInteger, 0), @as(?objc.Object, null), @as(i16, 0), @as(objc.NSInteger, 0), @as(objc.NSInteger, 0),
        });
        objc.msg(void, self.nsapp, "postEvent:atStart:", .{ ev, objc.YES });
    }

    /// The generated JavaScript client, served to pages at `/nanoui.js`.
    pub fn clientJs(self: *App) ![]const u8 {
        if (self.client_js) |js| return js;
        var aw: std.Io.Writer.Allocating = .init(self.gpa);
        errdefer aw.deinit();
        try aw.writer.writeAll(tsgen.runtime_js);
        var it = self.services.valueIterator();
        while (it.next()) |svc| try aw.writer.writeAll(svc.client.js);
        for (self.events.items) |e| try aw.writer.writeAll(e.js);
        self.client_js = try aw.toOwnedSlice();
        return self.client_js.?;
    }

    /// The generated declarations of the client (`nanoui.d.ts`).
    pub fn clientDts(self: *App, gpa: std.mem.Allocator) ![]u8 {
        var aw: std.Io.Writer.Allocating = .init(gpa);
        errdefer aw.deinit();
        try aw.writer.writeAll(tsgen.runtime_dts);
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(gpa);
        var parts: std.ArrayList(tsgen.Service) = .empty;
        defer parts.deinit(gpa);
        // Services sorted by name, so the output is stable.
        var it = self.services.valueIterator();
        while (it.next()) |svc| try parts.append(gpa, svc.client);
        std.mem.sort(tsgen.Service, parts.items, {}, struct {
            fn lt(_: void, x: tsgen.Service, y: tsgen.Service) bool {
                return std.mem.lessThan(u8, x.dts, y.dts);
            }
        }.lt);
        try parts.appendSlice(gpa, self.events.items);
        for (parts.items) |p| {
            for (p.decls) |d| {
                if ((try seen.getOrPut(gpa, d.name)).found_existing) continue;
                try aw.writer.print("\n{s}\n", .{d.source});
            }
        }
        for (parts.items) |p| try aw.writer.print("\n{s}", .{p.dts});
        return aw.toOwnedSlice();
    }

    fn writeClient(self: *App, dir_path: []const u8) !void {
        const cwd = std.Io.Dir.cwd();
        try cwd.createDirPath(self.io, dir_path);
        var dir = try cwd.openDir(self.io, dir_path, .{});
        defer dir.close(self.io);
        const dts = try self.clientDts(self.gpa);
        defer self.gpa.free(dts);
        try dir.writeFile(self.io, .{ .sub_path = "nanoui.d.ts", .data = dts });
        try dir.writeFile(self.io, .{ .sub_path = "nanoui.js", .data = try self.clientJs() });
        std.log.info("nanoui: wrote {s}/nanoui.js and nanoui.d.ts", .{dir_path});
    }

    /// From any thread: calls `func(ctx)` on the main thread soon. True
    /// when the call is queued; false when it never will run (on the Mac
    /// GCD's main queue always takes it), so a caller that keeps a "wake in
    /// flight" flag can lower it and retry.
    pub fn onMain(ctx: ?*anyopaque, func: *const fn (?*anyopaque) callconv(.c) void) bool {
        objc.dispatchMain(ctx, func);
        return true;
    }

    /// Calls `func(ctx)` on the main thread after `ms` milliseconds.
    pub fn after(ms: u64, ctx: ?*anyopaque, func: *const fn (?*anyopaque) callconv(.c) void) void {
        objc.dispatchAfter(ms * std.time.ns_per_ms, ctx, func);
    }

    /// Main thread only: calls `func(ctx)` once the current event (and any
    /// frame it runs) is done, in every run loop mode: also under a modal
    /// dialog or a menu being tracked, unlike `onMain`/`after`, whose GCD
    /// main-queue blocks all wait while one of them runs a modal. Where to
    /// open the dialogs and context menus a view asked for.
    pub fn soon(ctx: ?*anyopaque, func: *const fn (?*anyopaque) callconv(.c) void) void {
        @import("cf_soon.zig").soon(ctx, func);
    }

    /// Replaces the menu bar with one built from `template`.
    pub fn setMenu(self: *App, template: []const menu_mod.MenuItem) !void {
        const settings = self.options.on_settings != null;
        const m = try menu_mod.Menu.createWith(self.gpa, self.options.name, template, .{ .settings = settings });
        // Settings… with nothing to call can't be chosen.
        if (!settings) for (m.items.items) |it| if (it.role == .settings and it.click == null) it.setEnabled(false);
        objc.msg(void, self.nsapp, "setMainMenu:", .{m.ns});
        if (m.windows_menu) |w| objc.msg(void, self.nsapp, "setWindowsMenu:", .{w});
        if (self.main_menu) |old| old.destroy();
        self.main_menu = m;
    }

    /// The menu bar's item whose template had `id`.
    pub fn menuItem(self: *App, id: []const u8) ?*menu_mod.Item {
        const m = self.main_menu orelse return null;
        return m.item(id);
    }

    /// Adds an icon to the menu bar's status area; it lives until removed
    /// with `Tray.destroy` or the app ends. Not when the app runs hidden.
    pub fn newTray(self: *App, opts: tray_mod.Options) !*tray_mod.Tray {
        // Headless runs (snapshots, scripts, tests) keep out of the menu bar.
        if (self.flags.hidden) return error.Hidden;
        const t = try tray_mod.Tray.create(self.gpa, self.options.name, opts);
        errdefer t.destroy();
        try self.trays.append(self.gpa, t);
        return t;
    }

    /// The menu every app starts with: the app menu (with Settings… when
    /// `Options.on_settings` is set), Edit, View, Window.
    pub const default_menu = [_]menu_mod.MenuItem{
        .{ .role = .app_menu },
        .{ .role = .edit_menu },
        .{ .role = .view_menu },
        .{ .role = .window_menu },
    };
};

/// The app's `NSApplicationDelegate`; its object carries the `App`.
pub fn delegateClass() objc.Class {
    return objc.defineClass(.{
        .name = "NanoUIAppDelegate",
        .protocols = &.{"NSApplicationDelegate"},
        .methods = &.{
            .{ .name = "applicationDidFinishLaunching:", .imp = &launch_mod.didFinishLaunching, .types = "v@:@" },
            .{ .name = "applicationShouldTerminate:", .imp = &shouldTerminate, .types = "Q@:@" },
            .{ .name = "applicationShouldHandleReopen:hasVisibleWindows:", .imp = &shouldReopen, .types = "c@:@c" },
            .{ .name = "application:openURLs:", .imp = &openURLs, .types = "v@:@@" },
            .{ .name = "applicationDockMenu:", .imp = &dockMenu, .types = "@@:@" },
            .{ .name = "application:continueUserActivity:restorationHandler:", .imp = &continueActivity, .types = "c@:@@@?" },
            .{ .name = "applicationDidBecomeActive:", .imp = &becameActive, .types = "v@:@" },
            .{ .name = "applicationDidResignActive:", .imp = &resignedActive, .types = "v@:@" },
            // The menu's About (`menu.zig`'s `.about` role).
            .{ .name = "nanouiAbout:", .imp = &aboutAction, .types = "v@:@" },
            // Its Settings… (`.settings`).
            .{ .name = "nanouiSettings:", .imp = &settingsAction, .types = "v@:@" },
        },
    });
}

fn shouldTerminate(self_obj: objc.Object, _: objc.SEL, _: objc.Object) callconv(.c) objc.NSUInteger {
    // AppKit would call exit(); stop the loop instead so `App.run` returns.
    if (objc.getZig(App, self_obj)) |app| app.quit();
    return 0; // NSTerminateCancel
}

pub const ReopenAction = enum { keep_visible, restore_minimized, call_reopen, appkit_default };

/// Chooses Dock-reopen handling from the app's own windows rather than
/// AppKit's `hasVisibleWindows:` flag, which is YES even when only a
/// miniaturized window exists.
pub fn decideReopen(has_on_screen: bool, has_minimized: bool, has_on_reopen: bool) ReopenAction {
    if (has_on_screen) return .keep_visible;
    if (has_minimized) return .restore_minimized;
    if (has_on_reopen) return .call_reopen;
    return .appkit_default;
}

fn shouldReopen(self_obj: objc.Object, _: objc.SEL, _: objc.Object, visible: objc.BOOL) callconv(.c) objc.BOOL {
    _ = visible;
    const app = objc.getZig(App, self_obj) orelse return objc.YES;
    var has_on_screen = false;
    var first_minimized: ?*Window = null;
    for (app.windows.items) |w| {
        if (w.closed) continue;
        const mini = objc.msg(objc.BOOL, w.nswindow, "isMiniaturized", .{});
        const vis = objc.msg(objc.BOOL, w.nswindow, "isVisible", .{});
        if (vis and !mini) has_on_screen = true;
        if (mini and first_minimized == null) first_minimized = w;
    }
    return switch (decideReopen(has_on_screen, first_minimized != null, app.options.on_reopen != null)) {
        .keep_visible => objc.YES,
        .restore_minimized => blk: {
            objc.msg(void, first_minimized.?.nswindow, "deminiaturize:", .{@as(?objc.Object, null)});
            first_minimized.?.focus();
            break :blk objc.NO;
        },
        .call_reopen => blk: {
            app.options.on_reopen.?(app.options.ctx);
            break :blk objc.NO;
        },
        .appkit_default => objc.YES,
    };
}

fn openURLs(self_obj: objc.Object, _: objc.SEL, _: objc.Object, urls: objc.Object) callconv(.c) void {
    const app = objc.getZig(App, self_obj) orelse return;
    if (app.open_files) |handler| {
        const pool = objc.Pool.push();
        defer pool.pop();
        var paths: std.ArrayList([]const u8) = .empty;
        defer paths.deinit(app.gpa);
        const n = objc.msg(objc.NSUInteger, urls, "count", .{});
        var i: objc.NSUInteger = 0;
        while (i < n) : (i += 1) {
            const url = objc.msg(objc.Object, urls, "objectAtIndex:", .{i});
            if (objc.msg(objc.BOOL, url, "isFileURL", .{}) == objc.NO) continue;
            const path = objc.fromNSString(objc.msg(?objc.Object, url, "path", .{}));
            if (path.len > 0) paths.append(app.gpa, path) catch {};
        }
        if (paths.items.len > 0) handler.func(handler.ctx, paths.items);
    }
    const f = app.options.on_open_urls orelse return;
    var arena: std.heap.ArenaAllocator = .init(app.gpa);
    defer arena.deinit();
    const n = objc.msg(objc.NSUInteger, urls, "count", .{});
    const list = arena.allocator().alloc([]const u8, n) catch return;
    for (list, 0..) |*s, i| {
        const url = objc.msg(objc.Object, urls, "objectAtIndex:", .{@as(objc.NSUInteger, i)});
        s.* = arena.allocator().dupe(u8, objc.fromNSString(objc.msg(?objc.Object, url, "absoluteString", .{}))) catch "";
    }
    f(app.options.ctx, list);
}

fn dockMenu(self_obj: objc.Object, _: objc.SEL, _: objc.Object) callconv(.c) ?objc.Object {
    const app = objc.getZig(App, self_obj) orelse return null;
    const template = app.options.dock_menu orelse return null;
    if (app.dock_menu == null) app.dock_menu = menu_mod.Menu.create(app.gpa, app.options.name, template) catch return null;
    return app.dock_menu.?.ns;
}

fn continueActivity(self_obj: objc.Object, _: objc.SEL, _: objc.Object, activity: objc.Object, _: ?*anyopaque) callconv(.c) objc.BOOL {
    const app = objc.getZig(App, self_obj) orelse return objc.NO;
    const f = app.options.on_continue_activity orelse return objc.NO;
    const url = objc.msg(?objc.Object, activity, "webpageURL", .{}) orelse return objc.NO;
    f(app.options.ctx, objc.fromNSString(objc.msg(?objc.Object, url, "absoluteString", .{})));
    return objc.YES;
}

fn becameActive(self_obj: objc.Object, _: objc.SEL, _: objc.Object) callconv(.c) void {
    const app = objc.getZig(App, self_obj) orelse return;
    app.quiet = false;
    if (app.options.on_active) |f| f(app.options.ctx, true);
}

fn aboutAction(self_obj: objc.Object, _: objc.SEL, _: ?objc.Object) callconv(.c) void {
    const app = objc.getZig(App, self_obj) orelse return;
    app.showAbout();
}

fn settingsAction(self_obj: objc.Object, _: objc.SEL, _: ?objc.Object) callconv(.c) void {
    const app = objc.getZig(App, self_obj) orelse return;
    if (app.options.on_settings) |f| f(app.options.ctx);
}

fn resignedActive(self_obj: objc.Object, _: objc.SEL, _: objc.Object) callconv(.c) void {
    const app = objc.getZig(App, self_obj) orelse return;
    if (app.options.on_active) |f| f(app.options.ctx, false);
    app.wentAway();
}
