//! NanoUIView's keys: key combinations offered to the view first (as
//! `input.shortcut`), Tab's focus traversal, the focused text field's
//! input system, then plain keys and typed text; keys let go
//! (`input.key_up`), Command's included, and all of them when the
//! keyboard goes elsewhere (`input.keys_released`); the modifier keys
//! alone; Paste; and the menu bar's key equivalents held back while a
//! view captures chords (`keys.suspendMenuKeyEquivalents`).
const std = @import("std");
const objc = @import("../objc.zig");
const cf = @import("cf.zig");
const textinput = @import("textinput.zig");
const input = @import("input.zig");
const keys = @import("keys.zig");
const Surface = @import("surface.zig").Surface;
const setMods = @import("surface_events.zig").setMods;

pub const methods = [_]objc.Method{
    .{ .name = "keyDown:", .imp = &keyDown, .types = "v@:@" },
    .{ .name = "keyUp:", .imp = &keyUp, .types = "v@:@" },
    .{ .name = "flagsChanged:", .imp = &flagsChanged, .types = "v@:@" },
    .{ .name = "paste:", .imp = &paste, .types = "v@:@" },
    .{ .name = "performKeyEquivalent:", .imp = &performKeyEquivalent, .types = "c@:@" },
    .{ .name = "menuBeganTracking:", .imp = &menuBeganTracking, .types = "v@:@" },
};

const command_flag: objc.NSUInteger = 1 << 20;

/// The app's one monitor of key-ups (`watch`), kept while it runs.
var command_key_ups: ?objc.Object = null;
var monitor_ctx: u8 = 0;

/// A new view: the Command key-ups AppKit drops, and menus that take the
/// keys while they track (the menu bar, a context menu).
pub fn watch(nsview: objc.Object) void {
    const center = objc.msg(objc.Object, objc.class("NSNotificationCenter"), "defaultCenter", .{});
    objc.msg(void, center, "addObserver:selector:name:object:", .{ nsview, objc.sel("menuBeganTracking:"), objc.nsString("NSMenuDidBeginTrackingNotification"), @as(?objc.Object, null) });
    if (command_key_ups != null) return;
    var block = objc.BlockRet(u8, &.{objc.Object}, ?objc.Object).init(&monitor_ctx, commandKeyUp);
    const mask: u64 = 1 << 11; // NSEventMaskKeyUp
    const m = objc.msg(?objc.Object, objc.class("NSEvent"), "addLocalMonitorForEventsMatchingMask:handler:", .{ mask, &block });
    if (m) |o| command_key_ups = objc.retain(o);
}

/// A view going away stops watching the menus.
pub fn unwatch(nsview: objc.Object) void {
    const center = objc.msg(objc.Object, objc.class("NSNotificationCenter"), "defaultCenter", .{});
    objc.msg(void, center, "removeObserver:name:object:", .{ nsview, objc.nsString("NSMenuDidBeginTrackingNotification"), @as(?objc.Object, null) });
}

/// -[NSApplication sendEvent:] drops a key-up whose modifier flags hold
/// Command: the modifiers at the moment the key is let go, whatever was
/// held when it went down (hold L, press ⌘, let L go). GLFW's, SDL's
/// and winit's `sendEvent:` hand those to the key window; this monitor
/// hands them to the window's NanoUIView when it is the first responder,
/// and keeps them (nil) so none comes twice. Any other key-up goes on.
fn commandKeyUp(_: *u8, event: objc.Object) ?objc.Object {
    const win = objc.msg(?objc.Object, event, "window", .{}) orelse return event;
    return if (sendCommandKeyUp(win, event)) null else event;
}

/// True if `event` was a Command key-up for `win`'s NanoUIView, now sent.
pub fn sendCommandKeyUp(win: objc.Object, event: objc.Object) bool {
    if (objc.msg(objc.NSUInteger, event, "modifierFlags", .{}) & command_flag == 0) return false;
    const first = objc.msg(?objc.Object, win, "firstResponder", .{}) orelse return false;
    if (!objc.msg(objc.BOOL, first, "isKindOfClass:", .{objc.class("NanoUIView")})) return false;
    objc.msg(void, first, "keyUp:", .{event});
    return true;
}

