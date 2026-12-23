//! macOS hidden-window tests verifying unclaimed AppKit key-down delivery
//! (Page Up / Page Down, Shift/Option modifiers, repeat, no key-up action)
//! and IME/command exclusion while a text field holds focus, and how a
//! shortcut names a digit-row key on a layout without digits there.
const std = @import("std");
const testing = std.testing;
const objc = @import("objc.zig");
const ui = @import("ui/ui.zig");
const input = @import("ui/input.zig");
const textinput = @import("ui/textinput.zig");
const App = @import("app.zig").App;

const NSRange = extern struct {
    location: objc.NSUInteger,
    length: objc.NSUInteger,
};

fn makeApp(gpa: std.mem.Allocator) !*App {
    const app = try gpa.create(App);
    app.* = .{
        .gpa = gpa,
        .io = testing.io,
        .options = .{ .quit_on_last_window_closed = false },
        .nsapp = objc.msg(objc.Object, objc.class("NSApplication"), "sharedApplication", .{}),
        .delegate = objc.msg(objc.Object, objc.class("NSObject"), "new", .{}),
        .flags = .{ .hidden = true },
    };
    return app;
}

fn freeApp(app: *App) void {
    app.running = false;
    while (app.windows.items.len > 0) app.windows.items[app.windows.items.len - 1].close();
    app.windows.deinit(app.gpa);
    objc.release(app.delegate);
    app.gpa.destroy(app);
}

fn keyEventOf(kind: objc.NSUInteger, code: u16, flags: objc.NSUInteger, chars: []const u8, ign: []const u8, repeat: objc.BOOL) objc.Object {
    return objc.msg(objc.Object, objc.class("NSEvent"), "keyEventWithType:location:modifierFlags:timestamp:windowNumber:context:characters:charactersIgnoringModifiers:isARepeat:keyCode:", .{
        kind, objc.CGPoint{}, flags, @as(f64, 0), @as(objc.NSInteger, 0), @as(?objc.Object, null), objc.nsString(chars), objc.nsString(ign), repeat, code,
    });
}

const shift_flag: objc.NSUInteger = 1 << 17;
const alt_flag: objc.NSUInteger = 1 << 19;
const command_flag: objc.NSUInteger = 1 << 20;

test "unclaimed PageUp and PageDown reach a focused text view on key-down, repeat, and not key-up" {
    const View = struct {
        text: ui.TextBuffer = .{},
        actions: usize = 0,
        repeats: usize = 0,
        last_key: ?input.Key = null,
        saw_shift: bool = false,
        saw_alt: bool = false,

        fn render(v: *@This(), c: *ui.Context) void {
            if (c.input.key) |k| if (k == .page_up or k == .page_down) {
                v.actions += 1;
                v.last_key = k;
                if (c.input.repeat) v.repeats += 1;
                if (c.input.shift) v.saw_shift = true;
                if (c.input.alt) v.saw_alt = true;
            };
            _ = ui.textArea(c, &v.text, .{});
        }
    };
    const pool = objc.Pool.push();
    defer pool.pop();
    const app = try makeApp(testing.allocator);
    defer freeApp(app);
    var state: View = .{};
    defer state.text.deinit();
    state.text.set("hello");
    state.text.focus();
    const w = try app.newWindow(.{ .title = "unclaimed page keys", .width = 320, .height = 200, .visible = false, .content = .{ .view = .init(&state, View.render) } });
    const surface = w.surface.?;
    surface.frame();
    try testing.expect(surface.ctx.focused_text != null);

    // Unmodified PageUp: down, repeat, then up (no action on release).
    objc.msg(void, surface.nsview, "keyDown:", .{keyEventOf(10, 116, 0, "\u{F72C}", "\u{F72C}", objc.NO)});
    try testing.expectEqual(@as(usize, 1), state.actions);
    try testing.expectEqual(@as(?input.Key, .page_up), state.last_key);
    try testing.expectEqual(@as(usize, 0), state.repeats);
    objc.msg(void, surface.nsview, "keyDown:", .{keyEventOf(10, 116, 0, "\u{F72C}", "\u{F72C}", objc.YES)});
    try testing.expectEqual(@as(usize, 2), state.actions);
    try testing.expectEqual(@as(usize, 1), state.repeats);
    objc.msg(void, surface.nsview, "keyUp:", .{keyEventOf(11, 116, 0, "\u{F72C}", "\u{F72C}", objc.NO)});
    try testing.expectEqual(@as(usize, 2), state.actions);

    // Shift+PageUp -> pageUpAndModifySelection: (unclaimed by commands) falls through.
    objc.msg(void, surface.nsview, "keyDown:", .{keyEventOf(10, 116, shift_flag, "\u{F72C}", "\u{F72C}", objc.NO)});
    try testing.expectEqual(@as(usize, 3), state.actions);
    try testing.expect(state.saw_shift);

    // PageDown down, repeat, up, plus Option+PageDown -> pageDown:.
    objc.msg(void, surface.nsview, "keyDown:", .{keyEventOf(10, 121, 0, "\u{F72D}", "\u{F72D}", objc.NO)});
    try testing.expectEqual(@as(usize, 4), state.actions);
    try testing.expectEqual(@as(?input.Key, .page_down), state.last_key);
    objc.msg(void, surface.nsview, "keyDown:", .{keyEventOf(10, 121, 0, "\u{F72D}", "\u{F72D}", objc.YES)});
    try testing.expectEqual(@as(usize, 5), state.actions);
    try testing.expectEqual(@as(usize, 2), state.repeats);
    objc.msg(void, surface.nsview, "keyDown:", .{keyEventOf(10, 121, alt_flag, "\u{F72D}", "\u{F72D}", objc.NO)});
    try testing.expectEqual(@as(usize, 6), state.actions);
    try testing.expect(state.saw_alt);
    objc.msg(void, surface.nsview, "keyUp:", .{keyEventOf(11, 121, 0, "\u{F72D}", "\u{F72D}", objc.NO)});
    try testing.expectEqual(@as(usize, 6), state.actions);
    try testing.expectEqualStrings("hello", state.text.text());
}

