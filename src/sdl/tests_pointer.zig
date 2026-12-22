//! The SDL host's pointer, clipboard and renderers, end to end on SDL's
//! offscreen driver (`tests_sdl.zig` has what the tests share).
const std = @import("std");
const c = @import("c.zig");
const sdl = @import("sdl.zig");
const ui = @import("../ui/ui.zig");
const shared = @import("tests_sdl.zig");

const Panel = struct {
    clicks: u32 = 0,
    frames: u32 = 0,
    field: ui.TextBuffer = .{},
    with_field: bool = false,
    /// More rows than the window holds, in a box that scrolls.
    long: bool = false,
    /// A row wider than the window, that scrolls sideways.
    wide: bool = false,

    fn view(s: *Panel, ctx: *ui.Context) void {
        s.frames += 1;
        if (s.wide) {
            ui.row(ctx, .{ .width = .fill, .gap = 8, .scroll_x = true });
            defer ui.end(ctx);
            for ([_][]const u8{ "A", "B", "C", "D", "E", "F", "G", "H" }) |name| _ = ui.button(ctx, name, .{ .width = .{ .px = 200 } });
            return;
        }
        if (s.long) {
            ui.scroll(ctx, .{ .width = .fill, .height = .fill, .gap = 8 });
            defer ui.end(ctx);
            var name: [8]u8 = undefined;
            for (0..40) |i| _ = ui.button(ctx, std.fmt.bufPrint(&name, "Row {d}", .{i}) catch "", .{});
            return;
        }
        ui.column(ctx, .{ .width = .fill, .height = .fill, .gap = 8 });
        defer ui.end(ctx);
        if (s.with_field) _ = ui.textField(ctx, &s.field, .{});
        if (ui.button(ctx, "Press", .{ .focusable = true, .width = .{ .px = 200 } }).clicked) s.clicks += 1;
    }
};

fn open(state: *Panel, options: sdl.Options) !*sdl.Surface {
    const s = try shared.openView(.init(state, Panel.view), options);
    shared.settle(s, &state.frames);
    return s;
}

fn mouse(s: *sdl.Surface, kind: u32, x: i32, y: i32) void {
    var e = std.mem.zeroes(c.Event);
    if (kind == c.MOUSEMOTION) {
        const m: *c.MouseMotionEvent = @ptrCast(&e);
        m.* = .{ .kind = kind, .timestamp = 0, .window = s.window_id, .which = 0, .state = 0, .x = x, .y = y, .xrel = 0, .yrel = 0 };
    } else {
        const b: *c.MouseButtonEvent = @ptrCast(&e);
        b.* = .{ .kind = kind, .timestamp = 0, .window = s.window_id, .which = 0, .button = c.BUTTON_LEFT, .state = 0, .clicks = 1, .pad = 0, .x = x, .y = y };
    }
    _ = c.api.SDL_PushEvent(&e);
}

/// A point inside the panel's button, in SDL's window coordinates.
fn onButton(s: *sdl.Surface) [2]i32 {
    for (s.ctx.nodes.items) |n| if (n.interactive and n.rect.w == 200) {
        const kx = s.window_size.w / s.size.w;
        const ky = s.window_size.h / s.size.h;
        return .{ @intFromFloat((n.rect.x + 50) * kx), @intFromFloat((n.rect.y + 5) * ky) };
    };
    unreachable;
}

fn key(s: *sdl.Surface, sym: i32, mod: u16) void {
    var e = std.mem.zeroes(c.Event);
    const k: *c.KeyboardEvent = @ptrCast(&e);
    k.kind = c.KEYDOWN;
    k.window = s.window_id;
    k.keysym.sym = sym;
    k.keysym.mod = mod;
    _ = c.api.SDL_PushEvent(&e);
    k.kind = c.KEYUP;
    _ = c.api.SDL_PushEvent(&e);
    _ = s.pump();
}

