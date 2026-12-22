//! SDL 2, loaded when a surface is made (as GTK is in `linux/gtk.zig`): no
//! headers and no libraries at build time, so the SDL host builds from any
//! machine. Each function is looked up by the name of its field. Only what
//! the surface uses; all of it is in SDL 2.0.14, the oldest it ran with.
const std = @import("std");

pub const Window = opaque {};
pub const GlContext = *anyopaque;
pub const Cursor = opaque {};

pub const Version = extern struct { major: u8, minor: u8, patch: u8 };
pub const EventFilter = *const fn (userdata: ?*anyopaque, e: *Event) callconv(.c) c_int;
pub const DisplayMode = extern struct { format: u32, w: c_int, h: c_int, refresh_rate: c_int, driverdata: ?*anyopaque };

pub const Api = struct {
    // The subsystems are counted: an app's own SDL (its audio, say) stays up.
    SDL_InitSubSystem: *const fn (flags: u32) callconv(.c) c_int,
    SDL_QuitSubSystem: *const fn (flags: u32) callconv(.c) void,
    SDL_GetError: *const fn () callconv(.c) [*:0]const u8,
    SDL_GetVersion: *const fn (v: *Version) callconv(.c) void,
    SDL_SetHint: *const fn (name: [*:0]const u8, value: [*:0]const u8) callconv(.c) c_int,
    SDL_GetCurrentVideoDriver: *const fn () callconv(.c) ?[*:0]const u8,
    SDL_CreateWindow: *const fn (title: [*:0]const u8, x: c_int, y: c_int, w: c_int, h: c_int, flags: u32) callconv(.c) ?*Window,
    SDL_DestroyWindow: *const fn (w: *Window) callconv(.c) void,
    SDL_GetWindowSize: *const fn (w: *Window, width: *c_int, height: *c_int) callconv(.c) void,
    SDL_GetWindowDisplayIndex: *const fn (w: *Window) callconv(.c) c_int,
    SDL_GetCurrentDisplayMode: *const fn (display: c_int, mode: *DisplayMode) callconv(.c) c_int,
    SDL_GetWindowID: *const fn (w: *Window) callconv(.c) u32,
    SDL_GetWindowSurface: *const fn (w: *Window) callconv(.c) ?*Surface,
    SDL_UpdateWindowSurface: *const fn (w: *Window) callconv(.c) c_int,
    SDL_GetWindowWMInfo: *const fn (w: *Window, info: *WmInfo) callconv(.c) c_int,
    SDL_GL_SetAttribute: *const fn (attr: c_int, value: c_int) callconv(.c) c_int,
    SDL_GL_GetAttribute: *const fn (attr: c_int, value: *c_int) callconv(.c) c_int,
    SDL_GL_CreateContext: *const fn (w: *Window) callconv(.c) ?GlContext,
    SDL_GL_DeleteContext: *const fn (ctx: GlContext) callconv(.c) void,
    SDL_GL_MakeCurrent: *const fn (w: *Window, ctx: GlContext) callconv(.c) c_int,
    SDL_GL_SetSwapInterval: *const fn (interval: c_int) callconv(.c) c_int,
    SDL_GL_SwapWindow: *const fn (w: *Window) callconv(.c) void,
    SDL_GL_GetDrawableSize: *const fn (w: *Window, width: *c_int, height: *c_int) callconv(.c) void,
    SDL_PollEvent: *const fn (e: *Event) callconv(.c) c_int,
    SDL_WaitEventTimeout: *const fn (e: *Event, ms: c_int) callconv(.c) c_int,
    SDL_PushEvent: *const fn (e: *Event) callconv(.c) c_int,
    SDL_RegisterEvents: *const fn (n: c_int) callconv(.c) u32,
    SDL_AddEventWatch: *const fn (filter: EventFilter, userdata: ?*anyopaque) callconv(.c) void,
    SDL_DelEventWatch: *const fn (filter: EventFilter, userdata: ?*anyopaque) callconv(.c) void,
    SDL_StartTextInput: *const fn () callconv(.c) void,
    SDL_StopTextInput: *const fn () callconv(.c) void,
    SDL_ShowCursor: *const fn (toggle: c_int) callconv(.c) c_int,
    SDL_CreateSystemCursor: *const fn (id: c_int) callconv(.c) ?*Cursor,
    SDL_SetCursor: *const fn (cursor: *Cursor) callconv(.c) void,
    SDL_GetModState: *const fn () callconv(.c) c_int,
    SDL_GetKeyboardState: *const fn (count: ?*c_int) callconv(.c) [*]const u8,
    SDL_SetClipboardText: *const fn (text: [*:0]const u8) callconv(.c) c_int,
    SDL_GetClipboardText: *const fn () callconv(.c) ?[*:0]u8,
    SDL_free: *const fn (ptr: ?*anyopaque) callconv(.c) void,
};

