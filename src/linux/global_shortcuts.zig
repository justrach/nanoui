//! The application's opt-in system shortcuts on Linux. Under X11 a passive
//! grab on the root window, on a connection of nanoui's own (libX11, loaded
//! with dlopen as GTK is), whose events GLib's loop reads from its socket on
//! the main thread: GTK 3 and 4 alike, before any window. Wayland sessions
//! bind through the XDG GlobalShortcuts portal (`global_shortcuts_portal.zig`).
//! The platform-free half is `global_shortcuts_model.zig`.
const std = @import("std");
const fdwatch = @import("fdwatch.zig");
const gtk = @import("gtk.zig");
const model = @import("global_shortcuts_model.zig");
const portal_mod = @import("global_shortcuts_portal.zig");
const Shortcut = @import("../ui/input.zig").Shortcut;

pub const Session = model.Session;
pub const Callback = model.Callback;

/// An app-owned registration. Use it with the app that returned it.
pub const Registration = struct {
    owner: *const Registry,
    id: u32,
};

const Display = opaque {};
const Window = c_ulong;

const KeyEvent = extern struct {
    type: c_int,
    serial: c_ulong,
    send_event: c_int,
    display: ?*Display,
    window: Window,
    root: Window,
    subwindow: Window,
    time: c_ulong,
    x: c_int,
    y: c_int,
    x_root: c_int,
    y_root: c_int,
    state: c_uint,
    keycode: c_uint,
    same_screen: c_int,
};

const Event = extern union { type: c_int, key: KeyEvent, pad: [24]c_long };

const ErrorEvent = extern struct {
    type: c_int,
    display: ?*Display,
    resource: c_ulong,
    serial: c_ulong,
    error_code: u8,
    request_code: u8,
    minor_code: u8,
};

const ModifierKeymap = extern struct { max_keypermod: c_int, modifiermap: [*]u8 };

const ErrorHandler = ?*const fn (*Display, *ErrorEvent) callconv(.c) c_int;

const Api = struct {
    XOpenDisplay: *const fn (name: ?[*:0]const u8) callconv(.c) ?*Display,
    XCloseDisplay: *const fn (d: *Display) callconv(.c) c_int,
    XDefaultRootWindow: *const fn (d: *Display) callconv(.c) Window,
    XConnectionNumber: *const fn (d: *Display) callconv(.c) c_int,
    XKeysymToKeycode: *const fn (d: *Display, sym: c_ulong) callconv(.c) u8,
    XGrabKey: *const fn (d: *Display, keycode: c_int, modifiers: c_uint, window: Window, owner_events: c_int, pointer_mode: c_int, keyboard_mode: c_int) callconv(.c) c_int,
    XUngrabKey: *const fn (d: *Display, keycode: c_int, modifiers: c_uint, window: Window) callconv(.c) c_int,
    XSync: *const fn (d: *Display, discard: c_int) callconv(.c) c_int,
    XFlush: *const fn (d: *Display) callconv(.c) c_int,
    XPending: *const fn (d: *Display) callconv(.c) c_int,
    XEventsQueued: *const fn (d: *Display, mode: c_int) callconv(.c) c_int,
    XNextEvent: *const fn (d: *Display, event: *Event) callconv(.c) c_int,
    XSetErrorHandler: *const fn (handler: ErrorHandler) callconv(.c) ErrorHandler,
    XGetModifierMapping: *const fn (d: *Display) callconv(.c) ?*ModifierKeymap,
    XFreeModifiermap: *const fn (map: *ModifierKeymap) callconv(.c) c_int,
    XkbSetDetectableAutoRepeat: *const fn (d: *Display, detectable: c_int, supported: ?*c_int) callconv(.c) c_int,
};

var api: Api = undefined;
var lib_state: enum { unknown, ready, absent } = .unknown;

/// Loads libX11 once; false where it isn't installed.
fn load() bool {
    if (lib_state == .unknown) lib_state = blk: {
        const lib = std.c.dlopen("libX11.so.6", .{ .LAZY = true }) orelse break :blk .absent;
        inline for (@typeInfo(Api).@"struct".field_names) |name| {
            const sym = std.c.dlsym(lib, name) orelse break :blk .absent;
            @field(api, name) = @ptrCast(@alignCast(sym));
        }
        break :blk .ready;
    };
    return lib_state == .ready;
}

