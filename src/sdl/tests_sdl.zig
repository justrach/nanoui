//! The SDL host end to end, with SDL's offscreen driver: no window shows.
//! Skipped where SDL 2 isn't installed or has no such driver. Keys and
//! text go in as SDL's own events, through the surface's loop. Here: what
//! the tests share, then keys, the D-pad's focus and text; the loop and
//! the window are in `tests_loop.zig`, the pointer in `tests_pointer.zig`,
//! the D-pad among boxes that clip in `tests_dpad.zig`.
const std = @import("std");
const c = @import("c.zig");
const sdl = @import("sdl.zig");
const ui = @import("../ui/ui.zig");

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

pub const Remote = struct {
    clicked: ?usize = null,
    clicks: u32 = 0,
    primary: bool = false,
    backs: u32 = 0,
    frames: u32 = 0,
    field: ui.TextBuffer = .{},
    with_field: bool = false,
    /// Something that turns with the clock alone, as `Style.spin` does.
    spins: bool = false,
    ctrl_a: u32 = 0,
    /// The last character that came as text.
    char: u8 = 0,
    light: bool = false,

    fn view(s: *Remote, ctx: *ui.Context) void {
        s.frames += 1;
        if (s.light) ctx.theme_chosen = .light;
        ui.column(ctx, .{ .width = .fill, .height = .fill, .gap = 8 });
        defer ui.end(ctx);
        if (s.spins) ctx.time_driven = .fast;
        if (ctx.shortcut(.{ .key = ui.Shortcut.escape })) s.backs += 1;
        if (ctx.shortcut(.{ .key = 'a', .ctrl = true })) s.ctrl_a += 1;
        if (!s.with_field and ctx.input.chars.len > 0) s.char = ctx.input.chars[0];
        if (s.with_field) _ = ui.textField(ctx, &s.field, .{});
        for ([_][]const u8{ "One", "Two", "Three" }, 0..) |name, i| {
            if (ui.button(ctx, name, .{ .focusable = true, .variant = if (s.primary) .primary else .secondary }).clicked) {
                s.clicked = i;
                s.clicks += 1;
            }
        }
    }
};

/// The video driver the tests run on: SDL's offscreen one, which shows
/// nothing, unless NANOUI_SDL_TEST_DRIVER names another (x11 under Xvfb,
/// wayland under a headless compositor: an SDL built without offscreen).
/// The environment says which (a hint is not read before SDL 2.0.22, and
/// loses to the environment after).
pub fn useTestDriver() [*:0]const u8 {
    const driver: [*:0]const u8 = std.c.getenv("NANOUI_SDL_TEST_DRIVER") orelse "offscreen";
    _ = setenv("SDL_VIDEODRIVER", driver, 1);
    return driver;
}

/// A surface on the tests' driver. The test is skipped where SDL isn't
/// installed or its video doesn't start on that driver (it has none, or
/// no display to show on); with SDL's video up, a surface that can't be
/// made fails the test.
pub fn openView(view: ui.View, options: sdl.Options) !*sdl.Surface {
    if (!c.load()) return error.SkipZigTest;
    const driver = useTestDriver();
    // A driver that was asked for by name has to start.
    if (c.api.SDL_InitSubSystem(c.INIT_VIDEO) != 0) return if (std.c.getenv("NANOUI_SDL_TEST_DRIVER") != null) error.SdlVideoFailed else error.SkipZigTest;
    defer c.api.SDL_QuitSubSystem(c.INIT_VIDEO);
    const got = c.api.SDL_GetCurrentVideoDriver() orelse return error.SkipZigTest;
    if (!std.mem.eql(u8, std.mem.span(got), std.mem.span(driver))) return error.SkipZigTest;
    var o = options;
    o.width = 640;
    o.height = 360;
    return sdl.Surface.create(std.testing.allocator, view, o);
}

/// For a test of OpenGL ES where SDL gave none: skipped, or a failure
/// where NANOUI_SDL_TEST_GLES=1 says the machine has it.
pub fn noGles() anyerror {
    return if (std.c.getenv("NANOUI_SDL_TEST_GLES") != null) error.NoOpenGlEs else error.SkipZigTest;
}

