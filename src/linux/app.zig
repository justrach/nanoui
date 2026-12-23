//! The application on Linux: GTK's main loop, windows, menus' accelerators
//! and timers. Headless runs (`--nanoui-snapshot`, `--nanoui-generate`)
//! need no display and never start GTK. Otherwise GTK starts with the first
//! window: which GTK depends on whether it shows a page (`webkit.zig`).
const std = @import("std");

const app_hooks = @import("../app_hooks.zig");
const appearance = @import("appearance.zig");
const dev = @import("../dev.zig");
const global_shortcuts = @import("global_shortcuts.zig");
const gtk = @import("gtk.zig");
const ipc = @import("../ipc.zig").ipc(window_mod.Window, App);
const menu_mod = @import("../menu_accel.zig");
const renderer = @import("renderer.zig");
const tray_mod = @import("tray.zig");
const tsgen = @import("../tsgen.zig");
const ui = @import("../ui/ui.zig");
const window_mod = @import("window.zig");

const Window = window_mod.Window;

pub const Options = struct {
    name: []const u8 = "nanoui",
    /// Quit when the last window closes.
    quit_on_last_window_closed: bool = true,
    /// Given to the hooks below.
    ctx: ?*anyopaque = null,
    /// The URLs the app was launched with (a scheme handler's desktop
    /// entry runs `app %u`), delivered once, as `run` starts. Only at launch:
    /// nanoui keeps no single instance, so a second launch is a second
    /// app with URLs of its own. Paths stay the app's to read.
    on_open_urls: ?*const fn (ctx: ?*anyopaque, urls: []const []const u8) void = null,
    /// The Mac's Dock reopen: with no single instance and no Dock, nothing
    /// here is one, so never called.
    on_reopen: ?*const fn (ctx: ?*anyopaque) void = null,
    /// A menu bar app with no Dock icon, on the Mac.
    activation: enum { regular, accessory } = .regular,
    dock_menu: ?[]const menu_mod.MenuItem = null,
    /// False vetoes `quit` before it changes state or stops the event loop.
    should_terminate: ?*const fn (ctx: ?*anyopaque) bool = null,
    on_terminate: ?*const fn (ctx: ?*anyopaque) void = null,
    /// Handoff, Apple's alone: never called here.
    on_continue_activity: ?*const fn (ctx: ?*anyopaque, url: []const u8) void = null,
    /// The app became active (true: one of its windows, or a dialog GTK
    /// shows for it in process, has the focus, GTK's `is-active`, where none
    /// had) or stopped being (none has, or its last window closed). Moving
    /// between the app's own windows and dialogs changes nothing: they are
    /// asked once they have all said what changed. With
    /// `quit_on_last_window_closed`, the last window's closing quits the app
    /// first, and that `false` is not reported.
    on_active: ?*const fn (ctx: ?*anyopaque, active: bool) void = null,
    /// A `.settings` item of the menu (`setMenu`) calls it when its
    /// accelerator is pressed; on the Mac it is the app menu's Settings….
    on_settings: ?*const fn (ctx: ?*anyopaque) void = null,
};

/// GTK 4's main loop, while it runs.
var main_loop: ?*anyopaque = null;

/// The app whose windows were made last: dialogs, which have no app of
/// their own, tell it when their focus changes (`noticeActive`).
var watched: ?*App = null;

/// A dialog's focus changed, or a dialog answered: the app asks whether it
/// is still active (`Options.on_active`).
pub fn noticeActive() void {
    if (watched) |app| app.activeNoticed();
}

