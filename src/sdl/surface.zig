//! Native UI in an SDL 2 window, for devices with SDL but no GTK (set-top
//! boxes, TVs, kiosks): one window of one view, drawn with OpenGL ES 3
//! (the Linux renderer's shaders, in GLSL ES) or, without it, the CPU
//! renderer copied into the window's surface. The app owns the loop: it
//! calls `run`, or `pump` from its own. Frames run on input, on `wake`
//! (from any thread), or at each refresh while something moves; idle,
//! nothing runs. A transparent window clears to alpha 0, so the view can
//! sit over a video plane or another app's output.
const std = @import("std");
const c = @import("c.zig");
const loop = @import("loop.zig");
const edit = @import("edit.zig");
const cursor_mod = @import("cursor.zig");
const window_mod = @import("window.zig");
const types = @import("../ui/types.zig");
const gpu = @import("../ui/gpu.zig");
const canvas = @import("../ui/canvas.zig");
const opengl = @import("../ui/opengl.zig");
const png = @import("../ui/png.zig");
const text = @import("../ui/text.zig");
const frame_mod = @import("../ui/frame.zig");
const clock = @import("../ui/clock.zig");
const themes = @import("../ui/theme.zig");
const Theme = themes.Theme;
const Context = @import("../ui/context.zig").Context;
const FocusRing = @import("../ui/context.zig").FocusRing;
const ui = @import("../ui/ui.zig");
const next_frame = @import("../ui/next_frame.zig");

pub const Options = struct {
    title: [:0]const u8 = "nanoui",
    /// The window's size as SDL takes it (points, on a scaled display);
    /// ignored full screen.
    width: u32 = 1280,
    height: u32 = 720,
    /// Full screen at the display's own mode.
    fullscreen: bool = false,
    /// Pixels per point. Null: the drawable's pixels over the window's
    /// size (1 where SDL has no high-density displays).
    scale: ?f32 = null,
    /// The view's theme; null: the one the view picks, or the dark theme.
    theme: ?Theme = null,
    /// An alpha channel, cleared to 0 where the view draws nothing (the
    /// theme's background is not drawn). OpenGL ES only: SDL's surface
    /// for the CPU renderer has no alpha.
    transparent: bool = false,
    /// A remote's D-pad: the arrows move the focus (`keys.press`), and
    /// what has it is ringed in the theme's text color, which shows on an
    /// accent-filled button too (`Context.focus_ring`, which the app may
    /// set to its own).
    dpad: bool = false,
    /// The pointer's cursor shows (a device with a remote has none).
    cursor: bool = true,
    /// Frames wait for the display's beat in the swap. False: the swap
    /// never waits and the loop paces frames by its own clock; for a
    /// compositor whose swap can block for good while the window is
    /// covered (the loop stays answerable to `quitLoop` and input).
    vsync: bool = true,
    /// OpenGL ES 3 when it is there; false: the CPU renderer always.
    gles: bool = true,
    /// Keys before the view sees them (a remote's media keys, say): the
    /// SDL keycode and whether it went down; true takes the key. A key
    /// SDL's keymap has no keycode for comes as its scancode | 1 << 30.
    on_key: ?KeyHook = null,
    /// Keycodes read as others, before `on_key`: a device's own Back key
    /// as Escape (0x1b). Kept, not copied: it outlives the surface.
    key_aliases: []const KeyAlias = &.{},
};

pub const KeyAlias = struct { from: i32, to: i32 };

pub const KeyHook = struct {
    ptr: ?*anyopaque,
    call: *const fn (ptr: ?*anyopaque, sym: i32, down: bool) bool,
};

pub const Error = error{ NoSdl, NoWindow, OutOfMemory };