/// Every key held goes elsewhere (`input.keys_released`); a frame being
/// built is built again with it, one in progress asks for the next.
pub fn releaseKeys(s: *Surface) void {
    s.ctx.input.releaseKeys();
    if (s.ctx.building) {
        s.ctx.changed = true;
    } else if (s.in_frame) {
        s.requestFrame();
    } else s.frame();
}

/// The window became key (the modifiers are read: they may have changed
/// while it wasn't), or stopped being key: its keys go to another
/// window, app, sheet or modal panel, and the view lets them go.
pub fn keyWindowChanged(s: *Surface, key: bool) void {
    if (!key) return releaseKeys(s);
    setMods(&s.ctx.input, objc.msg(objc.NSUInteger, objc.class("NSEvent"), "modifierFlags", .{}));
}

/// A menu tracks (the menu bar, a context menu): its loop takes the keys
/// while the window stays key.
fn menuBeganTracking(obj: objc.Object, _: objc.SEL, _: objc.Object) callconv(.c) void {
    const s = surfaceOf(obj) orelse return;
    if (s.window.isFocused()) releaseKeys(s);
}

fn surfaceOf(obj: objc.Object) ?*Surface {
    return objc.getZig(Surface, obj);
}

fn keyDown(obj: objc.Object, _: objc.SEL, event: objc.Object) callconv(.c) void {
    const s = surfaceOf(obj) orelse return;
    deliver(s, event);
}

/// A key let go: a frame with `input.key_up`. One let go with Command
/// held comes by way of `commandKeyUp`, which NSApplication would have
/// dropped; the modifiers alone come to `flagsChanged:`.
fn keyUp(obj: objc.Object, _: objc.SEL, event: objc.Object) callconv(.c) void {
    const s = surfaceOf(obj) orelse return;
    const code = objc.msg(u16, event, "keyCode", .{});
    const in = &s.ctx.input;
    setMods(in, objc.msg(objc.NSUInteger, event, "modifierFlags", .{}));
    const ign = objc.fromNSString(objc.msg(?objc.Object, event, "charactersIgnoringModifiers", .{}));
    if (ign.len == 0) return;
    const cp = std.unicode.utf8Decode(ign[0..@min(ign.len, cf.seqLen(ign[0]))]) catch return;
    const key = shortcutKey(event, code, cp, in);
    in.queueKeyUp(s.gpa, .{ .key = key, .cmd = in.cmd, .ctrl = in.ctrl, .alt = in.alt, .shift = in.shift });
    if (s.in_frame) s.requestFrame() else s.frame();
}

/// While the menu's key equivalents are held back, a ⌘ chord meant for
/// the menu comes to the focused view as a key instead.
fn performKeyEquivalent(obj: objc.Object, _: objc.SEL, event: objc.Object) callconv(.c) objc.BOOL {
    const s = surfaceOf(obj) orelse return objc.NO;
    if (keys.menu_key_equivalents_suspended) {
        const first = objc.msg(?objc.Object, s.window.nswindow, "firstResponder", .{});
        if (first != null and first.? == obj) {
            deliver(s, event);
            return objc.YES;
        }
    }
    return objc.msgSuper(objc.BOOL, obj, objc.class("NSView"), "performKeyEquivalent:", .{event});
}

/// The key a shortcut names for this event: the character without
/// modifiers (Shift+1 is '1' with Shift, not '!'), ASCII lowered;
/// function keys as AppKit's code points. A Command, Control or Option
/// chord on the digit row names the digit (`keys.chordKey`).
pub fn shortcutKey(event: objc.Object, code: u16, ignoring: u21, in: *const input.Input) u21 {
    return keys.chordKey(code, layoutKey(event, code, ignoring, in.shift), in.cmd or in.ctrl or in.alt);
}