/// Turns the loop until the window has settled: on a window system, what
/// it sends as the window maps (its size, its focus) draws frames for a
/// while after the first. `frames` counts the view's.
pub fn settle(s: *sdl.Surface, frames: *const u32) void {
    _ = s.pump();
    _ = s.pump();
    if (std.mem.eql(u8, s.videoDriver(), "offscreen")) return;
    var quiet: u32 = 0;
    var turns: u32 = 0;
    while (quiet < 5 and turns < 200) : (turns += 1) {
        const before = frames.*;
        var none: [0]std.c.pollfd = .{};
        _ = std.c.poll(&none, 0, 20);
        _ = s.pump();
        quiet = if (frames.* == before) quiet + 1 else 0;
    }
}

pub fn open(state: *Remote, options: sdl.Options) !*sdl.Surface {
    return openView(.init(state, Remote.view), options);
}

pub fn openCpu(state: *Remote, options: sdl.Options) !*sdl.Surface {
    var o = options;
    o.gles = false;
    return open(state, o);
}

pub fn push(s: *sdl.Surface, kind: u32, sym: i32) void {
    var e = std.mem.zeroes(c.Event);
    const k: *c.KeyboardEvent = @ptrCast(&e);
    k.kind = kind;
    k.window = s.window_id;
    k.keysym.sym = sym;
    _ = c.api.SDL_PushEvent(&e);
}

/// Text as SDL's text input sends it, then a turn of the loop.
pub fn text(s: *sdl.Surface, what: []const u8) void {
    var e = std.mem.zeroes(c.Event);
    const t: *c.TextInputEvent = @ptrCast(&e);
    t.kind = c.TEXTINPUT;
    t.window = s.window_id;
    @memcpy(t.text[0..what.len], what);
    // sdl2-compat crashes on a text event that is pushed.
    if (c.over_sdl3) @import("events.zig").handle(s, &e) else _ = c.api.SDL_PushEvent(&e);
    _ = s.pump();
}

pub fn tap(s: *sdl.Surface, sym: i32) void {
    push(s, c.KEYDOWN, sym);
    push(s, c.KEYUP, sym);
    _ = s.pump();
}

pub fn windowEvent(s: *sdl.Surface, what: u8) void {
    var e = std.mem.zeroes(c.Event);
    const w: *c.WindowEvent = @ptrCast(&e);
    w.kind = c.WINDOWEVENT;
    w.window = s.window_id;
    w.event = what;
    _ = c.api.SDL_PushEvent(&e);
    _ = s.pump();
}

test "SDL draws TrueType labels without a GTK or Pango context" {
    var state: Remote = .{};
    const s = try openCpu(&state, .{});
    defer s.destroy();
    _ = s.pump();
    try std.testing.expect(s.text.backend == .truetype);
    try std.testing.expect(s.text.atlas.sprites.count() > 0);
}

test "the D-pad walks the buttons and OK presses the focused one" {
    var state: Remote = .{};
    const s = try openCpu(&state, .{ .dpad = true });
    defer s.destroy();
    _ = s.pump();
    tap(s, c.K_DOWN);
    tap(s, c.K_DOWN);
    tap(s, c.K_DOWN);
    tap(s, c.K_UP);
    tap(s, c.K_RETURN);
    try std.testing.expectEqual(@as(?usize, 1), state.clicked);
}

test "Back is the view's escape, unless the app's hook takes it first" {
    var state: Remote = .{};
    const Hook = struct {
        fn call(ptr: ?*anyopaque, sym: i32, down: bool) bool {
            const n: *u32 = @ptrCast(@alignCast(ptr.?));
            if (sym == c.K_F12 and down) n.* += 1;
            return sym == c.K_F12;
        }
    };
    var hooked: u32 = 0;
    const s = try openCpu(&state, .{ .dpad = true, .on_key = .{ .ptr = &hooked, .call = Hook.call } });
    defer s.destroy();
    _ = s.pump();
    tap(s, c.K_AC_BACK);
    tap(s, c.K_F12);
    try std.testing.expectEqual(@as(u32, 1), state.backs);
    try std.testing.expectEqual(@as(u32, 1), hooked);
}