test "a click presses the button: move, down and up in one turn of the loop, or no move at all" {
    var state: Panel = .{};
    const s = try open(&state, .{ .gles = false });
    defer s.destroy();
    const at = onButton(s);
    mouse(s, c.MOUSEMOTION, 1, 1);
    mouse(s, c.MOUSEMOTION, at[0], at[1]);
    mouse(s, c.MOUSEBUTTONDOWN, at[0], at[1]);
    mouse(s, c.MOUSEBUTTONUP, at[0], at[1]);
    _ = s.pump();
    try std.testing.expectEqual(@as(u32, 1), state.clicks);
    // A remote that points sends a press where the pointer never moved to.
    mouse(s, c.MOUSEMOTION, 600, 300);
    _ = s.pump();
    mouse(s, c.MOUSEBUTTONDOWN, at[0], at[1]);
    mouse(s, c.MOUSEBUTTONUP, at[0], at[1]);
    _ = s.pump();
    try std.testing.expectEqual(@as(u32, 2), state.clicks);
}

test "a button let go outside the window is let go, though SDL names no window" {
    var state: Panel = .{};
    const s = try open(&state, .{ .gles = false });
    defer s.destroy();
    const at = onButton(s);
    mouse(s, c.MOUSEMOTION, at[0], at[1]);
    mouse(s, c.MOUSEBUTTONDOWN, at[0], at[1]);
    _ = s.pump();
    try std.testing.expect(s.ctx.input.down);
    // As SDL before 2.0.22 sends it, at the window's nearest point, which
    // the button may reach; no driver of the tests' does.
    var e = std.mem.zeroes(c.Event);
    const b: *c.MouseButtonEvent = @ptrCast(&e);
    b.* = .{ .kind = c.MOUSEBUTTONUP, .timestamp = 0, .window = 0, .which = 0, .button = c.BUTTON_LEFT, .state = 0, .clicks = 1, .pad = 0, .x = at[0], .y = at[1] };
    @import("events.zig").handle(s, &e);
    try std.testing.expect(!s.ctx.input.down);
    try std.testing.expectEqual(@as(u32, 0), state.clicks);
}

test "with a scale of its own the view is smaller and the pointer lands where it shows" {
    var state: Panel = .{};
    const s = try open(&state, .{ .gles = false, .scale = 2 });
    defer s.destroy();
    try std.testing.expectEqual(@as(f32, @floatFromInt(s.pixels.width)), s.size.w * 2);
    const at = onButton(s);
    mouse(s, c.MOUSEBUTTONDOWN, at[0], at[1]);
    mouse(s, c.MOUSEBUTTONUP, at[0], at[1]);
    _ = s.pump();
    try std.testing.expectEqual(@as(u32, 1), state.clicks);
}

test "the wheel scrolls what is under the pointer" {
    if (c.load() and c.over_sdl3) return error.SkipZigTest; // sdl2-compat changes an event that is pushed.
    var state: Panel = .{ .long = true };
    const s = try open(&state, .{ .gles = false });
    defer s.destroy();
    mouse(s, c.MOUSEMOTION, 100, 100);
    _ = s.pump();
    const first = s.ctx.nodes.items[2].rect.y;
    var e = std.mem.zeroes(c.Event);
    const w: *c.MouseWheelEvent = @ptrCast(&e);
    w.* = .{ .kind = c.MOUSEWHEEL, .timestamp = 0, .window = s.window_id, .which = 0, .x = 0, .y = -2, .direction = 0 };
    _ = c.api.SDL_PushEvent(&e);
    _ = s.pump();
    _ = s.pump();
    try std.testing.expect(s.ctx.nodes.items[2].rect.y < first);
}

fn wheel(s: *sdl.Surface, x: i32, y: i32, direction: u32) void {
    var e = std.mem.zeroes(c.Event);
    const w: *c.MouseWheelEvent = @ptrCast(&e);
    w.* = .{ .kind = c.MOUSEWHEEL, .timestamp = 0, .window = s.window_id, .which = 0, .x = x, .y = y, .direction = direction };
    @import("events.zig").handle(s, &e);
    _ = s.pump();
    _ = s.pump();
}