pub var api: Api = undefined;
var loaded = false;
/// The version loaded.
pub var version: Version = undefined;
/// The library is sdl2-compat, SDL 2's functions over SDL 3: what newer
/// distributions install as SDL 2. It counts its patch versions from 50.
pub var over_sdl3 = false;

/// Whether the SDL loaded is older than 2.0.`patch`.
pub fn before(patch: u8) bool {
    return version.major == 2 and version.minor == 0 and version.patch < patch;
}

/// Loads SDL 2's functions; false when it is not installed.
pub fn load() bool {
    if (loaded) return true;
    // SDL takes the launcher's token out of the environment, as GTK does.
    @import("../linux/gtk.zig").protectStartupEnvp();
    const lib = std.c.dlopen("libSDL2-2.0.so.0", .{ .LAZY = true }) orelse
        std.c.dlopen("libSDL2.so", .{ .LAZY = true }) orelse return false;
    inline for (@typeInfo(Api).@"struct".field_names) |name| {
        const sym = std.c.dlsym(lib, name) orelse {
            std.log.warn("nanoui: SDL 2 lacks {s}", .{name});
            _ = std.c.dlclose(lib);
            return false;
        };
        @field(api, name) = @ptrCast(@alignCast(sym));
    }
    api.SDL_GetVersion(&version);
    over_sdl3 = version.patch >= 50;
    loaded = true;
    return true;
}

/// SDL's last error, for logs.
pub fn err() []const u8 {
    return std.mem.span(api.SDL_GetError());
}

pub const INIT_VIDEO: u32 = 0x20;
pub const INIT_EVENTS: u32 = 0x4000;

pub const WINDOW_FULLSCREEN: u32 = 0x1;
pub const WINDOW_OPENGL: u32 = 0x2;
pub const WINDOW_HIDDEN: u32 = 0x8;
pub const WINDOW_BORDERLESS: u32 = 0x10;
pub const WINDOW_RESIZABLE: u32 = 0x20;
pub const WINDOW_FULLSCREEN_DESKTOP: u32 = 0x1001;
pub const WINDOW_ALLOW_HIGHDPI: u32 = 0x2000;
pub const WINDOWPOS_UNDEFINED = 0x1FFF0000;

// SDL_GLattr, by position.
pub const GL_RED_SIZE = 0;
pub const GL_GREEN_SIZE = 1;
pub const GL_BLUE_SIZE = 2;
pub const GL_ALPHA_SIZE = 3;
pub const GL_DOUBLEBUFFER = 5;
pub const GL_DEPTH_SIZE = 6;
pub const GL_STENCIL_SIZE = 7;
pub const GL_CONTEXT_MAJOR_VERSION = 17;
pub const GL_CONTEXT_MINOR_VERSION = 18;
pub const GL_CONTEXT_PROFILE_MASK = 21;
pub const GL_CONTEXT_PROFILE_ES = 0x4;

// Event types.
pub const QUIT = 0x100;
pub const WINDOWEVENT = 0x200;
pub const KEYDOWN = 0x300;
pub const KEYUP = 0x301;
pub const TEXTINPUT = 0x303;
pub const MOUSEMOTION = 0x400;
pub const MOUSEBUTTONDOWN = 0x401;
pub const MOUSEBUTTONUP = 0x402;
pub const MOUSEWHEEL = 0x403;
pub const USEREVENT = 0x8000;

// SDL_WindowEventID.
pub const WINDOWEVENT_SHOWN = 1;
pub const WINDOWEVENT_HIDDEN = 2;
pub const WINDOWEVENT_EXPOSED = 3;
pub const WINDOWEVENT_SIZE_CHANGED = 6;
pub const WINDOWEVENT_MINIMIZED = 7;
pub const WINDOWEVENT_RESTORED = 9;
pub const WINDOWEVENT_LEAVE = 11;
pub const WINDOWEVENT_FOCUS_GAINED = 12;
pub const WINDOWEVENT_FOCUS_LOST = 13;
pub const WINDOWEVENT_CLOSE = 14;

pub const BUTTON_LEFT = 1;
pub const BUTTON_RIGHT = 3;

pub const KMOD_SHIFT = 0x0003;
pub const KMOD_CTRL = 0x00C0;
pub const KMOD_ALT = 0x0300;
pub const KMOD_RALT = 0x0200;
pub const KMOD_GUI = 0x0C00;

/// SDL_Event: 56 bytes; its members with 64-bit ids align it to 8.
pub const Event = extern struct {
    kind: u32 align(8),
    timestamp: u32,
    rest: [48]u8,

    pub fn as(e: *const Event, comptime T: type) *const T {
        return @ptrCast(e);
    }
};

