//! GTK input methods, candidate placement and password fields. Window tests
//! use a hidden window and skip without a display (CI runs them under Xvfb).

const std = @import("std");
const testing = std.testing;
const gtk = @import("gtk.zig");
const fixture = @import("tests_window.zig");
const keys = @import("surface_keys.zig");
const ui = @import("../ui/ui.zig");
const Editor = @import("../ui/tests_clipboard.zig").Editor;
const Surface = @import("surface.zig").Surface;

fn sym(comptime F: type, name: [*:0]const u8) F {
    return @ptrCast(@alignCast(std.c.dlsym(null, name).?));
}

/// GTK's simple context, which no input method is behind.
fn isSimple(im: *anyopaque) bool {
    const name = sym(*const fn (*anyopaque) callconv(.c) [*:0]const u8, "g_type_name_from_instance");
    return std.mem.eql(u8, std.mem.span(name(im)), "GtkIMContextSimple");
}

/// The context the keys go to: GTK 4's controller holds one of its own.
fn keysGoTo(s: *Surface) *anyopaque {
    if (!gtk.v4) return s.im;
    const of = sym(*const fn (*anyopaque) callconv(.c) *anyopaque, "gtk_event_controller_key_get_im_context");
    return of(s.ime_state.controller.?);
}

/// GTK's context as with this module, whatever the test's display has.
const Module = struct {
    var id: [*:0]const u8 = "";
    const Get = @TypeOf(gtk.api.gtk_im_multicontext_get_context_id);

    fn get(_: *anyopaque) callconv(.c) ?[*:0]const u8 {
        return id;
    }
    fn use(name: [*:0]const u8) Get {
        defer gtk.api.gtk_im_multicontext_get_context_id = get;
        id = name;
        return gtk.api.gtk_im_multicontext_get_context_id;
    }
    fn restore(real: Get) void {
        gtk.api.gtk_im_multicontext_get_context_id = real;
    }
};

test "IME candidate rectangle follows layout in logical client coordinates" {
    var ts = @import("../ui/text.zig").TextSystem.init(testing.allocator, .truetype);
    defer ts.deinit();
    var c = ui.Context.init(testing.allocator, &ts);
    defer c.deinit();
    c.scale = 2;
    const field: @import("../ui/input.zig").FocusedText = .{
        .id = 1,
        .text = "",
        .caret = 0,
        .anchor = 0,
        .marked = null,
        .caret_rect = .{ .x = 12.75, .y = 22.5, .w = 0.25, .h = 10.75 },
    };
    try c.prev_rects.put(c.gpa, field.id, .{ .x = 10, .y = 20, .h = 20 });
    try c.rects.put(c.gpa, field.id, .{ .x = 14, .y = 14, .h = 30 });
    const candidateRect = @import("ime.zig").candidateRect;
    // A single line follows the field's vertical center in its parent's window.
    try testing.expectEqual(gtk.Rectangle{ .x = 13, .y = 30, .width = 1, .height = 11 }, candidateRect(&c, field, .{ .x = -3, .y = 9 }));
    // A multiline caret follows the top edge. Widget coordinates have zero offset.
    c.focused_multiline = true;
    try testing.expectEqual(gtk.Rectangle{ .x = 16, .y = 16, .width = 1, .height = 11 }, candidateRect(&c, field, .{}));
}

test "GTK receives the focused field's caret in logical coordinates" {
    const Field = struct {
        buf: ui.TextBuffer = .{},
        padding: f32 = 20,
        fn view(self: *@This(), c: *ui.Context) void {
            ui.column(c, .{ .padding = .all(self.padding) });
            defer ui.end(c);
            _ = ui.textField(c, &self.buf, .{ .multiline = true });
        }
    };
    const Capture = struct {
        var rect: ?gtk.Rectangle = null;
        fn set(_: *anyopaque, r: *const gtk.Rectangle) callconv(.c) void {
            rect = r.*;
        }
    };
    const app = try fixture.makeApp(testing.allocator);
    defer app.destroy();
    var field: Field = .{};
    defer field.buf.deinit();
    field.buf.set("one\ntwo");
    const w = try app.newWindow(.{ .visible = false, .content = .{ .view = .init(&field, Field.view) } });
    const s = w.surface.?;
    s.size = .{ .w = 360, .h = 200 };
    s.scale = 2;
    const set = gtk.api.gtk_im_context_set_cursor_location;
    defer gtk.api.gtk_im_context_set_cursor_location = set;
    gtk.api.gtk_im_context_set_cursor_location = Capture.set;
    Capture.rect = null;
    s.frame();
    try testing.expect(Capture.rect == null);

    field.buf.focus();
    s.frame();
    const end = Capture.rect orelse return error.MissingImeLocation;
    field.buf.want_caret = 0;
    s.frame();
    const start = Capture.rect.?;
    const caret = s.ctx.focused_text.?.caret_rect;
    try testing.expect(start.x >= 20 and start.y >= 20);
    try testing.expect(start.x < end.x and start.y < end.y);
    try testing.expectEqual(@as(c_int, @intFromFloat(@floor(caret.x))), start.x);
    try testing.expectEqual(@as(c_int, @intFromFloat(@floor(caret.y))), start.y);
    try testing.expectEqual(@as(c_int, @intFromFloat(@round(caret.h))), start.height);
    try testing.expect(start.width >= 1);

    field.padding += 40;
    s.frame();
    try testing.expectEqual(start.x + 40, Capture.rect.?.x);
    try testing.expectEqual(start.y + 40, Capture.rect.?.y);
}

