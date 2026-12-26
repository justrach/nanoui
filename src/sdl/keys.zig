//! Keys from SDL for a surface: named keys, shortcuts, typed text, and a
//! remote's D-pad (arrows that move the focus, OK, Back) on devices with no
//! keyboard and no pointer.
const std = @import("std");
const c = @import("c.zig");
const input = @import("../ui/input.zig");
const Key = input.Key;
const Shortcut = input.Shortcut;
const Direction = @import("spatial.zig").Direction;

/// SDL keycodes of the keys that are not text.
pub fn keyOf(sym: i32) ?Key {
    return switch (sym) {
        c.K_BACKSPACE => .backspace,
        c.K_DELETE => .delete,
        c.K_INSERT => .insert,
        c.K_LEFT => .left,
        c.K_RIGHT => .right,
        c.K_UP => .up,
        c.K_DOWN => .down,
        c.K_HOME => .home,
        c.K_END => .end,
        c.K_RETURN, c.K_KP_ENTER, c.K_SELECT => .enter,
        c.K_TAB => .tab,
        c.K_ESCAPE, c.K_AC_BACK => .escape,
        c.K_PAGEUP => .page_up,
        c.K_PAGEDOWN => .page_down,
        c.K_F1...c.K_F12 => @fromBackingInt(@intCast(@backingInt(Key.f1) + (sym - c.K_F1))),
        else => null,
    };
}

/// The shortcut's key for a named key (`Shortcut.up` and the like).
pub fn shortcutKey(k: Key) ?u21 {
    return switch (k) {
        .up => Shortcut.up,
        .down => Shortcut.down,
        .left => Shortcut.left,
        .right => Shortcut.right,
        .tab => Shortcut.tab,
        .escape => Shortcut.escape,
        .enter => Shortcut.enter,
        .page_up => Shortcut.page_up,
        .page_down => Shortcut.page_down,
        .home => Shortcut.home,
        .end => Shortcut.end,
        else => null,
    };
}

pub const Mods = struct {
    shift: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    cmd: bool = false,

    pub fn of(mod: u16) Mods {
        return .{
            .shift = mod & c.KMOD_SHIFT != 0,
            .ctrl = mod & c.KMOD_CTRL != 0,
            .alt = mod & c.KMOD_ALT != 0,
            .cmd = mod & c.KMOD_GUI != 0,
        };
    }
};

/// What a key press asks of the view, in order: a shortcut it may take,
/// then (if it didn't) a named key with Shift as given.
pub const Press = struct {
    shortcut: ?Shortcut = null,
    key: ?Key = null,
    shift: bool = false,
    /// The D-pad's arrow: the focus goes that way on the screen
    /// (`spatial.move`), or failing that as `key` and `shift` say.
    move: ?Direction = null,
    /// A character typed with no text field to take it: the view's, as
    /// text (`Input.chars`), once it has left it as a shortcut.
    char: ?u21 = null,
};

/// What has the keyboard: no text field, a field of one line, or of many.
pub const Editing = enum { none, line, lines };

/// A key press as the view sees it. With `dpad`, once the view has
/// declined an arrow as a shortcut it moves the focus (a remote has no
/// other way to reach a button): to the box that way on the screen, or as
/// Tab and Shift+Tab do when none is. All four outside a text field, up
/// and down in a field of one line (left and right move its caret), none
/// in a field of many lines.
pub fn press(sym: i32, mods: Mods, editing: Editing, dpad: bool) Press {
    if (keyOf(sym)) |k| {
        var p: Press = .{ .key = k, .shift = mods.shift };
        if (shortcutKey(k)) |sk| if (offered(k, mods, dpad and editing == .none)) {
            p.shortcut = .{ .key = sk, .ctrl = mods.ctrl, .alt = mods.alt, .shift = mods.shift, .cmd = mods.cmd };
        };
        p.move = if (!dpad or editing == .lines) null else switch (k) {
            .down => .down,
            .up => .up,
            .right => if (editing == .none) .right else null,
            .left => if (editing == .none) .left else null,
            else => null,
        };
        if (p.move) |dir| {
            p.key = .tab;
            p.shift = dir == .up or dir == .left;
        }
        return p;
    }
    // A character with Ctrl or Alt: a shortcut only, its text comes (or
    // not) as SDL's text input.
    const plain = keypadDigit(sym) orelse sym;
    if ((mods.ctrl or mods.alt or mods.cmd) and plain > 0 and plain < 0x110000) {
        const cp: u21 = @intCast(plain);
        return .{ .shortcut = .{ .key = Shortcut.keyOf(cp), .ctrl = mods.ctrl, .alt = mods.alt, .shift = mods.shift, .cmd = mods.cmd } };
    }
    // A character and no field for SDL's text input: Space presses the
    // focused button, a remote's digits are the view's to read. It is the
    // key's own character, whatever the layout makes of it with Shift.
    if (editing == .none and plain >= 0x20 and plain != 0x7f and plain < 0x110000) {
        const cp: u21 = @intCast(plain);
        const upper = mods.shift and cp >= 'a' and cp <= 'z';
        return .{ .shortcut = .{ .key = Shortcut.keyOf(cp), .shift = mods.shift }, .char = if (upper) cp - 32 else cp };
    }
    return .{};
}