test "a key with no keycode goes by its scancode, and an alias makes it Back" {
    if (c.load() and c.over_sdl3) return error.SkipZigTest; // sdl2-compat changes an event that is pushed.
    var state: Remote = .{};
    const Hook = struct {
        fn call(ptr: ?*anyopaque, sym: i32, down: bool) bool {
            const seen: *i32 = @ptrCast(@alignCast(ptr.?));
            if (down) seen.* = sym;
            return false;
        }
    };
    var seen: i32 = 0;
    const aliases = [_]sdl.KeyAlias{.{ .from = c.scancodeKey(511), .to = c.K_ESCAPE }};
    const s = try openCpu(&state, .{ .dpad = true, .on_key = .{ .ptr = &seen, .call = Hook.call }, .key_aliases = &aliases });
    defer s.destroy();
    _ = s.pump();
    for ([_]i32{ 510, 511 }) |scancode| {
        var e = std.mem.zeroes(c.Event);
        const k: *c.KeyboardEvent = @ptrCast(&e);
        k.kind = c.KEYDOWN;
        k.window = s.window_id;
        k.keysym.scancode = scancode;
        _ = c.api.SDL_PushEvent(&e);
        _ = s.pump();
        if (scancode == 510) try std.testing.expectEqual(c.scancodeKey(510), seen);
    }
    try std.testing.expectEqual(c.K_ESCAPE, seen);
    try std.testing.expectEqual(@as(u32, 1), state.backs);
}

test "typed text reaches the focused field" {
    var state: Remote = .{ .with_field = true };
    state.field.want_focus = true;
    defer state.field.buf.deinit(std.heap.c_allocator);
    const s = try openCpu(&state, .{});
    defer s.destroy();
    _ = s.pump();
    _ = s.pump();
    text(s, "café");
    try std.testing.expectEqualStrings("café", state.field.buf.items);
}

test "the D-pad leaves a text field of one line" {
    var state: Remote = .{ .with_field = true };
    state.field.want_focus = true;
    defer state.field.buf.deinit(std.heap.c_allocator);
    const s = try openCpu(&state, .{ .dpad = true });
    defer s.destroy();
    _ = s.pump();
    _ = s.pump();
    try std.testing.expect(s.ctx.focused_text != null);
    tap(s, c.K_DOWN);
    _ = s.pump();
    try std.testing.expect(s.ctx.focused_text == null);
    tap(s, c.K_RETURN);
    try std.testing.expectEqual(@as(?usize, 0), state.clicked);
}

test "a held modifier goes when its key does" {
    var state: Remote = .{};
    const s = try openCpu(&state, .{});
    defer s.destroy();
    _ = s.pump();
    s.ctx.input.shift = true;
    push(s, c.KEYUP, 'a');
    _ = s.pump();
    try std.testing.expect(!s.ctx.input.shift);
}

/// Three rows of two buttons: 0 1 / 2 3 / 4 5.
const Grid = struct {
    clicked: ?usize = null,

    fn view(s: *Grid, ctx: *ui.Context) void {
        ui.column(ctx, .{ .width = .fill, .height = .fill, .gap = 8 });
        defer ui.end(ctx);
        const names = [_][]const u8{ "A", "B", "C", "D", "E", "F" };
        for (0..3) |r| {
            ui.row(ctx, .{ .gap = 8 });
            defer ui.end(ctx);
            for (0..2) |col| {
                const i = r * 2 + col;
                if (ui.button(ctx, names[i], .{ .focusable = true, .width = .{ .px = 120 } }).clicked) s.clicked = i;
            }
        }
    }
};

test "in a grid the D-pad goes to the button that way, not the next Tab stop" {
    var state: Grid = .{};
    const s = try openView(.init(&state, Grid.view), .{ .dpad = true, .gles = false });
    defer s.destroy();
    _ = s.pump();
    // The first arrow takes the first Tab stop; then down twice is the
    // first column's last row (the Tab order would be at D), right is F.
    tap(s, c.K_DOWN);
    tap(s, c.K_DOWN);
    tap(s, c.K_DOWN);
    tap(s, c.K_RIGHT);
    tap(s, c.K_RETURN);
    try std.testing.expectEqual(@as(?usize, 5), state.clicked);
    // Nothing lies right of the last column: the Tab order goes on (to A).
    state.clicked = null;
    tap(s, c.K_RIGHT);
    tap(s, c.K_RETURN);
    try std.testing.expectEqual(@as(?usize, 0), state.clicked);
    tap(s, c.K_DOWN);
    tap(s, c.K_RIGHT);
    tap(s, c.K_RETURN);
    try std.testing.expectEqual(@as(?usize, 3), state.clicked);
}