test "recognized AppKit editing commands and IME composition still return handled from interpret" {
    const View = struct {
        text: ui.TextBuffer = .{},
        raw_fallthrough: usize = 0,

        fn render(v: *@This(), c: *ui.Context) void {
            if (c.input.key != null or c.input.chars.len > 0) v.raw_fallthrough += 1;
            _ = ui.textField(c, &v.text, .{});
        }
    };
    const pool = objc.Pool.push();
    defer pool.pop();
    const app = try makeApp(testing.allocator);
    defer freeApp(app);
    var state: View = .{};
    defer state.text.deinit();
    state.text.set("ab");
    state.text.focus();
    state.text.want_caret = 2;
    const w = try app.newWindow(.{ .title = "handled commands", .width = 320, .height = 120, .visible = false, .content = .{ .view = .init(&state, View.render) } });
    const surface = w.surface.?;
    surface.frame();
    state.raw_fallthrough = 0;

    // Backspace command (`deleteBackward:`) is handled and never double-delivered as raw Key.backspace.
    try testing.expect(textinput.interpret(surface, keyEventOf(10, 51, 0, "\x08", "\x08", objc.NO)));
    try testing.expectEqualStrings("a", state.text.text());
    try testing.expectEqual(@as(usize, 0), state.raw_fallthrough);

    // Character insertion (`insertText:replacementRange:`) is handled and not duplicated in `in.chars`.
    try testing.expect(textinput.interpret(surface, keyEventOf(10, 7, 0, "x", "x", objc.NO)));
    try testing.expectEqualStrings("ax", state.text.text());
    try testing.expectEqual(@as(usize, 0), state.raw_fallthrough);

    // Active IME composition always returns handled from `interpret` even for unclaimed keys.
    objc.msg(void, surface.nsview, "setMarkedText:selectedRange:replacementRange:", .{
        objc.nsString("e"),
        NSRange{ .location = 1, .length = 0 },
        NSRange{ .location = std.math.maxInt(objc.NSUInteger), .length = 0 },
    });
    try testing.expect(textinput.composing(surface));
    try testing.expect(textinput.interpret(surface, keyEventOf(10, 121, 0, "\u{F72D}", "\u{F72D}", objc.NO)));
    objc.msg(void, surface.nsview, "unmarkText", .{});
    try testing.expect(!textinput.composing(surface));
    try testing.expectEqual(@as(usize, 0), state.raw_fallthrough);
}