test "a wheel the user's setting turned around scrolls as it says" {
    var state: Panel = .{ .long = true };
    const s = try open(&state, .{ .gles = false });
    defer s.destroy();
    mouse(s, c.MOUSEMOTION, 100, 100);
    _ = s.pump();
    const top = s.ctx.nodes.items[2].rect.y;
    wheel(s, 0, -2, 0);
    const once = s.ctx.nodes.items[2].rect.y;
    try std.testing.expect(once < top);
    wheel(s, 0, -2, 1);
    try std.testing.expect(s.ctx.nodes.items[2].rect.y < once);
}

test "a sideways wheel scrolls a row under the pointer, and back" {
    var state: Panel = .{ .wide = true };
    const s = try open(&state, .{ .gles = false });
    defer s.destroy();
    mouse(s, c.MOUSEMOTION, 100, 20);
    _ = s.pump();
    const left = s.ctx.nodes.items[2].rect.x;
    const right = sdlRight();
    wheel(s, 2 * right, 0, 0);
    try std.testing.expect(s.ctx.nodes.items[2].rect.x < left);
    wheel(s, -2 * right, 0, 0);
    try std.testing.expectEqual(left, s.ctx.nodes.items[2].rect.x);
}

/// A notch to the right, as the SDL loaded counts it.
fn sdlRight() i32 {
    return if (c.before(18)) -1 else 1;
}

/// A list that scrolls down, in a box that scrolls sideways.
const Sheet = struct {
    fn view(_: *Sheet, ctx: *ui.Context) void {
        ui.row(ctx, .{ .width = .fill, .height = .fill, .scroll_x = true });
        defer ui.end(ctx);
        ui.column(ctx, .{ .width = .{ .px = 2000 }, .height = .{ .px = 200 }, .scroll = true });
        defer ui.end(ctx);
        var name: [8]u8 = undefined;
        for (0..40) |i| _ = ui.button(ctx, std.fmt.bufPrint(&name, "Row {d}", .{i}) catch "", .{});
    }
};

test "a wheel turned both ways at once scrolls both ways" {
    var state: Sheet = .{};
    const s = try shared.openView(.init(&state, Sheet.view), .{ .gles = false });
    defer s.destroy();
    mouse(s, c.MOUSEMOTION, 100, 50);
    _ = s.pump();
    _ = s.pump();
    const row = for (s.ctx.nodes.items, 0..) |n, i| {
        if (n.interactive) break i;
    } else unreachable;
    const from = s.ctx.nodes.items[row].rect;
    for (0..3) |_| wheel(s, sdlRight(), -1, 0);
    s.pending = true;
    _ = s.pump();
    const to = s.ctx.nodes.items[row].rect;
    try std.testing.expectEqual(@as(f32, -144), to.x - from.x);
    try std.testing.expect(to.y < from.y);
}

test "Ctrl+V, A, C and X in a field go through SDL's clipboard" {
    var state: Panel = .{ .with_field = true };
    state.field.want_focus = true;
    defer state.field.deinit();
    const s = try open(&state, .{ .gles = false });
    defer s.destroy();
    // SDL's offscreen driver keeps the clipboard to the process; any
    // other is a session's own, which a test leaves alone.
    if (!std.mem.eql(u8, s.videoDriver(), "offscreen")) return error.SkipZigTest;
    try std.testing.expect(s.ctx.focused_text != null);
    _ = c.api.SDL_SetClipboardText("one\ntwo");
    key(s, 'v', 0x40);
    // A field of one line takes the paste as one line.
    try std.testing.expectEqualStrings("one two", state.field.buf.items);
    _ = c.api.SDL_SetClipboardText("");
    key(s, 'a', 0x40);
    key(s, 'c', 0x40);
    const copied = c.api.SDL_GetClipboardText().?;
    defer c.api.SDL_free(copied);
    try std.testing.expectEqualStrings("one two", std.mem.span(copied));
    key(s, 'x', 0x40);
    try std.testing.expectEqualStrings("", state.field.buf.items);
}

