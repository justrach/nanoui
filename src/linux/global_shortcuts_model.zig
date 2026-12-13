//! Linux global shortcuts' platform-free half, tested on every host: which
//! path a session takes, a `ui.Shortcut` as an X11 keysym and modifier mask,
//! and as the XDG desktop portal's trigger and shortcut id.
const std = @import("std");
const Shortcut = @import("../ui/input.zig").Shortcut;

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

/// The keysym's name, as the shortcuts spec writes the key.
fn keysymName(buf: []u8, sym: u32) ?[]const u8 {
    const named = [_]struct { u32, []const u8 }{
        .{ ' ', "space" },      .{ '!', "exclam" },       .{ '"', "quotedbl" },    .{ '#', "numbersign" },
        .{ '$', "dollar" },     .{ '%', "percent" },      .{ '&', "ampersand" },   .{ '\'', "apostrophe" },
        .{ '(', "parenleft" },  .{ ')', "parenright" },   .{ '*', "asterisk" },    .{ '+', "plus" },
        .{ ',', "comma" },      .{ '-', "minus" },        .{ '.', "period" },      .{ '/', "slash" },
        .{ ':', "colon" },      .{ ';', "semicolon" },    .{ '<', "less" },        .{ '=', "equal" },
        .{ '>', "greater" },    .{ '?', "question" },     .{ '@', "at" },          .{ '[', "bracketleft" },
        .{ '\\', "backslash" }, .{ ']', "bracketright" }, .{ '^', "asciicircum" }, .{ '_', "underscore" },
        .{ '`', "grave" },      .{ '{', "braceleft" },    .{ '|', "bar" },         .{ '}', "braceright" },
        .{ '~', "asciitilde" }, .{ 0xff08, "BackSpace" }, .{ 0xff09, "Tab" },      .{ 0xff0d, "Return" },
        .{ 0xff1b, "Escape" },  .{ 0xff50, "Home" },      .{ 0xff51, "Left" },     .{ 0xff52, "Up" },
        .{ 0xff53, "Right" },   .{ 0xff54, "Down" },      .{ 0xff55, "Page_Up" },  .{ 0xff56, "Page_Down" },
        .{ 0xff57, "End" },     .{ 0xff63, "Insert" },    .{ 0xffff, "Delete" },
    };
    for (named) |n| if (n[0] == sym) return n[1];
    return switch (sym) {
        '0'...'9', 'a'...'z' => std.fmt.bufPrint(buf, "{c}", .{@as(u8, @intCast(sym))}) catch null,
        0xffbe...0xffd1 => std.fmt.bufPrint(buf, "F{d}", .{sym - 0xffbe + 1}) catch null,
        // Latin-1's other names are long; its keysyms read as `0x..` too.
        else => std.fmt.bufPrint(buf, "0x{x}", .{sym}) catch null,
    };
}

/// `s` as the portal's `preferred_trigger` (the XDG shortcuts spec's
/// `CTRL+SHIFT+a`), written into `buf`; null when it has no trigger.
pub fn portalTrigger(buf: []u8, s: Shortcut) ?[]const u8 {
    const chord = x11Chord(s) orelse return null;
    var name_buf: [8]u8 = undefined;
    const name = keysymName(&name_buf, chord.keysym) orelse return null;
    return std.fmt.bufPrint(buf, "{s}{s}{s}{s}", .{
        if (s.ctrl) "CTRL+" else "",
        if (s.alt) "ALT+" else "",
        if (s.shift) "SHIFT+" else "",
        name,
    }) catch null;
}

/// The portal shortcut id of registration `id`.
pub fn portalId(buf: []u8, id: u32) []const u8 {
    return std.fmt.bufPrint(buf, "nanoui-{d}", .{id}) catch unreachable;
}

/// The registration a portal shortcut id names, or null when it isn't ours.
pub fn parsePortalId(text: []const u8) ?u32 {
    if (!std.mem.startsWith(u8, text, "nanoui-")) return null;
    return std.fmt.parseInt(u32, text["nanoui-".len..], 10) catch null;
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

test "Linux global shortcuts write portal triggers and ids" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("CTRL+SHIFT+a", portalTrigger(&buf, .{ .key = 'A', .ctrl = true, .shift = true }).?);
    try testing.expectEqualStrings("CTRL+ALT+space", portalTrigger(&buf, .{ .key = ' ', .ctrl = true, .alt = true }).?);
    try testing.expectEqualStrings("ALT+F10", portalTrigger(&buf, .{ .key = Shortcut.f(10), .alt = true }).?);
    try testing.expectEqualStrings("SHIFT+Return", portalTrigger(&buf, .{ .key = Shortcut.enter, .shift = true }).?);
    try testing.expectEqualStrings("CTRL+slash", portalTrigger(&buf, .{ .key = '/', .ctrl = true }).?);
    try testing.expectEqualStrings("CTRL+7", portalTrigger(&buf, .{ .key = '7', .ctrl = true }).?);
    try testing.expectEqual(@as(?[]const u8, null), portalTrigger(&buf, .{ .key = 'k' }));
    try testing.expectEqual(@as(?[]const u8, null), portalTrigger(buf[0..4], .{ .key = 'k', .ctrl = true, .alt = true }));

    try testing.expectEqualStrings("nanoui-42", portalId(&buf, 42));
    try testing.expectEqual(@as(?u32, 42), parsePortalId("nanoui-42"));
    try testing.expectEqual(@as(?u32, null), parsePortalId("other-42"));
    try testing.expectEqual(@as(?u32, null), parsePortalId("nanoui-"));
    try testing.expectEqual(@as(?u32, null), parsePortalId("nanoui-4x"));
}
