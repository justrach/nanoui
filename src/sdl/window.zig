//! A surface's SDL window: with an OpenGL ES 3 context when SDL has one,
//! plain for the CPU renderer otherwise, and on Wayland kept transparent
//! where SDL itself calls it opaque.
const std = @import("std");
const c = @import("c.zig");
const gl = @import("../ui/gl.zig");
const Options = @import("surface.zig").Options;

pub const Made = struct {
    window: *c.Window,
    /// The window's OpenGL ES context, current; null: the CPU draws.
    glc: ?c.GlContext = null,
    /// A swap waits for the display's beat (the swap interval was taken).
    vsync: bool = false,
};

/// Starts SDL's video and opens the window; null when SDL can't.
pub fn open(options: Options) ?Made {
    const sdl = &c.api;
    if (sdl.SDL_InitSubSystem(c.INIT_VIDEO) != 0) {
        std.log.warn("nanoui: SDL's video failed: {s}", .{c.err()});
        return null;
    }
    // SDL 2.24 and later keep a transparent EGL window's alpha with
    // this; before it, `Native.clearOpaque` does on Wayland.
    if (options.transparent) _ = sdl.SDL_SetHint("SDL_VIDEO_EGL_ALLOW_TRANSPARENCY", "1");
    // SDL 3 asks GLX for OpenGL ES first, and gives up where GLX has none.
    if (c.over_sdl3) _ = sdl.SDL_SetHint("SDL_VIDEO_X11_FORCE_EGL", "1");
    if (options.gles and setGlAttributes(options.transparent)) {
        if (create(options, c.WINDOW_OPENGL)) |window| {
            if (makeContext(window, options.vsync)) |made| return made;
            // A window made for OpenGL takes no CPU-drawn surface: another.
            sdl.SDL_DestroyWindow(window);
        }
        std.log.warn("nanoui: no OpenGL ES 3 ({s}): drawing on the CPU", .{c.err()});
    }
    if (plain(options)) |window| return .{ .window = window };
    std.log.warn("nanoui: SDL_CreateWindow failed: {s}", .{c.err()});
    sdl.SDL_QuitSubSystem(c.INIT_VIDEO);
    return null;
}

/// A window the CPU renderer draws into. It has no alpha channel: a
/// transparent surface needs OpenGL ES.
pub fn plain(options: Options) ?*c.Window {
    // On Wayland SDL shows a window's surface through a renderer of its
    // own. Before 2.0.22 the desktop OpenGL one it picks was seen to
    // crash on Mesa's software driver after a resize (2.0.14 to 2.0.18;
    // not 2.0.22): OpenGL ES there.
    var v: c.Version = undefined;
    c.api.SDL_GetVersion(&v);
    const old = v.major == 2 and v.minor == 0 and v.patch < 22;
    if (old and onWayland()) _ = c.api.SDL_SetHint("SDL_FRAMEBUFFER_ACCELERATION", "opengles2");
    return create(options, 0);
}

/// Closes the window and SDL's video, as far as this surface started it.
pub fn close(window: *c.Window, glc: ?c.GlContext) void {
    if (glc) |g| c.api.SDL_GL_DeleteContext(g);
    c.api.SDL_DestroyWindow(window);
    c.api.SDL_QuitSubSystem(c.INIT_VIDEO);
}

fn onWayland() bool {
    const driver = c.api.SDL_GetCurrentVideoDriver() orelse return false;
    return std.mem.eql(u8, std.mem.span(driver), "wayland");
}

fn create(options: Options, kind: u32) ?*c.Window {
    var flags: u32 = c.WINDOW_ALLOW_HIGHDPI | kind;
    if (options.fullscreen) flags |= c.WINDOW_FULLSCREEN_DESKTOP else flags |= c.WINDOW_RESIZABLE;
    const pos = c.WINDOWPOS_UNDEFINED;
    const side = 16384;
    return c.api.SDL_CreateWindow(options.title, pos, pos, @intCast(@min(options.width, side)), @intCast(@min(options.height, side)), flags);
}