test "an OpenGL ES context that is lost leaves the CPU drawing, in a new window" {
    var state: Panel = .{};
    const s = try open(&state, .{});
    defer s.destroy();
    // Xlib ends the process on a GLX context deleted under it.
    if (s.glc == null) return shared.noGles();
    if (std.mem.eql(u8, s.videoDriver(), "x11")) return error.SkipZigTest;
    c.api.SDL_GL_DeleteContext(s.glc.?);
    s.wake();
    _ = s.pump();
    try std.testing.expect(s.glc == null);
    try std.testing.expect(!s.quitting());
    shared.settle(s, &state.frames);
    try std.testing.expectEqualStrings("CPU", s.ctx.renderer);
    const shot = try s.snapshot();
    defer shot.deinit(std.testing.allocator);
    try std.testing.expect(shot.width > 0 and shot.height > 0);
    const at = onButton(s);
    mouse(s, c.MOUSEBUTTONDOWN, at[0], at[1]);
    mouse(s, c.MOUSEBUTTONUP, at[0], at[1]);
    _ = s.pump();
    try std.testing.expectEqual(@as(u32, 1), state.clicks);
}

test "the CPU's frame is the size of the window's surface, in pixels" {
    var state: Panel = .{};
    const s = try open(&state, .{ .gles = false });
    defer s.destroy();
    // On a scaled display SDL may make the surface larger than the window.
    // (An old SDL resizes a Wayland window as it is shown, and says so
    // after: the turn that follows draws at the new size.)
    var surface = c.api.SDL_GetWindowSurface(s.window).?;
    for (0..10) |_| {
        s.wake();
        _ = s.pump();
        surface = c.api.SDL_GetWindowSurface(s.window).?;
        if (surface.w == @as(c_int, @intCast(s.pixels.width)) and surface.h == @as(c_int, @intCast(s.pixels.height))) break;
    }
    try std.testing.expectEqual(@as(usize, @intCast(surface.w)), s.pixels.width);
    try std.testing.expectEqual(@as(usize, @intCast(surface.h)), s.pixels.height);
}

fn openFiles() usize {
    var n: usize = 0;
    var fd: c_int = 0;
    while (fd < 1024) : (fd += 1) {
        if (std.c.fcntl(fd, std.c.F.GETFD) != -1) n += 1;
    }
    return n;
}

test "surfaces made and destroyed leave no file open" {
    var state: Panel = .{};
    for ([_]bool{ false, true }) |gles| {
        // The first loads what stays for the process (SDL's drivers, Mesa).
        (try shared.openView(.init(&state, Panel.view), .{ .gles = gles })).destroy();
        const before = openFiles();
        for (0..10) |_| {
            const s = try shared.openView(.init(&state, Panel.view), .{ .gles = gles, .transparent = gles });
            _ = s.pump();
            s.wake();
            _ = s.pump();
            s.destroy();
        }
        try std.testing.expectEqual(before, openFiles());
    }
}

test "the last frame is written as a PNG" {
    var state: Panel = .{};
    const s = try open(&state, .{ .gles = false });
    defer s.destroy();
    // Into memory, by a file's name: nothing is left on a disk.
    const fd = std.c.memfd_create("nanoui-sdl-shot", 0);
    if (fd < 0) return error.SkipZigTest;
    defer _ = std.c.close(fd);
    if (std.c.access("/proc/self/fd", std.c.F_OK) != 0) return error.SkipZigTest;
    var path: [40]u8 = undefined;
    try s.writeSnapshot(try std.fmt.bufPrintSentinel(&path, "/proc/self/fd/{d}", .{fd}, 0));
    var head: [24]u8 = undefined;
    try std.testing.expectEqual(@as(isize, head.len), std.c.pread(fd, &head, head.len, 0));
    try std.testing.expectEqualSlices(u8, "\x89PNG\r\n\x1a\n", head[0..8]);
    // IHDR's width and height, big-endian: the frame's, in pixels.
    try std.testing.expectEqual(@as(u32, @intCast(s.pixels.width)), std.mem.readInt(u32, head[16..20], .big));
    try std.testing.expectEqual(@as(u32, @intCast(s.pixels.height)), std.mem.readInt(u32, head[20..24], .big));
}