fn layoutKey(event: objc.Object, code: u16, ignoring: u21, shift: bool) u21 {
    const key = input.Shortcut.keyOf(ignoring);
    // Shift is the one modifier `charactersIgnoringModifiers` keeps.
    if (!shift or ignoring >= 0xF700 or ignoring == 0x19 or ignoring < 0x20) return key;
    const plain = objc.fromNSString(objc.msg(?objc.Object, event, "charactersByApplyingModifiers:", .{@as(objc.NSUInteger, 0)}));
    if (plain.len > 0) {
        const cp = std.unicode.utf8Decode(plain[0..@min(plain.len, cf.seqLen(plain[0]))]) catch 0;
        if (cp >= 0x20) return input.Shortcut.keyOf(cp);
    }
    const ansi = keys.ansiChar(code);
    return if (ansi != 0) ansi else key;
}

/// A key press, as `keyDown:` has it.
pub fn deliver(s: *Surface, event: objc.Object) void {
    if (s.frame_log) |*log| {
        if (log.pending_input == null) log.pending_input = .{ .kind = .key, .received_t = cf.CACurrentMediaTime() };
    }
    const tok = s.token();
    const code = objc.msg(u16, event, "keyCode", .{});
    const flags = objc.msg(objc.NSUInteger, event, "modifierFlags", .{});
    const in = &s.ctx.input;
    setMods(in, flags);
    // Every frame this press runs says so (each frame clears its edges).
    const repeat = objc.msg(objc.BOOL, event, "isARepeat", .{}) != objc.NO;
    in.repeat = repeat;
    defer if (Surface.alive(tok)) {
        in.repeat = false;
    };
    // Key combinations go to the view first, which may take them; while an
    // input method composes, only ⌘'s do (↓, Space, Esc, Tab are its).
    // With no text field focused every key is offered, with its modifiers
    // (Shift+1, a bare letter, Home, F5): the app's own key bindings.
    const composing = textinput.composing(s);
    const ign = objc.fromNSString(objc.msg(?objc.Object, event, "charactersIgnoringModifiers", .{}));
    if (ign.len > 0) {
        const cp = std.unicode.utf8Decode(ign[0..@min(ign.len, cf.seqLen(ign[0]))]) catch 0;
        const key = shortcutKey(event, code, cp, in);
        // A custom editor can take paging on key-down before AppKit
        // interprets the event as a text command.
        const special = switch (key) {
            input.Shortcut.up, input.Shortcut.down, input.Shortcut.page_up, input.Shortcut.page_down, '\t', 0x1b => true,
            else => false,
        };
        const no_field = s.ctx.focused_text == null;
        // Option too: a text field with Emacs's keys takes ⌥B, ⌥F, ⌥D.
        if (in.cmd or (!composing and (in.ctrl or in.alt or special or no_field))) {
            s.ctx.shortcut_taken = false;
            in.shortcut = .{ .key = key, .cmd = in.cmd, .ctrl = in.ctrl, .alt = in.alt, .shift = in.shift };
            s.frame();
            if (!Surface.alive(tok)) return;
            in.shortcut = null;
            in.repeat = repeat;
            if (s.ctx.shortcut_taken) return;
            if (in.cmd and !in.ctrl and !in.alt and !in.shift) switch (key) {
                'c' => return textinput.copy(s),
                'x' => return textinput.cut(s),
                'v' => return pasteText(s),
                'a' => return textinput.selectAll(s),
                else => {},
            };
        }
    }
    if (code == 48 and !composing and !in.cmd and !in.ctrl and !in.alt and !s.ctx.focused_multiline and s.ctx.focusable_ids.items.len > 0) {
        s.ctx.focusCycle(in.shift);
        s.frame();
        return;
    }
    // A focused text field gets the event through the input system:
    // accents, input methods, the system's key bindings.
    if (textinput.interpret(s, event)) return;
    in.key = keyOf(code);
    var buf: [64]u8 = undefined;
    var n: usize = 0;
    if (in.key == null and !in.cmd and !in.ctrl and s.ctx.focused_text == null) {
        const chars = objc.fromNSString(objc.msg(?objc.Object, event, "characters", .{}));
        // Printable text only: no controls, no function keys (U+F700…).
        var i: usize = 0;
        while (i < chars.len) {
            const len = cf.seqLen(chars[i]);
            const seq = chars[i..@min(chars.len, i + len)];
            const printable = seq[0] >= 0x20 and seq[0] != 0x7f and !(seq.len == 3 and seq[0] == 0xef and seq[1] >= 0x9c and seq[1] <= 0x9f);
            if (printable and n + seq.len <= buf.len) {
                @memcpy(buf[n .. n + seq.len], seq);
                n += seq.len;
            }
            i += len;
        }
    }
    in.chars = buf[0..n];
    if (in.key == null and n == 0) return;
    in.repeat = repeat;
    s.frame();
}