/// Asks SDL for OpenGL ES 3 with eight bits a channel (and alpha when the
/// window is transparent); false if SDL refuses.
fn setGlAttributes(transparent: bool) bool {
    const attrs = [_][2]c_int{
        .{ c.GL_CONTEXT_PROFILE_MASK, c.GL_CONTEXT_PROFILE_ES },
        .{ c.GL_CONTEXT_MAJOR_VERSION, 3 },
        .{ c.GL_CONTEXT_MINOR_VERSION, 0 },
        .{ c.GL_RED_SIZE, 8 },
        .{ c.GL_GREEN_SIZE, 8 },
        .{ c.GL_BLUE_SIZE, 8 },
        .{ c.GL_ALPHA_SIZE, if (transparent) 8 else 0 },
        .{ c.GL_DEPTH_SIZE, 0 },
        .{ c.GL_STENCIL_SIZE, 0 },
        .{ c.GL_DOUBLEBUFFER, 1 },
    };
    for (attrs) |a| if (c.api.SDL_GL_SetAttribute(a[0], a[1]) != 0) return false;
    return true;
}

/// The window's OpenGL ES 3 context, current, its functions loaded.
fn makeContext(window: *c.Window, vsync: bool) ?Made {
    const sdl = &c.api;
    const g = sdl.SDL_GL_CreateContext(window) orelse return null;
    if (sdl.SDL_GL_MakeCurrent(window, g) != 0 or !gl.loadEs()) {
        sdl.SDL_GL_DeleteContext(g);
        return null;
    }
    const wait = vsync and !swapDivides(window);
    return .{ .window = window, .glc = g, .vsync = sdl.SDL_GL_SetSwapInterval(@intFromBool(wait)) == 0 and wait };
}

/// The shortest time between two swaps that wait for the window's
/// display, with room to spare: 0.6 of its period (60 Hz where the
/// display states no rate).
pub fn swapFloor(window: *c.Window) f64 {
    var mode = std.mem.zeroes(c.DisplayMode);
    const display = c.api.SDL_GetWindowDisplayIndex(window);
    const stated = display >= 0 and c.api.SDL_GetCurrentDisplayMode(display, &mode) == 0 and mode.refresh_rate > 0;
    const hz: f64 = if (stated) @floatFromInt(mode.refresh_rate) else 60;
    return 0.6 / hz;
}

/// SDL 2.0.16 on Wayland divides by the display's refresh rate in a swap
/// that waits, and a display that states none (0) is a crash there: such
/// a window swaps without waiting and the loop paces its frames.
fn swapDivides(window: *c.Window) bool {
    var v: c.Version = undefined;
    c.api.SDL_GetVersion(&v);
    if (v.major != 2 or v.minor != 0 or v.patch != 16) return false;
    if (!onWayland()) return false;
    var mode = std.mem.zeroes(c.DisplayMode);
    const display = c.api.SDL_GetWindowDisplayIndex(window);
    return display < 0 or c.api.SDL_GetCurrentDisplayMode(display, &mode) != 0 or mode.refresh_rate <= 0;
}