test "a key the app takes types nothing, and what it changed is drawn" {
    var state: Remote = .{ .with_field = true };
    defer state.field.buf.deinit(std.heap.c_allocator);
    const Hook = struct {
        fn call(_: ?*anyopaque, sym: i32, _: bool) bool {
            return sym == 'q';
        }
    };
    const s = try openCpu(&state, .{ .on_key = .{ .ptr = null, .call = Hook.call } });
    defer s.destroy();
    settle(s, &state.frames);
    tap(s, c.K_TAB);
    try std.testing.expect(s.ctx.focused_text != null);
    settle(s, &state.frames);
    const before = state.frames;
    push(s, c.KEYDOWN, 'q');
    _ = s.pump();
    try std.testing.expect(state.frames > before);
    text(s, "q");
    push(s, c.KEYUP, 'q');
    push(s, c.KEYDOWN, 'w');
    _ = s.pump();
    text(s, "w");
    try std.testing.expectEqualStrings("w", state.field.buf.items);
}

test "Space presses the focused button, and a character with no field is the view's text" {
    var state: Remote = .{};
    const s = try openCpu(&state, .{ .dpad = true });
    defer s.destroy();
    _ = s.pump();
    tap(s, c.K_DOWN);
    tap(s, c.K_DOWN);
    tap(s, ' ');
    try std.testing.expectEqual(@as(?usize, 1), state.clicked);
    // Once: not as the shortcut and again as text.
    try std.testing.expectEqual(@as(u32, 1), state.clicks);
    tap(s, c.K_RETURN);
    try std.testing.expectEqual(@as(u32, 2), state.clicks);
    tap(s, '5');
    try std.testing.expectEqual(@as(u8, '5'), state.char);
}

test "a key's modifiers are the ones it came with" {
    var state: Remote = .{};
    const s = try openCpu(&state, .{});
    defer s.destroy();
    _ = s.pump();
    var e = std.mem.zeroes(c.Event);
    const k: *c.KeyboardEvent = @ptrCast(&e);
    k.kind = c.KEYDOWN;
    k.window = s.window_id;
    k.keysym.sym = 'a';
    k.keysym.mod = 0x0040;
    _ = c.api.SDL_PushEvent(&e);
    _ = s.pump();
    try std.testing.expectEqual(@as(u32, 1), state.ctrl_a);
}

test "a shortcut's key types nothing into the field" {
    if (c.load() and c.over_sdl3) return error.SkipZigTest; // sdl2-compat changes an event that is pushed.
    var state: Remote = .{ .with_field = true };
    const s = try openCpu(&state, .{});
    defer s.destroy();
    _ = s.pump();
    tap(s, c.K_TAB);
    try std.testing.expect(s.ctx.focused_text != null);
    var e = std.mem.zeroes(c.Event);
    const k: *c.KeyboardEvent = @ptrCast(&e);
    k.kind = c.KEYDOWN;
    k.window = s.window_id;
    k.keysym.sym = 'f';
    k.keysym.mod = 0x0100;
    _ = c.api.SDL_PushEvent(&e);
    text(s, "f");
    try std.testing.expectEqualStrings("", state.field.buf.items);
    // Nor does Ctrl and a digit, for which SDL gives text on X11.
    k.keysym.sym = '1';
    k.keysym.mod = 0x0040;
    _ = c.api.SDL_PushEvent(&e);
    text(s, "1");
    try std.testing.expectEqualStrings("", state.field.buf.items);
    // The next key, plain, types.
    push(s, c.KEYDOWN, 'g');
    text(s, "g");
    try std.testing.expectEqualStrings("g", state.field.buf.items);
}