/// The editing key of a Mac virtual key code.
fn keyOf(code: u16) ?input.Key {
    return switch (code) {
        51 => .backspace,
        117 => .delete,
        114 => .insert,
        123 => .left,
        124 => .right,
        125 => .down,
        126 => .up,
        115 => .home,
        119 => .end,
        36, 76 => .enter,
        48 => .tab,
        53 => .escape,
        116 => .page_up,
        121 => .page_down,
        122 => .f1,
        120 => .f2,
        99 => .f3,
        118 => .f4,
        96 => .f5,
        97 => .f6,
        98 => .f7,
        100 => .f8,
        101 => .f9,
        109 => .f10,
        103 => .f11,
        111 => .f12,
        else => null,
    };
}

/// The modifier keys alone: a frame with `mods_changed` (a switcher that
/// commits as Control is let go).
fn flagsChanged(obj: objc.Object, _: objc.SEL, event: objc.Object) callconv(.c) void {
    const s = surfaceOf(obj) orelse return;
    setMods(&s.ctx.input, objc.msg(objc.NSUInteger, event, "modifierFlags", .{}));
    s.ctx.input.mods_changed = true;
    s.frame();
}

fn pasteText(s: *Surface) void {
    const pb = objc.msg(objc.Object, objc.class("NSPasteboard"), "generalPasteboard", .{});
    const str = objc.msg(?objc.Object, pb, "stringForType:", .{objc.nsString("public.utf8-plain-text")});
    const bytes = objc.fromNSString(str);
    s.pasted.clearRetainingCapacity();
    if (s.ctx.focused_multiline) {
        var i: usize = 0;
        while (i < bytes.len) : (i += 1) {
            if (bytes[i] == '\r') {
                if (i + 1 < bytes.len and bytes[i + 1] == '\n') i += 1;
                s.pasted.append(s.gpa, '\n') catch return;
            } else {
                s.pasted.append(s.gpa, bytes[i]) catch return;
            }
        }
    } else {
        s.pasted.appendSlice(s.gpa, bytes) catch return;
        for (s.pasted.items) |*ch| if (ch.* == '\n' or ch.* == '\r') {
            ch.* = ' ';
        };
    }
    textinput.paste(s, s.pasted.items);
}

fn paste(obj: objc.Object, _: objc.SEL, _: ?objc.Object) callconv(.c) void {
    const s = surfaceOf(obj) orelse return;
    const tok = s.token();
    // ⌘V goes to the view first, as other shortcuts do: it may paste what
    // is not text (an image).
    s.ctx.shortcut_taken = false;
    s.ctx.input.shortcut = .{ .key = 'v', .cmd = true };
    s.frame();
    if (!Surface.alive(tok)) return;
    s.ctx.input.shortcut = null;
    if (s.ctx.shortcut_taken) return;
    pasteText(s);
}