pub const Surface = struct {
    gpa: std.mem.Allocator,
    options: Options,
    window: *c.Window,
    window_id: u32,
    /// The window's OpenGL ES context; null when the CPU draws.
    glc: ?c.GlContext = null,
    /// A swap waits for the display's beat; false: the loop paces frames.
    vsync: bool = false,
    /// Swaps in a row that came back at once, though they should wait.
    fast_swaps: u8 = 0,
    text: text.TextSystem,
    ctx: Context,
    view: ui.View,
    instances: std.ArrayList(gpu.Instance) = .empty,
    /// The GPU's renderer, made on the first frame OpenGL ES draws.
    renderer: ?opengl.Renderer = null,
    /// The CPU's pixels, where it draws.
    pixels: canvas.Canvas = .{},
    size: types.Size = .{},
    scale: f32 = 1,
    /// The window's size in SDL's coordinates, which pointer events use.
    window_size: types.Size = .{},
    /// The theme the view last picked (`c.theme_chosen`).
    theme_chosen: ?Theme = null,
    last_frame_time: f64 = 0,
    /// When the last frame reached the window.
    last_present: f64 = 0,
    /// When the next frame is due while something moves and no swap waits
    /// for the display: beats on a grid, so a late frame doesn't slow them.
    beat_at: f64 = 0,
    /// A frame was built and the window has yet to show it (`show`).
    unshown: bool = false,
    start_time: f64,
    /// The window can be seen; hidden or minimized, nothing draws.
    shown: bool = true,
    /// A frame is owed: on the next turn of the loop, or (hidden) when the
    /// window shows again.
    pending: bool = true,
    in_frame: bool = false,
    /// When the next frame is due, from `next_frame.after`.
    next: next_frame.Next = .none,
    next_at: f64 = 0,
    /// Typed text kept for the frame that reads it.
    typed: std.ArrayList(u8) = .empty,
    /// The text field that had the focus last frame (text input follows it).
    editing: bool = false,
    /// The window's surface refused the CPU's pixels: said once.
    cpu_failed: bool = false,
    /// `run` returns once this is set (the window closed, or `quitLoop`).
    quit: std.atomic.Value(bool) = .init(false),
    waker: loop.Waker = .{},
    cursor: cursor_mod.State = .{},
    /// The key just pressed was a shortcut (the view or `on_key` took it, or
    /// it came with Ctrl, Alt or a GUI key): the text SDL sends for it is
    /// not typed.
    drop_text: bool = false,
    /// The focus ring as the host set it (`ringFocus`).
    ring: ?FocusRing = null,
    /// Presents closer than this are a swap that did not wait.
    swap_floor: f64,

    /// Loads SDL, opens its window and shows `view` in it.
    pub fn create(gpa: std.mem.Allocator, view: ui.View, options: Options) Error!*Surface {
        if (!c.load()) return error.NoSdl;
        const sdl = &c.api;
        const made = window_mod.open(options) orelse return error.NoWindow;
        const self = gpa.create(Surface) catch |e| {
            window_mod.close(made.window, made.glc);
            return e;
        };
        self.* = .{
            .gpa = gpa,
            .options = options,
            .window = made.window,
            .window_id = sdl.SDL_GetWindowID(made.window),
            .glc = made.glc,
            .vsync = made.vsync,
            .swap_floor = window_mod.swapFloor(made.window),
            .text = .init(gpa, .truetype),
            .ctx = undefined,
            .view = view,
            .start_time = clock.now(),
        };
        self.ctx = .init(gpa, &self.text);
        // No theme background under a transparent window's view; the
        // CPU's window has no alpha, and keeps the background.
        self.ctx.transparent_root = options.transparent and self.glc != null;
        self.ctx.waker = .{ .ctx = self, .wake = wakeFromView };
        self.ctx.clipboard = .{ .ctx = self, .write = edit.copy };
        // A remote has no pointer to say where it is: the focus shows.
        if (options.dpad) self.ringFocus();
        var v: c.Version = undefined;
        sdl.SDL_GetVersion(&v);
        var alpha: c_int = 0;
        if (self.glc != null) _ = sdl.SDL_GL_GetAttribute(c.GL_ALPHA_SIZE, &alpha);
        std.log.debug("nanoui: SDL {d}.{d}.{d} ({s}), {s}, {d} bits of alpha", .{ v.major, v.minor, v.patch, self.videoDriver(), if (self.glc != null) "OpenGL ES 3" else "CPU", alpha });
        if (options.transparent and self.glc == null) std.log.warn("nanoui: a transparent window needs OpenGL ES: the CPU's is opaque", .{});
        if (!options.cursor) _ = sdl.SDL_ShowCursor(0);
        // Text input only while a field has the focus: an on-screen
        // keyboard, where there is one, follows it.
        sdl.SDL_StopTextInput();
        self.waker.init(self.window);
        if (options.transparent and self.glc != null and !self.waker.native.canClearOpaque(v)) std.log.info("nanoui: no libwayland-client of SDL's to reach: the compositor may take the window for opaque", .{});
        self.updateGeometry();
        return self;
    }

    pub fn destroy(self: *Surface) void {
        if (self.renderer) |*r| if (self.makeCurrent()) r.deinit();
        // Before SDL's events go: a thread may be pushing one.
        self.waker.deinit();
        window_mod.close(self.window, self.glc);
        self.instances.deinit(self.gpa);
        self.pixels.deinit(self.gpa);
        self.typed.deinit(self.gpa);
        self.ctx.deinit();
        self.text.deinit();
        const gpa = self.gpa;
        gpa.destroy(self);
    }

    /// Runs frames and events until the window closes or `quitLoop`.
    pub const run = loop.run;
    /// Handles the events waiting and draws a frame if one is due, without
    /// waiting for events (the frame's swap may wait for the display's
    /// beat); for an app that runs its own loop. False once it should stop.
    pub const pump = loop.pump;
    /// Waits for an event, a wake or the next frame's time: between pumps,
    /// in an app's own loop that waits for nothing else.
    pub const wait = loop.wait;

    /// A frame soon, from any thread: for changes from outside the view
    /// (a player's position, a subtitle's next line).
    pub fn wake(self: *Surface) void {
        self.waker.wake();
    }

    fn wakeFromView(ptr: *anyopaque) void {
        const self: *Surface = @ptrCast(@alignCast(ptr));
        self.waker.wake();
    }

    /// Ends `run` from any thread.
    pub fn quitLoop(self: *Surface) void {
        self.quit.store(true, .release);
        self.waker.wake();
    }

    /// The loop ended or is about to (the window closed, or `quitLoop`):
    /// for a thread of the app's that runs beside it.
    pub fn quitting(self: *Surface) bool {
        return self.quit.load(.acquire);
    }

    /// SDL's video driver for the window ("wayland", "x11", "offscreen").
    pub fn videoDriver(_: *Surface) []const u8 {
        return if (c.api.SDL_GetCurrentVideoDriver()) |d| std.mem.span(d) else "";
    }

    /// The window's size and scale, as SDL has them now.
    pub fn updateGeometry(self: *Surface) void {
        const sdl = &c.api;
        var ww: c_int = 0;
        var wh: c_int = 0;
        sdl.SDL_GetWindowSize(self.window, &ww, &wh);
        var pw: c_int = ww;
        var ph: c_int = wh;
        // In pixels: the context's drawable, or for the CPU the window's
        // surface (SDL makes it in pixels where a display is scaled).
        if (self.glc != null) {
            sdl.SDL_GL_GetDrawableSize(self.window, &pw, &ph);
        } else if (sdl.SDL_GetWindowSurface(self.window)) |surface| {
            pw = surface.w;
            ph = surface.h;
        }
        if (ww <= 0 or wh <= 0 or pw <= 0 or ph <= 0) return;
        self.window_size = .{ .w = @floatFromInt(ww), .h = @floatFromInt(wh) };
        const k = self.options.scale orelse @as(f32, @floatFromInt(pw)) / @as(f32, @floatFromInt(ww));
        self.scale = k;
        self.size = .{ .w = @as(f32, @floatFromInt(pw)) / k, .h = @as(f32, @floatFromInt(ph)) / k };
        self.text.setScale(k);
        self.pending = true;
    }

    /// A point in SDL's window coordinates, in the view's points.
    pub fn pointOf(self: *Surface, x: i32, y: i32) types.Point {
        const fx: f32 = @floatFromInt(x);
        const fy: f32 = @floatFromInt(y);
        if (self.window_size.w <= 0 or self.window_size.h <= 0) return .{ .x = fx, .y = fy };
        return .{ .x = fx * self.size.w / self.window_size.w, .y = fy * self.size.h / self.window_size.h };
    }

    /// The focus ring in the theme's text color, which shows on a filled
    /// button too; it follows the theme the view picks until the app sets
    /// a ring of its own, or none.
    fn ringFocus(self: *Surface) void {
        if (self.ring != null and !std.meta.eql(self.ctx.focus_ring, self.ring)) return;
        self.ring = .{ .color = self.theme().text };
        self.ctx.focus_ring = self.ring;
    }

    fn theme(self: *Surface) Theme {
        return self.options.theme orelse self.theme_chosen orelse Theme.dark_theme;
    }

    /// What the frame is drawn over: nothing, in a transparent window (all
    /// four channels zero: the pixels are premultiplied) that OpenGL ES
    /// draws; the CPU's has no alpha.
    fn clearColor(self: *Surface) types.Color {
        return if (self.options.transparent and self.glc != null) .transparent else self.ctx.theme.background;
    }

    /// The window can be drawn into: seen, and of some size.
    pub fn canDraw(self: *Surface) bool {
        return self.shown and self.size.w > 0 and self.size.h > 0;
    }

    /// Builds, lays out and paints one frame; `show` (the loop, once its
    /// events are handled) draws it in the window. False when it had to
    /// wait (inside another frame, or the window can't be seen: `pending`
    /// stays, and the window showing again draws).
    pub fn frame(self: *Surface) bool {
        if (self.in_frame or !self.canDraw()) {
            self.pending = true;
            return false;
        }
        self.pending = false;
        self.in_frame = true;
        if (self.options.dpad) self.ringFocus();
        const ctx = &self.ctx;
        const now = clock.now();
        const dt: f32 = if (self.last_frame_time > 0) @floatCast(@min(now - self.last_frame_time, 0.1)) else 1.0 / 60.0;
        self.last_frame_time = now;
        ctx.input.chars = self.typed.items;
        var r = frame_mod.run(ctx, self.view, &self.text, &self.instances, self.size, self.scale, self.theme(), dt, now - self.start_time);
        // The view picked another theme: the same frame is built with it.
        if (self.options.theme == null and !themes.sameChoice(self.theme_chosen, ctx.theme_chosen)) {
            self.theme_chosen = ctx.theme_chosen;
            if (self.options.dpad) self.ringFocus();
            r = frame_mod.run(ctx, self.view, &self.text, &self.instances, self.size, self.scale, self.theme(), dt, now - self.start_time);
        }
        self.typed.clearRetainingCapacity();
        self.unshown = true;
        self.in_frame = false;
        self.syncTextInput();
        if (self.options.cursor) self.cursor.sync(ctx);
        self.next = next_frame.after(ctx.animating or r.hot_changed or self.pending, ctx.frame_in, ctx.time_driven, self.shown);
        if (self.next == .later) self.next_at = now + self.next.later;
        // The next beat stays on the grid unless this frame missed one.
        if (now >= self.beat_at) self.beat_at = if (now - self.beat_at > loop.beat) now + loop.beat else self.beat_at + loop.beat;
        if (!ctx.animating) self.last_frame_time = 0;
        return true;
    }

    /// Draws the last frame built in the window, if it isn't there yet.
    pub fn show(self: *Surface) void {
        if (!self.unshown) return;
        self.unshown = false;
        // Hidden since it was built: nothing swaps into a window that
        // can't be seen (a swap there may wait for good); owed instead.
        if (!self.shown) {
            self.pending = true;
            return;
        }
        self.present();
        self.last_present = clock.now();
    }

    /// SDL's text input (and an on-screen keyboard) while a field has the focus.
    fn syncTextInput(self: *Surface) void {
        const editing = self.ctx.focused_text != null;
        if (editing == self.editing) return;
        self.editing = editing;
        if (editing) c.api.SDL_StartTextInput() else c.api.SDL_StopTextInput();
    }

    /// The last frame's pixels (BGRA, premultiplied, top row first), from
    /// the GPU's frame or the CPU's; the caller frees them.
    pub fn snapshot(self: *Surface) !gpu.Pixels {
        self.show();
        if (self.renderer) |*r| if (self.makeCurrent()) return r.read(self.gpa);
        const p = &self.pixels;
        if (p.bytes.len == 0) return error.NoFrame;
        return .{ .bytes = try self.gpa.dupe(u8, p.bytes), .width = p.width, .height = p.height };
    }

    /// The last frame as a PNG at `path`, for checks without a screen
    /// (SDL's offscreen driver), as `--nanoui-snapshot` is elsewhere.
    pub fn writeSnapshot(self: *Surface, path: [:0]const u8) !void {
        const pixels = try self.snapshot();
        defer pixels.deinit(self.gpa);
        const bytes = try png.encode(self.gpa, pixels);
        defer self.gpa.free(bytes);
        const f = std.c.fopen(path, "wb") orelse return error.CannotWrite;
        defer _ = std.c.fclose(f);
        if (std.c.fwrite(bytes.ptr, 1, bytes.len, f) != bytes.len) return error.CannotWrite;
    }

    fn makeCurrent(self: *Surface) bool {
        const g = self.glc orelse return false;
        return c.api.SDL_GL_MakeCurrent(self.window, g) == 0;
    }

    fn present(self: *Surface) void {
        if (self.glc != null) {
            if (self.presentGl()) return;
            // OpenGL ES failing once it worked: the CPU draws from now on,
            // in a window of its own (SDL's surface for a window made for
            // OpenGL is OpenGL again).
            std.log.warn("nanoui: OpenGL ES renderer failed: drawing on the CPU", .{});
            if (!self.toCpu()) return;
        }
        self.presentCpu();
    }

    fn presentGl(self: *Surface) bool {
        if (!self.makeCurrent()) return false;
        if (self.renderer == null) {
            self.renderer = opengl.Renderer.initEs() catch return false;
            self.ctx.renderer = "OpenGL ES";
        }
        const r = &self.renderer.?;
        self.text.images.device_side = opengl.Renderer.maxTextureSide();
        r.sync(self.text.atlas.mask(), self.text.atlas.generation, self.text.images.pictures(), self.text.images.generation);
        r.draw(self.instances.items, self.size, self.scale, self.clearColor(), 0, self.ctx.time);
        if (self.options.transparent) self.waker.native.clearOpaque();
        c.api.SDL_GL_SwapWindow(self.window);
        // A swap that should wait for the display and doesn't (a driver
        // that ignores the interval, a window the compositor hides) would
        // let frames run as fast as they draw: the loop paces them then.
        // Told by frames reaching the window well inside the display's
        // period (`swap_floor`), eight in a row: one swap that returns at
        // once, after a pause or a late frame, says nothing. A frame that
        // takes longer than that to draw hides it: `Options.vsync`.
        if (self.vsync) {
            self.fast_swaps = if (clock.now() - self.last_present < self.swap_floor) self.fast_swaps + 1 else 0;
            if (self.fast_swaps >= 8) {
                self.vsync = false;
                _ = c.api.SDL_GL_SetSwapInterval(0);
            }
        }
        return true;
    }

    /// From OpenGL ES to the CPU renderer, in a new window; false (and the
    /// loop ends) when SDL has none.
    fn toCpu(self: *Surface) bool {
        if (self.renderer) |*r| if (self.makeCurrent()) r.deinit();
        self.renderer = null;
        if (self.glc) |g| c.api.SDL_GL_DeleteContext(g);
        self.glc = null;
        self.vsync = false;
        self.ctx.transparent_root = false;
        self.ctx.renderer = "CPU";
        const plain = window_mod.plain(self.options) orelse {
            std.log.warn("nanoui: no window for the CPU renderer: {s}", .{c.err()});
            self.quit.store(true, .release);
            return false;
        };
        c.api.SDL_DestroyWindow(self.window);
        self.window = plain;
        self.window_id = c.api.SDL_GetWindowID(plain);
        self.waker.native = .of(plain);
        // Its size may be another: the next frame is laid out for it.
        self.updateGeometry();
        return true;
    }

    /// The CPU's frame, drawn where it changed, copied into the window's surface.
    fn presentCpu(self: *Surface) void {
        const sdl = &c.api;
        self.pixels.draw(self.gpa, .{
            .instances = self.instances.items,
            .text = &self.text,
            .clear = self.clearColor(),
            .size = self.size,
            .scale = self.scale,
            .textures = self.ctx.textures.items,
            .gradients = self.ctx.gradients.items,
            .time = self.ctx.time,
        });
        const p = &self.pixels;
        if (p.bytes.len == 0) return;
        const dst = sdl.SDL_GetWindowSurface(self.window) orelse return self.cpuFailed("no window surface");
        const bits = dst.pixels orelse return self.cpuFailed("no pixels");
        const swap = switch (dst.format.format) {
            c.PIXELFORMAT_ARGB8888, c.PIXELFORMAT_RGB888 => false,
            c.PIXELFORMAT_ABGR8888, c.PIXELFORMAT_BGR888 => true,
            else => return self.cpuFailed("an unknown pixel format"),
        };
        const w = @min(p.width, @as(usize, @intCast(@max(0, dst.w))));
        const h = @min(p.height, @as(usize, @intCast(@max(0, dst.h))));
        const stride: usize = @intCast(@max(0, dst.pitch));
        for (0..h) |y| {
            const to = bits[y * stride ..][0 .. w * 4];
            const from = p.bytes[y * p.width * 4 ..][0 .. w * 4];
            if (swap) swapRedBlue(to, from) else @memcpy(to, from);
        }
        if (sdl.SDL_UpdateWindowSurface(self.window) != 0) self.cpuFailed("the update failed");
    }

    fn cpuFailed(self: *Surface, what: []const u8) void {
        if (self.cpu_failed) return;
        self.cpu_failed = true;
        std.log.warn("nanoui: the CPU's frame can't reach the SDL window ({s}: {s})", .{ what, c.err() });
    }
};

/// The renderer's BGRA, as a surface's RGBA.
fn swapRedBlue(dst: []u8, src: []const u8) void {
    var i: usize = 0;
    while (i + 4 <= src.len) : (i += 4) {
        dst[i..][0..4].* = .{ src[i + 2], src[i + 1], src[i], src[i + 3] };
    }
}

test "BGRA becomes RGBA" {
    const src = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    var dst: [8]u8 = undefined;
    swapRedBlue(&dst, &src);
    try std.testing.expectEqualSlices(u8, &.{ 3, 2, 1, 4, 7, 6, 5, 8 }, &dst);
}