test "a digit-row key offers the digit printed on it beside the character its layout types" {
    const View = struct {
        text: ui.TextBuffer = .{},
        keys: [4]?input.Shortcut = .{ null, null, null, null },
        count: usize = 0,
        first: u32 = 0,

        fn render(v: *@This(), c: *ui.Context) void {
            if (c.input.shortcut) |s| {
                if (v.count < v.keys.len) v.keys[v.count] = s;
                v.count += 1;
            }
            if (c.shortcut(.{ .key = '1', .alt = true })) v.first += 1;
            _ = ui.textField(c, &v.text, .{});
        }
    };
    const pool = objc.Pool.push();
    defer pool.pop();
    const app = try makeApp(testing.allocator);
    defer freeApp(app);
    var state: View = .{};
    defer state.text.deinit();
    state.text.set("ab");
    state.text.focus();
    const w = try app.newWindow(.{ .title = "digit row", .width = 320, .height = 120, .visible = false, .content = .{ .view = .init(&state, View.render) } });
    const surface = w.surface.?;
    surface.frame();
    state.count = 0;

    // AZERTY: the 1 key (code 18) types `&` unshifted. Option+1 is `&`
    // with the digit '1', and takes the view's Option+1.
    objc.msg(void, surface.nsview, "keyDown:", .{keyEventOf(10, 18, alt_flag, "\u{F8FF}", "&", objc.NO)});
    // Its 6 key (code 22) types `-`: Command+- stays `-`, the digit '6' beside it.
    objc.msg(void, surface.nsview, "keyDown:", .{keyEventOf(10, 22, command_flag, "-", "-", objc.NO)});
    // Swedish: Option+2 (code 19) types `@`, its key is '2': no second key.
    objc.msg(void, surface.nsview, "keyDown:", .{keyEventOf(10, 19, alt_flag, "@", "2", objc.NO)});
    try testing.expectEqual(@as(usize, 3), state.count);
    try testing.expectEqual(@as(u21, '&'), state.keys[0].?.key);
    try testing.expectEqual(@as(u21, '1'), state.keys[0].?.digit);
    try testing.expect(state.keys[0].?.alt);
    try testing.expectEqual(@as(u32, 1), state.first);
    try testing.expectEqual(@as(u21, '-'), state.keys[1].?.key);
    try testing.expectEqual(@as(u21, '6'), state.keys[1].?.digit);
    try testing.expect(state.keys[1].?.cmd);
    try testing.expectEqual(@as(u21, '2'), state.keys[2].?.key);
    try testing.expectEqual(@as(u21, 0), state.keys[2].?.digit);
}

test "a digit-row key is named alike going down and up, whatever modifiers change between" {
    const View = struct {
        down: ?input.Shortcut = null,
        up: ?input.Shortcut = null,

        fn render(v: *@This(), c: *ui.Context) void {
            if (c.input.shortcut) |s| v.down = s;
            if (c.input.key_up) |u| v.up = u;
        }
    };
    const pool = objc.Pool.push();
    defer pool.pop();
    const app = try makeApp(testing.allocator);
    defer freeApp(app);
    var state: View = .{};
    const w = try app.newWindow(.{ .title = "digit up", .width = 320, .height = 120, .visible = false, .content = .{ .view = .init(&state, View.render) } });
    const surface = w.surface.?;
    surface.frame();

    // AZERTY: Option+1 goes down, Option is let go, then the 1 key.
    objc.msg(void, surface.nsview, "keyDown:", .{keyEventOf(10, 18, alt_flag, "\u{F8FF}", "&", objc.NO)});
    objc.msg(void, surface.nsview, "keyUp:", .{keyEventOf(11, 18, 0, "&", "&", objc.NO)});
    try testing.expectEqual(@as(u21, '&'), state.down.?.key);
    try testing.expectEqual(@as(u21, '&'), state.up.?.key);
    try testing.expectEqual(@as(u21, '1'), state.up.?.digit);
    try testing.expect(!state.up.?.alt);
}

