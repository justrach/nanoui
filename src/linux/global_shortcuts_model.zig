//! Linux global shortcuts' platform-free half, tested on every host: which
//! path a session takes, a `ui.Shortcut` as an X11 keysym and modifier mask,
//! and the same chord as an XDG GlobalShortcuts `preferred_trigger`.
const std = @import("std");
const Shortcut = @import("../ui/input.zig").Shortcut;

/// The function a registration calls, once per press, on the app thread.
pub const Callback = struct {
    ctx: ?*anyopaque = null,
    func: *const fn (?*anyopaque) void,
};

/// How a session offers system-wide shortcuts.
pub const Session = enum {
    /// No display: unsupported.
    none,
    /// An X server: a passive grab on the root window (`XGrabKey`).
    x11,
    /// Wayland: only the GlobalShortcuts portal can bind keys there.
    portal,
};

/// The session's path, from `WAYLAND_DISPLAY` and `DISPLAY`. Wayland wins even
/// with `GDK_BACKEND=x11`: an Xwayland grab sees keys only while an Xwayland
/// window has focus, so it is never global.
pub fn session(wayland_display: ?[]const u8, display: ?[]const u8) Session {
    if (wayland_display) |w| if (w.len > 0) return .portal;
    if (display) |d| if (d.len > 0) return .x11;
    return .none;
}

// X11's modifier masks.
pub const shift_mask: u32 = 1 << 0;
pub const lock_mask: u32 = 1 << 1;
pub const control_mask: u32 = 1 << 2;
pub const mod1_mask: u32 = 1 << 3;
/// Where NumLock usually is, when the keymap doesn't say.
pub const mod2_mask: u32 = 1 << 4;

/// A chord as X11 grabs it.
pub const X11Chord = struct { keysym: u32, modifiers: u32 };

/// The keysym and modifiers of `s`, or null when X11 can't grab it here: no
/// key, no Control, Alt or Shift, or Command (Linux keys never carry it).
pub fn x11Chord(s: Shortcut) ?X11Chord {
    if (s.cmd or !(s.ctrl or s.alt or s.shift)) return null;
    return .{
        .keysym = keysym(s.key) orelse return null,
        .modifiers = (if (s.shift) shift_mask else 0) |
            (if (s.ctrl) control_mask else 0) |
            (if (s.alt) mod1_mask else 0),
    };
}

/// The modifier sets one chord is grabbed with, so that CapsLock and NumLock
/// don't hide it. With no NumLock mask, the repeats are harmless.
pub fn lockVariants(modifiers: u32, num_lock: u32) [4]u32 {
    return .{ modifiers, modifiers | lock_mask, modifiers | num_lock, modifiers | lock_mask | num_lock };
}

/// Whether a key event's `state` is the chord's `modifiers`, locks aside.
pub fn stateMatches(modifiers: u32, state: u32, num_lock: u32) bool {
    // The low byte holds the modifiers; buttons and the XKB group sit above.
    return state & 0xff & ~(lock_mask | num_lock) == modifiers;
}

/// The chord as the GlobalShortcuts portal's `preferred_trigger` (XDG
/// shortcuts spec / GNOME: `CTRL+SHIFT+a`, `ALT+F10`). Written into `buf`;
/// null when the chord is unqualified, uses Command, or has no keysym name.
pub fn portalTrigger(s: Shortcut, buf: []u8) ?[]const u8 {
    if (s.cmd or !(s.ctrl or s.alt or s.shift)) return null;
    var n: usize = 0;
    const parts = [_]struct { on: bool, name: []const u8 }{
        .{ .on = s.ctrl, .name = "CTRL" },
        .{ .on = s.alt, .name = "ALT" },
        .{ .on = s.shift, .name = "SHIFT" },
    };
    for (parts) |p| {
        if (!p.on) continue;
        if (n != 0) {
            if (n >= buf.len) return null;
            buf[n] = '+';
            n += 1;
        }
        if (n + p.name.len > buf.len) return null;
        @memcpy(buf[n..][0..p.name.len], p.name);
        n += p.name.len;
    }
    if (n >= buf.len) return null;
    buf[n] = '+';
    n += 1;
    const rest = buf[n..];
    const key = writePortalKey(s.key, rest) orelse return null;
    return buf[0 .. n + key.len];
}