const key_press = 2;
const key_release = 3;
const grab_mode_async = 1;
const queued_already = 0;
const bad_access = 10;
const num_lock_keysym = 0xff7f;

/// The error a grab drew on `grab_display`. The process's Xlib handler is
/// chained: only this connection's errors are swallowed, so GDK's Display*
/// still sees its own.
var grab_error: u8 = 0;
var grab_display: ?*Display = null;
var previous_handler: ErrorHandler = null;
var handler_installed: bool = false;
var our_displays: [4]?*Display = @splat(null);

fn ours(d: ?*Display) bool {
    const disp = d orelse return false;
    for (our_displays) |slot| if (slot == disp) return true;
    return false;
}

fn trackDisplay(d: *Display, add: bool) void {
    for (&our_displays) |*slot| {
        if (add) {
            if (slot.* == null) {
                slot.* = d;
                return;
            }
        } else if (slot.* == d) {
            slot.* = null;
            return;
        }
    }
}

fn anyTracked() bool {
    for (our_displays) |slot| if (slot != null) return true;
    return false;
}

fn installHandler() void {
    if (handler_installed) return;
    previous_handler = api.XSetErrorHandler(onError);
    handler_installed = true;
}

/// Puts the previous handler back once no connection of ours is open, if
/// ours is still on top. If a handler set later (one that may chain to
/// ours) is on top, it stays, and ours keeps passing other displays' errors on.
fn restoreHandler() void {
    if (!handler_installed or anyTracked()) return;
    const top = api.XSetErrorHandler(previous_handler);
    if (top != @as(ErrorHandler, onError)) {
        _ = api.XSetErrorHandler(top);
        return;
    }
    previous_handler = null;
    handler_installed = false;
}

fn onError(d: *Display, e: *ErrorEvent) callconv(.c) c_int {
    if (ours(e.display)) {
        if (grab_display != null and e.display == grab_display) grab_error = e.error_code;
        return 0;
    }
    if (previous_handler) |h| return h(d, e);
    return 0;
}

const Entry = struct {
    callback: Callback,
    keycode: u8,
    modifiers: u32,
    /// Held: a key's auto-repeat presses don't call again.
    down: bool = false,
};