pub const App = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    options: Options,
    windows: std.ArrayList(*Window) = .empty,
    chrome: appearance.Chrome = .{},
    main_menu: ?*menu_mod.Menu = null,
    /// Icons published on the session bus (`newTray`), destroyed with the app.
    trays: std.ArrayList(*tray_mod.Tray) = .empty,
    /// System-wide shortcuts, and the session's way of making them.
    global_shortcuts: global_shortcuts.Registry = .{},
    shortcut_session: global_shortcuts.Session = .none,
    /// The thread that created the app: global shortcuts are made and
    /// released only there.
    main_thread: ?std.Thread.Id = null,
    flags: dev.Flags = .{},
    /// The services pages call (`bind`) and the events they listen for.
    services: std.StringHashMapUnmanaged(ipc.Service) = .empty,
    events: std.ArrayList(tsgen.Service) = .empty,
    /// `/nanoui.js`, made once and kept.
    client_js: ?[]u8 = null,
    /// The WebKitWebContext every page shares, and 6.0's network session.
    web_context: ?*anyopaque = null,
    web_session: ?*anyopaque = null,
    /// The command line's URLs, for `on_open_urls`; delivered once, as
    /// `run` starts.
    launch_urls: [][]u8 = &.{},
    /// Whether the app is active, as its windows last said (`on_active`),
    /// and the idle source that will ask them again, while one waits.
    active: app_hooks.Active = .{},
    active_source: c_uint = 0,
    /// A run that needs no display: GTK never starts.
    headless: bool = false,
    /// GTK runs: windows show on a display.
    gui: bool = false,
    running: bool = false,
    stopping: bool = false,
    debug: bool = false,
    /// Draw native UI on the CPU (auto-detected without hardware GPU, or
    /// `NANOUI_RENDERER=cpu`).
    cpu_only: bool = false,
    /// Set `GSK_RENDERER=cairo` before loading GTK when using CPU rendering.
    set_gsk_cairo: bool = false,

    pub fn create(init: anytype, options: Options) !*App {
        if (@TypeOf(init) == std.process.Init.Minimal) {
            if (@import("../rt.zig").enabled) {
                const Ext = struct {
                    extern fn nanoui_rt_app_create_minimal(min_ptr: *const std.process.Init.Minimal, opts_ptr: *const Options, out: **App) callconv(.c) u8;
                };
                var out: *App = undefined;
                if (Ext.nanoui_rt_app_create_minimal(&init, &options, &out) != 0) return error.AppInitFailed;
                return out;
            }
            return @import("../rt.zig").createFromMinimal(init, options);
        }
        if (@import("../rt.zig").enabled) {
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
        const gpa = init.gpa;
        const self = try gpa.create(App);
        errdefer gpa.destroy(self);
        const flags = try dev.Flags.parse(init);
        const headless = flags.snapshot != null or flags.generate_dir != null;
        const env_renderer = renderer.parseEnv(init.environ_map.get("NANOUI_RENDERER"));
        const sw_hint = renderer.softwareHint(init.environ_map.get("LIBGL_ALWAYS_SOFTWARE"), init.environ_map.get("GALLIUM_DRIVER"));
        const has_gpu = if (headless) false else if (env_renderer == .auto and !sw_hint) renderer.hasHardwareGpu(init.io) else false;
        const decision = renderer.decide(env_renderer, has_gpu, sw_hint, false, init.environ_map.get("GSK_RENDERER") != null);
        self.* = .{
            .gpa = gpa,
            .io = init.io,
            .options = options,
            .flags = flags,
            .debug = init.environ_map.get("NANOUI_DEBUG") != null,
            .cpu_only = decision.backend == .cpu,
            .set_gsk_cairo = decision.set_gsk_cairo,
            .headless = headless,
            .shortcut_session = @import("global_shortcuts_model.zig").session(init.environ_map.get("WAYLAND_DISPLAY"), init.environ_map.get("DISPLAY")),
            .main_thread = std.Thread.getCurrentId(),
            .launch_urls = app_hooks.urlArgs(gpa, try init.minimal.args.toSlice(init.arena.allocator())) catch &.{},
        };
        errdefer app_hooks.freeUrls(gpa, self.launch_urls);
        // `kv.standard()` kept between launches, in the app's data
        // directory; never for headless runs (tests, snapshots).
        if (!headless and !flags.hidden) if (@import("desktop.zig").path(gpa, .data, options.name)) |dir| {
            defer gpa.free(dir);
            @import("../basics/kv.zig").attach(init.io, dir);
        } else |_| {};
        return self;
    }

    /// Says that a window of this app will ask for a layer surface
    /// (`Options.layer_shell`), before GTK is loaded. gtk4-layer-shell has to
    /// be in the global scope ahead of libwayland for its shim to work, and
    /// that order only exists while GTK is being loaded. `Window.create`
    /// says it itself; an app that starts GTK on its own says it here first.
    pub fn wantLayerShell() void {
        @import("gtk.zig").wants_layer_shell = true;
    }

    /// Brings GTK up, once, for a window that is about to be made. A page
    /// needs the GTK its WebKitGTK is built for, so it has the first say.
    pub fn startGtk(self: *App, for_page: bool) !void {
        if (self.gui or self.headless) return;
        if (for_page) @import("webkit.zig").prepare();
        if (self.set_gsk_cairo and !for_page) renderer.configureGskForCpu();
        if (!gtk.load()) return error.GtkMissing;
        @import("layer_probe.zig").chooseBackend();
        if (!gtk.ready()) return error.NoDisplay;
        if (self.debug) std.debug.print("nanoui: GTK {d} ({s})\n", .{ @as(u8, if (gtk.v4) 4 else 3), if (self.cpu_only) "cpu" else "gl" });
        self.gui = true;
    }

    pub fn destroy(self: *App) void {
        if (@import("../rt.zig").enabled) {
            const Ext = struct {
                extern fn nanoui_rt_app_destroy(app: *App) callconv(.c) void;
            };
            return Ext.nanoui_rt_app_destroy(self);
        }
        self.destroyImpl();
    }

    pub fn destroyImpl(self: *App) void {
        // Closing its windows makes the app inactive; the app is going, and
        // its hooks are not told.
        self.options.on_active = null;
        if (watched == self) watched = null;
        while (self.windows.items.len > 0) self.windows.items[self.windows.items.len - 1].destroyNow();
        self.windows.deinit(self.gpa);
        while (self.trays.items.len > 0) self.trays.items[self.trays.items.len - 1].destroy();
        self.trays.deinit(self.gpa);
        self.global_shortcuts.deinit(self.gpa);
        if (self.main_menu) |m| m.destroy();
        self.services.deinit(self.gpa);
        self.events.deinit(self.gpa);
        if (self.client_js) |js| self.gpa.free(js);
        @import("page_download.zig").sweepOrphans();
        if (self.web_session) |s| gtk.api.g_object_unref(s);
        if (self.web_context) |c| gtk.api.g_object_unref(c);
        // A wait for the windows' word must not run into a freed app.
        if (self.active_source != 0) _ = gtk.api.g_source_remove(self.active_source);
        app_hooks.freeUrls(self.gpa, self.launch_urls);
        self.gpa.destroy(self);
    }

    /// Makes a service's methods callable from pages.
    pub fn bind(self: *App, service: anytype) !void {
        const T = @typeInfo(@TypeOf(service)).pointer.child;
        const svc = ipc.service(T, service);
        try self.services.put(self.gpa, svc.name, svc);
        if (self.client_js) |js| self.gpa.free(js);
        self.client_js = null;
    }

    pub fn registerEvent(self: *App, comptime E: type) !void {
        try self.events.append(self.gpa, E.client);
        if (self.client_js) |js| self.gpa.free(js);
        self.client_js = null;
    }

    /// `/nanoui.js`: the client of every service and event, made once.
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

    /// `--nanoui-generate=DIR`: `nanoui.js` and `nanoui.d.ts` for a frontend.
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

    pub fn newWindow(self: *App, options: window_mod.Options) !*Window {
        if (@import("../rt.zig").enabled) {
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
        watched = self;
        self.updateChrome();
        return w;
    }

    pub fn removeWindow(self: *App, w: *Window) void {
        for (self.windows.items, 0..) |item, i| if (item == w) {
            _ = self.windows.orderedRemove(i);
            break;
        };
        self.updateChrome();
        // The window that goes may have been the one with the focus.
        self.activeNoticed();
        if (self.windows.items.len == 0 and self.options.quit_on_last_window_closed and self.running) self.quit();
    }

    /// A window's or a dialog's `is-active` changed, or a window went. Focus
    /// moving between two of the app's windows leaves one and enters the
    /// other apart: the windows are asked once both have, when GLib is idle.
    pub fn activeNoticed(self: *App) void {
        if (self.options.on_active == null or self.active_source != 0 or !self.gui) return;
        self.active_source = gtk.api.g_idle_add(settleActive, self);
    }

    fn settleActive(data: ?*anyopaque) callconv(.c) c_int {
        const self: *App = @ptrCast(@alignCast(data));
        self.active_source = 0;
        // Any of the process's windows: a message box or a chooser GTK
        // draws in process is the app's as much as its windows are.
        const now = self.active.set(gtk.anyToplevelActive()) orelse return 0;
        if (self.options.on_active) |f| f(self.options.ctx, now);
        return 0; // G_SOURCE_REMOVE
    }

    /// The launch's URLs to `on_open_urls`, once.
    pub fn deliverLaunchUrls(self: *App) void {
        if (self.launch_urls.len == 0) return;
        const f = self.options.on_open_urls orelse return;
        const urls: []const []const u8 = @ptrCast(self.launch_urls);
        f(self.options.ctx, urls);
        app_hooks.freeUrls(self.gpa, self.launch_urls);
        self.launch_urls = &.{};
    }

    /// Vote for shared GTK chrome only when all our windows agree.
    pub fn updateChrome(self: *App) void {
        const present = self.windows.items.len > 0;
        var common: ?bool = null;
        for (self.windows.items) |window| {
            if (window.gtkwindow == null) return self.chrome.update(present, null);
            const chosen = if (window.surface) |surface| surface.theme_chosen else null;
            const theme = window.theme orelse chosen orelse return self.chrome.update(present, null);
            if (common) |dark| if (dark != theme.dark) return self.chrome.update(present, null);
            common = theme.dark;
        }
        self.chrome.update(present, common);
    }

    pub fn run(self: *App) !void {
        if (@import("../rt.zig").enabled) {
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
        try self.startGtk(false);
        if (self.stopping or !self.gui) return;
        // Before the loop: a hook that quits stops it before it starts.
        self.deliverLaunchUrls();
        if (self.stopping) return;
        // `--nanoui-eval` drives the page rather than waiting on anyone: the
        // loop runs while the web process answers, then the app quits.
        if (self.flags.eval != null) {
            const seconds = if (self.flags.wait > 0) self.flags.wait else 5;
            after(@intFromFloat(seconds * 1000), self, quitNow);
        }
        self.running = true;
        if (gtk.v4) {
            // GTK 4 has no gtk_main: GLib's loop, quit by `quit`.
            const loop = gtk.api.g_main_loop_new(null, 0);
            main_loop = loop;
            gtk.api.g_main_loop_run(loop);
            main_loop = null;
            gtk.api.g_main_loop_unref(loop);
        } else gtk.v3.gtk_main();
        self.running = false;
    }

    pub fn quit(self: *App) void {
        if (self.stopping) return;
        if (self.options.should_terminate) |f| if (!f(self.options.ctx)) return;
        self.stopping = true;
        if (!self.running) return;
        if (gtk.v4) {
            if (main_loop) |loop| gtk.api.g_main_loop_quit(loop);
        } else gtk.v3.gtk_main_quit();
    }

    fn quitNow(ctx: ?*anyopaque) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(ctx));
        self.quit();
    }

    /// From any thread: calls `func(ctx)` on the main thread soon (GLib's
    /// main context takes sources from any thread). False when it never
    /// will (no GTK, no memory for the source), as on Windows.
    pub fn onMain(ctx: ?*anyopaque, func: *const fn (?*anyopaque) callconv(.c) void) bool {
        return schedule(0, ctx, func);
    }

    /// iPad's New Window (`ios/scenes.zig`): the system doesn't ask for windows here.
    pub fn onNewWindow(_: *App, _: *anyopaque, _: *const fn (ctx: *anyopaque, app: *App) void) void {}

    /// Files the system asks the app to open: on macOS only; here a file
    /// is named on the command line, which the app reads itself.
    pub fn onOpenFiles(_: *App, _: *anyopaque, _: *const fn (ctx: *anyopaque, paths: []const []const u8) void) void {}

    /// Calls `func(ctx)` on the main thread after `ms` milliseconds.
    pub fn after(ms: u64, ctx: ?*anyopaque, func: *const fn (?*anyopaque) callconv(.c) void) void {
        _ = schedule(ms, ctx, func);
    }

    fn schedule(ms: u64, ctx: ?*anyopaque, func: *const fn (?*anyopaque) callconv(.c) void) bool {
        const Timer = struct {
            ctx: ?*anyopaque,
            func: *const fn (?*anyopaque) callconv(.c) void,
            fn fire(data: ?*anyopaque) callconv(.c) c_int {
                const t: *@This() = @ptrCast(@alignCast(data));
                t.func(t.ctx);
                std.heap.c_allocator.destroy(t);
                return 0;
            }
        };
        if (!gtk.load()) return false;
        const t = std.heap.c_allocator.create(Timer) catch return false;
        t.* = .{ .ctx = ctx, .func = func };
        if (gtk.api.g_timeout_add(@intCast(ms), Timer.fire, t) == 0) {
            std.heap.c_allocator.destroy(t);
            return false;
        }
        return true;
    }

    pub fn setMenu(self: *App, template: []const menu_mod.MenuItem) !void {
        const m = try menu_mod.Menu.create(self.gpa, template);
        if (self.main_menu) |old| old.destroy();
        self.main_menu = m;
    }

    pub fn menuItem(self: *App, id: []const u8) ?*menu_mod.Item {
        const m = self.main_menu orelse return null;
        return m.item(id);
    }

    /// Adds an icon to the session bus's status notifier host; it lives until
    /// removed with `Tray.destroy` or the app ends. Not when the app runs
    /// hidden or headless (snapshots, scripts, tests).
    pub fn newTray(self: *App, opts: tray_mod.Options) !*tray_mod.Tray {
        if (self.flags.hidden or self.headless) return error.Hidden;
        try self.trays.ensureUnusedCapacity(self.gpa, 1);
        const t = try tray_mod.Tray.create(self.gpa, self.options.name, opts);
        t.owner = .{ .ctx = self, .quit = trayQuit, .forget = trayForget };
        self.trays.appendAssumeCapacity(t);
        return t;
    }

    fn trayQuit(ctx: *anyopaque) void {
        const self: *App = @ptrCast(@alignCast(ctx));
        self.quit();
    }

    fn trayForget(ctx: *anyopaque, t: *tray_mod.Tray) void {
        const self: *App = @ptrCast(@alignCast(ctx));
        for (self.trays.items, 0..) |item, i| if (item == t) {
            _ = self.trays.orderedRemove(i);
            return;
        };
    }

    /// Runs the menu item whose accelerator `sc` is; true if one was.
    pub fn accelerator(self: *App, sc: ui.Shortcut) bool {
        const m = self.main_menu orelse return false;
        const it = m.match(sc) orelse return false;
        if (it.role) |role| switch (role) {
            .quit => {
                self.quit();
                return true;
            },
            .close => {
                if (self.windows.items.len > 0) self.windows.items[0].close();
                return true;
            },
            // The app's settings, unless the item has a click of its own.
            .settings => if (it.click == null) {
                const f = self.options.on_settings orelse return false;
                f(self.options.ctx);
                return true;
            },
            // Text editing goes to the focused field.
            .copy, .cut, .paste, .select_all, .undo, .redo, .delete => return false,
            else => {},
        };
        menu_mod.Menu.activate(it);
        return true;
    }

    pub const GlobalShortcut = global_shortcuts.Registration;
    pub const GlobalShortcutCallback = global_shortcuts.Callback;

    /// Registers a system shortcut, on the main thread: an X11 grab, or the
    /// GlobalShortcuts portal on Wayland (the person confirms the binding).
    /// The callback context remains owned by the caller through cancellation
    /// or app destruction. A collision returns error.ShortcutUnavailable.
    pub fn registerGlobalShortcut(self: *App, shortcut: ui.Shortcut, callback: GlobalShortcutCallback) !GlobalShortcut {
        if (self.main_thread != std.Thread.getCurrentId()) return error.WrongThread;
        if (self.headless or self.flags.hidden or self.stopping) return error.GlobalShortcutsUnavailable;
        // A portal bind waits on the person; a quit meanwhile ends the wait.
        self.global_shortcuts.portal.quitting = &self.stopping;
        return self.global_shortcuts.register(self.gpa, self.shortcut_session, shortcut, callback);
    }

    /// Releases the registration on the main thread. Repeated calls are safe.
    pub fn unregisterGlobalShortcut(self: *App, registration: GlobalShortcut) !void {
        if (self.main_thread != std.Thread.getCurrentId()) return error.WrongThread;
        self.global_shortcuts.unregister(registration);
    }
};