test "a focused password allows only Roman input sources and takes no drafts" {
    const View = struct {
        text: ui.TextBuffer = .{},
        password: bool = true,

        fn render(v: *@This(), c: *ui.Context) void {
            _ = ui.textField(c, &v.text, .{ .password = v.password });
        }
    };
    const pool = objc.Pool.push();
    defer pool.pop();
    const app = try makeApp(testing.allocator);
    defer freeApp(app);
    var state: View = .{};
    defer state.text.deinit();
    state.text.set("ab");
    state.text.focus();
    state.text.want_caret = 2;
    const w = try app.newWindow(.{ .title = "password", .width = 320, .height = 120, .visible = false, .content = .{ .view = .init(&state, View.render) } });
    const surface = w.surface.?;
    surface.frame();
    const ic = objc.msg(?objc.Object, surface.nsview, "inputContext", .{}).?;
    const locales = objc.msg(?objc.Object, ic, "allowedInputSourceLocales", .{}).?;
    try testing.expectEqual(@as(objc.NSUInteger, 1), objc.msg(objc.NSUInteger, locales, "count", .{}));
    try testing.expect(objc.msg(objc.BOOL, locales, "containsObject:", .{textinput.NSAllRomanInputSourcesLocaleIdentifier}));
    // A hidden window has no keys, so secure input stays off.
    try testing.expect(!surface.secure.events);

    objc.msg(void, surface.nsview, "setMarkedText:selectedRange:replacementRange:", .{
        objc.nsString("ni"),
        NSRange{ .location = 2, .length = 0 },
        NSRange{ .location = std.math.maxInt(objc.NSUInteger), .length = 0 },
    });
    try testing.expect(!textinput.composing(surface));
    try testing.expectEqualStrings("ab", state.text.text());
    // Keys still go through the input system: accents, key bindings.
    try testing.expect(textinput.interpret(surface, keyEventOf(10, 7, 0, "x", "x", objc.NO)));
    try testing.expectEqualStrings("abx", state.text.text());

    state.password = false;
    surface.frame();
    try testing.expect(objc.msg(?objc.Object, ic, "allowedInputSourceLocales", .{}) == null);
}

test "a password types what a plain field does for a dead key" {
    const View = struct {
        text: ui.TextBuffer = .{},
        password: bool = false,

        fn render(v: *@This(), c: *ui.Context) void {
            _ = ui.textField(c, &v.text, .{ .password = v.password });
        }
    };
    const pool = objc.Pool.push();
    defer pool.pop();
    const app = try makeApp(testing.allocator);
    defer freeApp(app);
    var state: View = .{};
    defer state.text.deinit();
    state.text.focus();
    const w = try app.newWindow(.{ .title = "dead key", .width = 320, .height = 120, .visible = false, .content = .{ .view = .init(&state, View.render) } });
    const surface = w.surface.?;
    surface.frame();

    var typed: [2][32]u8 = undefined;
    var lens: [2]usize = undefined;
    for (0..2) |i| {
        state.password = i == 1;
        state.text.set("");
        surface.frame();
        // The keyboard's layout says what these keys are: on a US one,
        // Option+E waits as an accent and the E after it types `é`.
        _ = textinput.interpret(surface, keyEventOf(10, 14, alt_flag, "", "e", objc.NO));
        _ = textinput.interpret(surface, keyEventOf(10, 14, 0, "e", "e", objc.NO));
        const text = state.text.text();
        lens[i] = @min(text.len, typed[i].len);
        @memcpy(typed[i][0..lens[i]], text[0..lens[i]]);
    }
    try testing.expectEqualStrings(typed[0][0..lens[0]], typed[1][0..lens[1]]);

    // What AppKit sends for one: the accent as a draft, then the letter.
    state.text.set("ab");
    state.text.want_caret = 2;
    surface.frame();
    const anywhere: NSRange = .{ .location = std.math.maxInt(objc.NSUInteger), .length = 0 };
    objc.msg(void, surface.nsview, "setMarkedText:selectedRange:replacementRange:", .{ objc.nsString("´"), NSRange{ .location = 1, .length = 0 }, anywhere });
    try testing.expectEqualStrings("ab", state.text.text());
    objc.msg(void, surface.nsview, "insertText:replacementRange:", .{ objc.nsString("é"), anywhere });
    try testing.expectEqualStrings("abé", state.text.text());
}