test "GTK password fields type through the simple IM context and restore the default" {
    const app = try fixture.makeApp(testing.allocator);
    defer app.destroy();
    var editor: Editor = .{};
    defer editor.buf.deinit();
    const win = try app.newWindow(.{ .visible = false, .content = .{ .view = .init(&editor, Editor.view) } });
    const s = win.surface.?;
    s.size = .{ .w = 300, .h = 150 };
    editor.buf.focus();
    s.frame();
    const real = Module.use("ibus");
    defer Module.restore(real);
    const user = s.im;

    editor.password = true;
    s.frame();
    try testing.expect(s.ctx.focused_password);
    try testing.expect(isSimple(s.im) and !isSimple(user));
    try testing.expectEqual(s.im, keysGoTo(s));
    // The simple context's commits (plain keys, dead keys, Compose) still type.
    fixture.emit(s.im, "commit", .{@as([*:0]const u8, "é")});
    try testing.expectEqualStrings("é", editor.buf.text());

    editor.password = false;
    s.frame();
    try testing.expectEqual(user, s.im);
    try testing.expectEqual(user, keysGoTo(s));
    fixture.emit(s.im, "commit", .{@as([*:0]const u8, "你")});
    try testing.expectEqualStrings("é你", editor.buf.text());
}

/// A key as GTK hands it to the surface: the input context first.
const Typist = struct {
    s: *Surface,
    /// GTK 4 names the window a key is for: one of its own, never shown.
    toplevel: ?*anyopaque = null,

    const Gdk3KeyEvent = extern struct {
        type: c_int,
        window: ?*anyopaque,
        send_event: i8,
        time: u32,
        state: c_uint,
        keyval: c_uint,
        length: c_int,
        string: ?[*:0]u8,
        keycode: u16,
        group: u8,
        is_modifier: c_uint,
    };
    const Gdk4KeymapKey = extern struct { keycode: c_uint, group: c_int, level: c_int };

    fn init(s: *Surface) Typist {
        if (gtk.v4) return .{ .s = s, .toplevel = sym(*const fn (?*anyopaque) callconv(.c) *anyopaque, "gdk_surface_new_toplevel")(gtk.api.gdk_display_get_default()) };
        // A GTK 3 event is for a GdkWindow, which the area has once realized.
        sym(*const fn (*anyopaque) callconv(.c) void, "gtk_widget_realize")(s.area);
        return .{ .s = s };
    }

    fn deinit(t: Typist) void {
        const toplevel = t.toplevel orelse return;
        // This drops the reference too.
        sym(*const fn (*anyopaque) callconv(.c) void, "gdk_surface_destroy")(toplevel);
    }

    fn send(t: Typist, down: bool, keyval: c_uint, state: c_uint) !void {
        if (gtk.v4) return t.send4(down, keyval, state);
        const new = sym(*const fn (c_int) callconv(.c) *anyopaque, "gdk_event_new");
        const free = sym(*const fn (*anyopaque) callconv(.c) void, "gdk_event_free");
        const raw = new(if (down) 8 else 9);
        defer free(raw);
        const e: *Gdk3KeyEvent = @ptrCast(@alignCast(raw));
        e.window = gtk.api.g_object_ref(gtk.v3.gtk_widget_get_window(t.s.area).?);
        e.keyval = keyval;
        e.state = state;
        _ = if (down) keys.onKey(t.s.area, @ptrCast(raw), t.s) else keys.onKeyRelease(t.s.area, @ptrCast(raw), t.s);
    }

    /// GTK 4 makes the event itself, of a key on the display's keyboard.
    fn send4(t: Typist, down: bool, keyval: c_uint, state: c_uint) !void {
        const map = sym(*const fn (*anyopaque, c_uint, *?[*]Gdk4KeymapKey, *c_int) callconv(.c) c_int, "gdk_display_map_keyval");
        const keyboard = sym(*const fn (*anyopaque) callconv(.c) ?*anyopaque, "gdk_seat_get_keyboard");
        const filter = sym(*const fn (*anyopaque, c_int, ?*anyopaque, ?*anyopaque, u32, c_uint, c_uint, c_int) callconv(.c) c_int, "gtk_im_context_filter_key");
        const display = gtk.api.gdk_display_get_default().?;
        var found: ?[*]Gdk4KeymapKey = null;
        var n: c_int = 0;
        if (map(display, keyval, &found, &n) == 0 or n == 0) return error.SkipZigTest;
        defer gtk.api.g_free(@ptrCast(found));
        const device = keyboard(gtk.api.gdk_display_get_default_seat(display));
        if (filter(t.s.im, @intFromBool(down), t.toplevel, device, 0, found.?[0].keycode, state, found.?[0].group) != 0) return;
        if (down) _ = keys.keyPress(t.s, keyval, state, null);
    }

    fn tap(t: Typist, keyval: c_uint) !void {
        try t.send(true, keyval, 0);
        try t.send(false, keyval, 0);
    }
};