/// The digit of a keypad's key (a remote's number keys, on some).
fn keypadDigit(sym: i32) ?i32 {
    // SDL_SCANCODE_KP_1 (89) to KP_9, then KP_0.
    const first = c.scancodeKey(89);
    if (sym < first or sym > first + 9) return null;
    return if (sym == first + 9) '0' else '1' + (sym - first);
}

/// Named keys offered as shortcuts first, as on Linux: with a modifier,
/// or the keys that scroll, move the focus or dismiss; `sides`: also left
/// and right (the D-pad outside a text field: a player seeks on them).
fn offered(k: Key, mods: Mods, sides: bool) bool {
    if (mods.ctrl or mods.alt or mods.cmd) return true;
    return switch (k) {
        .up, .down, .page_up, .page_down, .tab, .escape => true,
        .left, .right => sides,
        else => false,
    };
}

/// Text typed, as UTF-8, from SDL's fixed buffer.
pub fn typed(e: *const c.TextInputEvent) []const u8 {
    return std.mem.sliceTo(&e.text, 0);
}

const testing = std.testing;

test "named keys and a remote's keys" {
    try testing.expectEqual(Key.enter, keyOf(c.K_RETURN).?);
    try testing.expectEqual(Key.escape, keyOf(c.K_AC_BACK).?);
    try testing.expectEqual(Key.f5, keyOf(c.scancodeKey(62)).?);
    try testing.expectEqual(Key.f12, keyOf(c.K_F12).?);
    try testing.expectEqual(@as(?Key, null), keyOf('a'));
}

test "the D-pad moves the focus outside a text field" {
    const down = press(c.K_DOWN, .{}, .none, true);
    try testing.expectEqual(Key.tab, down.key.?);
    try testing.expect(!down.shift);
    try testing.expectEqual(Shortcut.down, down.shortcut.?.key);
    try testing.expectEqual(Direction.down, down.move.?);
    const up = press(c.K_UP, .{}, .none, true);
    try testing.expectEqual(Key.tab, up.key.?);
    try testing.expect(up.shift);
    // Without the D-pad, arrows are arrows, and left and right no shortcuts.
    const right = press(c.K_RIGHT, .{}, .none, false);
    try testing.expectEqual(Key.right, right.key.?);
    try testing.expectEqual(@as(?Shortcut, null), right.shortcut);
    try testing.expectEqual(Shortcut.right, press(c.K_RIGHT, .{}, .none, true).shortcut.?.key);
    // Return goes to the focused button as a key.
    try testing.expectEqual(@as(?Shortcut, null), press(c.K_RETURN, .{}, .none, true).shortcut);
}

test "the D-pad leaves a one-line field by up and down, and moves its caret" {
    try testing.expectEqual(Key.tab, press(c.K_DOWN, .{}, .line, true).key.?);
    try testing.expect(press(c.K_UP, .{}, .line, true).shift);
    const left = press(c.K_LEFT, .{}, .line, true);
    try testing.expectEqual(Key.left, left.key.?);
    try testing.expectEqual(@as(?Shortcut, null), left.shortcut);
    // A field of many lines keeps all four.
    try testing.expectEqual(Key.down, press(c.K_DOWN, .{}, .lines, true).key.?);
}

test "a character is a shortcut with a modifier, or with no field to type it in" {
    // In a field it comes as SDL's text input.
    try testing.expectEqual(Press{}, press('a', .{}, .line, false));
    const plain = press('a', .{ .shift = true }, .none, false);
    try testing.expectEqual(@as(u21, 'a'), plain.shortcut.?.key);
    try testing.expectEqual(@as(?u21, 'A'), plain.char);
    try testing.expectEqual(@as(?u21, ' '), press(' ', .{}, .none, true).char);
    try testing.expectEqual(@as(?u21, '5'), press(c.scancodeKey(93), .{}, .none, true).char);
    try testing.expectEqual(@as(?u21, '0'), press(c.scancodeKey(98), .{}, .none, true).char);
    const p = press('A', .{ .ctrl = true, .shift = true }, .none, false);
    try testing.expectEqual(@as(u21, 'a'), p.shortcut.?.key);
    try testing.expect(p.shortcut.?.ctrl and p.shortcut.?.shift);
    try testing.expectEqual(@as(?Key, null), p.key);
}
