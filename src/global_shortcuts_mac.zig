//! Application-owned global shortcuts on macOS via Carbon RegisterEventHotKey.
//! Callbacks run on the main thread when a registered chord is pressed, even
//! while the application's windows are unfocused.
const std = @import("std");
const objc = @import("objc.zig");
const Shortcut = @import("ui/input.zig").Shortcut;

const OSType = u32;
const OSStatus = i32;
const OptionBits = u32;
const ByteCount = c_ulong;
const ItemCount = c_ulong;
const EventTargetRef = ?*anyopaque;
const EventHandlerCallRef = ?*anyopaque;
const EventHandlerRef = ?*anyopaque;
const EventHotKeyRef = ?*anyopaque;
const EventRef = ?*anyopaque;

const EventTypeSpec = extern struct {
    event_class: OSType,
    event_kind: u32,
};

const EventHotKeyID = extern struct {
    signature: OSType,
    id: u32,
};

const EventHandlerProc = *const fn (EventHandlerCallRef, EventRef, ?*anyopaque) callconv(.c) OSStatus;

extern "Carbon" fn GetApplicationEventTarget() EventTargetRef;
extern "Carbon" fn InstallEventHandler(target: EventTargetRef, handler: EventHandlerProc, num_types: ItemCount, list: [*]const EventTypeSpec, user_data: ?*anyopaque, out_ref: *EventHandlerRef) OSStatus;
extern "Carbon" fn RemoveEventHandler(ref: EventHandlerRef) OSStatus;
extern "Carbon" fn RegisterEventHotKey(hot_key_code: u32, modifiers: u32, hot_key_id: EventHotKeyID, target: EventTargetRef, options: OptionBits, out_ref: *EventHotKeyRef) OSStatus;
extern "Carbon" fn UnregisterEventHotKey(ref: EventHotKeyRef) OSStatus;
extern "Carbon" fn GetEventParameter(event: EventRef, name: OSType, desired_type: OSType, actual_type: ?*OSType, buffer_size: ByteCount, actual_size: ?*ByteCount, out_data: *anyopaque) OSStatus;

fn fourCC(comptime s: *const [4]u8) u32 {
    return (@as(u32, s[0]) << 24) | (@as(u32, s[1]) << 16) | (@as(u32, s[2]) << 8) | s[3];
}

const k_event_class_keyboard = fourCC("keyb");
const k_event_hot_key_pressed: u32 = 5;
const k_event_param_direct_object = fourCC("----");
const type_event_hot_key_id = fourCC("hkid");
const k_event_hot_key_exclusive: OptionBits = 1;
const event_not_handled_err: OSStatus = -9874;
const cmd_key: u32 = 1 << 8;
const shift_key: u32 = 1 << 9;
const option_key: u32 = 1 << 11;
const control_key: u32 = 1 << 12;

pub const Callback = struct {
    ctx: ?*anyopaque = null,
    func: *const fn (?*anyopaque) void,
};

/// An app-owned registration. Use it with the app that returned it.
pub const Registration = struct {
    owner: *const Registry,
    id: u32,
};

const Entry = struct {
    callback: Callback,
    ref: EventHotKeyRef,
    key_code: u32,
    modifiers: u32,
};