fn writePortalKey(key: u21, buf: []u8) ?[]const u8 {
    const k: u21 = if (key >= 'A' and key <= 'Z') key + ('a' - 'A') else key;
    if ((k >= 'a' and k <= 'z') or (k >= '0' and k <= '9')) {
        if (buf.len == 0) return null;
        buf[0] = @intCast(k);
        return buf[0..1];
    }
    if (k >= 0xF704 and k <= 0xF717) {
        const n: u8 = @intCast(k - 0xF704 + 1);
        const written = std.fmt.bufPrint(buf, "F{d}", .{n}) catch return null;
        return written;
    }
    const name: []const u8 = switch (k) {
        ' ' => "space",
        '.' => "period",
        ',' => "comma",
        ';' => "semicolon",
        '\'' => "apostrophe",
        '/' => "slash",
        '\\' => "backslash",
        '[' => "bracketleft",
        ']' => "bracketright",
        '-' => "minus",
        '=' => "equal",
        '`' => "grave",
        Shortcut.backspace => "BackSpace",
        Shortcut.tab => "Tab",
        Shortcut.enter => "Return",
        Shortcut.escape => "Escape",
        Shortcut.home => "Home",
        Shortcut.left => "Left",
        Shortcut.up => "Up",
        Shortcut.right => "Right",
        Shortcut.down => "Down",
        Shortcut.page_up => "Page_Up",
        Shortcut.page_down => "Page_Down",
        Shortcut.end => "End",
        Shortcut.insert => "Insert",
        Shortcut.forward_delete => "Delete",
        else => return null,
    };
    if (name.len > buf.len) return null;
    @memcpy(buf[0..name.len], name);
    return buf[0..name.len];
}

fn keysym(key: u21) ?u32 {
    return switch (key) {
        // Latin-1's keysyms are its code points; a letter's is its lowercase.
        'A'...'Z' => key + ('a' - 'A'),
        0x20...0x40, 0x5b...0x7e, 0xa0...0xff => key,
        Shortcut.backspace => 0xff08,
        Shortcut.tab => 0xff09,
        Shortcut.enter => 0xff0d,
        Shortcut.escape => 0xff1b,
        Shortcut.home => 0xff50,
        Shortcut.left => 0xff51,
        Shortcut.up => 0xff52,
        Shortcut.right => 0xff53,
        Shortcut.down => 0xff54,
        Shortcut.page_up => 0xff55,
        Shortcut.page_down => 0xff56,
        Shortcut.end => 0xff57,
        Shortcut.insert => 0xff63,
        Shortcut.forward_delete => 0xffff,
        // F1 to F20, consecutive in both.
        0xF704...0xF717 => 0xffbe + @as(u32, key - 0xF704),
        else => null,
    };
}

const testing = std.testing;

test "Linux global shortcuts take the portal on Wayland, X11 on X, else nothing" {
    try testing.expectEqual(Session.portal, session("wayland-0", ":0"));
    try testing.expectEqual(Session.portal, session("wayland-0", null));
    try testing.expectEqual(Session.x11, session(null, ":0"));
    try testing.expectEqual(Session.x11, session("", ":1"));
    try testing.expectEqual(Session.none, session(null, null));
    try testing.expectEqual(Session.none, session("", ""));
}

