//! Key combinations as each platform writes them: the Mac's symbols
//! (⌘⇧M) where they are the norm, words elsewhere (Ctrl+Shift+M), where
//! Command shortcuts are Control ones.
const std = @import("std");
const builtin = @import("builtin");

/// Whether this platform's command key is Command (macOS, and iOS with a
/// keyboard) or Control.
pub const mac = builtin.os.tag == .macos or builtin.os.tag == .ios;

/// `s` (written with the Mac's ⌘ ⌃ ⌥ ⇧) as this platform shows it.
pub fn label(comptime s: []const u8) []const u8 {
    if (mac) return s;
    return comptime blk: {
        @setEvalBranchQuota(100_000);
        var out: []const u8 = "";
        var i: usize = 0;
        while (i < s.len) {
            const rest = s[i..];
            const subs = .{ .{ "⌘", "Ctrl+" }, .{ "⌃", "Ctrl+" }, .{ "⌥", "Alt+" }, .{ "⇧", "Shift+" } };
            var matched = false;
            for (subs) |sub| if (std.mem.startsWith(u8, rest, sub[0])) {
                // ⌘⌃ is one Ctrl here.
                if (!std.mem.endsWith(u8, out, sub[1])) out = out ++ sub[1];
                i += sub[0].len;
                matched = true;
                break;
            };
            if (!matched) {
                out = out ++ s[i .. i + 1];
                i += 1;
            }
        }
        break :blk out;
    };
}

/// While true, the menu bar's key equivalents are held back: a view that
/// captures key combinations (a shortcut editor) gets ⌘ chords as its
/// own shortcuts, and the main menu's `performKeyEquivalent:` says no.
pub var menu_key_equivalents_suspended: bool = false;

/// Holds the menu bar's key equivalents back (`true`) or lets them work
/// again. Main thread. No effect where nanoui has no native menu bar.
pub fn suspendMenuKeyEquivalents(on: bool) void {
    menu_key_equivalents_suspended = on;
    // The runtime library (`rt.zig`) keeps its own copy, and its menu
    // handling reads that one.
    if (comptime @import("../rt.zig").enabled) {
        const Ext = struct {
            extern fn nanoui_rt_suspend_menu_key_equivalents(on: u8) callconv(.c) void;
        };
        Ext.nanoui_rt_suspend_menu_key_equivalents(@intFromBool(on));
    }
}

/// The key a shifted punctuation mark is typed with on a US keyboard
/// (`!` is Shift+1), or null: menus and shortcuts name the unshifted key.
pub fn unshiftedUs(cp: u21) ?u21 {
    const pairs = [_][2]u21{
        .{ '!', '1' },  .{ '@', '2' }, .{ '#', '3' },  .{ '$', '4' }, .{ '%', '5' },
        .{ '^', '6' },  .{ '&', '7' }, .{ '*', '8' },  .{ '(', '9' }, .{ ')', '0' },
        .{ '~', '`' },  .{ '_', '-' }, .{ '+', '=' },  .{ '{', '[' }, .{ '}', ']' },
        .{ '|', '\\' }, .{ ':', ';' }, .{ '"', '\'' }, .{ '<', ',' }, .{ '>', '.' },
        .{ '?', '/' },
    };
    for (pairs) |p| if (p[0] == cp) return p[1];
    return null;
}

/// The unshifted character of a Mac virtual key code on an ANSI keyboard
/// (digits, punctuation), or 0: what Shift+key is offered as when the
/// keyboard layout can't say.
pub fn ansiChar(code: u16) u21 {
    return switch (code) {
        18 => '1',
        19 => '2',
        20 => '3',
        21 => '4',
        23 => '5',
        22 => '6',
        26 => '7',
        28 => '8',
        25 => '9',
        29 => '0',
        27 => '-',
        24 => '=',
        33 => '[',
        30 => ']',
        42 => '\\',
        41 => ';',
        39 => '\'',
        43 => ',',
        47 => '.',
        44 => '/',
        50 => '`',
        else => 0,
    };
}

/// The key a Command, Control or Option chord (`chord`) on Mac virtual
/// key `code` names, given the key its layout types there (`key`). Some
/// layouts type other characters on the digit row without Shift (AZERTY's
/// `&` on 1, Czech's `+`); a chord there names the digit, so ⌥1 and ⌘1
/// work on every layout. Letters and other keys keep the layout's
/// character, as Command shortcuts do on AZERTY and Dvorak.
pub fn chordKey(code: u16, key: u21, chord: bool) u21 {
    if (!chord or (key >= '0' and key <= '9')) return key;
    const ansi = ansiChar(code);
    return if (ansi >= '0' and ansi <= '9') ansi else key;
}

test "shifted punctuation names its key" {
    try std.testing.expectEqual(@as(?u21, '1'), unshiftedUs('!'));
    try std.testing.expectEqual(@as(?u21, null), unshiftedUs('a'));
    try std.testing.expectEqual(@as(u21, '1'), ansiChar(18));
}

test "a chord on a digit key names the digit whatever the layout types there" {
    // AZERTY's 1 key types `&` and Czech's types `+` without Shift.
    try std.testing.expectEqual(@as(u21, '1'), chordKey(18, '&', true));
    try std.testing.expectEqual(@as(u21, '2'), chordKey(19, '+', true));
    // A layout with digits there keeps them, as does a key off the digit row.
    try std.testing.expectEqual(@as(u21, '2'), chordKey(19, '2', true));
    try std.testing.expectEqual(@as(u21, 'q'), chordKey(0, 'q', true));
    try std.testing.expectEqual(@as(u21, '-'), chordKey(27, '-', true));
    // Without Command, Control or Option the key is what the layout types.
    try std.testing.expectEqual(@as(u21, '&'), chordKey(18, '&', false));
}

test "labels" {
    if (mac) {
        try std.testing.expectEqualStrings("⌘⇧M", label("⌘⇧M"));
    } else {
        try std.testing.expectEqualStrings("Ctrl+Shift+M", label("⌘⇧M"));
        try std.testing.expectEqualStrings("Ctrl+=", label("⌘⌃="));
        try std.testing.expectEqualStrings("Ctrl+I switches.", label("⌘I switches."));
    }
}