pub const Registry = struct {
    handler_ref: EventHandlerRef = null,
    signature: OSType = 0,
    entries: std.AutoHashMapUnmanaged(u32, Entry) = .empty,
    next_id: u32 = 1,

    pub fn register(r: *Registry, gpa: std.mem.Allocator, shortcut: Shortcut, callback: Callback) !Registration {
        if (!objc.isMainThread()) return error.WrongThread;
        const key_code = macKeyCode(shortcut.key) orelse return error.UnsupportedShortcut;
        if (!(shortcut.cmd or shortcut.ctrl or shortcut.alt or shortcut.shift)) return error.UnsupportedShortcut;
        const modifiers: u32 =
            @as(u32, if (shortcut.cmd) cmd_key else 0) |
            @as(u32, if (shortcut.shift) shift_key else 0) |
            @as(u32, if (shortcut.alt) option_key else 0) |
            @as(u32, if (shortcut.ctrl) control_key else 0);
        if (r.hasChord(key_code, modifiers)) return error.ShortcutUnavailable;
        const id = r.next_id;
        if (id == 0) return error.TooManyShortcutRegistrations;
        const target = GetApplicationEventTarget() orelse return error.ShortcutUnavailable;
        if (r.signature == 0) {
            const addr = @intFromPtr(r);
            const mixed: u32 = @truncate(addr ^ (addr >> 32));
            r.signature = if (mixed == 0) 1 else mixed;
        }
        try r.ensureHandler(target);
        var ref: EventHotKeyRef = null;
        if (RegisterEventHotKey(key_code, modifiers, .{ .signature = r.signature, .id = id }, target, k_event_hot_key_exclusive, &ref) != 0)
            return error.ShortcutUnavailable;
        errdefer _ = UnregisterEventHotKey(ref);
        try r.entries.put(gpa, id, .{ .callback = callback, .ref = ref, .key_code = key_code, .modifiers = modifiers });
        r.next_id +%= 1;
        return .{ .owner = r, .id = id };
    }

    pub fn unregister(r: *Registry, registration: Registration) void {
        if (!objc.isMainThread() or registration.owner != r) return;
        const removed = r.entries.fetchRemove(registration.id) orelse return;
        _ = UnregisterEventHotKey(removed.value.ref);
    }

    pub fn deinit(r: *Registry, gpa: std.mem.Allocator) void {
        var it = r.entries.valueIterator();
        while (it.next()) |entry| _ = UnregisterEventHotKey(entry.ref);
        r.entries.deinit(gpa);
        if (r.handler_ref) |href| _ = RemoveEventHandler(href);
        r.* = .{};
    }

    pub fn dispatchHotKey(r: *Registry, id: u32) bool {
        const entry = r.entries.get(id) orelse return false;
        entry.callback.func(entry.callback.ctx);
        return true;
    }

    fn hasChord(r: *const Registry, key_code: u32, modifiers: u32) bool {
        var it = r.entries.valueIterator();
        while (it.next()) |entry| {
            if (entry.key_code == key_code and entry.modifiers == modifiers) return true;
        }
        return false;
    }

    fn ensureHandler(r: *Registry, target: EventTargetRef) !void {
        if (r.handler_ref != null) return;
        const spec = [_]EventTypeSpec{.{ .event_class = k_event_class_keyboard, .event_kind = k_event_hot_key_pressed }};
        var href: EventHandlerRef = null;
        if (InstallEventHandler(target, &onHotKeyEvent, spec.len, &spec, r, &href) != 0)
            return error.ShortcutUnavailable;
        r.handler_ref = href;
    }

    fn onHotKeyEvent(_: EventHandlerCallRef, event: EventRef, user_data: ?*anyopaque) callconv(.c) OSStatus {
        const r: *Registry = @ptrCast(@alignCast(user_data orelse return event_not_handled_err));
        var hk_id: EventHotKeyID = undefined;
        if (GetEventParameter(event, k_event_param_direct_object, type_event_hot_key_id, null, @sizeOf(EventHotKeyID), null, &hk_id) != 0)
            return event_not_handled_err;
        if (hk_id.signature != r.signature) return event_not_handled_err;
        return if (r.dispatchHotKey(hk_id.id)) 0 else event_not_handled_err;
    }
};

pub fn registerApp(app: anytype, shortcut: Shortcut, callback: Callback) !Registration {
    if (!objc.isMainThread()) return error.WrongThread;
    if (app.flags.hidden or app.stopping) return error.GlobalShortcutsUnavailable;
    return app.global_shortcuts.register(app.gpa, shortcut, callback);
}

pub fn unregisterApp(app: anytype, registration: Registration) !void {
    if (!objc.isMainThread()) return error.WrongThread;
    app.global_shortcuts.unregister(registration);
}

fn macKeyCode(key: u21) ?u32 {
    if (key == 0) return null;
    const k = if (key == Shortcut.tab or key >= 128) key else std.ascii.toLower(@intCast(key));
    return switch (k) {
        'a' => 0x00,
        's' => 0x01,
        'd' => 0x02,
        'f' => 0x03,
        'h' => 0x04,
        'g' => 0x05,
        'z' => 0x06,
        'x' => 0x07,
        'c' => 0x08,
        'v' => 0x09,
        'b' => 0x0B,
        'q' => 0x0C,
        'w' => 0x0D,
        'e' => 0x0E,
        'r' => 0x0F,
        'y' => 0x10,
        't' => 0x11,
        '1' => 0x12,
        '2' => 0x13,
        '3' => 0x14,
        '4' => 0x15,
        '6' => 0x16,
        '5' => 0x17,
        '=' => 0x18,
        '9' => 0x19,
        '7' => 0x1A,
        '-' => 0x1B,
        '8' => 0x1C,
        '0' => 0x1D,
        ']' => 0x1E,
        'o' => 0x1F,
        'u' => 0x20,
        '[' => 0x21,
        'i' => 0x22,
        'p' => 0x23,
        Shortcut.enter => 0x24,
        'l' => 0x25,
        'j' => 0x26,
        '\'' => 0x27,
        'k' => 0x28,
        ';' => 0x29,
        '\\' => 0x2A,
        ',' => 0x2B,
        '/' => 0x2C,
        'n' => 0x2D,
        'm' => 0x2E,
        '.' => 0x2F,
        Shortcut.tab => 0x30,
        ' ' => 0x31,
        '`' => 0x32,
        Shortcut.backspace => 0x33,
        Shortcut.escape => 0x35,
        Shortcut.home => 0x73,
        Shortcut.page_up => 0x74,
        Shortcut.forward_delete => 0x75,
        Shortcut.end => 0x77,
        Shortcut.page_down => 0x79,
        Shortcut.left => 0x7B,
        Shortcut.right => 0x7C,
        Shortcut.down => 0x7D,
        Shortcut.up => 0x7E,
        Shortcut.f(1) => 0x7A,
        Shortcut.f(2) => 0x78,
        Shortcut.f(3) => 0x63,
        Shortcut.f(4) => 0x76,
        Shortcut.f(5) => 0x60,
        Shortcut.f(6) => 0x61,
        Shortcut.f(7) => 0x62,
        Shortcut.f(8) => 0x64,
        Shortcut.f(9) => 0x65,
        Shortcut.f(10) => 0x6D,
        Shortcut.f(11) => 0x67,
        Shortcut.f(12) => 0x6F,
        else => null,
    };
}