/// The window's handles in its window system, where the loop waits and a
/// Wayland surface is kept transparent.
pub const Native = struct {
    kind: enum { none, x11, wayland } = .none,
    display: ?*anyopaque = null,
    /// Wayland's wl_surface.
    surface: ?*anyopaque = null,
    /// The display's socket; -1 where there is none.
    socket: c_int = -1,
    flush_fn: ?*const fn (*anyopaque) callconv(.c) c_int = null,
    /// X11: how many events Xlib has read and not handed out.
    queued_fn: ?*const fn (*anyopaque, c_int) callconv(.c) c_int = null,
    marshal: ?*const fn (*anyopaque, u32, ...) callconv(.c) void = null,
    /// Wayland: wl_display_prepare_read and wl_display_cancel_read.
    prepare_fn: ?*const fn (*anyopaque) callconv(.c) c_int = null,
    cancel_fn: ?*const fn (*anyopaque) callconv(.c) void = null,

    pub fn of(window: *c.Window) Native {
        var info = std.mem.zeroes(c.WmInfo);
        // The layout asked for: SDL fills what that version had (the
        // handles below), whatever its own.
        info.version = .{ .major = 2, .minor = 0, .patch = 10 };
        if (c.api.SDL_GetWindowWMInfo(window, &info) == 0) return .{};
        var n: Native = switch (info.subsystem) {
            c.SYSWM_WAYLAND => .{ .kind = .wayland, .display = info.info.wl.display, .surface = info.info.wl.surface },
            c.SYSWM_X11 => .{ .kind = .x11, .display = info.info.x11.display },
            else => return .{},
        };
        const display = n.display orelse return .{};
        const wl = n.kind == .wayland;
        // The library SDL itself has loaded, and no other copy: one opened
        // only here would know nothing of SDL's display. The handle is
        // kept for the process (its functions are called until `destroy`).
        const lib = std.c.dlopen(if (wl) "libwayland-client.so.0" else "libX11.so.6", .{ .LAZY = true, .NOLOAD = true }) orelse return .{};
        const get_fd: *const fn (*anyopaque) callconv(.c) c_int = @ptrCast(@alignCast(std.c.dlsym(lib, if (wl) "wl_display_get_fd" else "XConnectionNumber") orelse return .{}));
        n.socket = get_fd(display);
        if (std.c.dlsym(lib, if (wl) "wl_display_flush" else "XFlush")) |f| n.flush_fn = @ptrCast(@alignCast(f));
        if (wl) {
            if (std.c.dlsym(lib, "wl_proxy_marshal")) |f| n.marshal = @ptrCast(@alignCast(f));
            if (std.c.dlsym(lib, "wl_display_cancel_read")) |cancel| if (std.c.dlsym(lib, "wl_display_prepare_read")) |prepare| {
                n.cancel_fn = @ptrCast(@alignCast(cancel));
                n.prepare_fn = @ptrCast(@alignCast(prepare));
            };
        } else if (std.c.dlsym(lib, "XEventsQueued")) |f| {
            n.queued_fn = @ptrCast(@alignCast(f));
        }
        return n;
    }

    /// X11: events already read from the socket wait in Xlib (a flush
    /// reads what has come): the socket would not say so.
    pub fn readAhead(n: Native) bool {
        const queued = n.queued_fn orelse return false;
        // QueuedAlready: no read, no flush.
        return queued(n.display.?, 0) > 0;
    }

    /// Before a wait on the socket, `endWait` after it. Another thread that
    /// reads the same Wayland display (a video sink's, a driver's) reads
    /// SDL's events too, and the socket no longer says so. False when some
    /// are there already. Until `endWait`, libwayland lets no thread read.
    pub fn beginWait(n: Native) bool {
        const prepare = n.prepare_fn orelse return true;
        return prepare(n.display.?) == 0;
    }

    pub fn endWait(n: Native) void {
        if (n.cancel_fn) |cancel| cancel(n.display.?);
    }

    /// Sends what the client queued for the display.
    pub fn flush(n: Native) void {
        if (n.flush_fn) |f| _ = f(n.display.?);
    }

    /// False on Wayland with an SDL that marks the window opaque (before
    /// 2.24) where its surface can't be told otherwise.
    pub fn canClearOpaque(n: Native, v: c.Version) bool {
        if (!onWayland() or v.major > 2 or v.minor >= 24) return true;
        return n.marshal != null and n.surface != null;
    }

    /// Wayland: no opaque region for the next commit (the frame's swap).
    /// SDL before 2.24 sets the whole window opaque when it is configured
    /// and after each swap, and a compositor may then skip what is under
    /// it. Later SDL sets none for a transparent window: nothing to undo.
    pub fn clearOpaque(n: Native) void {
        const marshal = n.marshal orelse return;
        // wl_surface.set_opaque_region is the surface's request 4; a null
        // region is an empty one.
        marshal(n.surface orelse return, 4, @as(?*anyopaque, null));
    }
};