test "Linux global shortcuts map chords to X11 keysyms and modifier masks" {
    const ctrl_alt_space = x11Chord(.{ .key = ' ', .ctrl = true, .alt = true }).?;
    try testing.expectEqual(@as(u32, 0x20), ctrl_alt_space.keysym);
    try testing.expectEqual(control_mask | mod1_mask, ctrl_alt_space.modifiers);
    // Letters are lowered: the keysym of the key, not of what Shift types.
    try testing.expectEqual(X11Chord{ .keysym = 'k', .modifiers = shift_mask | control_mask }, x11Chord(.{ .key = 'K', .ctrl = true, .shift = true }).?);
    try testing.expectEqual(@as(u32, 0xffbe), x11Chord(.{ .key = Shortcut.f(1), .shift = true }).?.keysym);
    try testing.expectEqual(@as(u32, 0xffc9), x11Chord(.{ .key = Shortcut.f(12), .alt = true }).?.keysym);
    try testing.expectEqual(@as(u32, 0xffd1), x11Chord(.{ .key = Shortcut.f(20), .alt = true }).?.keysym);
    try testing.expectEqual(@as(u32, 0xff0d), x11Chord(.{ .key = Shortcut.enter, .ctrl = true }).?.keysym);
    try testing.expectEqual(@as(u32, 0xff08), x11Chord(.{ .key = Shortcut.backspace, .ctrl = true }).?.keysym);
    try testing.expectEqual(@as(u32, 0xffff), x11Chord(.{ .key = Shortcut.forward_delete, .ctrl = true }).?.keysym);
    try testing.expectEqual(@as(u32, 0xff52), x11Chord(.{ .key = Shortcut.up, .ctrl = true }).?.keysym);
    try testing.expectEqual(@as(u32, 0xff56), x11Chord(.{ .key = Shortcut.page_down, .ctrl = true }).?.keysym);
    try testing.expectEqual(@as(u32, 0xe9), x11Chord(.{ .key = 0xe9, .ctrl = true }).?.keysym);
    // Unqualified, Command, nothing, or a key X11 has no Latin keysym for.
    try testing.expectEqual(@as(?X11Chord, null), x11Chord(.{ .key = 'k' }));
    try testing.expectEqual(@as(?X11Chord, null), x11Chord(.{ .key = 'k', .cmd = true, .ctrl = true }));
    try testing.expectEqual(@as(?X11Chord, null), x11Chord(.{ .key = 0, .ctrl = true }));
    try testing.expectEqual(@as(?X11Chord, null), x11Chord(.{ .key = 0x4e2d, .ctrl = true }));
}

test "Linux global shortcuts grab past CapsLock and NumLock and match without them" {
    const m = control_mask | mod1_mask;
    try testing.expectEqual([4]u32{ m, m | lock_mask, m | mod2_mask, m | lock_mask | mod2_mask }, lockVariants(m, mod2_mask));
    try testing.expectEqual([4]u32{ m, m | lock_mask, m, m | lock_mask }, lockVariants(m, 0));
    try testing.expect(stateMatches(m, m, mod2_mask));
    try testing.expect(stateMatches(m, m | lock_mask | mod2_mask, mod2_mask));
    // Mouse buttons held (bits 8 and up) don't change the chord.
    try testing.expect(stateMatches(m, m | (1 << 8), mod2_mask));
    try testing.expect(!stateMatches(m, m | shift_mask, mod2_mask));
    try testing.expect(!stateMatches(m, control_mask, mod2_mask));
    // NumLock on another modifier is ignored there, and Mod2 then counts.
    try testing.expect(stateMatches(m, m | (1 << 7), 1 << 7));
    try testing.expect(!stateMatches(m, m | mod2_mask, 1 << 7));
}

test "Linux global shortcuts name GNOME portal triggers" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("CTRL+SHIFT+a", portalTrigger(.{ .key = 'A', .ctrl = true, .shift = true }, &buf).?);
    try testing.expectEqualStrings("ALT+F10", portalTrigger(.{ .key = Shortcut.f(10), .alt = true }, &buf).?);
    try testing.expectEqualStrings("CTRL+ALT+SHIFT+F1", portalTrigger(.{ .key = Shortcut.f(1), .ctrl = true, .alt = true, .shift = true }, &buf).?);
    try testing.expectEqualStrings("CTRL+Return", portalTrigger(.{ .key = Shortcut.enter, .ctrl = true }, &buf).?);
    try testing.expectEqualStrings("CTRL+space", portalTrigger(.{ .key = ' ', .ctrl = true }, &buf).?);
    try testing.expectEqualStrings("CTRL+period", portalTrigger(.{ .key = '.', .ctrl = true }, &buf).?);
    try testing.expectEqualStrings("SHIFT+Page_Down", portalTrigger(.{ .key = Shortcut.page_down, .shift = true }, &buf).?);
    try testing.expectEqual(@as(?[]const u8, null), portalTrigger(.{ .key = 'k' }, &buf));
    try testing.expectEqual(@as(?[]const u8, null), portalTrigger(.{ .key = 'k', .cmd = true, .ctrl = true }, &buf));
    try testing.expectEqual(@as(?[]const u8, null), portalTrigger(.{ .key = 0x4e2d, .ctrl = true }, &buf));
}