pub const Registry = struct {
    display: ?*Display = null,
    root: Window = 0,
    num_lock: u32 = model.mod2_mask,
    watch: ?fdwatch.Watch = null,
    /// The idle source reading events a sync left queued, while one is due.
    idle: c_uint = 0,
    entries: std.AutoHashMapUnmanaged(u32, Entry) = .empty,
    next_id: u32 = 1,
    portal: portal_mod.Client = .{},

    pub fn register(r: *Registry, gpa: std.mem.Allocator, session: Session, shortcut: Shortcut, callback: Callback) !Registration {
        switch (session) {
            .none => return error.GlobalShortcutsUnsupported,
            .portal => {
                const id = r.next_id;
                if (id == 0) return error.TooManyShortcutRegistrations;
                r.next_id +%= 1;
                try r.portal.bind(gpa, id, shortcut, callback);
                return .{ .owner = r, .id = id };
            },
            .x11 => {},
        }
        const chord = model.x11Chord(shortcut) orelse return error.UnsupportedShortcut;
        const d = try r.connect();
        const keycode = api.XKeysymToKeycode(d, chord.keysym);
        if (keycode == 0) return error.UnsupportedShortcut;
        if (r.hasChord(keycode, chord.modifiers)) return error.ShortcutUnavailable;
        const id = r.next_id;
        if (id == 0) return error.TooManyShortcutRegistrations;
        try r.entries.ensureUnusedCapacity(gpa, 1);
        if (!r.grab(keycode, chord.modifiers)) return error.ShortcutUnavailable;
        r.entries.putAssumeCapacity(id, .{ .callback = callback, .keycode = keycode, .modifiers = chord.modifiers });
        r.next_id +%= 1;
        return .{ .owner = r, .id = id };
    }

    pub fn unregister(r: *Registry, registration: Registration) void {
        if (registration.owner != r) return;
        if (r.portal.contains(registration.id)) {
            r.portal.unbind(r.portal.gpa, registration.id);
            return;
        }
        const removed = r.entries.fetchRemove(registration.id) orelse return;
        r.ungrab(removed.value.keycode, removed.value.modifiers);
        _ = api.XFlush(r.display.?);
    }

    pub fn deinit(r: *Registry, gpa: std.mem.Allocator) void {
        r.portal.deinit(gpa);
        if (r.idle != 0) _ = gtk.api.g_source_remove(r.idle);
        if (r.watch) |w| w.cancel();
        if (r.display) |d| {
            // Released before the connection closes, so the keys are free on return.
            var it = r.entries.valueIterator();
            while (it.next()) |e| r.ungrab(e.keycode, e.modifiers);
            _ = api.XSync(d, 0);
            _ = api.XCloseDisplay(d);
            trackDisplay(d, false);
            restoreHandler();
        }
        r.entries.deinit(gpa);
        r.* = .{};
    }

    /// Calls the registration a key event names, once per press; true if one did.
    pub fn dispatchKey(r: *Registry, kind: c_int, keycode: c_uint, state: c_uint) bool {
        var it = r.entries.iterator();
        if (kind == key_release) {
            // By key alone: the modifiers may have been let go first.
            var any = false;
            while (it.next()) |kv| if (kv.value_ptr.keycode == keycode) {
                kv.value_ptr.down = false;
                any = true;
            };
            return any;
        }
        while (it.next()) |kv| {
            const e = kv.value_ptr;
            if (e.keycode != keycode or !model.stateMatches(e.modifiers, state, r.num_lock)) continue;
            if (e.down) return true;
            e.down = true;
            // The callback may unregister: `e` is not touched after it.
            const callback = e.callback;
            callback.func(callback.ctx);
            return true;
        }
        return false;
    }

    fn hasChord(r: *const Registry, keycode: u8, modifiers: u32) bool {
        var it = r.entries.valueIterator();
        while (it.next()) |e| if (e.keycode == keycode and e.modifiers == modifiers) return true;
        return false;
    }

    /// The connection, opened on first use with its socket watched.
    fn connect(r: *Registry) !*Display {
        if (r.display) |d| return d;
        if (!load()) return error.GlobalShortcutsUnsupported;
        const d = api.XOpenDisplay(null) orelse return error.GlobalShortcutsUnsupported;
        errdefer _ = api.XCloseDisplay(d);
        r.watch = fdwatch.readable(api.XConnectionNumber(d), r, onReadable) catch |e| switch (e) {
            error.GtkMissing => return error.GlobalShortcutsUnsupported,
            else => |other| return other,
        };
        errdefer r.watch.?.cancel();
        // Repeats arrive as presses alone, so a held chord calls once.
        _ = api.XkbSetDetectableAutoRepeat(d, 1, null);
        r.display = d;
        r.root = api.XDefaultRootWindow(d);
        r.num_lock = numLockMask(d);
        trackDisplay(d, true);
        installHandler();
        return d;
    }

    /// Grabs the chord with each lock state; false, and nothing kept, when
    /// another client holds it.
    fn grab(r: *Registry, keycode: u8, modifiers: u32) bool {
        const d = r.display.?;
        grab_error = 0;
        grab_display = d;
        defer grab_display = null;
        for (model.lockVariants(modifiers, r.num_lock)) |m|
            _ = api.XGrabKey(d, keycode, m, r.root, 0, grab_mode_async, grab_mode_async);
        _ = api.XSync(d, 0);
        const failed = grab_error != 0;
        if (failed) {
            r.ungrab(keycode, modifiers);
            _ = api.XSync(d, 0);
        }
        if (failed and grab_error != bad_access) std.log.scoped(.nanoui).warn("global shortcut: X error {d}", .{grab_error});
        // A sync may have queued events the socket won't announce again.
        if (api.XEventsQueued(d, queued_already) > 0 and r.idle == 0)
            r.idle = gtk.api.g_timeout_add(0, onIdle, r);
        return !failed;
    }

    fn ungrab(r: *Registry, keycode: u8, modifiers: u32) void {
        for (model.lockVariants(modifiers, r.num_lock)) |m| _ = api.XUngrabKey(r.display.?, keycode, m, r.root);
    }

    fn drain(r: *Registry) void {
        const d = r.display orelse return;
        while (r.display != null and api.XPending(d) > 0) {
            var event: Event = undefined;
            _ = api.XNextEvent(d, &event);
            if (event.type == key_press or event.type == key_release)
                _ = r.dispatchKey(event.type, event.key.keycode, event.key.state);
        }
    }

    fn onReadable(ctx: ?*anyopaque) callconv(.c) void {
        const r: *Registry = @ptrCast(@alignCast(ctx));
        r.drain();
    }

    fn onIdle(ctx: ?*anyopaque) callconv(.c) c_int {
        const r: *Registry = @ptrCast(@alignCast(ctx));
        r.idle = 0;
        r.drain();
        return 0;
    }
};