/// A row wider than the window, in a box that scrolls sideways.
const Wide = struct {
    fn view(_: *Wide, ctx: *ui.Context) void {
        ui.row(ctx, .{ .width = .fill, .gap = 8, .scroll_x = true });
        defer ui.end(ctx);
        var name: [8]u8 = undefined;
        for (0..40) |i| _ = ui.button(ctx, std.fmt.bufPrint(&name, "No {d}", .{i}) catch "", .{ .focusable = true, .width = .{ .px = 100 } });
    }
};

test "the D-pad's focus scrolls a row into view" {
    var state: Wide = .{};
    const s = try openView(.init(&state, Wide.view), .{ .dpad = true, .gles = false });
    defer s.destroy();
    _ = s.pump();
    for (0..15) |_| tap(s, c.K_RIGHT);
    const r = s.ctx.rects.get(s.ctx.focus).?;
    try std.testing.expect(r.x >= 0 and r.x + r.w <= s.size.w);
}

test "with a D-pad what has the focus shows" {
    var state: Remote = .{};
    const s = try openCpu(&state, .{ .dpad = true });
    defer s.destroy();
    _ = s.pump();
    tap(s, c.K_DOWN);
    {
        // On a button filled with the accent too.
        state.primary = true;
        defer state.primary = false;
        s.wake();
        _ = s.pump();
        const a = try s.snapshot();
        defer a.deinit(std.testing.allocator);
        tap(s, c.K_DOWN);
        const b = try s.snapshot();
        defer b.deinit(std.testing.allocator);
        try std.testing.expect(!std.mem.eql(u8, a.bytes, b.bytes));
        tap(s, c.K_UP);
        s.wake();
        _ = s.pump();
    }
    const one = try s.snapshot();
    defer one.deinit(std.testing.allocator);
    tap(s, c.K_DOWN);
    const two = try s.snapshot();
    defer two.deinit(std.testing.allocator);
    try std.testing.expect(!std.mem.eql(u8, one.bytes, two.bytes));
}

test "the focus ring follows the theme the view picks, and an app's own is kept" {
    var state: Remote = .{};
    const s = try openCpu(&state, .{ .dpad = true });
    defer s.destroy();
    _ = s.pump();
    const dark = s.ctx.focus_ring.?.color;
    // In the frame that picks it: nothing asks for another.
    state.light = true;
    s.wake();
    _ = s.pump();
    try std.testing.expect(!std.meta.eql(dark, s.ctx.focus_ring.?.color));
    try std.testing.expectEqual(ui.Theme.light.text, s.ctx.focus_ring.?.color);
    // The app's ring in the theme's color, or none, is the app's.
    s.ctx.focus_ring = .{ .color = ui.Theme.light.text, .width = 4 };
    state.light = false;
    s.wake();
    _ = s.pump();
    try std.testing.expectEqual(@as(f32, 4), s.ctx.focus_ring.?.width);
    s.ctx.focus_ring = null;
    s.wake();
    _ = s.pump();
    try std.testing.expect(s.ctx.focus_ring == null);
}

/// More buttons than the window holds, in a box that scrolls.
const Long = struct {
    fn view(_: *Long, ctx: *ui.Context) void {
        ui.scroll(ctx, .{ .width = .fill, .height = .fill, .gap = 8 });
        defer ui.end(ctx);
        var name: [8]u8 = undefined;
        for (0..40) |i| _ = ui.button(ctx, std.fmt.bufPrint(&name, "Row {d}", .{i}) catch "", .{ .focusable = true });
    }
};

test "the D-pad's focus scrolls into view" {
    var state: Long = .{};
    const s = try openView(.init(&state, Long.view), .{ .dpad = true, .gles = false });
    defer s.destroy();
    _ = s.pump();
    for (0..25) |_| tap(s, c.K_DOWN);
    const r = s.ctx.rects.get(s.ctx.focus).?;
    try std.testing.expect(r.y >= 0 and r.y + r.h <= s.size.h);
    for (0..25) |_| tap(s, c.K_UP);
    const top = s.ctx.rects.get(s.ctx.focus).?;
    try std.testing.expect(top.y >= 0 and top.y + top.h <= s.size.h);
}
