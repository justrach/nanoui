//! The application on iOS: UIKit's lifecycle around nanoui's windows.
//!
//! `App.run` hands the main thread to `UIApplicationMain`, which never
//! returns. Windows made before it are shown once UIKit is up: the first
//! fills the screen, later ones cover it (`arrange`). With a scene
//! manifest in Info.plist (as `tools/ios/bundle.zig` writes it) a scene
//! delegate gets the screen; without one the app delegate does, as before
//! iOS 13. Headless runs (`--nanoui-snapshot`) render offscreen and never
//! start UIKit.
const std = @import("std");
const objc = @import("../objc.zig");
const dev = @import("../dev.zig");
const window_mod = @import("window.zig");
const menu_mod = @import("../menu_accel.zig");
const ui = @import("../ui/ui.zig");
const scenes = @import("scenes.zig");
const arrange_mod = @import("arrange.zig");
const tsgen = @import("../tsgen.zig");
const ipc = @import("../ipc.zig").ipc(Window, App);
const Window = window_mod.Window;

extern "c" fn UIApplicationMain(argc: c_int, argv: [*]?[*:0]u8, principal: ?objc.Object, delegate: ?objc.Object) c_int;
extern "c" fn _NSGetArgc() *c_int;
extern "c" fn _NSGetArgv() *[*]?[*:0]u8;

const activity_events = @import("../mobile_activity.zig");

pub const Options = struct {
    name: []const u8 = "nanoui",
    /// Reports the initial known state and subsequent foreground changes
    /// on the app thread while run is active. The callback context belongs
    /// to the app and must remain valid until run ends.
    on_activity: ?activity_events.Callback = null,
    /// Kept for the desktop's sake: iOS apps never quit themselves.
    quit_on_last_window_closed: bool = true,
    /// Given to `on_open_urls`: links that open the app, as on the desktop.
    ctx: ?*anyopaque = null,
    on_open_urls: ?*const fn (ctx: ?*anyopaque, urls: []const []const u8) void = null,
};

/// The one app: UIKit makes its delegates itself, by class name.
var current: ?*App = null;