/// The modifier NumLock is on in this keymap; Mod2 where it can't be found.
fn numLockMask(d: *Display) u32 {
    const code = api.XKeysymToKeycode(d, num_lock_keysym);
    const map = api.XGetModifierMapping(d) orelse return model.mod2_mask;
    defer _ = api.XFreeModifiermap(map);
    const per: usize = @intCast(map.max_keypermod);
    if (code == 0) return model.mod2_mask;
    for (0..8) |modifier| for (map.modifiermap[modifier * per ..][0..per]) |c| {
        if (c == code) return @as(u32, 1) << @intCast(modifier);
    };
    return model.mod2_mask;
}

test "Linux global shortcuts grab on X11, collide across connections and call once per press" {
    const testing = std.testing;
    const display = std.c.getenv("DISPLAY") orelse return error.SkipZigTest;
    if (std.mem.span(display).len == 0 or !load()) return error.SkipZigTest;
    const Probe = struct {
        calls: usize = 0,
        fn call(ctx: ?*anyopaque) void {
            const p: *@This() = @ptrCast(@alignCast(ctx.?));
            p.calls += 1;
        }
    };
    var probe: Probe = .{};
    const cb: Callback = .{ .ctx = &probe, .func = Probe.call };
    const chord: Shortcut = .{ .key = Shortcut.f(10), .ctrl = true, .alt = true, .shift = true };
    const gpa = testing.allocator;

    var owner: Registry = .{};
    var owner_live = true;
    defer if (owner_live) owner.deinit(gpa);
    var other: Registry = .{};
    defer other.deinit(gpa);

    try testing.expectError(error.UnsupportedShortcut, owner.register(gpa, .x11, .{ .key = 'k' }, cb));
    try testing.expectError(error.GlobalShortcutsUnsupported, owner.register(gpa, .none, chord, cb));
    // With a display named and libX11 present, failing to open it is a failure.
    const first = try owner.register(gpa, .x11, chord, cb);
    try testing.expectError(error.ShortcutUnavailable, owner.register(gpa, .x11, chord, cb));
    try testing.expectError(error.ShortcutUnavailable, other.register(gpa, .x11, chord, cb));
    other.unregister(first);

    const entry = owner.entries.get(first.id).?;
    const state = entry.modifiers | model.lock_mask;
    try testing.expect(owner.dispatchKey(key_press, entry.keycode, state));
    try testing.expect(owner.dispatchKey(key_press, entry.keycode, state));
    try testing.expectEqual(@as(usize, 1), probe.calls);
    try testing.expect(owner.dispatchKey(key_release, entry.keycode, 0));
    try testing.expect(owner.dispatchKey(key_press, entry.keycode, state));
    try testing.expectEqual(@as(usize, 2), probe.calls);
    try testing.expect(!owner.dispatchKey(key_press, entry.keycode, model.control_mask));

    owner.unregister(first);
    try testing.expect(!owner.dispatchKey(key_press, entry.keycode, state));
    const second = try owner.register(gpa, .x11, chord, cb);
    try testing.expect(first.id != second.id);

    owner.deinit(gpa);
    owner_live = false;
    const third = try other.register(gpa, .x11, chord, cb);
    other.unregister(third);
}

