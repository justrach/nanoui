//! Unsupported-platform global shortcut contract shared by hosts without OS
//! system-wide shortcut registration (Linux, iOS, Android).
const Shortcut = @import("ui/input.zig").Shortcut;

pub const Callback = struct {
    ctx: ?*anyopaque = null,
    func: *const fn (?*anyopaque) void,
};

pub const Registration = struct {
    id: u32 = 0,
};

pub fn registerUnsupported(_: Shortcut, _: Callback) error{GlobalShortcutsUnsupported}!Registration {
    return error.GlobalShortcutsUnsupported;
}

pub fn unregisterUnsupported(_: Registration) error{GlobalShortcutsUnsupported}!void {
    return error.GlobalShortcutsUnsupported;
}
