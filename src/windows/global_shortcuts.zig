//! The application's opt-in system shortcuts use a message-only window.
//! Windows dispatches their messages on the app thread, even with no focused window.
const std = @import("std");
const w = @import("win32.zig");
const Shortcut = @import("../ui/input.zig").Shortcut;
const key_names = @import("key_names.zig");

const wm_hotkey = 0x0312;
const mod_no_repeat = 0x4000;
const max_id = 0xBFFF;

extern "user32" fn RegisterHotKey(window: w.HWND, id: c_int, modifiers: u32, virtual_key: u32) callconv(.winapi) w.BOOL;
extern "user32" fn UnregisterHotKey(window: w.HWND, id: c_int) callconv(.winapi) w.BOOL;

pub const Callback = struct {
    ctx: ?*anyopaque = null,
    func: *const fn (?*anyopaque) void,
};

/// An app-owned registration. Use it with the app that returned it.
pub const Registration = struct {
    owner: *const Registry,
    id: u16,
};

pub const Registry = struct {
    window: ?w.HWND = null,
    entries: std.AutoHashMapUnmanaged(u16, Callback) = .empty,
    // Messages already queued for a cancelled ID must never reach another handler.
    next_id: u16 = 1,

    pub fn register(r: *Registry, gpa: std.mem.Allocator, shortcut: Shortcut, callback: Callback) !Registration {
        const key = virtualKey(shortcut.key) orelse return error.UnsupportedShortcut;
        if (shortcut.cmd or !(shortcut.ctrl or shortcut.alt or shortcut.shift)) return error.UnsupportedShortcut;
        if (r.next_id > max_id) return error.TooManyShortcutRegistrations;
        const window = try r.messageWindow();
        const id = r.next_id;
        try r.entries.put(gpa, id, callback);
        errdefer _ = r.entries.remove(id);
        const modifiers: u32 = mod_no_repeat |
            @as(u32, if (shortcut.alt) 1 else 0) |
            @as(u32, if (shortcut.ctrl) 2 else 0) |
            @as(u32, if (shortcut.shift) 4 else 0);
        if (RegisterHotKey(window, id, modifiers, key) == 0) return error.ShortcutUnavailable;
        r.next_id += 1;
        return .{ .owner = r, .id = id };
    }

    pub fn unregister(r: *Registry, registration: Registration) void {
        if (registration.owner != r or !r.entries.remove(registration.id)) return;
        _ = UnregisterHotKey(r.window.?, registration.id);
    }

    pub fn deinit(r: *Registry, gpa: std.mem.Allocator) void {
        if (r.window) |window| {
            _ = w.SetWindowLongPtrW(window, w.GWLP_USERDATA, 0);
            var ids = r.entries.keyIterator();
            while (ids.next()) |id| _ = UnregisterHotKey(window, id.*);
            _ = w.DestroyWindow(window);
        }
        r.entries.deinit(gpa);
        r.* = .{};
    }

    fn messageWindow(r: *Registry) !w.HWND {
        if (r.window) |window| return window;
        const class = std.unicode.utf8ToUtf16LeStringLiteral("nanoui.global-shortcuts");
        const instance = w.GetModuleHandleW(null);
        _ = w.RegisterClassExW(&.{ .lpfnWndProc = message, .hInstance = instance, .lpszClassName = class });
        const parent: w.HWND = @ptrFromInt(@as(usize, @bitCast(@as(isize, -3)))); // HWND_MESSAGE
        const window = w.CreateWindowExW(0, class, class, 0, 0, 0, 0, 0, parent, null, instance, null) orelse return error.CreateWindow;
        _ = w.SetWindowLongPtrW(window, w.GWLP_USERDATA, @bitCast(@intFromPtr(r)));
        r.window = window;
        return window;
    }

    fn message(window: w.HWND, msg: u32, wp: w.WPARAM, lp: w.LPARAM) callconv(.winapi) w.LRESULT {
        if (msg != wm_hotkey) return w.DefWindowProcW(window, msg, wp, lp);
        const id = std.math.cast(u16, wp) orelse return 0;
        const pointer = w.GetWindowLongPtrW(window, w.GWLP_USERDATA);
        if (pointer == 0) return 0;
        const r: *Registry = @ptrFromInt(@as(usize, @bitCast(pointer)));
        const callback = r.entries.get(id) orelse return 0;
        callback.func(callback.ctx);
        return 0;
    }
};

fn virtualKey(key: u21) ?u32 {
    if (key == 0 or key == Shortcut.f(12)) return null;
    // Prefer a regular punctuation key to its keypad equivalent.
    for (1..256) |vk| if (key_names.letter(@intCast(vk)) == key) return @intCast(vk);
    for (1..256) |vk| if (key_names.upKey(@intCast(vk)) == key) return @intCast(vk);
    return null;
}

test "global shortcut collisions, cancellation and app cleanup use the message window" {
    const testing = std.testing;
    const Probe = struct {
        calls: usize = 0,
        thread: u32 = 0,
        fn call(ctx: ?*anyopaque) void {
            const probe: *@This() = @ptrCast(@alignCast(ctx.?));
            probe.calls += 1;
            probe.thread = w.GetCurrentThreadId();
        }
    };
    var probe: Probe = .{};
    const callback: Callback = .{ .ctx = &probe, .func = Probe.call };
    const chord: Shortcut = .{ .key = Shortcut.f(10), .ctrl = true, .alt = true, .shift = true };
    const App = @import("app.zig").App;
    const owner = try testing.allocator.create(App);
    owner.* = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .options = .{},
        .gui = true,
        .thread_id = w.GetCurrentThreadId(),
    };
    var owner_live = true;
    defer if (owner_live) owner.destroy();
    const other = try testing.allocator.create(App);
    other.* = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .options = .{},
        .gui = true,
        .thread_id = w.GetCurrentThreadId(),
    };
    defer other.destroy();

    const first = try owner.registerGlobalShortcut(chord, callback);
    try testing.expectError(error.ShortcutUnavailable, other.registerGlobalShortcut(chord, callback));
    try other.unregisterGlobalShortcut(first);
    const window = owner.global_shortcuts.window.?;
    try testing.expect(w.PostMessageW(window, wm_hotkey, first.id, 0) != 0);
    var msg: w.MSG = undefined;
    try testing.expect(w.PeekMessageW(&msg, window, wm_hotkey, wm_hotkey, 1) != 0);
    _ = w.DispatchMessageW(&msg);
    try testing.expectEqual(@as(usize, 1), probe.calls);
    try testing.expectEqual(w.GetCurrentThreadId(), probe.thread);

    try owner.unregisterGlobalShortcut(first);
    const second = try owner.registerGlobalShortcut(chord, callback);
    try testing.expect(first.id != second.id);
    try testing.expect(w.PostMessageW(window, wm_hotkey, first.id, 0) != 0);
    try testing.expect(w.PeekMessageW(&msg, window, wm_hotkey, wm_hotkey, 1) != 0);
    _ = w.DispatchMessageW(&msg);
    try testing.expectEqual(@as(usize, 1), probe.calls);

    owner.destroy();
    owner_live = false;
    _ = try other.registerGlobalShortcut(chord, callback);
}