test "macOS global shortcut registration, collision, dispatch, teardown and thread rules" {
    const testing = std.testing;
    const App = @import("app.zig").App;
    const Probe = struct {
        calls: usize = 0,
        on_main: bool = false,
        fn call(ctx: ?*anyopaque) void {
            const p: *@This() = @ptrCast(@alignCast(ctx.?));
            p.calls += 1;
            p.on_main = objc.isMainThread();
        }
    };
    const makeTestApp = struct {
        fn f(hidden: bool) !*App {
            const app = try testing.allocator.create(App);
            app.* = .{
                .gpa = testing.allocator,
                .io = testing.io,
                .options = .{ .quit_on_last_window_closed = false },
                .nsapp = objc.msg(objc.Object, objc.class("NSApplication"), "sharedApplication", .{}),
                .delegate = objc.msg(objc.Object, objc.class("NSObject"), "new", .{}),
                .flags = .{ .hidden = hidden },
            };
            return app;
        }
        fn free(app: *App) void {
            app.global_shortcuts.deinit(app.gpa);
            app.windows.deinit(app.gpa);
            objc.release(app.delegate);
            app.gpa.destroy(app);
        }
    };
    var probe: Probe = .{};
    const cb: Callback = .{ .ctx = &probe, .func = Probe.call };
    const chord: Shortcut = .{ .key = Shortcut.f(10), .ctrl = true, .alt = true, .shift = true };

    const hidden = try makeTestApp.f(true);
    defer makeTestApp.free(hidden);
    try testing.expectError(error.GlobalShortcutsUnavailable, hidden.registerGlobalShortcut(chord, cb));

    const owner = try makeTestApp.f(false);
    var owner_live = true;
    defer if (owner_live) makeTestApp.free(owner);
    const other = try makeTestApp.f(false);
    defer makeTestApp.free(other);

    try testing.expectError(error.UnsupportedShortcut, owner.registerGlobalShortcut(.{ .key = 'k' }, cb));
    const first = try owner.registerGlobalShortcut(chord, cb);
    try testing.expectError(error.ShortcutUnavailable, owner.registerGlobalShortcut(chord, cb));
    try testing.expectError(error.ShortcutUnavailable, other.registerGlobalShortcut(chord, cb));
    try other.unregisterGlobalShortcut(first);
    try testing.expect(owner.global_shortcuts.dispatchHotKey(first.id));
    try testing.expectEqual(@as(usize, 1), probe.calls);
    try testing.expect(probe.on_main);

    try owner.unregisterGlobalShortcut(first);
    try testing.expect(!owner.global_shortcuts.dispatchHotKey(first.id));
    const second = try owner.registerGlobalShortcut(chord, cb);
    try testing.expect(first.id != second.id);
    try testing.expect(!owner.global_shortcuts.dispatchHotKey(first.id));
    try testing.expect(owner.global_shortcuts.dispatchHotKey(second.id));
    try testing.expectEqual(@as(usize, 2), probe.calls);

    const OffThread = struct {
        reg_err: ?anyerror = null,
        unreg_err: ?anyerror = null,
        fn run(self: *@This(), app: *App, c: Shortcut, call: Callback, reg: Registration) void {
            _ = app.registerGlobalShortcut(c, call) catch |e| {
                self.reg_err = e;
            };
            app.unregisterGlobalShortcut(reg) catch |e| {
                self.unreg_err = e;
            };
        }
    };
    var off: OffThread = .{};
    const t = try std.Thread.spawn(.{}, OffThread.run, .{ &off, owner, chord, cb, second });
    t.join();
    try testing.expectEqual(@as(?anyerror, error.WrongThread), off.reg_err);
    try testing.expectEqual(@as(?anyerror, error.WrongThread), off.unreg_err);

    makeTestApp.free(owner);
    owner_live = false;
    const third = try other.registerGlobalShortcut(chord, cb);
    try other.unregisterGlobalShortcut(third);
}