pub const App = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    options: Options,
    activity_delivery: activity_events.Delivery = .{},
    windows: std.ArrayList(*Window) = .empty,
    main_menu: ?*menu_mod.Menu = null,
    /// What pages call (`ipc.zig`), and the client they load it through.
    services: std.StringHashMapUnmanaged(ipc.Service) = .empty,
    events: std.ArrayList(tsgen.Service) = .empty,
    client_js: ?[]u8 = null,
    /// Windows waiting for their own scene, and what makes one for the system's
    /// New Window (`scenes.zig`).
    pending_scenes: std.ArrayList(*Window) = .empty,
    on_new_window: ?struct { ctx: *anyopaque, func: *const fn (ctx: *anyopaque, app: *App) void } = null,
    answering_scene: bool = false,
    flags: dev.Flags = .{},
    /// The UIWindow nanoui's windows show in, once UIKit made it.
    uiwindow: ?objc.Object = null,
    /// Last active/interacted UIWindowScene for scene-scoped alerts and `⌘W`.
    last_scene: ?objc.Object = null,
    /// What the screen shows while no window of the app does.
    placeholder: ?objc.Object = null,
    /// In the foreground: frames are drawn (never in the background).
    active: bool = true,
    /// Where the next window shown stacks: over every other.
    next_order: u64 = 0,
    /// `arrange`'s state: a present or dismiss of its own under way (its
    /// completion arranges again); a transition awaited, or a timed try
    /// again; one running; a call made while it ran (UIKit ran a frame);
    /// one on the next turn; timed tries in a row, given up after a few.
    transitioning: bool = false,
    awaiting: bool = false,
    arranging: bool = false,
    arrange_again: bool = false,
    arrange_scheduled: bool = false,
    tries: u32 = 0,
    running: bool = false,
    stopping: bool = false,
    debug: bool = false,

    /// Creates the app. Call from `main`, on the main thread.
    pub fn create(init: std.process.Init, options: Options) !*App {
        if (!objc.isMainThread()) return error.NotMainThread;
        const gpa = init.gpa;
        const self = try gpa.create(App);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .io = init.io,
            .options = options,
            .flags = try dev.Flags.parse(init),
            .debug = init.environ_map.get("NANOUI_DEBUG") != null,
        };
        current = self;
        return self;
    }

    /// The app, for what UIKit calls without one (dialogs, delegates).
    pub fn shared() ?*App {
        return current;
    }

    pub fn destroy(self: *App) void {
        self.running = false;
        self.stopping = true;
        while (self.windows.items.len > 0) self.windows.items[self.windows.items.len - 1].close();
        self.windows.deinit(self.gpa);
        self.pending_scenes.deinit(self.gpa);
        self.services.deinit(self.gpa);
        self.events.deinit(self.gpa);
        if (self.client_js) |js| self.gpa.free(js);
        if (self.main_menu) |m| m.destroy();
        if (self.placeholder) |p| objc.release(p);
        if (self.uiwindow) |w| objc.release(w);
        if (current == self) current = null;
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

    pub fn newWindow(self: *App, options: window_mod.Options) !*Window {
        const w = try Window.create(self, options);
        errdefer w.close();
        try self.windows.append(self.gpa, w);
        if (w.own_scene) {
            // Not up yet: `attach` asks. Where there are no scenes to have, on the stack.
            if (self.uiwindow == null or scenes.request(self, w)) return w;
            w.own_scene = false;
        }
        if (self.uiwindow != null) {
            w.realize();
            self.arrange();
        }
        return w;
    }

    /// What makes a window when the system opens a new one of the app (iPad's New
    /// Window, a window restored): `func` calls `newWindow` with `.own_scene`.
    pub fn onNewWindow(self: *App, ctx: *anyopaque, func: *const fn (ctx: *anyopaque, app: *App) void) void {
        self.on_new_window = .{ .ctx = ctx, .func = func };
    }

    /// Where a window shown now stacks: over every other.
    pub fn nextOrder(self: *App) u64 {
        self.next_order += 1;
        return self.next_order;
    }

    pub fn removeWindow(self: *App, w: *Window) void {
        for (self.windows.items, 0..) |item, i| if (item == w) {
            _ = self.windows.orderedRemove(i);
            break;
        };
    }

    /// Runs UIKit: it never returns while the app runs. With
    /// `--nanoui-snapshot` it renders the first window offscreen instead.
    pub fn run(self: *App) !void {
        // The client is written from a Mac or a PC's build; a phone has no project to write it into.
        if (self.flags.generate_dir != null) return error.GenerateUnsupported;
        if (self.flags.snapshot) |path| return dev.snapshot(self, path);
        if (self.stopping) return;
        self.running = true;
        const steps = self.flags.play;
        var player: @import("../play.zig").Player(App) = undefined;
        if (steps) |script| player.start(self, script);
        defer if (steps != null) player.stop();
        _ = scenes.defineClasses();
        const name = objc.nsString("NanoUIAppDelegate");
        _ = UIApplicationMain(_NSGetArgc().*, _NSGetArgv().*, null, name);
        self.running = false;
    }

    /// iOS apps don't quit themselves (the system ends them): before `run`,
    /// it keeps `run` from starting UIKit; after, it does nothing.
    pub fn quit(self: *App) void {
        self.stopping = true;
    }

    /// Calls `func(ctx)` on the main thread after `ms` milliseconds.
    /// From any thread: calls `func(ctx)` on the main thread soon. True
    /// when queued (GCD's main queue always takes it), as on the Mac.
    pub fn onMain(ctx: ?*anyopaque, func: *const fn (?*anyopaque) callconv(.c) void) bool {
        objc.dispatchMain(ctx, func);
        return true;
    }

    /// Main thread only: calls `func(ctx)` once the current event is done,
    /// outside GCD's main queue. Where to open dialogs a view asked for.
    pub fn soon(ctx: ?*anyopaque, func: *const fn (?*anyopaque) callconv(.c) void) void {
        @import("../cf_soon.zig").soon(ctx, func);
    }

    /// Files the system opens with the app: not taken on iOS yet.
    pub fn onOpenFiles(_: *App, _: *anyopaque, _: *const fn (ctx: *anyopaque, paths: []const []const u8) void) void {}

    pub fn after(ms: u64, ctx: ?*anyopaque, func: *const fn (?*anyopaque) callconv(.c) void) void {
        objc.dispatchAfter(ms * std.time.ns_per_ms, ctx, func);
    }

    /// Menus become the accelerators of a hardware keyboard.
    pub fn setMenu(self: *App, template: []const menu_mod.MenuItem) !void {
        const m = try menu_mod.Menu.create(self.gpa, template);
        if (self.main_menu) |old| old.destroy();
        self.main_menu = m;
    }

    pub fn menuItem(self: *App, id: []const u8) ?*menu_mod.Item {
        const m = self.main_menu orelse return null;
        return m.item(id);
    }

    pub fn newTray(self: *App, opts: anytype) !noreturn {
        _ = self;
        _ = opts;
        return error.TraysUnsupported;
    }

    /// Runs the menu item whose accelerator `sc` is; true if one was.
    pub fn accelerator(self: *App, sc: ui.Shortcut) bool {
        return self.acceleratorFor(null, sc);
    }

    /// Runs `sc` against `source` window's scene (or the active scene when null).
    pub fn acceleratorFor(self: *App, source: ?*Window, sc: ui.Shortcut) bool {
        const m = self.main_menu orelse return false;
        const it = m.match(sc) orelse return false;
        if (it.role) |role| switch (role) {
            .quit => return true,
            .close => {
                // Close the focused scene's own window or the topmost stacked window on the main scene.
                const win = (if (source) |src| (if (src.own_scene) src.scene_window else self.uiwindow) else scenes.activeWindow(self)) orelse return true;
                const top = topControllerOf(win) orelse return true;
                if (scenes.ownWindowFor(self, win)) |own_w| {
                    if (own_w.controller == top) own_w.close();
                    return true;
                }
                if (top == objc.msg(?objc.Object, win, "rootViewController", .{})) return true;
                for (self.windows.items) |w| if (w.controller == top) {
                    w.close();
                    break;
                };
                return true;
            },
            .copy, .cut, .paste, .select_all, .undo, .redo, .delete => return false,
            else => {},
        };
        menu_mod.Menu.activate(it);
        return true;
    }

    /// Topmost non-dismissing controller presented in `win`.
    pub fn topControllerOf(win: objc.Object) ?objc.Object {
        var vc = objc.msg(?objc.Object, win, "rootViewController", .{}) orelse return null;
        while (objc.msg(?objc.Object, vc, "presentedViewController", .{})) |next| {
            if (objc.msg(objc.BOOL, next, "isBeingDismissed", .{})) break;
            vc = next;
        }
        return vc;
    }

    /// The controller everything is presented from: the active scene's topmost one.
    pub fn topController(self: *App) ?objc.Object {
        const win = scenes.activeWindow(self) orelse return null;
        return topControllerOf(win);
    }

    // The windows on screen, stacked (`arrange.zig`).
    pub const scheduleArrange = arrange_mod.scheduleArrange;
    pub const arrange = arrange_mod.arrange;
    pub const moving = arrange_mod.moving;
    const nth = arrange_mod.nth;
    const markShown = arrange_mod.markShown;

    /// A window went: a keyboard's keys go to the one now on top.
    pub fn refocus(self: *App) void {
        const top = self.topController() orelse return;
        for (self.windows.items) |w| if (w.controller == top) {
            if (w.surface) |s| @import("keys.zig").takeKeys(s);
            return;
        };
    }

    /// UIKit made the window the app shows in: nanoui's windows go in it.
    pub fn attach(self: *App, uiwindow: objc.Object) void {
        self.uiwindow = objc.retain(uiwindow);
        self.placeholder = objc.new("UIViewController");
        // Made now, or kept from a scene that went. The first takes the
        // screen at once; the others go over it once it is on screen.
        for (self.windows.items) |w| {
            if (!w.own_scene) w.realize();
        }
        const root = if (self.nth(0)) |w| w.controller.? else self.placeholder.?;
        // Its first frame may show or close windows: `arrange` waits.
        self.arranging = true;
        objc.msg(void, uiwindow, "setRootViewController:", .{root});
        objc.msg(void, uiwindow, "makeKeyAndVisible", .{});
        self.arranging = false;
        self.markShown();
        self.scheduleArrange();
        // Windows made before UIKit ran that asked for a scene of their own.
        const early = self.gpa.dupe(*Window, self.windows.items) catch return;
        defer self.gpa.free(early);
        for (early) |w| if (w.own_scene and w.controller == null and !scenes.request(self, w)) {
            w.own_scene = false;
            w.realize();
            self.arrange();
        };
    }

    /// Foreground and background: frames stop in the background, where
    /// the GPU is not the app's, and the one waiting runs on return.
    pub fn setActive(self: *App, on: bool) void {
        if (self.active == on) {
            if (self.running) self.activity_delivery.report(self.options.on_activity, on);
            return;
        }
        self.active = on;
        // A frame waiting may close a window: go through a copy, skipping
        // the windows gone since.
        if (self.gpa.dupe(*Window, self.windows.items)) |list| {
            defer self.gpa.free(list);
            for (list) |w| {
                if (std.mem.indexOfScalar(*Window, self.windows.items, w) == null) continue;
                if (w.surface) |s| s.activeChanged(on);
            }
        } else |_| {}
        if (self.running) self.activity_delivery.report(self.options.on_activity, self.active);
    }

    /// The system let the scene go (it may connect a new one later): the
    /// windows leave its UIWindow, free to go in the next one's.
    pub fn detach(self: *App) void {
        const win = self.uiwindow orelse return;
        const share = @import("share_text.zig").primarySceneDetached();
        if (self.last_scene) |ls| if (objc.msg(?objc.Object, win, "windowScene", .{}) == ls) {
            self.last_scene = null;
        };
        // A dialog up goes with it, unanswered: its wait ends.
        @import("dialog.zig").scene_gone +%= 1;
        for (self.windows.items) |window| {
            if (window.own_scene) continue;
            const request = window.scoped_document orelse continue;
            window.scoped_document = null;
            request.closeOwner();
        }
        if (objc.msg(?objc.Object, win, "rootViewController", .{})) |root| {
            objc.msg(void, root, "dismissViewControllerAnimated:completion:", .{ objc.NO, @as(?*anyopaque, null) });
        }
        objc.msg(void, win, "setRootViewController:", .{@as(?objc.Object, null)});
        objc.release(win);
        if (self.placeholder) |p| objc.release(p);
        self.placeholder = null;
        self.uiwindow = null;
        self.transitioning = false;
        self.awaiting = false;
        self.markShown();
        if (share) |completion| completion.call();
    }

    pub const GlobalShortcut = @import("../global_shortcuts_stub.zig").Registration;
    pub const GlobalShortcutCallback = @import("../global_shortcuts_stub.zig").Callback;

    pub fn registerGlobalShortcut(_: *App, shortcut: ui.Shortcut, callback: GlobalShortcutCallback) !GlobalShortcut {
        return @import("../global_shortcuts_stub.zig").registerUnsupported(shortcut, callback);
    }

    pub fn unregisterGlobalShortcut(_: *App, registration: GlobalShortcut) !void {
        return @import("../global_shortcuts_stub.zig").unregisterUnsupported(registration);
    }
};