test "GTK keeps an accent waiting for its letter in a password field" {
    const app = try fixture.makeApp(testing.allocator);
    defer app.destroy();
    var editor: Editor = .{ .password = true };
    defer editor.buf.deinit();
    const win = try app.newWindow(.{ .visible = false, .content = .{ .view = .init(&editor, Editor.view) } });
    const s = win.surface.?;
    s.size = .{ .w = 300, .h = 150 };
    editor.buf.focus();
    // An input method's drafts are its own: GTK's are what this is about.
    const use = sym(*const fn (*anyopaque, [*:0]const u8) callconv(.c) void, "gtk_im_multicontext_set_context_id");
    use(s.im, "gtk-im-context-simple");
    s.frame();
    const typist: Typist = .init(s);
    defer typist.deinit();

    // Ctrl+Shift+U, then a code point: GTK drafts it as it does an accent.
    const hold = gtk.control_mask | gtk.shift_mask;
    try typist.send(true, 'U', hold);
    try typist.send(false, 0xffe3, hold);
    try testing.expectEqualStrings("", editor.buf.text());
    for ("e9 ") |key| try typist.tap(key);
    try testing.expectEqualStrings("é", editor.buf.text());
    try typist.tap('a');
    try testing.expectEqualStrings("éa", editor.buf.text());

    // The test display's layout has no dead keys, so GTK 4 cannot send one.
    if (gtk.v4) return;
    for ([_]c_uint{ 0xfe51, 'e' }) |key| try typist.tap(key); // acute
    try testing.expectEqualStrings("éaé", editor.buf.text());
    for ([_]c_uint{ 0xfe52, ' ' }) |key| try typist.tap(key); // circumflex
    try testing.expectEqualStrings("éaé^", editor.buf.text());
    for ([_]c_uint{ 0xff20, '\'', 'e' }) |key| try typist.tap(key); // Compose
    try testing.expectEqualStrings("éaé^é", editor.buf.text());
    // The same sequence shows as a draft where text is plain.
    editor.password = false;
    s.frame();
    try typist.tap(0xfe51);
    try testing.expect(s.ctx.focused_text.?.marked != null);
    try typist.tap('e');
    try testing.expectEqualStrings("éaé^éé", editor.buf.text());
}

const Login = struct {
    code: ui.TextBuffer = .{},
    password: ui.TextBuffer = .{},

    fn view(v: *@This(), c: *ui.Context) void {
        _ = ui.textField(c, &v.password, .{ .password = true });
        if (ui.textField(c, &v.code, .{}).changed and v.code.text().len == 2) v.password.focus();
    }
    fn deinit(v: *@This()) void {
        v.code.deinit();
        v.password.deinit();
    }
};

test "GTK's input method outlives the text that moves the focus to a password" {
    const app = try fixture.makeApp(testing.allocator);
    defer app.destroy();
    var login: Login = .{};
    defer login.deinit();
    const win = try app.newWindow(.{ .visible = false, .content = .{ .view = .init(&login, Login.view) } });
    const s = win.surface.?;
    s.size = .{ .w = 300, .h = 150 };
    login.code.focus();
    s.frame();
    const real = Module.use("ibus");
    defer Module.restore(real);
    const user = s.im;

    fixture.emit(user, "commit", .{@as([*:0]const u8, "1")});
    try testing.expectEqual(user, s.im);
    fixture.emit(user, "commit", .{@as([*:0]const u8, "2")});
    try testing.expect(s.ctx.focused_password);
    // The next key is the simple context's already. What the input method
    // still says goes nowhere.
    try testing.expect(isSimple(s.im));
    fixture.emit(user, "commit", .{@as([*:0]const u8, "你")});
    fixture.emit(s.im, "commit", .{@as([*:0]const u8, "p")});
    try testing.expectEqualStrings("p", login.password.text());
    try testing.expectEqualStrings("12", login.code.text());
    login.code.focus();
    s.frame();
    try testing.expectEqual(user, s.im);
    fixture.emit(user, "commit", .{@as([*:0]const u8, "3")});
    try testing.expectEqualStrings("123", login.code.text());
}