pub const Keysym = extern struct { scancode: i32, sym: i32, mod: u16, unused: u32 };
pub const KeyboardEvent = extern struct { kind: u32, timestamp: u32, window: u32, state: u8, repeat: u8, pad2: u8, pad3: u8, keysym: Keysym };
pub const TextInputEvent = extern struct { kind: u32, timestamp: u32, window: u32, text: [32]u8 };
pub const MouseMotionEvent = extern struct { kind: u32, timestamp: u32, window: u32, which: u32, state: u32, x: i32, y: i32, xrel: i32, yrel: i32 };
pub const MouseButtonEvent = extern struct { kind: u32, timestamp: u32, window: u32, which: u32, button: u8, state: u8, clicks: u8, pad: u8, x: i32, y: i32 };
pub const MouseWheelEvent = extern struct { kind: u32, timestamp: u32, window: u32, which: u32, x: i32, y: i32, direction: u32 };
pub const WindowEvent = extern struct { kind: u32, timestamp: u32, window: u32, event: u8, pad1: u8, pad2: u8, pad3: u8, data1: i32, data2: i32 };
pub const UserEvent = extern struct { kind: u32, timestamp: u32, window: u32, code: i32, data1: ?*anyopaque, data2: ?*anyopaque };

/// The window's surface for the CPU renderer's pixels.
pub const Surface = extern struct {
    flags: u32,
    format: *const PixelFormat,
    w: c_int,
    h: c_int,
    pitch: c_int,
    pixels: ?[*]u8,
};

pub const PixelFormat = extern struct { format: u32, palette: ?*anyopaque, bits: u8, bytes: u8 };

/// Byte order B, G, R, A in memory: the CPU renderer's own.
pub const PIXELFORMAT_ARGB8888 = 0x16362004;
pub const PIXELFORMAT_RGB888 = 0x16161804;
/// R, G, B, A in memory.
pub const PIXELFORMAT_ABGR8888 = 0x16762004;
pub const PIXELFORMAT_BGR888 = 0x16561804;

/// SDL_SysWMinfo: the version asked for, the window system, and its
/// handles (a union of 64 bytes at most).
pub const WmInfo = extern struct {
    version: Version,
    subsystem: c_int,
    info: extern union { x11: extern struct { display: ?*anyopaque, window: c_ulong }, wl: extern struct { display: ?*anyopaque, surface: ?*anyopaque }, pad: [64]u8 } align(@alignOf(usize)),
};

pub const SYSWM_X11 = 2;
pub const SYSWM_WAYLAND = 6;

// Keycodes: characters as themselves, the rest as scancode | 1 << 30.
pub const K_RETURN = '\r';
pub const K_ESCAPE = 0x1b;
pub const K_BACKSPACE = 0x08;
pub const K_TAB = '\t';
pub const K_DELETE = 0x7f;

pub fn scancodeKey(scancode: i32) i32 {
    return scancode | 1 << 30;
}

pub const K_F1 = scancodeKey(58);
pub const K_F12 = scancodeKey(69);
pub const K_INSERT = scancodeKey(73);
pub const K_HOME = scancodeKey(74);
pub const K_PAGEUP = scancodeKey(75);
pub const K_END = scancodeKey(77);
pub const K_PAGEDOWN = scancodeKey(78);
pub const K_RIGHT = scancodeKey(79);
pub const K_LEFT = scancodeKey(80);
pub const K_DOWN = scancodeKey(81);
pub const K_UP = scancodeKey(82);
pub const K_KP_ENTER = scancodeKey(88);
pub const K_SELECT = scancodeKey(119);
pub const K_AC_BACK = scancodeKey(270);
/// SDL 3's number for it, which sdl2-compat passes on; Sleep in SDL 2.
pub const K_AC_BACK_SDL3 = scancodeKey(282);

comptime {
    // On every target built, not only where the tests run: 32-bit too.
    std.debug.assert(@sizeOf(Event) == 56 and @alignOf(Event) == 8);
    std.debug.assert(@sizeOf(KeyboardEvent) == 32 and @offsetOf(KeyboardEvent, "keysym") == 16);
    std.debug.assert(@offsetOf(WmInfo, "info") == 8 and @sizeOf(WmInfo) == 72);
    std.debug.assert(@sizeOf(TextInputEvent) == 44 and @offsetOf(TextInputEvent, "text") == 12);
    std.debug.assert(@sizeOf(MouseMotionEvent) == 36 and @sizeOf(MouseButtonEvent) == 28);
    std.debug.assert(@sizeOf(MouseWheelEvent) == 28 and @sizeOf(WindowEvent) == 24);
    std.debug.assert(@offsetOf(Surface, "pitch") == 8 + 2 * @sizeOf(usize));
}

test "SDL's structs keep their C sizes" {
    try std.testing.expectEqual(56, @sizeOf(Event));
    try std.testing.expectEqual(8, @alignOf(Event));
    try std.testing.expectEqual(32, @sizeOf(KeyboardEvent));
    try std.testing.expectEqual(44, @sizeOf(TextInputEvent));
    try std.testing.expectEqual(28, @sizeOf(MouseButtonEvent));
    try std.testing.expectEqual(24, @sizeOf(WindowEvent));
    try std.testing.expect(@sizeOf(UserEvent) <= 56);
}