test "Linux global shortcuts chain Xlib's error handler: another display's errors reach its own" {
    const testing = std.testing;
    const display = std.c.getenv("DISPLAY") orelse return error.SkipZigTest;
    if (std.mem.span(display).len == 0 or !load()) return error.SkipZigTest;
    const Theirs = struct {
        var errors: usize = 0;
        fn on(_: *Display, _: *ErrorEvent) callconv(.c) c_int {
            errors += 1;
            return 0;
        }
    };
    const nop = struct {
        fn f(_: ?*anyopaque) void {}
    }.f;
    const gpa = testing.allocator;
    // As GDK does: a handler of its own, then its own connection.
    const before = api.XSetErrorHandler(Theirs.on);
    defer _ = api.XSetErrorHandler(before);
    const gdk = api.XOpenDisplay(null) orelse return error.NoDisplay;
    defer _ = api.XCloseDisplay(gdk);
    const gdk_root = api.XDefaultRootWindow(gdk);

    // Theirs holds a chord: our grab fails on our connection, and theirs isn't told.
    const taken: Shortcut = .{ .key = Shortcut.f(11), .ctrl = true, .alt = true, .shift = true };
    const taken_chord = model.x11Chord(taken).?;
    const taken_code = api.XKeysymToKeycode(gdk, taken_chord.keysym);
    _ = api.XGrabKey(gdk, taken_code, taken_chord.modifiers, gdk_root, 0, grab_mode_async, grab_mode_async);
    _ = api.XSync(gdk, 0);
    var r: Registry = .{};
    var live = true;
    defer if (live) r.deinit(gpa);
    try testing.expectError(error.ShortcutUnavailable, r.register(gpa, .x11, taken, .{ .func = nop }));
    try testing.expectEqual(@as(usize, 0), Theirs.errors);

    // We hold one: their failed grab is their error, passed on to their handler.
    const ours_reg = try r.register(gpa, .x11, .{ .key = Shortcut.f(12), .ctrl = true, .alt = true, .shift = true }, .{ .func = nop });
    const entry = r.entries.get(ours_reg.id).?;
    _ = api.XGrabKey(gdk, entry.keycode, entry.modifiers, gdk_root, 0, grab_mode_async, grab_mode_async);
    _ = api.XSync(gdk, 0);
    try testing.expectEqual(@as(usize, 1), Theirs.errors);

    // Our last connection closed, theirs is the process's handler again.
    r.deinit(gpa);
    live = false;
    const top = api.XSetErrorHandler(Theirs.on);
    try testing.expect(top == @as(ErrorHandler, Theirs.on));
    _ = api.XUngrabKey(gdk, taken_code, taken_chord.modifiers, gdk_root);
    _ = api.XSync(gdk, 0);
}

test "Linux global shortcuts are made and released only on the app's thread" {
    const testing = std.testing;
    const App = @import("app.zig").App;
    var app: App = .{ .gpa = testing.allocator, .io = testing.io, .options = .{}, .main_thread = std.Thread.getCurrentId() };
    const Off = struct {
        register: anyerror = error.Unset,
        unregister: anyerror = error.Unset,
        fn run(o: *@This(), a: *App) void {
            const nop = struct {
                fn f(_: ?*anyopaque) void {}
            }.f;
            if (a.registerGlobalShortcut(.{ .key = 'k', .ctrl = true }, .{ .func = nop })) |_| {} else |e| o.register = e;
            if (a.unregisterGlobalShortcut(.{ .owner = &a.global_shortcuts, .id = 1 })) |_| {} else |e| o.unregister = e;
        }
    };
    var off: Off = .{};
    const thread = try std.Thread.spawn(.{}, Off.run, .{ &off, &app });
    thread.join();
    try testing.expectEqual(error.WrongThread, off.register);
    try testing.expectEqual(error.WrongThread, off.unregister);
    // On its own thread the check passes, and an unknown registration is ignored.
    try app.unregisterGlobalShortcut(.{ .owner = &app.global_shortcuts, .id = 1 });
}