test "an accent waiting in a GTK password field goes with the focus" {
    const app = try fixture.makeApp(testing.allocator);
    defer app.destroy();
    for ([_][*:0]const u8{ "gtk-im-context-simple", "ibus" }) |name| {
        var login: Login = .{};
        defer login.deinit();
        const win = try app.newWindow(.{ .visible = false, .content = .{ .view = .init(&login, Login.view) } });
        defer win.close();
        const s = win.surface.?;
        s.size = .{ .w = 300, .h = 150 };
        const real = Module.use(name);
        defer Module.restore(real);
        login.password.focus();
        s.frame();
        const typist: Typist = .init(s);
        defer typist.deinit();
        const hold = gtk.control_mask | gtk.shift_mask;
        for ([_]bool{ false, true }) |window_left| {
            try typist.send(true, 'U', hold);
            try typist.send(false, 0xffe3, hold);
            if (window_left) {
                @import("ime.zig").focusOut(s);
                @import("ime.zig").focusIn(s);
            }
            login.code.focus();
            s.frame();
            try typist.tap('e');
            try testing.expectEqualStrings("e", login.code.text());
            login.code.set("");
            login.password.focus();
            s.frame();
            try testing.expectEqualStrings("", login.password.text());
        }
    }
}

test "Wayland's compositor hears that a field is a password, and keeps its module" {
    const purpose = struct {
        fn of(im: *anyopaque) c_int {
            var value: c_int = -1;
            sym(*const fn (*anyopaque, [*:0]const u8, ...) callconv(.c) void, "g_object_get")(im, "input-purpose", &value, @as(?*anyopaque, null));
            return value;
        }
    }.of;
    const app = try fixture.makeApp(testing.allocator);
    defer app.destroy();
    var editor: Editor = .{};
    defer editor.buf.deinit();
    const win = try app.newWindow(.{ .visible = false, .content = .{ .view = .init(&editor, Editor.view) } });
    const s = win.surface.?;
    s.size = .{ .w = 300, .h = 150 };
    editor.buf.focus();
    s.frame();
    const real = Module.use("wayland");
    defer Module.restore(real);
    const free_form = 0;
    const password = 8;
    try testing.expectEqual(@as(c_int, free_form), purpose(s.im));
    const user = s.im;
    editor.password = true;
    s.frame();
    try testing.expectEqual(user, s.im);
    try testing.expectEqual(@as(c_int, password), purpose(s.im));
    editor.password = false;
    s.frame();
    try testing.expectEqual(@as(c_int, free_form), purpose(s.im));
}

test "a GTK draft that comes as the view moves the focus is plain text in the new field" {
    const Fields = struct {
        area: ui.TextBuffer = .{},
        field: ui.TextBuffer = .{},
        fn view(v: *@This(), c: *ui.Context) void {
            _ = ui.textArea(c, &v.area, .{});
            _ = ui.textField(c, &v.field, .{});
        }
    };
    const Draft = struct {
        fn get(_: *anyopaque, str: *?[*:0]u8, _: ?*anyopaque, cursor: *c_int) callconv(.c) void {
            str.* = sym(*const fn ([*:0]const u8) callconv(.c) ?[*:0]u8, "g_strdup")("k");
            cursor.* = 1;
        }
    };
    const app = try fixture.makeApp(testing.allocator);
    defer app.destroy();
    var fields: Fields = .{};
    defer fields.area.deinit();
    defer fields.field.deinit();
    fields.area.set("ab");
    const win = try app.newWindow(.{ .visible = false, .content = .{ .view = .init(&fields, Fields.view) } });
    const s = win.surface.?;
    s.size = .{ .w = 300, .h = 150 };
    fields.field.focus();
    s.frame();
    const get = gtk.api.gtk_im_context_get_preedit_string;
    defer gtk.api.gtk_im_context_get_preedit_string = get;
    gtk.api.gtk_im_context_get_preedit_string = Draft.get;

    fields.area.focus();
    fixture.emit(s.im, "preedit-changed", .{});
    try testing.expectEqual(fields.area.last_id, s.ctx.focus);
    try testing.expectEqualStrings("abk", fields.area.text());
    try testing.expect(s.ctx.edits.getPtr(fields.area.last_id).?.marked == null);
    // Backspace takes the letter. A range left marked would be past the end.
    s.ctx.input.key = .backspace;
    s.frame();
    fixture.emit(s.im, "commit", .{@as([*:0]const u8, "c")});
    try testing.expectEqualStrings("abc", fields.area.text());
    try testing.expectEqualStrings("", fields.field.text());
}
